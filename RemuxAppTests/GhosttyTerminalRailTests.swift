import SwiftUI
import XCTest
@testable import Remux

final class GhosttyRailViewportTests: XCTestCase {
    func testStatusAndKeyboardBoundTheScrollableArea() {
        let frame = GhosttyRailViewport.availableFrame(
            in: CGRect(x: 300, y: 0, width: 76, height: 700),
            avoiding: [CGRect(x: 300, y: 20, width: 76, height: 110),
                       CGRect(x: 0, y: 400, width: 400, height: 300)], spacing: 12)
        XCTAssertEqual(frame, CGRect(x: 300, y: 142, width: 76, height: 246))
    }

    func testKeyboardResizingDoesNotDiscardATallSystemRegion() {
        let frame = GhosttyRailViewport.availableFrame(
            in: CGRect(x: 300, y: 0, width: 76, height: 200),
            avoiding: [CGRect(x: 300, y: 0, width: 76, height: 110)], spacing: 12)
        XCTAssertEqual(frame, CGRect(x: 300, y: 122, width: 76, height: 66))
    }

    func testBottomOcclusionAndUnrelatedHorizontalRegion() {
        let frame = GhosttyRailViewport.availableFrame(
            in: CGRect(x: 300, y: 0, width: 76, height: 700),
            avoiding: [CGRect(x: 300, y: 600, width: 76, height: 100),
                       CGRect(x: 0, y: 0, width: 200, height: 700)], spacing: 12)
        XCTAssertEqual(frame, CGRect(x: 300, y: 12, width: 76, height: 576))
    }

    func testFullyBlockedRailHasNoVisibleViewport() {
        let frame = GhosttyRailViewport.availableFrame(
            in: CGRect(x: 300, y: 0, width: 76, height: 100),
            avoiding: [CGRect(x: 300, y: 0, width: 76, height: 150)], spacing: 12)
        XCTAssertEqual(frame.height, 0)
    }
}

final class GhosttyTerminalControlsPlacementTests: XCTestCase {
    /// Beside a rail there is no toolbar to leave room for, and the terminal takes the whole height.
    func testTheTerminalTakesTheToolbarsHeightBesideARail() {
        let screen = CGSize(width: 430, height: 600)
        let toolbar = GhosttyPhoneChromeLayout(screenSize: screen)
        let rail = GhosttyPhoneChromeLayout(screenSize: screen, usesRail: true)

        XCTAssertEqual(toolbar.terminalSize.height, 600 - toolbar.toolbarHeight)
        XCTAssertEqual(rail.terminalSize, screen)
        // The composer and the find bar still open at the toolbar's height.
        XCTAssertEqual(rail.toolbarHeight, toolbar.toolbarHeight)
    }

    func testTheHeightUnderTheLastRowIsWhatNoWholeRowFills() {
        // 600 pt less the toolbar's 52, at 3x: 1644 pixels, 34 rows of 48 and 12 pixels over.
        let layout = GhosttyPhoneChromeLayout(screenSize: CGSize(width: 390, height: 600))
        XCTAssertEqual(layout.terminalSize.height, 548)
        XCTAssertEqual(layout.heightUnderLastRow(cellPixelHeight: 48, scale: 3), 4, accuracy: 0.001)
        XCTAssertEqual(layout.heightUnderLastRow(cellPixelHeight: 0, scale: 3), 0)
    }
}

final class GhosttyTerminalBottomEdgeTests: XCTestCase {
    func testOnlyTheDuosLayoutsOfferTheBottomEdge() {
        typealias Edge = GhosttyTerminalBottomEdge
        XCTAssertTrue(Edge.isOffered(usesRail: true, isRegularWidth: false, isPortrait: true))
        XCTAssertTrue(Edge.isOffered(usesRail: true, isRegularWidth: true, isPortrait: false))
        XCTAssertTrue(Edge.isOffered(usesRail: false, isRegularWidth: true, isPortrait: true))
        XCTAssertFalse(Edge.isOffered(usesRail: false, isRegularWidth: false, isPortrait: true))
        // A large iPhone on its side is regular width too.
        XCTAssertFalse(Edge.isOffered(usesRail: false, isRegularWidth: true, isPortrait: false))
    }
}

@MainActor
final class GhosttyTerminalSizeSettlerTests: XCTestCase {
    /// The screen can be drawn at its final size without SwiftUI reporting the change.
    func testWhatTheScreenShowsLastIsAppliedThoughItWasNeverReported() async throws {
        let settler = GhosttyTerminalSizeSettler()
        var applied: [String] = []
        settler.updatePending(size: { applied.append("not settling") }, keyboardArea: {})
        XCTAssertFalse(settler.isSettling)

        settler.settleKeyboardArea { applied.append("keyboard 583") }
        settler.settleSize { applied.append("size 583") }
        settler.updatePending(size: { applied.append("size 669") }, keyboardArea: { applied.append("keyboard 669") })
        XCTAssertTrue(settler.isSettling)
        XCTAssertEqual(applied, [])

        try await Task.sleep(for: GhosttyTerminalSizeSettler.quietPeriod + .milliseconds(200))
        XCTAssertEqual(applied, ["size 669", "keyboard 669"])
        XCTAssertFalse(settler.isSettling)
    }

    func testTheRailNeedsAnInsetWideEnoughToTouch() {
        typealias Placement = GhosttyTerminalControlsPlacement
        let wide = EdgeInsets(top: 0, leading: 0, bottom: 34, trailing: 84)
        XCTAssertEqual(Placement.railEdge(barEdge: .trailing, insets: wide), .trailing)
        XCTAssertNil(Placement.railEdge(barEdge: .leading, insets: wide))
        XCTAssertNil(Placement.railEdge(barEdge: nil, insets: wide))
    }
}
