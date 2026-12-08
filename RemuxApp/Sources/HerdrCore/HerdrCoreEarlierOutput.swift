import Foundation

/// Loading a core terminal's earlier output: the rows of history each load asks for, and where the rows a person reads
/// are in the terminal a load brings.
///
/// Core has no call for older rows alone, so a load is a second attach of the terminal with more history
/// (`HerdrCorePane.init(loadingFrom:)`), whose terminal is put where the reader is before it takes the screen. Core's
/// rows carry no numbers, so the place is found by the rows' text, as measured on recorded loads of Claude Code, zsh
/// and plain output (N9b groundwork, 78 places of 78 found right, none wrong).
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
        /// The row of the load's terminal whose screen shows the reader's rows where the reader sees them.
        case found(UInt64)
        /// No row within the search does.
        case none
        /// A row couldn't be read: the program is inside a synchronized update. Asked again after its next output.
        case unreadable
    }

    /// Where the rows the reader sees, `reading` (the screen's rows from its top), stand in the load's terminal, whose
    /// screen `rows(row)` reads scrolled to `row`, up to `last`, its newest screen's top.
    ///
    /// The search starts at `guess`, the row as far from the load's newest row as the reader's is from the screen's
    /// newest row, and goes outward from it, nearest first, up to `window` rows either way: the rows the terminal on
    /// screen gained since the tap, and a screen. A row matches when its screen's rows, blank rows left out, and the
    /// reader's, blank rows left out, are one the start of the other, with the first row that isn't blank on the same
    /// line of the screen: the two terminals differ only in blank rows around where each one's picture ended. A
    /// reader's screen with nothing but blank rows has no place.
    static func place(
        of reading: [String],
        guess: Int64,
        window: Int64,
        last: UInt64,
        rows: (UInt64) -> [String]?
    ) -> Place {
        let anchor = Screen(reading)
        guard anchor.firstText != nil else { return .none }
        var step: Int64 = 0
        while abs(step) <= window {
            let row = guess + step
            if row >= 0, UInt64(row) <= last {
                guard let there = rows(UInt64(row)) else { return .unreadable }
                if Screen(there).matches(anchor) { return .found(UInt64(row)) }
            }
            step = step > 0 ? -step : -step + 1
        }
        return .none
    }

    /// A screen's rows as the finder compares them.
    private struct Screen {
        /// The rows that aren't blank, in order.
        let text: [String]
        /// The line of the first of them on the screen.
        let firstText: Int?

        init(_ rows: [String]) {
            let isText = { (row: String) in !row.trimmingCharacters(in: .whitespaces).isEmpty }
            text = rows.filter(isText)
            firstText = rows.firstIndex(where: isText)
        }

        func matches(_ other: Screen) -> Bool {
            let shared = min(text.count, other.text.count)
            return shared > 0 && firstText == other.firstText && text.prefix(shared).elementsEqual(other.text.prefix(shared))
        }
    }
}
