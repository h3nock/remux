import Foundation
import XCTest
@testable import Remux

/// What a close from the phone takes out of the layout and which programs it ends, worked out as Herdr's desktop works
/// out its own `pane.close`, `tab.close` and `space.close` (app `window.rs`, `model.rs`, `layout.rs`).
final class HerdrCoreCloseTests: XCTestCase {
    private typealias Plan = HerdrCoreClosePlan

    // MARK: - The layout's change

    /// A pane's share goes back to the neighbour before it, else the one after; one sized in pixels gives and takes
    /// nothing; a row left with one child gives way to it, which takes the row's size (`remove_inner`, `collapse`).
    func testAPaneGivesItsShareToItsNeighbourAndARowOfOneGivesWay() throws {
        let tree = #"{"id":"r","type":"row","children":[{"id":"a","type":"block","content":{"terminal":"t1"},"size":{"weight":0.5}},{"id":"c","type":"column","size":{"weight":2.0},"children":[{"id":"b","type":"block","content":{"terminal":"t2"}},{"id":"x","type":"block","content":{"terminal":"t3"},"size":{"weight":0.3}}]},{"id":"d","type":"block","content":{"terminal":"t4"},"size":{"px":200.0}}]}"#
        let document = try Self.document(tabs: [("t", tree)])

        // t2 goes: its column is left with t3, which takes the column's place and its size.
        XCTAssertEqual(try Self.root(document.applying(.removePane(terminal: "t2"))), try Self.json(
            #"{"id":"r","type":"row","children":[{"id":"a","type":"block","content":{"terminal":"t1"},"size":{"weight":0.5}},{"id":"x","type":"block","content":{"terminal":"t3"},"size":{"weight":2.0}},{"id":"d","type":"block","content":{"terminal":"t4"},"size":{"px":200.0}}]}"#
        ))
        // t3 goes: its weight goes to t2 before it, which has none, so 1 + 0.3 in f32, written as the desktop's f64.
        let withoutT3 = try XCTUnwrap(document.applying(.removePane(terminal: "t3")))
        XCTAssertEqual(try Self.root(withoutT3), try Self.json(
            #"{"id":"r","type":"row","children":[{"id":"a","type":"block","content":{"terminal":"t1"},"size":{"weight":0.5}},{"id":"b","type":"block","content":{"terminal":"t2"},"size":{"weight":2.0}},{"id":"d","type":"block","content":{"terminal":"t4"},"size":{"px":200.0}}]}"#
        ), "the column of one gives way to t2 with the column's size")
        // t1 goes: the column after it takes its share; t4, in pixels, gives nothing to the column before it.
        XCTAssertEqual(try Self.root(document.applying(.removePane(terminal: "t1")))["children"].map(Self.sizes), [#"{"weight":2.5}"#, #"{"px":200.0}"#])
        XCTAssertEqual(try Self.root(document.applying(.removePane(terminal: "t4")))["children"].map(Self.sizes), [#"{"weight":0.5}"#, #"{"weight":2.0}"#])
    }

    func testASummedWeightIsWrittenAsTheDesktopWritesAnF32() throws {
        let tree = #"{"id":"r","type":"row","children":[{"id":"a","type":"block","content":{"terminal":"t1"}},{"id":"b","type":"block","content":{"terminal":"t2"},"size":{"weight":0.3}},{"id":"c","type":"block","content":{"terminal":"t3"}}]}"#
        let root = try Self.root(Self.document(tabs: [("t", tree)]).applying(.removePane(terminal: "t2")))
        XCTAssertEqual(root["children"].map(Self.sizes), [#"{"weight":1.2999999523162842}"#, "none"])
    }

    /// A stack whose shown child goes shows the one that slides into its place, else its last; a stack keeps its
    /// children however few, and a tab left with no pane goes, its space staying.
    func testAStackShowsItsNeighbourAndATabWithNoPaneGoes() throws {
        let stack = #"{"id":"r","type":"row","children":[{"id":"s","type":"stack","active":"b","children":[{"id":"a","type":"block","content":{"terminal":"t1"}},{"id":"b","type":"block","content":{"terminal":"t2"}},{"id":"c","type":"block","content":{"terminal":"t3"}}]}]}"#
        let document = try Self.document(tabs: [("t", stack), ("u", #"{"id":"u","type":"row","children":[{"id":"p","type":"block","content":{"terminal":"t9"}},{"id":"q","type":"block","content":{"tab":"u"}}]}"#)])
        let shown = try Self.root(document.applying(.removePane(terminal: "t2")))
        XCTAssertEqual(Self.children(shown).first?["active"], .string("c"))
        let last = try Self.root(XCTUnwrap(try HerdrCoreLayoutDocument(value: XCTUnwrap(document.applying(.removePane(terminal: "t3"))), version: 1)
            .applying(.removePane(terminal: "t2"))))
        XCTAssertEqual(Self.children(last).first?["active"], .string("a"))

        // t9 is tab u's only pane: a block showing a tab's terminals isn't one.
        let value = try XCTUnwrap(document.applying(.removePane(terminal: "t9")))
        XCTAssertEqual(try HerdrCoreLayoutDocument(value: value, version: 1).spaces.map { $0.tabs.map(\.id) }, [["t"]])
    }

    /// Only what the close takes changes: every other member, number and order stays as core gave it.
    func testRemovalsKeepEverythingElse() throws {
        let document = try HerdrCoreLayoutDocumentTests.read(#"{"value":\#(HerdrCoreLayoutDocumentTests.stored),"version":7}"#)
        let stored = HerdrCoreLayoutDocumentTests.stored
        XCTAssertEqual(try Self.text(document.applying(.removeTab(id: "u"))),
                       stored.replacingOccurrences(of: #",{"id":"u","root":{"children":[],"id":"u","type":"column"}}"#, with: ""))
        XCTAssertEqual(try Self.text(document.applying(.removeSpace(id: "s2"))),
                       stored.replacingOccurrences(of: #",{"folder":"/x","id":"s2","tabs":[]}"#, with: ""))
        // A tab's last tab goes and its space stays: Remux closes a space only as a space.
        let lone = try Self.document(tabs: [("t", #"{"id":"t","type":"row","children":[]}"#)])
        XCTAssertEqual(try Self.text(lone.applying(.removeTab(id: "t"))), #"{"spaces":[{"id":"s","name":"work","tabs":[]}]}"#)
        XCTAssertNil(document.applying(.removePane(terminal: "t2")), "a floating block isn't a pane")
        XCTAssertNil(document.applying(.removeTab(id: "s")), "a space's id")
        XCTAssertNil(document.applying(.removeSpace(id: "t")), "a tab's id")
    }

    /// The pane of a terminal that ended goes as a closed pane does, and a space it leaves with no tab goes with it, as
    /// the desktop takes out what a failed start made (`check_closed`); a space with a tab left stays.
    func testAnEndedTerminalsPaneTakesASpaceItEmpties() throws {
        let lone = try Self.document(tabs: [("t", #"{"id":"t","type":"row","children":[{"id":"p","type":"block","content":{"terminal":"t1"}}]}"#)])
        XCTAssertEqual(try Self.text(lone.applying(.removePane(terminal: "t1"))), #"{"spaces":[{"id":"s","name":"work","tabs":[]}]}"#,
                       "a closed pane leaves its space")
        XCTAssertEqual(try Self.text(lone.applying(.removeEndedPane(terminal: "t1"))), #"{"spaces":[]}"#)

        let two = try Self.document(tabs: [
            ("t", #"{"id":"t","type":"row","children":[{"id":"p","type":"block","content":{"terminal":"t1"}}]}"#),
            ("u", #"{"id":"u","type":"row","children":[{"id":"q","type":"block","content":{"terminal":"t2"}}]}"#),
        ])
        XCTAssertEqual(try Self.text(two.applying(.removeEndedPane(terminal: "t1"))),
                       #"{"spaces":[{"id":"s","name":"work","tabs":[{"id":"u","root":{"id":"u","type":"row","children":[{"id":"q","type":"block","content":{"terminal":"t2"}}]}}]}]}"#)
        XCTAssertNil(two.applying(.removeEndedPane(terminal: "t9")), "no pane of its own")
    }

    // MARK: - What closes, and what ends

    /// Space api (s1): tab a holds lead (t1) beside shell (t2), with float (t6) floating over it; tab b holds solo
    /// (t7), and late (t8) is placed there by its labels. lead started helper (t3, no pane, no label, ends with it),
    /// keeper (t4, started to outlive it) and reviewer (t5, ends with it, kept in a pane of space web). Space web (s2):
    /// tab c holds reviewer; tab d holds board (t12) beside a mod. loose (t9) is in no space, and started t10 (no
    /// pane, no label, started to outlive it).
    private static let records = [
        record("t1", name: "lead", labels: ["herdr.space": "s1", "herdr.tab": "a"]),
        record("t2", name: "shell", labels: ["herdr.space": "s1", "herdr.tab": "a"]),
        record("t3", name: "helper", parent: "t1", dies: true),
        record("t4", name: "keeper", parent: "t1"),
        record("t5", name: "reviewer", parent: "t1", dies: true),
        record("t6", name: "float", labels: ["herdr.space": "s1", "herdr.tab": "a"]),
        record("t7", name: "solo", labels: ["herdr.space": "s1", "herdr.tab": "b"]),
        record("t8", name: "late", labels: ["herdr.space": "s1", "herdr.tab": "b"]),
        record("t9", name: "loose"),
        record("t10", name: "kid", parent: "t9"),
        record("t12", name: "board", labels: ["herdr.space": "s2", "herdr.tab": "d"]),
    ]

    private static let layout = #"{"spaces":["#
        + #"{"id":"s1","name":"api","tabs":["#
        + #"{"id":"a","name":"","root":{"id":"a","type":"row","children":[{"id":"p1","type":"block","content":{"terminal":"t1"}},{"id":"p2","type":"block","content":{"terminal":"t2"}}],"floating":[{"id":"f6","content":{"terminal":"t6"}}]}},"#
        + #"{"id":"b","name":"build","root":{"id":"b","type":"row","children":[{"id":"p7","type":"block","content":{"terminal":"t7"}}]}}]},"#
        + #"{"id":"s2","name":"web","tabs":["#
        + #"{"id":"c","name":"","root":{"id":"c","type":"row","children":[{"id":"p5","type":"block","content":{"terminal":"t5"}}]}},"#
        + #"{"id":"d","name":"","root":{"id":"d","type":"row","children":[{"id":"p12","type":"block","content":{"terminal":"t12"}},{"id":"m","type":"block","content":{"mod":"board"}}]}}]}"#
        + "]}"

    /// A space ends its trees' terminals and those its labels placed, never a floating block's; the sub-agents that
    /// end with their parent end too, wherever they are, and one started to outlive it doesn't.
    func testASpaceEndsItsTreesAndLabelledTerminalsAndCoreEndsTheirSubAgents() throws {
        let plan = try Self.plan(.space("s1"))
        XCTAssertEqual(plan.scope, .space(name: "api", tabs: 2))
        XCTAssertEqual(plan.edit, .removeSpace(id: "s1"))
        XCTAssertEqual(plan.kills, ["t1", "t2", "t7", "t8"])
        XCTAssertEqual(plan.ends, ["t1", "t2", "t3", "t5", "t7", "t8"])
    }

    /// A tab ends its own; its space's last tab closes the space, as the desktop's `tab.close` asks `space.close`.
    func testATabEndsItsOwnAndItsSpacesLastClosesTheSpace() throws {
        let tab = try Self.plan(.tab(id: "b", holding: "t7"))
        XCTAssertEqual(tab.scope, .tab(name: "build", number: 2))
        XCTAssertEqual(tab.edit, .removeTab(id: "b"))
        XCTAssertEqual(tab.kills, ["t7", "t8"])
        XCTAssertEqual(tab.ends, ["t7", "t8"])

        let lone = try Self.plan(.tab(id: "c", holding: "t5"), records: Self.records.filter { !$0.contains(#""t12""#) }, layout: Self.layout.replacingOccurrences(
            of: #",{"id":"d","name":"","root":{"id":"d","type":"row","children":[{"id":"p12","type":"block","content":{"terminal":"t12"}},{"id":"m","type":"block","content":{"mod":"board"}}]}}"#, with: ""
        ))
        XCTAssertEqual(lone.scope, .space(name: "web", tabs: 1))
        XCTAssertEqual(lone.edit, .removeSpace(id: "s2"))
        XCTAssertEqual(HerdrCoreCloseQuestion(plan: lone).confirmation.message, "Its tab will close, and the program in it will end.")
    }

    /// A pane that is its tab's last closes the tab; a terminal its labels placed is a pane there, and so is a mod.
    func testAPaneThatIsItsTabsLastClosesTheTab() throws {
        let pane = try Self.plan(.pane("t7"))
        XCTAssertEqual(pane.scope, .pane)
        XCTAssertEqual(pane.edit, .removePane(terminal: "t7", keepingTab: true))
        XCTAssertEqual(pane.kills, ["t7"])
        let labelled = try Self.plan(.pane("t8"))
        XCTAssertEqual(labelled.edit, nil, "the layout doesn't hold it")
        XCTAssertEqual(labelled.kills, ["t8"])

        XCTAssertEqual(try Self.plan(.pane("t12")).scope, .pane, "a mod beside it is a pane")
        let last = try Self.plan(.pane("t5"))
        XCTAssertEqual(last.scope, .tab(name: "", number: 1))
        XCTAssertEqual(last.edit, .removeTab(id: "c"))
    }

    func testClosingTheOnlyStoredPaneKeepsTheTabOfALabelledPane() throws {
        var state = try Self.state(Self.records, layout: Self.layout)
        let plan = try Plan(.pane("t7"), in: state)
        let edit = try XCTUnwrap(plan.edit)
        let value = try XCTUnwrap(state.document?.applying(edit))
        state.document = try HerdrCoreLayoutDocument(value: value, version: 2)
        state.closing = ["t7"]
        let listing = HerdrCoreListing(core: "core", live: state, home: nil)
        let tab = try XCTUnwrap(listing.spaces.first?.tabs.first { $0.id == "b" })
        XCTAssertEqual(tab.name, "build")
        XCTAssertEqual(tab.panes, ["t8"])
        XCTAssertFalse(try Self.text(value).contains(#""terminal":"t7""#))
    }

    /// A pane whose program exited or was killed is one the desktop has taken out, and a terminal core doesn't know
    /// is gone; a kept terminal's pane, waiting for its program, stays, and what this connection is ending is gone.
    func testPanesAreCountedAsTheDesktopKeepsThem() throws {
        let records = Self.records + [
            Self.record("t13", state: "finished", reason: "exited"),
            Self.record("t14", state: "finished", reason: "server_stop"),
        ]
        let tab = #"{"id":"b","name":"build","root":{"id":"b","type":"row","children":[{"id":"p7","type":"block","content":{"terminal":"t7"}},{"id":"x","type":"block","content":{"terminal":"%@"}}]}}"#
        func layout(_ other: String) -> String {
            Self.layout.replacingOccurrences(of: #"{"id":"b","name":"build","root":{"id":"b","type":"row","children":[{"id":"p7","type":"block","content":{"terminal":"t7"}}]}}"#,
                                             with: tab.replacingOccurrences(of: "%@", with: other))
        }
        let unlabelled = records.filter { !$0.contains(#""t8""#) }
        XCTAssertEqual(try Self.plan(.pane("t7"), records: unlabelled, layout: layout("t13")).scope, .tab(name: "build", number: 2))
        XCTAssertEqual(try Self.plan(.pane("t7"), records: unlabelled, layout: layout("t99")).scope, .tab(name: "build", number: 2))
        XCTAssertEqual(try Self.plan(.pane("t7"), records: unlabelled, layout: layout("t14")).scope, .pane)
        XCTAssertEqual(try Self.plan(.pane("t1"), closing: ["t2"]).scope, .tab(name: "", number: 1))
        XCTAssertEqual(try Self.plan(.space("s1"), closing: ["t2"]).kills, ["t1", "t7", "t8"])
    }

    /// The desktop closes neither a block floating over a tab, which isn't one of its panes, nor one its layout makes
    /// unclosable.
    func testAFloatingOrUnclosablePaneIsntClosed() throws {
        XCTAssertThrowsError(try Self.plan(.pane("t6"))) { XCTAssertEqual($0 as? HerdrCoreCloseRefusal, .notClosable) }
        let fixed = Self.layout.replacingOccurrences(of: #"{"id":"p2","type":"block""#, with: #"{"id":"p2","type":"block","closable":false"#)
        XCTAssertThrowsError(try Self.plan(.pane("t2"), layout: fixed)) { XCTAssertEqual($0 as? HerdrCoreCloseRefusal, .notClosable) }
        XCTAssertThrowsError(try Self.plan(.pane("t3"))) { XCTAssertEqual($0 as? HerdrCoreCloseRefusal, .gone) }
    }

    /// A terminal in no space is its own session, which ends with the helpers it started that nothing shows, as the
    /// desktop's `terminal.kill` command follows them.
    func testALooseTerminalEndsWithTheHelpersNothingShows() throws {
        for target in [HerdrCoreCloseTarget.pane("t9"), .tab(id: nil, holding: "t9")] {
            let plan = try Self.plan(target)
            XCTAssertEqual(plan.scope, .terminal(name: "loose"))
            XCTAssertNil(plan.edit)
            XCTAssertEqual(plan.kills, ["t9", "t10"])
            XCTAssertEqual(plan.ends, ["t9", "t10"])
        }
    }

    /// A remote helper may outlive its parent. If Core would end both, refuse the close.
    func testALooseTerminalLeavesAnotherMachinesTerminalsRunning() throws {
        let plan = try Self.plan(.pane("t9"), records: Self.records + [Self.record("rohan/t1", parent: "t9")])
        XCTAssertEqual(plan.kills, ["t9", "t10"])
        XCTAssertEqual(plan.ends, ["t9", "t10"])

        let child = Self.record("rohan/t1", parent: "t9", dies: true)
        XCTAssertThrowsError(try Self.plan(.pane("t9"), records: Self.records + [child])) {
            XCTAssertEqual($0 as? HerdrCoreCloseRefusal, .anotherMachine)
        }
    }

    /// Nothing closes without the layout read, whose panes decide what closes.
    func testNothingClosesWithoutTheLayout() throws {
        var state = try Self.state(Self.records, layout: Self.layout)
        state.documentFailure = .noReply
        XCTAssertThrowsError(try Plan(.space("s1"), in: state)) { XCTAssertEqual($0 as? HerdrCoreCloseRefusal, .layoutUnavailable) }
    }

    /// Worked out again once agreed to, a plan does no more than was asked: it ends no other program, and takes no
    /// more of the layout.
    func testAPlanWorkedOutAgainIsCoveredOnlyByWhatWasAsked() throws {
        let asked = try Self.plan(.pane("t7"))
        XCTAssertTrue(try Self.plan(.pane("t7")).isCovered(by: asked))
        // late (t8) ended meanwhile: solo is the tab's last pane, and the tab goes with it.
        let alone = try Self.plan(.pane("t7"), records: Self.records.filter { !$0.contains(#""t8""#) })
        XCTAssertEqual(alone.ends, ["t7"])
        XCTAssertFalse(alone.isCovered(by: asked), "the tab goes too")
        // A sub-agent started meanwhile ends with it.
        let grown = try Self.plan(.pane("t7"), records: Self.records + [Self.record("t20", parent: "t7", dies: true)])
        XCTAssertFalse(grown.isCovered(by: asked))
        let tab = try Self.plan(.tab(id: "b", holding: "t7"))
        XCTAssertTrue(try Self.plan(.tab(id: "b", holding: "t7"), records: Self.records.filter { !$0.contains(#""t8""#) }).isCovered(by: tab))
        // A tab with no program in it, added to the space meanwhile, would go with it.
        let space = try Self.plan(.space("s2"))
        XCTAssertEqual(space.tabs, ["c", "d"])
        let files = #"{"id":"e","name":"files","root":{"id":"e","type":"row","children":[{"id":"m2","type":"block","content":{"mod":"files"}}]}}"#
        let added = try Self.plan(.space("s2"), layout: Self.layout.replacingOccurrences(of: #"]}]}"#, with: "," + files + "]}]}"))
        XCTAssertEqual(added.ends, space.ends)
        XCTAssertEqual(added.tabs, ["c", "d", "e"])
        XCTAssertFalse(added.isCovered(by: space), "a tab added since goes too")
    }

    func testTheQuestionSaysWhatClosesAndHowManyProgramsEnd() throws {
        XCTAssertEqual(HerdrCoreCloseQuestion(plan: try Self.plan(.space("s1"))).confirmation, GhosttyCloseConfirmation(
            title: "Delete “api”?", message: "Its 2 tabs will close, and 6 programs will end.", action: "Delete"
        ))
        XCTAssertEqual(HerdrCoreCloseQuestion(plan: try Self.plan(.tab(id: "b", holding: "t7"))).confirmation, GhosttyCloseConfirmation(
            title: "Close “build”?", message: "2 programs will end.", action: "Close"
        ))
        XCTAssertEqual(HerdrCoreCloseQuestion(plan: try Self.plan(.pane("t5"))).confirmation, GhosttyCloseConfirmation(
            title: "Close Tab 1?", message: "The program in it will end.", action: "Close"
        ))
        XCTAssertEqual(HerdrCoreCloseQuestion(plan: try Self.plan(.pane("t7")), pane: "api").confirmation, GhosttyCloseConfirmation(
            title: "Close “api”?", message: "The program in it will end.", action: "Close"
        ))
        XCTAssertEqual(HerdrCoreCloseQuestion(plan: try Self.plan(.pane("t7"))).confirmation.title, "Close Pane?")
        XCTAssertEqual(HerdrCoreCloseQuestion(plan: try Self.plan(.pane("t9"))).confirmation, GhosttyCloseConfirmation(
            title: "Delete “loose”?", message: "This session will end, with the program it started.", action: "Delete"
        ))
    }

    /// From 0.1.13 core ends a sub-agent with its parent; Remux closes from then on.
    func testClosingNeedsACoreThatEndsSubAgentsWithTheirParent() throws {
        func hello(_ version: String) throws -> HerdrCoreHello {
            try JSONDecoder().decode(HerdrCoreHello.self, from: Data(#"{"version":"\#(version)","core":{"id":"c","name":"lab"},"methods":[]}"#.utf8))
        }
        XCTAssertFalse(try hello("0.1.11").endsSubAgentsWithParent)
        XCTAssertFalse(try hello("0.1.12").endsSubAgentsWithParent)
        XCTAssertTrue(try hello("0.1.13").endsSubAgentsWithParent)
        XCTAssertTrue(try hello("0.1.23").endsSubAgentsWithParent)
        XCTAssertTrue(try hello("0.2.0").endsSubAgentsWithParent)
        XCTAssertEqual(HerdrCoreCloseRefusal.needsNewerCore(version: "0.1.11").message,
                       "Closing from Remux needs Herdr Core 0.1.13 or newer. This computer has 0.1.11.")
    }

    // MARK: - Helpers

    private static func plan(
        _ target: HerdrCoreCloseTarget,
        records: [String] = records,
        layout: String = layout,
        closing: Set<String> = []
    ) throws -> Plan {
        var state = try state(records, layout: layout)
        state.closing = closing
        return try Plan(target, in: state)
    }

    private static func state(_ records: [String], layout: String) throws -> HerdrCoreLive.State {
        let snapshot = #"{"seq":1,"terminals":[\#(records.joined(separator: ","))]}"#
        return HerdrCoreLive.State(
            terminals: HerdrCoreTerminals(try JSONDecoder().decode(HerdrCoreTerminalSnapshot.self, from: Data(snapshot.utf8))),
            document: try HerdrCoreLayoutDocumentTests.read(#"{"value":\#(layout),"version":1}"#)
        )
    }

    static func record(
        _ address: String,
        state: String = "live",
        reason: String? = nil,
        name: String? = nil,
        parent: String? = nil,
        dies: Bool = false,
        labels: [String: String] = [:]
    ) -> String {
        var fields: [String: Any] = ["address": address, "state": state, "cwd": "/", "labels": labels, "die_with_parent": dies]
        if let reason { fields["reason"] = reason }
        if let name { fields["name"] = name }
        if let parent { fields["parent"] = parent }
        return String(decoding: try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]), as: UTF8.self)
    }

    private static func document(tabs: [(id: String, root: String)]) throws -> HerdrCoreLayoutDocument {
        let tabs = tabs.map { #"{"id":"\#($0.id)","root":\#($0.root)}"# }.joined(separator: ",")
        return try HerdrCoreLayoutDocumentTests.read(#"{"value":{"spaces":[{"id":"s","name":"work","tabs":[\#(tabs)]}]},"version":1}"#)
    }

    /// The first tab's tree in an edited document.
    private static func root(_ value: HerdrCoreJSON?) throws -> HerdrCoreJSON {
        guard case .array(let spaces)? = try XCTUnwrap(value)["spaces"], case .array(let tabs)? = spaces.first?["tabs"] else {
            throw CocoaError(.coderReadCorrupt)
        }
        return try XCTUnwrap(tabs.first?["root"])
    }

    private static func children(_ node: HerdrCoreJSON) -> [HerdrCoreJSON] {
        if case .array(let children)? = node["children"] { children } else { [] }
    }

    /// Each child's size as written; "none" for one without.
    private static func sizes(_ children: HerdrCoreJSON) -> [String] {
        guard case .array(let children) = children else { return [] }
        return children.map { $0["size"].map { String(decoding: $0.bytes, as: UTF8.self) } ?? "none" }
    }

    private static func json(_ text: String) throws -> HerdrCoreJSON {
        try HerdrCoreJSON(parsing: Array(text.utf8))
    }

    private static func text(_ value: HerdrCoreJSON?) throws -> String {
        String(decoding: try XCTUnwrap(value).bytes, as: UTF8.self)
    }
}
