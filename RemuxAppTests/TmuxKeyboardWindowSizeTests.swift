import XCTest

@testable import Remux

/// Which tmux window the software keyboard sizes: the window on screen, when it has one pane whose program is on
/// the alternate screen, and only to fewer rows than the screen's own.
@MainActor
final class TmuxKeyboardWindowSizeTests: XCTestCase {
    private let keyboard: UInt16 = 25

    func testAFullScreenProgramAloneInTheWindowOnScreenGetsTheKeyboardsSize() {
        let size = size(for: keyboard, in: topology(windows: [(1, [10])], active: 1), alternateScreen: { _ in true })
        XCTAssertEqual(size, TmuxTerminalSession.KeyboardWindowSize(windowID: 1, cols: 50, rows: 25))
    }

    func testNothingIsSizedWhileTheKeyboardIsDown() {
        XCTAssertNil(size(for: nil, in: topology(windows: [(1, [10])], active: 1), alternateScreen: { _ in true }))
    }

    func testAProgramOnTheNormalScreenOnlySlides() {
        XCTAssertNil(size(for: keyboard, in: topology(windows: [(1, [10])], active: 1), alternateScreen: { _ in false }))
    }

    func testASplitWindowOnlySlidesWhateverItsPanesRunAndWhetherZoomed() {
        for zoomed in [false, true] {
            XCTAssertNil(size(for: keyboard, in: topology(windows: [(1, [10, 11])], active: 1, zoomed: zoomed), alternateScreen: { _ in true }))
        }
    }

    func testOnlyTheWindowOnScreenIsSized() {
        let twoWindows = topology(windows: [(1, [10]), (2, [20])], active: 2)
        XCTAssertEqual(
            size(for: keyboard, in: twoWindows, alternateScreen: { _ in true }),
            TmuxTerminalSession.KeyboardWindowSize(windowID: 2, cols: 50, rows: 25)
        )
        // The window on screen runs a shell: the other window's full-screen program isn't sized either.
        XCTAssertNil(size(for: keyboard, in: twoWindows, alternateScreen: { $0 == 10 }))
    }

    func testNoTopologyOrNoWindowOnScreenSizesNothing() {
        XCTAssertNil(size(for: keyboard, in: nil, alternateScreen: { _ in true }))
        XCTAssertNil(size(for: keyboard, in: topology(windows: [(1, [10])], active: nil), alternateScreen: { _ in true }))
    }

    func testAKeyboardLeavingAsManyRowsAsTheScreenSizesNothing() {
        let oneWindow = topology(windows: [(1, [10])], active: 1)
        XCTAssertNil(size(for: 41, in: oneWindow, alternateScreen: { _ in true }))
        XCTAssertNotNil(size(for: 40, in: oneWindow, alternateScreen: { _ in true }))
    }

    func testAPaneThatCantBeReadYetIsNeitherSizedNorRuledOut() {
        let oneWindow = topology(windows: [(1, [10])], active: 1)
        XCTAssertEqual(TmuxTerminalSession.keyboardCandidate(in: oneWindow, alternateScreen: { _ in nil }), .unknown)
        // Only a one-pane window waits to be read: a split only slides whatever its panes run.
        let split = topology(windows: [(1, [10, 11])], active: 1)
        XCTAssertEqual(TmuxTerminalSession.keyboardCandidate(in: split, alternateScreen: { _ in nil }), .none)
    }

    private func size(
        for rows: UInt16?,
        in topology: TmuxSessionController.TopologySnapshot?,
        alternateScreen: (TmuxPaneID) -> Bool?
    ) -> TmuxTerminalSession.KeyboardWindowSize? {
        TmuxTerminalSession.keyboardWindowSize(
            rows: rows,
            shown: TmuxTerminalSession.keyboardCandidate(in: topology, alternateScreen: alternateScreen).pane,
            screen: TmuxControlViewport(columns: 50, rows: 41, pixelWidth: 0, pixelHeight: 0)
        )
    }

    private func topology(
        windows: [(id: TmuxWindowID, panes: [TmuxPaneID])],
        active: TmuxWindowID?,
        zoomed: Bool = false
    ) -> TmuxSessionController.TopologySnapshot {
        TmuxSessionController.TopologySnapshot(
            sessionName: "keyboard",
            windows: windows.map { window in
                TmuxSessionController.WindowInfo(
                    id: window.id, name: "w", active: window.id == active, zoomed: zoomed,
                    width: 50, height: 41, activePaneID: window.panes.first
                )
            },
            panes: windows.flatMap { window in
                window.panes.enumerated().map { index, paneID in
                    TmuxSessionController.PaneInfo(
                        id: paneID, windowID: window.id, x: 0, y: UInt32(index * 20), width: 50, height: 20,
                        terminalX: 0, terminalY: UInt32(index * 20), columns: 50, rows: 20,
                        currentCommand: "vim", currentPath: "/", phase: .live
                    )
                }
            },
            activeWindowID: active
        )
    }
}
