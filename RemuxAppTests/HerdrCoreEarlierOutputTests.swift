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

    /// The reader's rows are found where the guess says, or nearest it, either way, within the window; not past it.
    func testTheReadersRowsAreFoundNearestTheGuessWithinTheWindow() {
        let loaded = Self.terminal((1...300).map { "row \($0)" })
        let reading = Array(loaded.rows[120..<124])

        XCTAssertEqual(Self.place(reading, guess: 120, window: 0, in: loaded), .found(120))
        XCTAssertEqual(Self.place(reading, guess: 117, window: 4, in: loaded), .found(120))
        XCTAssertEqual(Self.place(reading, guess: 123, window: 4, in: loaded), .found(120))
        XCTAssertEqual(Self.place(reading, guess: 115, window: 4, in: loaded), .none)
        XCTAssertEqual(Self.place(reading, guess: 400, window: 4, in: loaded), .none, "past the newest row")
    }

    /// Where the same rows stand twice, the one nearest the guess is taken, the newer first at the same distance.
    func testOfTwoPlacesTheNearestTheGuessIsTaken() {
        let screen = ["$ make", "ok", "$ "]
        let loaded = Self.terminal(["a"] + screen + (1...5).map { "b\($0)" } + screen + ["c"])
        XCTAssertEqual(Self.place(screen, guess: 3, window: 10, in: loaded), .found(1))
        XCTAssertEqual(Self.place(screen, guess: 7, window: 10, in: loaded), .found(9))
        XCTAssertEqual(Self.place(screen, guess: 5, window: 10, in: loaded), .found(9), "the newer, at the same distance")
    }

    /// Blank rows are left out of the comparison, around where each terminal's picture ended, but the first row with
    /// text is on the same line of the screen; a screen of blank rows has no place.
    func testBlankRowsAreLeftOutButTheFirstTextStaysOnItsLine() {
        let loaded = Self.terminal(["", "one", "", "two", "three", "", "four", "five"])
        XCTAssertEqual(Self.place(["", "one", "", "two"], guess: 0, window: 0, in: loaded), .found(0))
        XCTAssertEqual(Self.place(["", "one", "two", "three"], guess: 0, window: 0, in: loaded), .found(0), "a blank row less")
        XCTAssertEqual(Self.place(["one", "", "two", "three"], guess: 0, window: 0, in: loaded), .none, "one line up")
        XCTAssertEqual(Self.place(["one", "", "two", "three"], guess: 0, window: 2, in: loaded), .found(1))
        XCTAssertEqual(Self.place(["", "  ", "", ""], guess: 0, window: 5, in: loaded), .none)
    }

    /// A row that can't be read, while the program is inside a synchronized update, stops the search as unreadable,
    /// to be asked again after its next output.
    func testARowThatCantBeReadStopsTheSearch() {
        let loaded = Self.terminal((1...20).map { "row \($0)" })
        let place = HerdrCoreEarlierOutput.place(of: ["row 9"], guess: 10, window: 3, last: loaded.last) { row in
            row == 10 ? nil : loaded.screen(at: row)
        }
        XCTAssertEqual(place, .unreadable)
    }

    // MARK: - Support

    /// A terminal's rows, whose screen is four rows.
    private struct Terminal {
        let rows: [String]
        let screenRows = 4

        var last: UInt64 { UInt64(max(0, rows.count - screenRows)) }

        func screen(at row: UInt64) -> [String] {
            Array(rows[Int(row)..<min(rows.count, Int(row) + screenRows)])
        }
    }

    private static func terminal(_ rows: [String]) -> Terminal {
        Terminal(rows: rows)
    }

    private static func place(_ reading: [String], guess: Int64, window: Int64, in terminal: Terminal) -> HerdrCoreEarlierOutput.Place {
        HerdrCoreEarlierOutput.place(of: reading, guess: guess, window: window, last: terminal.last) { terminal.screen(at: $0) }
    }
}
