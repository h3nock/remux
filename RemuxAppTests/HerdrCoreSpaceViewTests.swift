import Foundation
import XCTest
@testable import Remux

/// Where the phone's screen is in a core space as its layout changes, as the desktop's focus moves (app `model.rs`).
final class HerdrCoreSpaceViewTests: XCTestCase {
    private typealias Tab = HerdrCoreSpaceView.Tab

    /// The first time, the screen goes to the terminal shown last while it is still there, else the first one; tabs
    /// with no live terminal aren't offered.
    func testOpensOnTheLastShownTerminalElseTheFirst() {
        let tabs = [Tab(id: "a", name: "1", terminals: []), Tab(id: "b", name: "2", terminals: ["t1", "t2"])]
        var view = HerdrCoreSpaceView()
        view.follow(tabs, lastShown: "t2")
        XCTAssertEqual(view.shown, "t2")
        XCTAssertEqual(view.tabs.map(\.id), ["b"])

        var fresh = HerdrCoreSpaceView()
        fresh.follow(tabs, lastShown: "t9")
        XCTAssertEqual(fresh.shown, "t1")
    }

    /// A tab shows the terminal of it shown most recently, else its first (`Tab::focus`, `focused_pane`).
    func testATabShowsItsMostRecentTerminal() {
        let tabs = [Tab(id: "a", name: "1", terminals: ["t1", "t2"]), Tab(id: "b", name: "2", terminals: ["t3"])]
        var view = HerdrCoreSpaceView()
        view.follow(tabs, lastShown: nil)
        XCTAssertEqual(view.focused(in: tabs[0]), "t1")
        view.show("t2")
        view.show("t3")
        XCTAssertEqual(view.focused(in: tabs[0]), "t2")
        XCTAssertEqual(view.shown, "t3")
        view.show("t9")
        XCTAssertEqual(view.shown, "t3", "A terminal of no tab isn't shown.")
    }

    /// The shown terminal stays while tabs and terminals come and go around it, renamed or moved.
    func testTheShownTerminalStaysAsTheLayoutChanges() {
        var view = HerdrCoreSpaceView()
        view.follow([Tab(id: "a", name: "1", terminals: ["t1"]), Tab(id: "b", name: "2", terminals: ["t2"])], lastShown: nil)
        view.show("t2")
        view.follow([Tab(id: "c", name: "new", terminals: ["t4"]), Tab(id: "b", name: "logs", terminals: ["t3", "t2"])], lastShown: nil)
        XCTAssertEqual(view.shown, "t2")
        XCTAssertEqual(view.tabs.map(\.name), ["new", "logs"])
    }

    /// When the shown terminal goes and its tab stays, the screen goes to the terminal of that tab shown before it,
    /// else the tab's first (`remove_pane`).
    func testATerminalThatGoesGivesWayToItsTabsPreviousTerminal() {
        var view = HerdrCoreSpaceView()
        view.follow([Tab(id: "a", name: "1", terminals: ["t1", "t2", "t3"]), Tab(id: "b", name: "2", terminals: ["t4"])], lastShown: nil)
        view.show("t2")
        view.show("t4")
        view.show("t3")
        view.follow([Tab(id: "a", name: "1", terminals: ["t1", "t2"]), Tab(id: "b", name: "2", terminals: ["t4"])], lastShown: nil)
        XCTAssertEqual(view.shown, "t2")
        view.follow([Tab(id: "a", name: "1", terminals: ["t1"]), Tab(id: "b", name: "2", terminals: ["t4"])], lastShown: nil)
        XCTAssertEqual(view.shown, "t1")
    }

    /// When the shown terminal's tab goes with it, the screen goes to the tab that took its place, else the last
    /// (`remove_tab`), to that tab's most recent terminal; a tab made for a terminal by its labels has no id and goes by
    /// its place too. With no tab left, nothing is shown.
    func testATabThatGoesGivesWayToTheTabInItsPlace() {
        var view = HerdrCoreSpaceView()
        let tabs = [
            Tab(id: "a", name: "1", terminals: ["t1"]),
            Tab(id: "b", name: "2", terminals: ["t2"]),
            Tab(id: "c", name: "3", terminals: ["t3", "t4"]),
        ]
        view.follow(tabs, lastShown: nil)
        view.show("t4")
        view.show("t2")
        view.follow([tabs[0], tabs[2]], lastShown: nil)
        XCTAssertEqual(view.shown, "t4")
        view.follow([tabs[0]], lastShown: nil)
        XCTAssertEqual(view.shown, "t1")

        var labelled = HerdrCoreSpaceView()
        labelled.follow([Tab(id: nil, name: "t7", terminals: ["t7"]), Tab(id: nil, name: "t8", terminals: ["t8"])], lastShown: "t7")
        labelled.follow([Tab(id: nil, name: "t8", terminals: ["t8"])], lastShown: nil)
        XCTAssertEqual(labelled.shown, "t8")
        labelled.follow([], lastShown: nil)
        XCTAssertNil(labelled.shown)
    }
}

/// Where the pane map puts a tab's terminals: placed apart by the layout's tree, which the map draws in equal shares.
@MainActor
final class HerdrCorePaneMapTests: XCTestCase {
    private typealias Node = HerdrCoreLayoutDocument.Node

    private static let side = HerdrCoreTerminalScreenAdapter.mapGrid

    private static func rect(_ x: UInt32, _ y: UInt32, _ columns: UInt32, _ rows: UInt32) -> GhosttyTerminalGridRect {
        GhosttyTerminalGridRect(x: x, y: y, columns: columns, rows: rows)
    }

    /// Rows side by side and columns one above the other; a finished terminal and a mod's block take no place.
    func testTheTreePlacesTheTerminals() {
        let root = Node(id: "r", kind: .row([
            Node(id: "p1", kind: .terminal("t1")),
            Node(id: "c", kind: .column([Node(id: "p2", kind: .terminal("t2")), Node(id: "p3", kind: .terminal("t3"))])),
            Node(id: "m", kind: .other),
        ]))
        let side = Self.side
        let frames = HerdrCoreTerminalScreenAdapter.mapFrames(root: root, terminals: ["t1", "t2", "t3"])
        XCTAssertEqual(frames, [
            "t1": Self.rect(0, 0, side / 3, side),
            "t2": Self.rect(side / 3, 0, side * 2 / 3 - side / 3, side / 2),
            "t3": Self.rect(side / 3, side / 2, side * 2 / 3 - side / 3, side / 2),
        ])
        Self.assertTheMapDraws(frames)
    }

    /// Terminals the tree doesn't place, floating or placed by their labels, sit in a row below it.
    func testTerminalsTheTreeDoesntPlaceSitBelowIt() {
        let root = Node(id: "r", kind: .row([Node(id: "p1", kind: .terminal("t1")), Node(id: "p2", kind: .terminal("t2"))]))
        let side = Self.side
        let top = side / 4 * 3
        let frames = HerdrCoreTerminalScreenAdapter.mapFrames(root: root, terminals: ["t1", "t2", "t5", "t6"])
        XCTAssertEqual(frames, [
            "t1": Self.rect(0, 0, side / 2, top),
            "t2": Self.rect(side / 2, 0, side / 2, top),
            "t5": Self.rect(0, top, side / 2, side - top),
            "t6": Self.rect(side / 2, top, side / 2, side - top),
        ])
        Self.assertTheMapDraws(frames)

        let alone = HerdrCoreTerminalScreenAdapter.mapFrames(root: nil, terminals: ["t7", "t8"])
        XCTAssertEqual(alone, ["t7": Self.rect(0, 0, side / 2, side), "t8": Self.rect(side / 2, 0, side / 2, side)])
        Self.assertTheMapDraws(alone)
    }

    private static func assertTheMapDraws(_ frames: [String: GhosttyTerminalGridRect], line: UInt = #line) {
        let panes = frames.values.map { PaneTopologyLayout.Pane(id: UUID(), frame: $0) }
        let drawn = PaneTopologyLayout.frames(panes: panes, size: CGSize(width: 300, height: 200))
        XCTAssertEqual(drawn?.byPaneID.count, frames.count, "The map leaves a terminal out.", line: line)
    }
}
