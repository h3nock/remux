import Foundation

/// Loading a core terminal's earlier output: the rows of history each load asks for, and where the rows a person reads
/// are in the terminal a load brings.
///
/// Core has no call for older rows alone, so a load is a second attach of the terminal with more history
/// (`HerdrCorePane.init(loadingFrom:)`), whose terminal is put where the reader is before it takes the screen. Core's
/// rows carry no numbers, so the place is found by the text (`place`).
enum HerdrCoreEarlierOutput {
    /// The rows of history the loads ask for, in turn: one more step per tap, after the 2,000 every attach brings
    /// (`HerdrCorePane.historyRows`), and none after the last.
    static let steps = [5_000, 10_000]

    /// How long a load waits for core's whole picture once core answered. A picture core can't queue never comes
    /// (`HerdrCorePane`), and output that never stops keeps a stream from going quiet, so the wait ends here: past the
    /// largest picture core sends (`wire.rs` `MAX_PENDING`, 4 MiB), which takes about 14 s at 3 Mbit/s with a 250 ms
    /// round trip (a 3.7 MB picture took 12.0 to 12.3 s there).
    static let pictureLimit = Duration.seconds(20)

    /// How long a load whose picture is in waits, with the screen at rest, on what it needs from the phone's terminals:
    /// rows on screen it can read, which a program inside a synchronized update or on its alternate screen keeps from
    /// it, and its renderer's first frame. Each takes milliseconds; a synchronized update only ends with the program's
    /// own end of it, since a terminal fed by a producer runs none of Ghostty's own wait on one (`termio/Thread.zig`
    /// `sync_reset_ms`); the first frame has its own 2 s limit (`TerminalPaneRenderer.framePublicationTimeout`), which
    /// this outlasts, so a renderer that fails says so first.
    static let screenLimit = Duration.seconds(3)

    /// The rows a load asks for, for a terminal holding `history` rows of history above `screenRows`: the first step
    /// more than a screen past what it holds, so a load always brings more than one screen; nil when no step is.
    static func step(holding history: UInt64, screenRows: UInt64) -> Int? {
        steps.first { UInt64($0) > history + screenRows }
    }

    /// Whether core held nothing older than an attach brought: its picture had fewer rows of history than it asked
    /// for, less a screen, for the rows core counts differently from the phone at the picture's end.
    static func holdsAll(pictureHistory: UInt64, asked: Int, screenRows: UInt64) -> Bool {
        pictureHistory + screenRows < UInt64(asked)
    }

    enum Place: Equatable {
        /// The row of the load's terminal to start its screen at, so the reader's text is where the reader sees it.
        case found(UInt64)
        /// The reader's text isn't within the search.
        case none
    }

    /// A terminal's rows read as text alone, every space and row break left out: each terminal breaks rows where its
    /// width did, and core paints history with every row break kept (`ghostty-vt` `lib.rs` `paint`, `unwrap: false`),
    /// so once the width changes, the rows of the phone's picture keep the old width's breaks while core's rows take the
    /// new width's; the text is the same. Read as UTF-8, which both terminals' rows are written in alike.
    struct Text {
        /// The bytes of the text, spaces and tabs left out.
        private(set) var bytes: [UInt8] = []
        /// Where each row's text starts in `bytes`.
        private var starts: [Int] = []

        init(_ rows: [String]) {
            starts.reserveCapacity(rows.count)
            for line in rows {
                starts.append(bytes.count)
                bytes.append(contentsOf: line.utf8.lazy.filter { $0 != 0x20 && $0 != 0x09 })
            }
        }

        var count: Int { bytes.count }

        /// Where the text of `row` starts, or the end past the last row.
        func start(of row: Int) -> Int {
            row < starts.count ? starts[row] : bytes.count
        }

        /// The row the byte at `index` is on: the last that starts at or before it.
        func row(of index: Int) -> Int {
            var low = 0, high = starts.count
            while low < high {
                let middle = (low + high) / 2
                if starts[middle] <= index { low = middle + 1 } else { high = middle }
            }
            return low - 1
        }
    }

    /// Where the reader's rows stand in the load's terminal, whose text is `loaded`. `reading` is the terminal on
    /// screen's text, whose screen shows `screenRows` rows from row `top`.
    ///
    /// Both terminals end with the same text, so the reader's text is as far from the load's end as from the phone's,
    /// in text though not in rows (`Text`); a program that prints again at each width, as Claude Code does, leaves
    /// copies of the same text, and that distance tells the reader's copy from the others. The screen's text is looked
    /// for that far from the load's end, up to `slack` bytes either way: output one terminal has before the other, and
    /// a screen the program may be drawing. The load's screen starts as many rows above the row the reader's text
    /// starts on as the reader's does. A screen without text, or one whose text starts other rows within the slack, so
    /// that which is the reader's isn't certain, has no place.
    static func place(of reading: Text, top: Int, screenRows: Int, slack: Int, in loaded: Text) -> Place {
        let first = reading.start(of: top), last = reading.start(of: top + screenRows)
        guard first < last else { return .none }
        let screen = reading.bytes[first..<last]
        let above = reading.row(of: first) - top
        let at = loaded.count - (reading.count - first)
        var found: UInt64?
        for start in stride(from: max(0, at - slack), through: min(loaded.count - screen.count, at + slack), by: 1)
        where loaded.bytes[start..<(start + screen.count)].elementsEqual(screen) {
            let row = UInt64(max(0, loaded.row(of: start) - above))
            guard found == nil || found == row else { return .none }
            found = row
        }
        return found.map { .found($0) } ?? .none
    }
}
