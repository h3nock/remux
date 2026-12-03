import XCTest

@testable import Remux

/// When a full-screen program's new state may show after the keyboard changes its rows.
final class TerminalRedrawWaitTests: XCTestCase {
    private let start = ContinuousClock.now

    private func at(_ milliseconds: Int) -> ContinuousClock.Instant {
        start + .milliseconds(milliseconds)
    }

    func testOpeningHoldsTheNewSizeUntilARedrawNewerThanTheOneAtThatSize() {
        var wait = TerminalRedrawWait(shownRows: 41, targetRows: 25, askedAt: at(0))
        XCTAssertEqual(wait.rowsChanged(to: 41, at: at(5)), .live)
        XCTAssertEqual(wait.progressed(revision: 3, busy: false, at: at(6)), .live)
        XCTAssertEqual(wait.rowsChanged(to: 25, at: at(10)), .hold)
        XCTAssertEqual(wait.progressed(revision: 3, busy: false, at: at(11)), .hold)
        XCTAssertEqual(wait.progressed(revision: 4, busy: true, at: at(30)), .hold)
        // The quiet doesn't run while a redraw is under way.
        XCTAssertEqual(wait.verdict(at: at(200)), .hold)
        XCTAssertEqual(wait.progressed(revision: 4, busy: false, at: at(210)), .show)
    }

    func testTheQuietCountsFromTheProgramsDrawingNotFromTheSizeApplying() {
        var wait = TerminalRedrawWait(shownRows: 41, targetRows: 25, askedAt: at(0))
        _ = wait.rowsChanged(to: 25, at: at(10))
        _ = wait.progressed(revision: 0, busy: false, at: at(11))
        // tmux holds the program's resize signal back: nothing drawn yet, so no quiet ends the hold.
        XCTAssertEqual(wait.verdict(at: at(300)), .hold)
        XCTAssertEqual(wait.progressed(revision: 0, busy: false, at: at(310)), .hold)
        XCTAssertEqual(wait.verdict(at: at(369)), .hold)
        XCTAssertEqual(wait.verdict(at: at(370)), .show)
    }

    func testAStateThatCarriesThePictureStartsTheQuiet() {
        var wait = TerminalRedrawWait(shownRows: 41, targetRows: 25, askedAt: at(0))
        // A Herdr frame at the new size can already hold the program's redraw.
        _ = wait.rowsChanged(to: 25, drawn: true, at: at(10))
        _ = wait.progressed(revision: 4, busy: false, at: at(10))
        XCTAssertEqual(wait.verdict(at: at(69)), .hold)
        XCTAssertEqual(wait.verdict(at: at(70)), .show)
    }

    func testAProgramThatMarksNoRedrawShowsOnceQuiet() {
        var wait = TerminalRedrawWait(shownRows: 41, targetRows: 25, askedAt: at(0))
        _ = wait.rowsChanged(to: 25, at: at(10))
        _ = wait.progressed(revision: 0, busy: false, at: at(11))
        XCTAssertEqual(wait.progressed(revision: 0, busy: false, at: at(40)), .hold)
        XCTAssertEqual(wait.verdict(at: at(99)), .hold)
        XCTAssertEqual(wait.due, at(100))
        XCTAssertEqual(wait.verdict(at: at(100)), .show)
    }

    func testARedrawUnderWayAtTheNewSizeIsNotTheRedrawForIt() {
        var wait = TerminalRedrawWait(shownRows: 41, targetRows: 25, askedAt: at(0))
        _ = wait.rowsChanged(to: 25, at: at(10))
        XCTAssertEqual(wait.progressed(revision: 7, busy: true, at: at(11)), .hold)
        // Its end isn't newer than the baseline: only the quiet after it counts.
        XCTAssertEqual(wait.progressed(revision: 7, busy: false, at: at(20)), .hold)
        XCTAssertEqual(wait.verdict(at: at(80)), .show)
    }

    func testClosingBeforeTheOpenAppliedNeverShowsTheShortState() {
        var wait = TerminalRedrawWait(shownRows: 41, targetRows: 25, askedAt: at(0))
        wait.retarget(41)
        XCTAssertEqual(wait.rowsChanged(to: 41, at: at(5)), .live)
        // The overtaken short state arrives, then the full one.
        XCTAssertEqual(wait.rowsChanged(to: 25, at: at(30)), .hold)
        XCTAssertEqual(wait.progressed(revision: 2, busy: false, at: at(31)), .hold)
        XCTAssertEqual(wait.verdict(at: at(200)), .hold)
        XCTAssertEqual(wait.rowsChanged(to: 41, at: at(300)), .hold)
        XCTAssertEqual(wait.progressed(revision: 2, busy: false, at: at(301)), .hold)
        XCTAssertEqual(wait.progressed(revision: 3, busy: false, at: at(320)), .show)
    }

    func testClosingAfterTheOpenAppliedWaitsForTheRedrawAtTheFullSize() {
        var wait = TerminalRedrawWait(shownRows: 41, targetRows: 25, askedAt: at(0))
        _ = wait.rowsChanged(to: 25, at: at(10))
        _ = wait.progressed(revision: 1, busy: false, at: at(11))
        wait.retarget(41)
        XCTAssertEqual(wait.progressed(revision: 2, busy: false, at: at(20)), .hold)
        XCTAssertEqual(wait.rowsChanged(to: 41, at: at(40)), .hold)
        XCTAssertEqual(wait.progressed(revision: 2, busy: false, at: at(41)), .hold)
        XCTAssertEqual(wait.progressed(revision: 3, busy: false, at: at(60)), .show)
    }

    func testAHeightChangeKeepsTheOvertakenSizeOffScreen() {
        var wait = TerminalRedrawWait(shownRows: 41, targetRows: 25, askedAt: at(0))
        wait.retarget(23)
        XCTAssertEqual(wait.rowsChanged(to: 25, at: at(10)), .hold)
        XCTAssertEqual(wait.progressed(revision: 1, busy: false, at: at(11)), .hold)
        XCTAssertEqual(wait.verdict(at: at(200)), .hold)
        XCTAssertEqual(wait.rowsChanged(to: 23, at: at(250)), .hold)
        XCTAssertEqual(wait.progressed(revision: 1, busy: false, at: at(251)), .hold)
        XCTAssertEqual(wait.progressed(revision: 2, busy: false, at: at(260)), .show)
    }

    func testAnOvertakenSizeArrivingAfterTheLandingDoesntCount() {
        var wait = TerminalRedrawWait(shownRows: 41, targetRows: 25, askedAt: at(0))
        wait.retarget(23)
        wait.retarget(25)
        // The first 25 lands, then the 23 asked in between arrives: its redraw is not the one for 25.
        _ = wait.rowsChanged(to: 25, at: at(10))
        _ = wait.progressed(revision: 1, busy: false, at: at(11))
        XCTAssertEqual(wait.rowsChanged(to: 23, at: at(20)), .hold)
        XCTAssertEqual(wait.progressed(revision: 2, busy: false, at: at(21)), .hold)
        XCTAssertEqual(wait.verdict(at: at(200)), .hold)
        XCTAssertEqual(wait.rowsChanged(to: 25, at: at(300)), .hold)
        XCTAssertEqual(wait.progressed(revision: 2, busy: false, at: at(301)), .hold)
        XCTAssertEqual(wait.progressed(revision: 3, busy: false, at: at(320)), .show)
    }

    func testTheLimitCountsFromTheFirstAskWhetherOrNotTheSizeApplied() {
        let unapplied = TerminalRedrawWait(shownRows: 41, targetRows: 25, askedAt: at(0))
        XCTAssertEqual(unapplied.due, at(1000))
        XCTAssertEqual(unapplied.verdict(at: at(999)), .live)
        XCTAssertEqual(unapplied.verdict(at: at(1000)), .show)

        var retargeted = TerminalRedrawWait(shownRows: 41, targetRows: 25, askedAt: at(0))
        _ = retargeted.rowsChanged(to: 25, at: at(10))
        _ = retargeted.progressed(revision: 1, busy: true, at: at(11))
        retargeted.retarget(23)
        XCTAssertEqual(retargeted.verdict(at: at(999)), .hold)
        XCTAssertEqual(retargeted.verdict(at: at(1000)), .show)
    }
}
