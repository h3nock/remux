import Foundation
import XCTest
@testable import Remux

/// The agents in a core's terminals as the desktop knows them (app `model.rs` `status`, `alert_for`; `window.rs`
/// `tend_terminals`), taken one whole state at a time as the link takes them.
final class HerdrCoreAgentsTests: XCTestCase {
    private static let core = HerdrCoreHello.Core(id: "c0re", name: "mac")

    // MARK: - Status, seen, pinned

    /// Working; blocked for `blocked` or `error`; done for a turn above the shared seen turn, whatever word says it
    /// stopped; else idle. A terminal that reports nothing, a finished one, and one on a machine core added are no
    /// agents here.
    func testTheStatusIsTheDesktops() throws {
        var agents = HerdrCoreAgents()
        _ = agents.take(try Self.state([
            Self.record("t1", word: "working", turn: 2, seen: "1"),
            Self.record("t2", word: "blocked", kind: "permission", turn: 3, seen: "3"),
            Self.record("t3", word: "error", turn: 0),
            Self.record("t4", word: "idle", turn: 4, seen: "3"),
            Self.record("t5", word: "done", turn: 4, seen: "4"),
            Self.record("t6", word: "waiting", turn: 5, seen: "2"),
            Self.record("t7"),
            Self.record("t8", state: "finished", word: "idle", turn: 1, seen: "0"),
            Self.record("rohan/t9", word: "idle", turn: 1, seen: "0"),
            Self.record("t10", word: "", turn: 1, seen: "0"),
        ]), core: Self.core, subscription: 1)
        XCTAssertEqual(agents.all.mapValues(\.status), [
            "t1": .working, "t2": .blocked, "t3": .blocked, "t4": .done, "t5": .idle, "t6": .done,
        ])
        XCTAssertEqual(agents["t4"], HerdrCoreAgent(status: .done, since: nil, turn: 4, seenTurn: 3, isPinned: false, parent: nil))
        XCTAssertNil(agents["t7"])
    }

    /// With no `herdr.seen`, which isn't 0, a terminal first met counts as seen, and a turn it finishes after that is
    /// done; a seen label of 0 is a shared seen turn like any other.
    func testAMissingSeenLabelIsNotZero() throws {
        var agents = HerdrCoreAgents()
        _ = agents.take(try Self.state([
            Self.record("t1", word: "idle", turn: 3),
            Self.record("t2", word: "idle", turn: 3, seen: "0"),
        ]), core: Self.core, subscription: 1)
        XCTAssertEqual(agents["t1"]?.status, .idle)
        XCTAssertNil(agents["t1"]?.seenTurn)
        XCTAssertEqual(agents["t2"]?.status, .done)

        _ = agents.take(try Self.state([Self.record("t1", word: "idle", turn: 4)]), core: Self.core, subscription: 1)
        XCTAssertEqual(agents["t1"]?.status, .done)
    }

    /// This connection's seen write counts from the moment it goes, and a higher label over it counts.
    func testThisConnectionsSeenWriteCountsAtOnce() throws {
        var agents = HerdrCoreAgents()
        var state = try Self.state([
            Self.record("t1", word: "idle", turn: 3, seen: "2"),
            Self.record("t2", word: "idle", turn: 5, seen: "5"),
            Self.record("t3", word: "idle", turn: 1),
        ])
        state.seenWrites = ["t1": 3, "t2": 4, "t3": 1]
        _ = agents.take(state, core: Self.core, subscription: 1)
        XCTAssertEqual(agents.all.mapValues(\.seenTurn), ["t1": 3, "t2": 5, "t3": 1])
        XCTAssertEqual(agents.all.mapValues(\.status), ["t1": .idle, "t2": .idle, "t3": .idle])
    }

    /// An agent says when its word last changed, as its record does; seeing its turn doesn't move it, so a turn
    /// finished unseen and then seen is idle from when it stopped working. Nil when the record doesn't say.
    func testAnAgentSaysWhenItsWordLastChanged() throws {
        let stopped = Date(timeIntervalSince1970: 1_796_386_821.086)
        var agents = HerdrCoreAgents()
        _ = agents.take(try Self.state([
            Self.record("t1", word: "idle", turn: 1, seen: "0", statusChanged: 1_796_386_821_086),
            Self.record("t2", word: "working"),
        ]), core: Self.core, subscription: 1)
        XCTAssertEqual(agents["t1"]?.status, .done)
        XCTAssertEqual(agents["t1"]?.since, stopped)
        XCTAssertNil(agents["t2"]?.since)

        _ = agents.take(try Self.state([
            Self.record("t1", word: "idle", turn: 1, seen: "1", statusChanged: 1_796_386_821_086),
        ]), core: Self.core, subscription: 1)
        XCTAssertEqual(agents["t1"]?.status, .idle)
        XCTAssertEqual(agents["t1"]?.since, stopped)
    }

    /// Pinned is a `herdr.pinned` that isn't empty.
    func testPinnedIsALabelThatIsntEmpty() throws {
        var agents = HerdrCoreAgents()
        _ = agents.take(try Self.state([
            Self.record("t1", word: "idle", labels: ["herdr.pinned": "1"]),
            Self.record("t2", word: "idle", labels: ["herdr.pinned": ""]),
            Self.record("t3", word: "idle"),
        ]), core: Self.core, subscription: 1)
        XCTAssertEqual(agents.all.mapValues(\.isPinned), ["t1": true, "t2": false, "t3": false])
    }

    /// A sub-agent sits under the live terminal on this computer that started it, named bare or under this core's id
    /// or name; not under one on another machine, or one that isn't live.
    func testASubAgentSitsUnderItsLiveParentOnThisComputer() throws {
        var agents = HerdrCoreAgents()
        _ = agents.take(try Self.state([
            Self.record("t1", word: "working"),
            Self.record("t2", word: "working", parent: "t1"),
            Self.record("t3", word: "working", parent: "c0re/t1"),
            Self.record("t4", word: "working", parent: "mac/t2"),
            Self.record("t5", word: "working", parent: "rohan/t1"),
            Self.record("t6", word: "working", parent: "t7"),
            Self.record("t7", state: "finished"),
            Self.record("t8", word: "working", parent: ""),
        ]), core: Self.core, subscription: 1)
        let parents: [String: String?] = ["t1": nil, "t2": "t1", "t3": "t1", "t4": "t2", "t5": nil, "t6": nil, "t8": nil]
        XCTAssertEqual(agents.all.mapValues(\.parent), parents)
    }

    /// A parent and its sub-agent as core 0.1.23 and core 0.1.11 record them (`events.subscribe` in N14a's lab), with
    /// the paths left out: the parent is bare on both.
    func testTheRecordedParentAndSubAgent() throws {
        for recorded in [Self.recorded0123, Self.recorded0111] {
            var agents = HerdrCoreAgents()
            var state = try Self.state(recorded)
            _ = agents.take(state, core: Self.core, subscription: 1)
            XCTAssertEqual(agents.all, [:], "neither has reported yet")
            state.terminals = try Self.terminals(recorded.map {
                $0.replacingOccurrences(of: #""status":null"#, with: #""status":{"app":"labagent","state":"working"}"#)
            })
            _ = agents.take(state, core: Self.core, subscription: 1)
            XCTAssertEqual(agents["t2"]?.parent, "t1")
            XCTAssertNil(agents["t1"]?.parent)
        }
    }

    // MARK: - Alerts

    /// The first state of a connection says what is so, not what happened: finished and blocked agents alert for
    /// nothing, and the same state again neither.
    func testAFirstSnapshotOfFinishedAgentsAlertsForNone() throws {
        var agents = HerdrCoreAgents()
        let state = try Self.state([
            Self.record("t1", word: "idle", turn: 4, seen: "2", space: "s"),
            Self.record("t2", word: "blocked", turn: 1, space: "s"),
            Self.record("t3", word: "done", turn: 1, space: "s"),
        ])
        XCTAssertEqual(agents.take(state, core: Self.core, subscription: 1), [])
        XCTAssertEqual(agents["t1"]?.status, .done)
        XCTAssertEqual(agents.take(state, core: Self.core, subscription: 1), [])
    }

    /// Working, a turn's end and work again all between two states: the turn went up, nobody saw it, so it alerts.
    func testABurstThatEndsWhereItBeganStillAlertsForATurnFinishedUnseen() throws {
        var agents = HerdrCoreAgents()
        _ = agents.take(try Self.state([Self.record("t1", word: "working", turn: 1, seen: "1", space: "s")]), core: Self.core, subscription: 1)
        let alerts = agents.take(try Self.state([Self.record("t1", word: "working", turn: 2, seen: "1", space: "s")]), core: Self.core, subscription: 1)
        XCTAssertEqual(alerts, [HerdrCoreAgentAlert(terminal: "t1", status: .done)])
        XCTAssertEqual(agents["t1"]?.status, .working)
    }

    /// A finished turn alerts once; not when another client, or this phone's write, has seen it by the state that
    /// brings it; and without a label, as the desktop's own memory says.
    func testAFinishedTurnAlertsOnceAndNotWhenSeen() throws {
        var agents = HerdrCoreAgents()
        _ = agents.take(try Self.state([
            Self.record("t1", word: "working", turn: 5, seen: "5", space: "s"),
            Self.record("t2", word: "working", turn: 5, seen: "5", space: "s"),
            Self.record("t3", word: "working", turn: 5, seen: "5", space: "s"),
            Self.record("t4", word: "working", turn: 5, space: "s"),
        ]), core: Self.core, subscription: 1)
        var state = try Self.state([
            Self.record("t1", word: "idle", turn: 6, seen: "5", space: "s"),
            Self.record("t2", word: "done", turn: 6, seen: "6", space: "s"),
            Self.record("t3", word: "idle", turn: 6, seen: "5", space: "s"),
            Self.record("t4", word: "idle", turn: 6, space: "s"),
        ])
        state.seenWrites = ["t3": 6]
        XCTAssertEqual(agents.take(state, core: Self.core, subscription: 1), [
            HerdrCoreAgentAlert(terminal: "t1", status: .done),
            HerdrCoreAgentAlert(terminal: "t4", status: .done),
        ])
        XCTAssertEqual(agents.take(state, core: Self.core, subscription: 1), [])
    }

    /// Blocking alerts when it comes from idle, which raises no turn, or from work, which does, never as done; staying
    /// blocked doesn't, and blocking again after working in between does.
    func testBlockingAlertsFromIdleAndFromWork() throws {
        var agents = HerdrCoreAgents()
        func take(_ word: String, turn: UInt64) throws -> [HerdrCoreAgentAlert] {
            agents.take(try Self.state([Self.record("t1", word: word, turn: turn, seen: "0", space: "s")]), core: Self.core, subscription: 1)
        }
        _ = try take("idle", turn: 2)
        XCTAssertEqual(try take("blocked", turn: 2), [HerdrCoreAgentAlert(terminal: "t1", status: .blocked)])
        XCTAssertEqual(try take("blocked", turn: 2), [])
        XCTAssertEqual(try take("blocked", turn: 3), [HerdrCoreAgentAlert(terminal: "t1", status: .blocked)])
        XCTAssertEqual(try take("error", turn: 3), [])
        XCTAssertEqual(try take("working", turn: 3), [])
        XCTAssertEqual(try take("error", turn: 4), [HerdrCoreAgentAlert(terminal: "t1", status: .blocked)])
    }

    /// Core sends the status that ends work before the turn it raises (core `viewers.rs`), and the link can take a
    /// state between the two, as it did against core 0.1.23: each change alerts once, in whichever state shows it.
    func testAStatusAndTheTurnItRaisesInTwoStatesAlertOnce() throws {
        var agents = HerdrCoreAgents()
        func take(_ word: String, turn: UInt64) throws -> [HerdrCoreAgentAlert] {
            agents.take(try Self.state([Self.record("t1", word: word, turn: turn, seen: "0", space: "s")]), core: Self.core, subscription: 1)
        }
        _ = try take("working", turn: 0)
        XCTAssertEqual(try take("blocked", turn: 0), [HerdrCoreAgentAlert(terminal: "t1", status: .blocked)])
        XCTAssertEqual(try take("blocked", turn: 1), [], "the turn its blocking raised")
        XCTAssertEqual(try take("working", turn: 1), [])
        XCTAssertEqual(try take("idle", turn: 1), [])
        XCTAssertEqual(try take("idle", turn: 2), [HerdrCoreAgentAlert(terminal: "t1", status: .done)])

        // Blocked again after work done between two states, the turn that work raised a state later.
        _ = try take("working", turn: 2)
        XCTAssertEqual(try take("blocked", turn: 3), [HerdrCoreAgentAlert(terminal: "t1", status: .blocked)])
        XCTAssertEqual(try take("blocked", turn: 3), [])
        XCTAssertEqual(try take("blocked", turn: 4), [HerdrCoreAgentAlert(terminal: "t1", status: .blocked)])
    }

    /// Only an agent in one of the spaces alerts, by the layout or by its labels, and never a sub-agent, whatever its
    /// parent.
    func testOnlyAnAgentInASpaceAlertsAndNoSubAgent() throws {
        let layout = #"{"spaces":[{"id":"s1","name":"work","tabs":[{"id":"a","root":{"id":"p","type":"block","content":{"terminal":"t5"}}}]}]}"#
        func records(_ word: String, _ turn: UInt64) -> [String] {
            [
                Self.record("t1", word: word, turn: turn, seen: "0", space: "s"),
                Self.record("t2", word: word, turn: turn, seen: "0", parent: "t1", space: "s"),
                Self.record("t3", word: word, turn: turn, seen: "0", parent: "rohan/t4", space: "s"),
                Self.record("t4", word: word, turn: turn, seen: "0"),
                Self.record("t5", word: word, turn: turn, seen: "0"),
            ]
        }
        var agents = HerdrCoreAgents()
        _ = agents.take(try Self.state(records("working", 0), layout: layout), core: Self.core, subscription: 1)
        XCTAssertEqual(agents.take(try Self.state(records("blocked", 1), layout: layout), core: Self.core, subscription: 1), [
            HerdrCoreAgentAlert(terminal: "t1", status: .blocked),
            HerdrCoreAgentAlert(terminal: "t5", status: .blocked),
        ])
        _ = agents.take(try Self.state(records("working", 1), layout: layout), core: Self.core, subscription: 1)
        XCTAssertEqual(agents.take(try Self.state(records("idle", 2), layout: layout), core: Self.core, subscription: 1), [
            HerdrCoreAgentAlert(terminal: "t1", status: .done),
            HerdrCoreAgentAlert(terminal: "t5", status: .done),
        ])
    }

    /// An agent only in a floating block alerts for nothing, as the desktop alerts only for one in a pane; once the
    /// desktop adopts it into a pane, its floating block staying, its next change alerts.
    func testAnAgentInAFloatingBlockAlertsForNothing() throws {
        let floating = #"{"spaces":[{"id":"s1","name":"api","tabs":[{"id":"a","root":{"id":"p","type":"block","content":{"mod":"board"},"floating":[{"id":"f","content":{"terminal":"t1"}}]}}]}]}"#
        let paned = #"{"spaces":[{"id":"s1","name":"api","tabs":[{"id":"a","root":{"id":"r","type":"row","children":["#
            + #"{"id":"p","type":"block","content":{"mod":"board"},"floating":[{"id":"f","content":{"terminal":"t1"}}]},"#
            + #"{"id":"q","type":"block","content":{"terminal":"t1"}}]}}]}]}"#
        var agents = HerdrCoreAgents()
        func take(_ word: String, turn: UInt64, layout: String) throws -> [HerdrCoreAgentAlert] {
            agents.take(try Self.state([Self.record("t1", word: word, turn: turn, seen: "0")], layout: layout), core: Self.core, subscription: 1)
        }
        _ = try take("working", turn: 0, layout: floating)
        XCTAssertEqual(try take("blocked", turn: 0, layout: floating), [])
        XCTAssertEqual(try take("idle", turn: 1, layout: floating), [])
        XCTAssertEqual(agents["t1"]?.status, .done, "an agent all the same, for its tile")
        _ = try take("working", turn: 1, layout: paned)
        XCTAssertEqual(try take("blocked", turn: 1, layout: paned), [HerdrCoreAgentAlert(terminal: "t1", status: .blocked)])
    }

    /// The state after a `missed`, and the first of another subscription, a new connection's or one made again on the
    /// same connection after the app was away, alert for nothing: what changed in between is lost. The states after
    /// them alert again.
    func testAStateAfterMissedEventsOrANewSubscriptionAlertsForNothing() throws {
        var agents = HerdrCoreAgents()
        func take(_ word: String, turn: UInt64, misses: UInt64, subscription: UInt64) throws -> [HerdrCoreAgentAlert] {
            var state = try Self.state([Self.record("t1", word: word, turn: turn, seen: "0", space: "s")])
            state.misses = misses
            return agents.take(state, core: Self.core, subscription: subscription)
        }
        _ = try take("working", turn: 0, misses: 0, subscription: 1)
        XCTAssertEqual(try take("blocked", turn: 1, misses: 1, subscription: 1), [])
        XCTAssertEqual(try take("idle", turn: 1, misses: 1, subscription: 1), [])
        XCTAssertEqual(try take("working", turn: 1, misses: 1, subscription: 1), [])
        XCTAssertEqual(try take("idle", turn: 2, misses: 0, subscription: 2), [])
        XCTAssertEqual(agents["t1"]?.status, .done, "still done: only the alert is left out")
        XCTAssertEqual(try take("blocked", turn: 2, misses: 0, subscription: 2), [HerdrCoreAgentAlert(terminal: "t1", status: .blocked)])
    }

    /// A terminal new since the last state that is blocked alerts, as the desktop rings for one blocked when it first
    /// lists it; one that comes finished doesn't.
    func testANewTerminalAlertsOnlyWhenItComesBlocked() throws {
        var agents = HerdrCoreAgents()
        _ = agents.take(try Self.state([Self.record("t1", word: "idle", space: "s")]), core: Self.core, subscription: 1)
        let alerts = agents.take(try Self.state([
            Self.record("t1", word: "idle", space: "s"),
            Self.record("t2", word: "blocked", turn: 1, space: "s"),
            Self.record("t3", word: "idle", turn: 1, space: "s"),
        ]), core: Self.core, subscription: 1)
        XCTAssertEqual(alerts, [HerdrCoreAgentAlert(terminal: "t2", status: .blocked)])
    }

    // MARK: - Helpers

    private static let recorded0123 = [
        #"{"address":"t1","cols":200,"created_ms":1796386821086,"die_with_parent":false,"exit_code":null,"finished_ms":null,"identity":"ghostty 1.3.2-dev","keep":false,"labels":{"herdr.space":"probe","herdr.tab":"probe-tab"},"name":"lead","notify":true,"parent":null,"pid":54811,"reason":null,"reported":false,"rm":false,"rows":120,"screen":"exact","signal":null,"state":"live","status":null,"status_ms":null,"template":null,"title":"","turn":0}"#,
        #"{"address":"t2","cols":200,"created_ms":1796386821115,"die_with_parent":true,"exit_code":null,"finished_ms":null,"identity":"ghostty 1.3.2-dev","keep":false,"labels":{},"name":"sub","notify":true,"parent":"t1","pid":54817,"reason":null,"reported":false,"rm":false,"rows":120,"screen":"exact","signal":null,"state":"live","status":null,"status_ms":null,"template":null,"title":"","turn":0}"#,
    ]

    private static let recorded0111 = [
        #"{"address":"t1","cols":200,"created_ms":1796386832701,"die_with_parent":false,"exit_code":null,"finished_ms":null,"identity":"ghostty","keep":false,"labels":{"herdr.space":"probe","herdr.tab":"probe-tab"},"name":"lead","notify":true,"parent":null,"pid":54911,"reason":null,"reported":false,"rm":false,"rows":120,"screen":"exact","signal":null,"state":"live","status":null,"status_ms":null,"template":null,"title":"","turn":0}"#,
        #"{"address":"t2","cols":200,"created_ms":1796386832725,"die_with_parent":false,"exit_code":null,"finished_ms":null,"identity":"ghostty","keep":false,"labels":{},"name":"sub","notify":true,"parent":"t1","pid":54917,"reason":null,"reported":false,"rm":false,"rows":120,"screen":"exact","signal":null,"state":"live","status":null,"status_ms":null,"template":null,"title":"","turn":0}"#,
    ]

    private static func state(_ records: [String], layout: String? = nil) throws -> HerdrCoreLive.State {
        let document = try layout.map { try HerdrCoreLayoutDocumentTests.read(#"{"value":\#($0),"version":1}"#) }
        return HerdrCoreLive.State(terminals: try terminals(records), document: document)
    }

    private static func terminals(_ records: [String]) throws -> HerdrCoreTerminals {
        let snapshot = #"{"seq":1,"terminals":[\#(records.joined(separator: ","))]}"#
        return HerdrCoreTerminals(try JSONDecoder().decode(HerdrCoreTerminalSnapshot.self, from: Data(snapshot.utf8)))
    }

    /// A terminal record: `word` is what its program reported, `statusChanged` its `status_ms`, `seen` its
    /// `herdr.seen`, `space` its `herdr.space`.
    static func record(
        _ address: String,
        state: String = "live",
        word: String? = nil,
        kind: String? = nil,
        turn: UInt64 = 0,
        seen: String? = nil,
        parent: String? = nil,
        space: String? = nil,
        labels: [String: String] = [:],
        statusChanged: UInt64? = nil
    ) -> String {
        var labels = labels
        if let seen { labels["herdr.seen"] = seen }
        if let space { labels["herdr.space"] = space }
        var fields: [String: Any] = ["address": address, "state": state, "cwd": "/", "turn": turn, "labels": labels]
        if let word {
            var status: [String: Any] = ["state": word, "app": "labagent"]
            if let kind { status["kind"] = kind }
            fields["status"] = status
        }
        if let statusChanged { fields["status_ms"] = statusChanged }
        if let parent { fields["parent"] = parent }
        return String(decoding: try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]), as: UTF8.self)
    }
}
