import XCTest
@testable import Remux

/// The rows each load of earlier output asks for.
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
}
