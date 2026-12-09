import Foundation

/// Loading a core terminal's earlier output: the rows of history each load asks for.
enum HerdrCoreEarlierOutput {
    /// The rows of history the loads ask for, in turn, after the 2,000 every attach brings
    /// (`HerdrCorePane.historyRows`), and none after the last.
    static let steps = [5_000, 10_000]

    /// How long a load waits for core's whole picture once core answered. A picture core can't queue never comes
    /// (`HerdrCorePane`), and output that never stops keeps a stream from going quiet, so the wait ends here: past the
    /// largest picture core sends (`wire.rs` `MAX_PENDING`, 4 MiB), which takes about 14 s at 3 Mbit/s with a 250 ms
    /// round trip (a 3.7 MB picture took 12.0 to 12.3 s there).
    static let pictureLimit = Duration.seconds(20)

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
}
