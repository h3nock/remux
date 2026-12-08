import XCTest
@testable import Remux

/// The rows each load of earlier output asks for, and where the rows a reader sees are in the terminal a load brings.
final class HerdrCoreEarlierOutputTests: XCTestCase {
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

    /// The reader's text is found as far from the load's end as it is from the phone's, or within the slack either way;
    /// not past it.
    func testTheReadersTextIsFoundAsFarFromTheEndAsOnThePhoneWithinTheSlack() {
        let loaded = (1...300).map { "row \($0)" }
        let phone = Array(loaded[200...])
        let reading = Array(phone[20...])

        XCTAssertEqual(Self.place(reading, slack: 0, in: loaded), .found(220))
        XCTAssertEqual(Self.place(reading, above: Array(phone[..<20]), slack: 0, in: loaded), .found(220), "rows above")
        XCTAssertEqual(Self.place(reading, slack: 0, in: loaded + ["row 301"]), .none, "a row of output more")
        XCTAssertEqual(Self.place(reading, slack: 6, in: loaded + ["row 301"]), .found(220), "\"row301\" is 6 characters")
        XCTAssertEqual(Self.place(reading, slack: 5, in: loaded + ["row 301"]), .none, "past the slack")
        XCTAssertEqual(Self.place(reading + ["row 301"], slack: 6, in: loaded), .found(220), "the phone a row ahead")
    }

    /// A width change breaks the same text into other rows on each side: the phone keeps the breaks its picture came
    /// with, core breaks for the new width. The reader's text is found all the same, the load's screen starting at
    /// the row the reader's first text starts in.
    func testTheReadersTextIsFoundWhereTheRowsBreakElsewhere() {
        let lines = (1...200).map { "L\($0) " + String(repeating: "abcdefgh ", count: $0 % 4 + 1) + "end" }
        let loaded = lines.flatMap { Self.broken($0, at: 30) }
        let phone = lines[120...].flatMap { Self.broken($0, at: 12) }
        let reading = Array(phone[phone.firstIndex(of: "L150 abcdefg")!...])
        let row = loaded.firstIndex { $0.hasPrefix("L150 ") }!

        XCTAssertEqual(Self.place(reading, slack: 0, in: loaded), .found(UInt64(row)))
        XCTAssertEqual(Self.place(["", ""] + reading, slack: 0, in: loaded), .found(UInt64(row - 2)), "two blank rows above")
    }

    /// The same text twice, as a program that prints again at a new width leaves it: the reader's copy is the one
    /// with as much text after it as the reader has below. A copy 837 bytes of text later.
    func testOfTwoCopiesTheReadersIsTheOneWithTheSameTextAfterIt() {
        let copy = (1...40).map { "line \($0) of the transcript" }
        let loaded = ["older"] + copy + ["$ again"] + copy + ["$ "]
        let reading = Array(loaded[11...])
        XCTAssertEqual(Self.place(reading, slack: 0, in: loaded), .found(11))
        XCTAssertEqual(Self.place(Array(loaded[53...]), slack: 0, in: loaded), .found(53))
        XCTAssertEqual(Self.place(reading, slack: 836, in: loaded), .found(11), "the other copy is past the slack")
    }

    /// Where the screen's text starts other rows within the slack, which is the reader's isn't certain: no place.
    /// Text the screen's starts twice in one row, which starts the same screen either way, is one place.
    func testTextStartingOtherRowsWithinTheSlackHasNoPlace() {
        let screen = ["$ make", "ok"]
        let loaded = ["a"] + screen + ["b"] + screen + ["c"]
        // "$makeokb", 8 bytes, from one copy to the other.
        XCTAssertEqual(Self.place(screen + ["b"] + screen + ["c"], screenRows: 2, slack: 7, in: loaded), .found(1))
        XCTAssertEqual(Self.place(screen + ["c"], screenRows: 2, slack: 7, in: loaded), .found(4))
        XCTAssertEqual(Self.place(screen + ["b"] + screen + ["c"], screenRows: 2, slack: 8, in: loaded), .none)
        XCTAssertEqual(Self.place(screen + ["c"], screenRows: 2, slack: 8, in: loaded), .none)

        XCTAssertEqual(Self.place(["ab", "y"], above: ["x", "ab"], screenRows: 1, slack: 2, in: ["x", "abab", "y"]), .found(1))
    }

    /// A screen without text has no place.
    func testAScreenWithoutTextHasNoPlace() {
        XCTAssertEqual(Self.place(["", "  ", ""], screenRows: 3, slack: 50, in: ["", "one", ""]), .none)
    }

    /// The rows on screen a load reads, a screen at a time from the row asked: whole, the last screen read from the
    /// terminal's last screen top, rows at a screen's end with nothing written read blank.
    func testTheRowsOnScreenAreReadAScreenAtATimeToTheLast() {
        let terminal = (0..<100).map { "row \($0)" }
        var top: UInt64 = 0
        var scrolls: [UInt64] = []
        let rows = TerminalPaneRenderer.rows(from: 5, total: 100, screenRows: 41, scroll: { row in
            scrolls.append(row)
            top = min(row, 59)
            return top
        }, read: {
            Array(terminal[Int(top)..<Int(top) + 41].prefix { $0 != "row 99" })
        }, isAlternate: { false })
        XCTAssertEqual(scrolls, [5, 46, 87])
        XCTAssertEqual(rows, Array(terminal[5..<99]) + [""])
    }

    /// A program that shows its alternate screen while the rows on screen are read shrinks the terminal's rows under
    /// the read: no scroll reaches past the rows read, and the read ends with nothing, as one in a synchronized update
    /// does, for the load to read again after the next output.
    func testAReadOfTheRowsOnScreenEndsWhenTheTerminalsRowsShrinkUnderIt() {
        var total: UInt64 = 5_041
        var scrolls = 0
        let rows = TerminalPaneRenderer.rows(from: 0, total: 5_041, screenRows: 41, scroll: { row in
            scrolls += 1
            // Past the scrolls 5,041 rows take, the terminal grows back, so a read that doesn't end fails here.
            if scrolls > 200 { total = 5_041 }
            return min(row, total - 41)
        }, read: {
            defer { total = 41 }
            return Array(repeating: "text", count: 41)
        }, isAlternate: { false })
        XCTAssertNil(rows)
        XCTAssertEqual(scrolls, 2)
    }

    /// A program that shows its alternate screen as a read begins, or by the time it ends, leaves rows that say nothing
    /// of what the terminal holds, which has no history there: the read gives nothing, so a load waits for the screen
    /// under it rather than take that screen's rows for all the terminal holds.
    func testAReadThatBeginsOrEndsOnTheAlternateScreenGivesNothing() {
        let screen = (0..<41).map { "row \($0)" }
        for (atStart, atEnd) in [(true, true), (true, false), (false, true), (false, false)] {
            var checks = 0
            let rows = TerminalPaneRenderer.rows(
                from: 0, total: 41, screenRows: 41, scroll: { _ in 0 }, read: { screen },
                isAlternate: {
                    checks += 1
                    return checks == 1 ? atStart : atEnd
                }
            )
            XCTAssertEqual(rows, atStart || atEnd ? nil : screen, "alternate as it begins: \(atStart), as it ends: \(atEnd)")
        }
    }

    // MARK: - Support

    /// The line in rows of `width` characters, as a terminal of that width shows it.
    private static func broken(_ line: String, at width: Int) -> [String] {
        stride(from: 0, to: line.count, by: width).map {
            let from = line.index(line.startIndex, offsetBy: $0)
            return String(line[from..<line.index(from, offsetBy: min(width, line.count - $0))])
        }
    }

    /// The place of the screen `screenRows` rows from the top of `reading`, the phone's rows below the reader's top;
    /// above it, the phone holds `above`.
    private static func place(
        _ reading: [String], above: [String] = [], screenRows: Int = 4, slack: Int, in loaded: [String]
    ) -> HerdrCoreEarlierOutput.Place {
        HerdrCoreEarlierOutput.place(
            of: HerdrCoreEarlierOutput.Text(above + reading), top: above.count, screenRows: screenRows, slack: slack,
            in: HerdrCoreEarlierOutput.Text(loaded)
        )
    }
}
