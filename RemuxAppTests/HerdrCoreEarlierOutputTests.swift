import GhosttyKit
import XCTest
@testable import Remux

/// The rows each load of earlier output asks for, and where the history the terminal on screen holds is in the rows a
/// load brought. Histories are synthetic, shaped like terminals the rule was replayed on.
final class HerdrCoreEarlierOutputTests: XCTestCase {
    /// The terminals a join lands in need the terminal library started, which the app's runtime does before any pane.
    @MainActor
    override func setUp() async throws {
        _ = try GhosttyKitRuntime()
    }

    /// Each load asks for the first step more than a screen past the history the terminal holds, so it always brings
    /// more than a screen; past the last step, there is none.
    func testEachLoadAsksForTheFirstStepMoreThanAScreenPastWhatTheTerminalHolds() {
        XCTAssertEqual(HerdrCoreEarlierOutput.step(holding: 2_000, screenRows: 41), 5_000)
        XCTAssertEqual(HerdrCoreEarlierOutput.step(holding: 4_959, screenRows: 41), 10_000)
        XCTAssertEqual(HerdrCoreEarlierOutput.step(holding: 4_958, screenRows: 41), 5_000)
        XCTAssertEqual(HerdrCoreEarlierOutput.step(holding: 5_000, screenRows: 41), 10_000)
        XCTAssertNil(HerdrCoreEarlierOutput.step(holding: 9_959, screenRows: 41))
        XCTAssertNil(HerdrCoreEarlierOutput.step(holding: 12_000, screenRows: 41))
    }

    /// Core held nothing older than an attach brought when its picture had fewer rows of history than it asked for,
    /// by more than a screen.
    func testCoreHeldAllItHadWhenThePictureBroughtLessThanAskedByMoreThanAScreen() {
        XCTAssertTrue(HerdrCoreEarlierOutput.holdsAll(pictureHistory: 300, asked: 2_000, screenRows: 41))
        XCTAssertTrue(HerdrCoreEarlierOutput.holdsAll(pictureHistory: 1_958, asked: 2_000, screenRows: 41))
        XCTAssertFalse(HerdrCoreEarlierOutput.holdsAll(pictureHistory: 1_959, asked: 2_000, screenRows: 41))
        XCTAssertFalse(HerdrCoreEarlierOutput.holdsAll(pictureHistory: 2_000, asked: 2_000, screenRows: 41))
    }

    /// A full reply that brought nothing older than the terminal held uses its step up: the next load asks for the step
    /// after it, and after the last, there is none.
    func testAStepWhoseFullReplyBroughtNothingOlderIsntAskedAgain() {
        XCTAssertEqual(HerdrCoreEarlierOutput.step(holding: 2_000, screenRows: 41, after: 5_000), 10_000)
        XCTAssertNil(HerdrCoreEarlierOutput.step(holding: 2_000, screenRows: 41, after: 10_000))
        XCTAssertEqual(HerdrCoreEarlierOutput.step(holding: 5_000, screenRows: 41, after: 5_000), 10_000)
    }

    /// The phone's history is found where it is as far from the end of the load's rows as from the end of the phone's:
    /// the rows above it there are the older ones, whatever output the phone took since the load began, or before the
    /// load's terminal.
    func testThePhonesHistoryIsFoundAsFarFromTheEndOfTheLoadsRowsAsFromThePhones() {
        let core = (1...6_000).map { "row \($0) of the output" }
        let phone = Array(core[3_959...])
        let brought = Array(core[959...])

        XCTAssertEqual(Self.join(phone, screen: 41, in: brought), .init(rows: 3_000, offset: 0))
        // Output since the load began: the phone ahead of the load's picture, or behind it.
        XCTAssertEqual(Self.join(phone, screen: 41, now: phone + ["row 6001 of the output"], in: brought), .init(rows: 3_000, offset: 0))
        XCTAssertEqual(Self.join(phone, screen: 41, in: brought + ["row 6001 of the output", "row 6002"]), .init(rows: 3_000, offset: 0))
        // The phone's oldest row is the load's: nothing older.
        XCTAssertEqual(Self.join(phone, screen: 41, in: phone), .init(rows: 0, offset: 0))
        XCTAssertTrue(Self.join(phone, screen: 41, in: phone)!.addsNothing)
    }

    /// A tab that repeats a block holds copies of the phone's history; the one as far from the end as on the phone is
    /// its own. A block shorter than the slack, the screen, puts two copies there: no place, rather than a guess.
    func testOfCopiesOfThePhonesHistoryItsOwnIsTheOneAsFarFromTheEnd() {
        let block = (1...150).map { "step \($0): the agent prints this again" }
        let core = (1...30).flatMap { _ in block } + ["$ "]
        let phone = Array(core[(core.count - 2_041)...])
        let brought = Array(core[(core.count - 4_041)...])
        XCTAssertEqual(Self.join(phone, screen: 41, in: brought), .init(rows: 2_000, offset: 0))

        let short = (1...20).map { "y\($0 % 2)" }
        let repeated = (1...300).flatMap { _ in short }
        XCTAssertNil(Self.join(Array(repeated[(repeated.count - 2_041)...]), screen: 41, in: Array(repeated[(repeated.count - 5_041)...])))
    }

    /// The rows a width change broke elsewhere hold the same text: the history is found all the same.
    func testThePhonesHistoryIsFoundWhereTheRowsBreakElsewhere() {
        let lines = (1...800).map { "L\($0) " + String(repeating: "abcdefgh ", count: $0 % 4 + 1) + "end" }
        let brought = lines.flatMap { Self.broken($0, at: 30) }
        let phone = lines[300...].flatMap { Self.broken($0, at: 12) }
        XCTAssertEqual(
            Self.join(phone, screen: 41, in: brought),
            .init(rows: brought.firstIndex { $0.hasPrefix("L301 ") }!, offset: 0)
        )
    }

    /// The phone's oldest row starts inside one of the load's rows, as after the phone turned: the seam is at the cell
    /// where the phone's row starts, the space it starts with included, given in bytes of that row's line, past
    /// characters of more than one byte; the rows above it are the older ones.
    func testThePhonesOldestRowStartingInsideOneOfTheLoadsGivesTheSeamInBytes() {
        let first = "\u{6f22}\u{5b57}\u{6f22}\u{5b57} ab cdef ghij klmn opqr stuv wxyz"
        let lines = (1...300).map { "line \($0) of the output" } + [first] + (301...900).map { "line \($0) of the output" }
        let brought = lines.flatMap { Self.broken($0, at: 30) }
        let row = brought.firstIndex(of: String(first.prefix(30)))!
        // The phone, 12 wide, kept the long line from its second row on.
        let phone = Array(Self.broken(first, at: 12).dropFirst(1)) + lines[301...].flatMap { Self.broken($0, at: 12) }
        XCTAssertEqual(phone[0], " ghij klmn o")
        XCTAssertEqual(Self.join(phone, screen: 41, in: brought), .init(rows: row, offset: 4 * 3 + 8))
        XCTAssertEqual(
            Array(Self.rows(brought).line(row).prefix(20)), Array("\u{6f22}\u{5b57}\u{6f22}\u{5b57} ab cdef".utf8),
            "the bytes before the seam"
        )
        // Text starting inside a row of the load can't have a blank row above it on the phone, even over a blank row
        // of the load.
        let blankAbove = Array(brought[..<row]) + [""] + Array(brought[row...])
        XCTAssertEqual(Self.join(phone, screen: 41, in: blankAbove), .init(rows: row + 1, offset: 4 * 3 + 8))
        XCTAssertNil(Self.join([""] + phone, screen: 41, in: blankAbove))
    }

    /// Blank rows at the top of the phone's history are counted back from its first text, over rows of the load that
    /// are blank too; where the load has text there, there is no place.
    func testBlankRowsAtTheTopOfThePhonesHistoryAreBlankRowsOfTheLoad() {
        let core = (1...1_000).map { "row \($0)" } + ["", "", ""] + (1_001...4_000).map { "row \($0)" }
        let phone = Array(core[1_001...])
        XCTAssertEqual(Self.join(phone, screen: 41, in: core), .init(rows: 1_001, offset: 0))
        XCTAssertEqual(Self.join([""] + phone, screen: 41, in: core), .init(rows: 1_000, offset: 0))
        XCTAssertNil(Self.join(["", ""] + phone, screen: 41, in: core), "the load's row there has text")
        XCTAssertNil(Self.join(["", ""] + phone, screen: 41, in: Array(core[1_001...])), "the load has fewer blank rows")
        let wholly = Array(repeating: "", count: 2_000) + Array(repeating: "", count: 41)
        XCTAssertNil(Self.join(wholly, screen: 41, in: Array(repeating: "", count: 5_041)), "history without text")
    }

    /// History the load hasn't got has no place: the phone missed some of the terminal's output, or the load's
    /// picture came without history, as core paints a terminal whose program shows its alternate screen on 0.1.11.
    func testHistoryTheLoadHasntGotHasNoPlace() {
        let core = (1...6_000).map { "row \($0)" }
        var missed = Array(core[3_959...])
        missed.removeSubrange(500..<620)
        XCTAssertNil(Self.join(missed, screen: 41, in: Array(core[959...])))
        XCTAssertNil(Self.join(Array(core[3_959...]), screen: 41, in: Array(core[(core.count - 41)...])))
    }

    /// Loads in turn, each finding the history the one before it brought, a seam inside a row included: the row cut
    /// there ends at the seam, and its empty cells read as nothing at its end.
    func testLoadsInTurnEachFindTheHistoryTheOneBeforeBrought() throws {
        let lines = (1...20_000).map { "prompt \($0) " + String(repeating: "word ", count: $0 % 7) + "$ " }
        let core = lines.flatMap { Self.broken($0, at: 30) }
        var phone = Array(lines[18_000...].flatMap { Self.broken($0, at: 12) }.dropFirst(5))
        for asked in [5_000, 10_000] {
            let brought = Array(core[(core.count - asked - 41)...])
            let join = try XCTUnwrap(Self.join(phone, screen: 41, in: brought), "asking \(asked)")
            XCTAssertGreaterThan(join.rows, 0, "asking \(asked)")
            if asked == 5_000 { XCTAssertGreaterThan(join.offset, 0, "the first seam is inside a row") }
            // The row cut at the seam reads as the line up to it, less the empty cells at its end.
            let line = Self.rows(brought).line(join.rows).prefix(join.offset)
            let cut = join.offset == 0 ? [] : [String(decoding: line.reversed().drop { $0 == 0x20 }.reversed(), as: UTF8.self)]
            phone = Array(brought[..<join.rows]) + cut + phone
            XCTAssertEqual(Self.rows(phone).ink, Self.rows(brought).ink, "asking \(asked)")
        }
    }

    /// A seam inside a row, found in rows two terminals read and added by the terminal's own prepend, past a character
    /// two cells wide: the terminal on screen then holds the load's text, its own after it, and the rows it held keep
    /// their place from the bottom.
    func testASeamInsideARowLandsThroughTheTerminalsPrepend() throws {
        let lines = (1...60).map { "\($0) \u{6f22}\u{5b57} " + String(repeating: "ab ", count: $0 % 5 + 3) + "end" }
        let load = try HerdrCorePane.defaultProducer(30, 5)
        XCTAssertEqual(load.feed(Array(lines.joined(separator: "\r\n").utf8)), GHOSTTY_TERMINAL_PRODUCER_RESULT_OK)
        // The phone took the same output in rows 12 characters wide, from the second of line 21's, then turned to 30
        // columns: its rows keep their breaks.
        let phoneRows = Array(lines[20...].flatMap { Self.broken($0, at: 12) }.dropFirst())
        let phone = try HerdrCorePane.defaultProducer(30, 5)
        XCTAssertEqual(phone.feed(Array(phoneRows.joined(separator: "\r\n").utf8)), GHOSTTY_TERMINAL_PRODUCER_RESULT_OK)
        let (source, destination) = (try load.retainTerminal(), try phone.retainTerminal())
        let brought = try XCTUnwrap(source.readRows()), held = try XCTUnwrap(destination.readRows())

        let heldRows = HerdrCoreEarlierOutput.Rows(held.text)
        let join = try XCTUnwrap(HerdrCoreEarlierOutput.join(
            held: heldRows, historyRows: held.historyRows, inkNow: heldRows.ink.count, in: HerdrCoreEarlierOutput.Rows(brought.text)
        ))
        XCTAssertGreaterThan(join.offset, 0)
        let added = destination.prepend(join.rows, offset: join.offset, from: source, expectedTop: held.top)
        XCTAssertEqual(added, HerdrTerminalPrepend(result: GHOSTTY_TERMINAL_PREPEND_RESULT_OK, rows: join.rows + 1, limited: false))
        let after = try XCTUnwrap(destination.readRows())
        XCTAssertEqual(HerdrCoreEarlierOutput.Rows(after.text).ink, HerdrCoreEarlierOutput.Rows(brought.text).ink)
        XCTAssertEqual(after.total, held.total + join.rows + 1)
        XCTAssertNotEqual(after.top, held.top)
        XCTAssertEqual(
            destination.prepend(join.rows, offset: join.offset, from: source, expectedTop: held.top).result,
            GHOSTTY_TERMINAL_PREPEND_RESULT_REFUSED, "a second prepend at the old top"
        )
    }

    /// The phone's oldest row starts with spaces: they stay its own, once, the row above ending before them, the line
    /// reading as the load's, whether the load has them inside a row (30 columns), at the end of the row above the one
    /// its ink starts (17: `xxxxxxxxxxxx     `, `tail`), or split between the two (15: `xxxxxxxxxxxx   `, `  tail`);
    /// with fewer spaces in the load there, the row above ends at its text.
    func testTheSpacesTheOldestRowStartsWithAreAddedOnce() throws {
        let later = (1...100).map { "shell output \($0)" }
        for (width, loaded, kept): (UInt16, String, String) in [
            (30, "xxxxxxxxxxxx     tail", "     tail"), (30, "xxxxxxxxxxxx  tail", "     tail"),
            (17, "xxxxxxxxxxxx     tail", "     tail"), (15, "xxxxxxxxxxxx     tail", "     tail"),
        ] {
            let load = try HerdrCorePane.defaultProducer(width, 5), phone = try HerdrCorePane.defaultProducer(width, 5)
            XCTAssertEqual(load.feed(Array((["older", loaded] + later).joined(separator: "\r\n").utf8)), GHOSTTY_TERMINAL_PRODUCER_RESULT_OK)
            XCTAssertEqual(phone.feed(Array(([kept] + later).joined(separator: "\r\n").utf8)), GHOSTTY_TERMINAL_PRODUCER_RESULT_OK)
            let (source, destination) = (try load.retainTerminal(), try phone.retainTerminal())
            let held = try XCTUnwrap(destination.readRows()), heldRows = HerdrCoreEarlierOutput.Rows(held.text)
            let join = try XCTUnwrap(HerdrCoreEarlierOutput.join(
                held: heldRows, historyRows: held.historyRows, inkNow: heldRows.ink.count,
                in: HerdrCoreEarlierOutput.Rows(try XCTUnwrap(source.readRows()).text)
            ))
            XCTAssertEqual(join, .init(rows: 1, offset: 12), "\(width) \(loaded)")
            XCTAssertEqual(destination.prepend(join.rows, offset: join.offset, from: source, expectedTop: held.top).rows, 2)
            let lines = String(decoding: try XCTUnwrap(destination.readRows()).text, as: UTF8.self).components(separatedBy: "\n")
            XCTAssertEqual(Array(lines.prefix(3)), ["older", "xxxxxxxxxxxx", kept], "\(width) \(loaded)")
            // Narrower, as wide as the row above's text, no row of the spaces comes between them.
            XCTAssertEqual(phone.resize(columns: 12, rows: 5, cellWidthPx: 10, cellHeightPx: 20), GHOSTTY_TERMINAL_PRODUCER_RESULT_OK)
            let narrow = String(decoding: try XCTUnwrap(destination.readRows()).text, as: UTF8.self).components(separatedBy: "\n")
            XCTAssertEqual(Array(narrow.prefix(3)), ["older", "xxxxxxxxxxxx", kept], "\(width) \(loaded)")
        }
    }

    private static func rows(_ lines: [String]) -> HerdrCoreEarlierOutput.Rows {
        HerdrCoreEarlierOutput.Rows(Array(lines.joined(separator: "\n").utf8))
    }

    /// Where `phone`'s history, all but its last `screen` rows, is in `brought`, with `now` the phone's rows by the time
    /// the load's are read.
    private static func join(_ phone: [String], screen: Int, now: [String]? = nil, in brought: [String]) -> HerdrCoreEarlierOutput.Join? {
        HerdrCoreEarlierOutput.join(
            held: rows(phone), historyRows: phone.count - screen, inkNow: rows(now ?? phone).ink.count, in: rows(brought)
        )
    }

    /// `line` in rows `width` characters wide, a blank line in one blank row.
    private static func broken(_ line: String, at width: Int) -> [String] {
        let characters = Array(line)
        guard !characters.isEmpty else { return [""] }
        return stride(from: 0, to: characters.count, by: width).map { String(characters[$0..<min($0 + width, characters.count)]) }
    }
}
