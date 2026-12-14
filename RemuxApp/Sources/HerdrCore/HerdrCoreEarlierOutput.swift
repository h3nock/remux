import Foundation

/// Loading a core terminal's earlier output: the rows of history each load asks for, and where the history the
/// terminal on screen holds is in the rows a load brought, so the older ones go above it.
///
/// Core has no call for older rows alone, so a load is a second attach of the terminal with more history, as an
/// observer (`HerdrCoreHistoryFetch`). Core's rows carry no numbers, so the place is found by the text (`join`).
enum HerdrCoreEarlierOutput {
    /// The rows of history the loads ask for, in turn, after the 2,000 every attach brings
    /// (`HerdrCorePane.historyRows`), and none after the last.
    static let steps = [5_000, 10_000]

    /// How long a load waits for core's whole picture once core answered, on a core that doesn't mark its pictures
    /// (0.1.11). A picture core can't queue never comes (`HerdrCorePane`), and output that never stops keeps a stream
    /// from going quiet, so the wait ends here: past the largest picture core sends (`wire.rs` `MAX_PENDING`, 4 MiB),
    /// which takes about 14 s at 3 Mbit/s with a 250 ms round trip (a 3.7 MB picture took 12.0 to 12.3 s there).
    static let pictureLimit = Duration.seconds(20)

    /// How long a load waits for the first byte of a picture core marks once core answered. Core queues the picture
    /// before it answers and sends it right behind the answer (`viewers.rs` `attach`, `server.rs`), or sends nothing of
    /// one its queue can't hold; what follows the first byte core ends itself, with the picture's end or a cut
    /// (`HerdrCorePaintEnd`), and a link that dies ends with the connection. At 3 Mbit/s with a 250 ms round trip the
    /// byte came 0 to 0.4 s after the answer, with or without other terminals printing hard on the connection.
    static let firstByteLimit = Duration.seconds(3)

    /// The rows a load asks for, for a terminal holding `history` rows of history above `screenRows`: the first step
    /// more than a screen past what it holds, so a load always brings more than one screen, and past `used`, a step
    /// whose full reply brought nothing older than the terminal held; nil when no step is.
    static func step(holding history: UInt64, screenRows: UInt64, after used: Int? = nil) -> Int? {
        steps.first { UInt64($0) > history + screenRows && $0 > (used ?? 0) }
    }

    /// Whether core held nothing older than an attach brought: its picture had fewer rows of history than it asked
    /// for, less a screen, for the rows core counts differently from the phone at the picture's end.
    static func holdsAll(pictureHistory: UInt64, asked: Int, screenRows: UInt64) -> Bool {
        pictureHistory + screenRows < UInt64(asked)
    }

    /// A terminal's rows as read (`HerdrTerminalRows`), and their text without spaces and tabs, its ink. Each terminal
    /// breaks rows where its width did, and core paints history with every row break kept (`ghostty-vt` `lib.rs`
    /// `paint`, `unwrap: false`), so once the width changes, the phone's rows keep the old width's breaks while core's
    /// take the new width's, and the cells a row leaves empty read as spaces or not at all; the ink is the same.
    struct Rows: Sendable {
        /// The rows as UTF-8 text: row i is line i, lines separated by a line feed, with none after the last.
        let text: [UInt8]
        /// Where each row's line starts in `text`, and one more past the last.
        private(set) var lineStarts = [0]
        /// The rows' ink, in order.
        private(set) var ink: [UInt8] = []
        /// Where each row's ink starts in `ink`, and its end past the last row.
        private(set) var inkStarts = [0]

        init(_ text: [UInt8]) {
            self.text = text
            ink.reserveCapacity(text.count)
            for (index, byte) in text.enumerated() {
                switch byte {
                case 0x0A:
                    lineStarts.append(index + 1)
                    inkStarts.append(ink.count)
                case 0x20, 0x09:
                    continue
                default:
                    ink.append(byte)
                }
            }
            lineStarts.append(text.count + 1)
            inkStarts.append(ink.count)
        }

        var count: Int { lineStarts.count - 1 }

        /// The text of `row`'s line.
        func line(_ row: Int) -> ArraySlice<UInt8> {
            text[lineStarts[row]..<(lineStarts[row + 1] - 1)]
        }

        /// Whether `row` has no ink.
        func isBlank(_ row: Int) -> Bool {
            inkStarts[row] == inkStarts[row + 1]
        }

        /// The row the ink byte at `index` is on.
        func row(holding index: Int) -> Int {
            // The last row starting at or before it: blank rows before it start there too.
            var low = 0, high = count
            while low < high {
                let middle = (low + high) / 2
                if inkStarts[middle] <= index { low = middle + 1 } else { high = middle }
            }
            return low - 1
        }
    }

    /// Where the terminal on screen's oldest row goes in the rows a load brought: below `rows` of them, and when the
    /// terminal on screen's oldest row starts inside the next one, after `offset` bytes of that row's line: before the
    /// spaces the oldest row starts with.
    struct Join: Equatable, Sendable {
        let rows: Int
        let offset: Int

        /// The terminal on screen's oldest row is the load's.
        var addsNothing: Bool { rows == 0 && offset == 0 }
    }

    /// Where the history the terminal on screen held as the load began, the first `historyRows` of `held`, is in
    /// `brought`, the load's rows; nil unless that is certain. `inkNow` is the length of the terminal on screen's ink
    /// now (`Rows.ink`), history and screen.
    ///
    /// Both terminals end with the same output, so the history is as far from the end of the load's ink as it is from
    /// the end of the phone's, give or take the phone's ink after the history: a screen, and output one terminal has
    /// before the other. The whole history's ink is looked for that far from the load's end, exactly: found once there,
    /// it is the place. A tab that repeats itself holds copies of the same text, and that distance tells the phone's
    /// copy from the others; history found twice there, or not at all, as for a phone that missed some of the
    /// terminal's output, or a load that brought no history, has no place. The history's blank rows at its top are
    /// counted back from the place, over rows of the load that are blank too.
    static func join(held: Rows, historyRows: Int, inkNow: Int, in brought: Rows) -> Join? {
        let length = held.inkStarts[historyRows]
        guard length > 0 else { return nil }
        let at = brought.ink.count - inkNow
        let slack = inkNow - length
        let low = max(0, at - slack), high = min(brought.ink.count - length, at + slack)
        guard low <= high else { return nil }
        let found: Int? = held.ink.withUnsafeBufferPointer { history in
            brought.ink.withUnsafeBufferPointer { loaded in
                var found: Int?
                for start in low...high
                where loaded[start] == history[0] && memcmp(loaded.baseAddress! + start, history.baseAddress!, length) == 0 {
                    guard found == nil else { return nil }
                    found = start
                }
                return found
            }
        }
        guard let found else { return nil }
        let row = brought.row(holding: found)
        let blank = (0..<historyRows).prefix(while: held.isBlank).count
        let first = row - blank
        guard first >= 0, (first..<row).allSatisfy(brought.isBlank) else { return nil }
        let inkBefore = found - brought.inkStarts[row]
        // Blank rows above the oldest row start where a load's row does.
        guard blank == 0 else { return inkBefore == 0 ? Join(rows: first, offset: 0) : nil }
        let line = brought.line(row)
        guard let seam = line.indices.lazy.filter({ !isSpace(line[$0]) }).dropFirst(inkBefore).first else { return nil }
        // The oldest row starts with the spaces before its ink, which the load has before it too: in its row, and, where
        // that row starts with the ink or some of the spaces, at the end of the row above. The seam goes before them, as
        // many as the load has there, so the row above doesn't end with them again.
        let spaces = held.line(0).prefix(while: isSpace).count
        let inRow = line[..<seam].reversed().prefix(while: isSpace).count
        let fromRow = min(spaces, inRow)
        let fromAbove = row > 0 && seam - inRow == line.startIndex
            ? min(spaces - fromRow, brought.line(row - 1).reversed().prefix(while: isSpace).count)
            : 0
        guard fromAbove > 0 else { return Join(rows: row, offset: seam - fromRow - line.startIndex) }
        return Join(rows: row - 1, offset: brought.line(row - 1).count - fromAbove)
    }

    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09
    }
}
