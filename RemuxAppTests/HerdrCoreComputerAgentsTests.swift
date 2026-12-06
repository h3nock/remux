import Foundation
import XCTest
@testable import Remux

/// One computer's agents where a person finds them, as Herdr's desktop lists them (app `window.rs` `agents()`,
/// `defaults/mods/agents/main.js`): the agents in a space's tab, each in its own state, in the spaces' order.
final class HerdrCoreComputerAgentsTests: XCTestCase {
    static let core = HerdrCoreHello.Core(id: "c0re", name: "mac")

    /// A terminal record placed by its labels: `word` is what its program reported, as `app`.
    static func record(
        _ address: String,
        word: String? = nil,
        turn: UInt64 = 0,
        seen: String? = nil,
        parent: String? = nil,
        space: String? = nil,
        tab: String? = nil,
        name: String? = nil,
        title: String = "",
        app: String = "claude-code",
        pinned: Bool = false,
        cwd: String = "/"
    ) -> String {
        var labels: [String: String] = [:]
        if let seen { labels["herdr.seen"] = seen }
        if let space { labels["herdr.space"] = space }
        if let tab { labels["herdr.tab"] = tab }
        if pinned { labels["herdr.pinned"] = "1" }
        var fields: [String: Any] = [
            "address": address, "state": "live", "cwd": cwd, "turn": turn, "labels": labels, "title": title,
        ]
        if let word { fields["status"] = ["state": word, "app": app] }
        if let parent { fields["parent"] = parent }
        if let name { fields["name"] = name }
        return String(decoding: try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]), as: UTF8.self)
    }

    static func state(_ records: [String], layout: String? = nil) throws -> HerdrCoreLive.State {
        let snapshot = #"{"seq":1,"terminals":[\#(records.joined(separator: ","))]}"#
        return HerdrCoreLive.State(
            terminals: HerdrCoreTerminals(try JSONDecoder().decode(HerdrCoreTerminalSnapshot.self, from: Data(snapshot.utf8))),
            document: try layout.map { try HerdrCoreLayoutDocumentTests.read(#"{"value":\#($0),"version":1}"#) }
        )
    }

    /// The computer's agents for `records`, as the store takes them from a link that took them.
    static func computer(
        _ records: [String],
        layout: String? = nil,
        after previous: HerdrCoreComputerAgents? = nil,
        now: ContinuousClock.Instant = .now
    ) throws -> HerdrCoreComputerAgents {
        let state = try state(records, layout: layout)
        var agents = HerdrCoreAgents()
        _ = agents.take(state, core: core, subscription: 1)
        return HerdrCoreComputerAgents(
            listing: HerdrCoreListing(core: core.id, live: state, home: nil),
            live: state,
            agents: agents,
            after: previous,
            now: now
        )
    }

    /// Every space's agents are listed, in the spaces' and tabs' order: a terminal in a tab whose program reports its
    /// status. A terminal in no space, and a sub-agent with no pane of its own, have no place to show, as the desktop
    /// lists neither; a plain terminal is no agent.
    func testTheAgentsAreTheOnesInASpacesTab() throws {
        let computer = try Self.computer([
            Self.record("t1", word: "working", space: "s1", tab: "a", cwd: "/src/api"),
            Self.record("t2", space: "s1", tab: "a", cwd: "/src/api"),
            Self.record("t3", word: "idle", space: "s2", tab: "b", cwd: "/src/web"),
            Self.record("t4", word: "blocked"),
            Self.record("t5", word: "blocked", parent: "t1"),
        ])
        XCTAssertEqual(computer.agents.map(\.address), ["t1", "t3"])
        XCTAssertEqual(computer.agents.map(\.spaceName), ["api", "web"])
        XCTAssertEqual(computer["t1"]?.space, HerdrCoreSessionID(core: "c0re", place: .space("s1")))
        XCTAssertNil(computer["t4"])
        XCTAssertNil(computer["t5"])
    }

    /// An agent only in a floating block is a tile in its tab's Panes sheet but no agent of the lists, nor of its
    /// space's dot, nor of what alerts on return, as the desktop's come from panes alone; once its block is a pane, or
    /// the desktop adopts it into one and the float stays, it is one.
    func testAnAgentInAFloatingBlockIsntListedUntilItIsAPane() throws {
        let records = [
            Self.record("t1", word: "working", space: "s1"),
            Self.record("t2", word: "blocked", turn: 1, seen: "0", space: "s1"),
        ]
        func layout(_ root: String) -> String {
            #"{"spaces":[{"id":"s1","name":"api","tabs":[{"id":"a","root":\#(root)}]}]}"#
        }
        let floating = layout(#"{"id":"p1","type":"block","content":{"terminal":"t1"},"floating":[{"id":"f","content":{"terminal":"t2"}}]}"#)
        let paned = layout(#"{"id":"r","type":"row","children":[{"id":"p1","type":"block","content":{"terminal":"t1"}},{"id":"p2","type":"block","content":{"terminal":"t2"}}]}"#)
        let space = HerdrCoreSessionID(core: "c0re", place: .space("s1"))

        let floated = try Self.computer(records, layout: floating)
        XCTAssertEqual(HerdrCoreListing(core: "c0re", live: try Self.state(records, layout: floating), home: nil).spaces.first?.tabs.first?.terminals, ["t1", "t2"], "still a tile")
        XCTAssertEqual(floated.agents.map(\.address), ["t1"])
        XCTAssertEqual(floated.status(ofSpace: space), .working)
        XCTAssertEqual(floated.alerts(after: HerdrCoreComputerAgents()), [])

        let docked = try Self.computer(records, layout: paned, after: floated)
        XCTAssertEqual(docked.agents.map(\.address), ["t1", "t2"])
        XCTAssertEqual(docked.status(ofSpace: space), .blocked)

        let both = layout(
            #"{"id":"r","type":"row","children":[{"id":"p1","type":"block","content":{"terminal":"t1"},"floating":[{"id":"f","content":{"terminal":"t2"}}]},"#
                + #"{"id":"p2","type":"block","content":{"terminal":"t2"}}]}"#
        )
        let adopted = try Self.computer(records, layout: both, after: floated)
        XCTAssertEqual(adopted.agents.map(\.address), ["t1", "t2"])
        XCTAssertEqual(adopted.status(ofSpace: space), .blocked)
    }

    /// A sub-agent with no pane of its own changes nothing of its parent, all the way down: blocked or working, it
    /// leaves its parent in its own state, and its space's dot too. A sub-agent kept in a pane of its own is an agent
    /// in its place, with its own state.
    func testASubAgentWithNoPaneLeavesItsParentInItsOwnState() throws {
        let computer = try Self.computer([
            Self.record("t1", word: "working", space: "s1"),
            Self.record("t2", word: "blocked", parent: "t1"),
            Self.record("t3", word: "idle", turn: 1, seen: "1", space: "s1"),
            Self.record("t4", word: "idle", turn: 2, seen: "1", parent: "t3"),
            Self.record("t5", word: "idle", turn: 1, seen: "1", space: "s2"),
            Self.record("t6", word: "working", parent: "t5"),
            Self.record("t7", word: "idle", turn: 1, seen: "1", parent: "t6"),
            Self.record("t8", word: "blocked", parent: "t7"),
            Self.record("t9", word: "error", parent: "t5", space: "s2"),
        ])
        XCTAssertEqual(computer.agents.map(\.address), ["t1", "t3", "t5", "t9"])
        XCTAssertEqual(computer.agents.map(\.state.status), [.working, .idle, .idle, .blocked])
        XCTAssertEqual(computer.status(ofSpace: HerdrCoreSessionID(core: "c0re", place: .space("s1"))), .working)
        XCTAssertEqual(computer.status(ofSpace: HerdrCoreSessionID(core: "c0re", place: .space("s2"))), .blocked)
        XCTAssertNil(computer.status(ofSpace: HerdrCoreSessionID(core: "c0re", place: .space("s3"))))
    }

    /// A sub-agent with a pane of its own has its own row and says its own state there: its parent's row doesn't take
    /// it, so one blocked sub-agent is one blocked agent; nor does a helper with no pane under it move it.
    func testASubAgentWithItsOwnPlaceSpeaksForItself() throws {
        let computer = try Self.computer([
            Self.record("t1", word: "working", space: "s1"),
            Self.record("t2", word: "blocked", parent: "t1", space: "s2"),
            Self.record("t3", word: "idle", turn: 1, seen: "1", space: "s3"),
            Self.record("t4", word: "idle", turn: 1, seen: "1", parent: "t3", space: "s3"),
            Self.record("t5", word: "blocked", parent: "t4"),
            Self.record("t6", word: "idle", turn: 1, seen: "1", parent: "t3"),
            Self.record("t7", word: "idle", turn: 1, seen: "1", parent: "t6", space: "s3"),
            Self.record("t8", word: "working", parent: "t7"),
        ])
        XCTAssertEqual(computer.agents.map(\.address), ["t1", "t2", "t3", "t4", "t7"])
        XCTAssertEqual(computer.agents.map(\.state.status), [.working, .blocked, .idle, .idle, .idle])
        XCTAssertEqual(computer.agents.map(\.isSubAgent), [false, true, false, true, true])
    }

    /// Back after it was away, this phone alerts for what changed since it last knew the agents, as the link alerts
    /// for a change: an agent that became blocked, or stopped working again to ask, and a turn finished since that
    /// nobody looked at, the blocked first. An agent still as it was, a finish someone looked at, a sub-agent, and a new
    /// agent that isn't blocked alert for nothing.
    func testWhatChangedWhileAwayAlerts() throws {
        let earlier = try Self.computer([
            Self.record("t1", word: "working", turn: 1, seen: "1", space: "s1"),
            Self.record("t2", word: "blocked", turn: 1, seen: "1", space: "s1"),
            Self.record("t3", word: "blocked", turn: 1, seen: "1", space: "s1"),
            Self.record("t4", word: "working", turn: 1, seen: "1", space: "s1"),
            Self.record("t5", word: "idle", turn: 1, seen: "1", space: "s1"),
            Self.record("t6", word: "idle", turn: 2, seen: "1", space: "s1"),
            Self.record("t7", word: "working", turn: 1, seen: "1", space: "s1"),
            Self.record("t8", word: "working", turn: 1, seen: "1", parent: "t7", space: "s1"),
        ])
        let later = try Self.computer([
            Self.record("t1", word: "blocked", turn: 2, seen: "1", space: "s1"),
            Self.record("t2", word: "blocked", turn: 1, seen: "1", space: "s1"),
            Self.record("t3", word: "blocked", turn: 3, seen: "1", space: "s1"),
            Self.record("t4", word: "idle", turn: 2, seen: "2", space: "s1"),
            Self.record("t5", word: "idle", turn: 2, seen: "1", space: "s1"),
            Self.record("t6", word: "idle", turn: 2, seen: "1", space: "s1"),
            Self.record("t7", word: "working", turn: 1, seen: "1", space: "s1"),
            Self.record("t8", word: "blocked", turn: 2, seen: "1", parent: "t7", space: "s1"),
            Self.record("t9", word: "blocked", turn: 1, space: "s1"),
            Self.record("t10", word: "idle", turn: 3, seen: "1", space: "s1"),
        ], after: earlier)
        XCTAssertEqual(later.alerts(after: earlier), [
            HerdrCoreAgentAlert(terminal: "t1", status: .blocked),
            HerdrCoreAgentAlert(terminal: "t3", status: .blocked),
            HerdrCoreAgentAlert(terminal: "t9", status: .blocked),
            HerdrCoreAgentAlert(terminal: "t5", status: .done),
        ])
        XCTAssertEqual(later.alerts(after: later), [])
    }

    /// An agent keeps when this phone saw it take its place in the order while it keeps that place, done and idle
    /// counting as one, as the desktop stamps its rows: looking at a finished agent isn't the agent doing anything.
    func testAnAgentKeepsItsTimeWhileItKeepsItsPlace() throws {
        let start = ContinuousClock.now
        let first = try Self.computer([Self.record("t1", word: "working", space: "s1")], now: start)
        let working = try Self.computer([Self.record("t1", word: "working", space: "s1", title: "new")], after: first, now: start + .seconds(1))
        XCTAssertEqual(working["t1"]?.since, start)
        let done = try Self.computer([Self.record("t1", word: "idle", turn: 1, seen: "0", space: "s1")], after: working, now: start + .seconds(2))
        XCTAssertEqual(done["t1"]?.since, start + .seconds(2))
        XCTAssertEqual(done["t1"]?.state.status, .done)
        let seen = try Self.computer([Self.record("t1", word: "idle", turn: 1, seen: "1", space: "s1")], after: done, now: start + .seconds(3))
        XCTAssertEqual(seen["t1"]?.state.status, .idle)
        XCTAssertEqual(seen["t1"]?.since, start + .seconds(2), "done to idle keeps the time")
    }

    /// An agent is called by the name a person gave it, else by what its program is called in the desktop, else by
    /// what it reported; its mark is Herdr's kind for it. Its tab is named by its own name, else by its number when its
    /// space has more than one, else not at all; its title is its program's, without the spinner.
    func testAnAgentIsNamedAndPlacedAsTheListsSayIt() throws {
        let computer = try Self.computer([
            Self.record("t1", word: "working", space: "s1", tab: "a", name: "fixer", title: "⠋ Fix tests"),
            Self.record("t2", word: "working", space: "s1", tab: "b", app: "codex"),
            Self.record("t3", word: "working", space: "s2", app: "kilo-code"),
        ])
        XCTAssertEqual(computer.agents.map(\.name), ["fixer", "Codex", "kilo"])
        XCTAssertEqual(computer.agents.map(\.program), [.agent("claude"), .agent("codex"), .agent("kilo")])
        XCTAssertEqual(computer.agents.map(\.tabName), ["1", "2", nil])
        XCTAssertEqual(computer.agents.map(\.title), ["Fix tests", nil, nil])
        XCTAssertEqual(computer.agents.map(\.givenName), ["fixer", nil, nil])
    }

    /// Pinned is the shared label.
    func testPinnedIsShared() throws {
        let computer = try Self.computer([
            Self.record("t1", word: "idle", space: "s1", pinned: true),
            Self.record("t2", word: "idle", space: "s1"),
        ])
        XCTAssertEqual(computer.agents.map(\.isPinned), [true, false])
    }
}
