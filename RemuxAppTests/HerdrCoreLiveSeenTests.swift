import Foundation
import XCTest
@testable import Remux

/// The seen turns one connection shares for what a person looks at, over an in-memory bridge, as the desktop shares
/// them (app `window.rs` `share_seen`; docs/labels.md): once per turn while in sight, only to raise one or set a missing
/// one, counted at once, taken back if core doesn't take it, and settled by the label core sends back before states
/// merge.
final class HerdrCoreLiveSeenTests: XCTestCase {
    /// A turn that ends on screen is shared in the very state that brings it, so no state shows it unseen, and once:
    /// the terminal's other changes in the same turn write nothing.
    func testATurnOnScreenIsSharedInTheStateThatBringsItOncePerTurn() async throws {
        let (transport, recorder, _) = try await following(
            [HerdrCoreAgentsTests.record("t1", word: "working", turn: 0, seen: "0")],
            looking: ["t1"]
        )
        try await Task.sleep(for: .milliseconds(100))
        let atFirst = try await CoreTest.requests(transport, "terminal.label")
        XCTAssertEqual(atFirst.count, 0, "seen already")

        await transport.serve(CoreTest.frame(3, CoreTest.event(6, type: "status", data: #"{"status":{"app":"labagent","state":"idle"}}"#)
            + CoreTest.event(7, type: "turn", data: #"{"state":"idle","turn":1}"#)))
        let ended = try await recorder.state { $0.terminals["t1"]?.turn == 1 }
        XCTAssertEqual(ended.seenWrites, ["t1": 1])
        for state in recorder.all {
            guard let terminal = state.terminals["t1"] else { continue }
            XCTAssertGreaterThanOrEqual(state.seenTurn(of: terminal) ?? 0, terminal.turn, "a state showed the turn unseen")
        }
        let written = try await CoreTest.waitForRequests(transport, "terminal.label") { $0.count >= 1 }
        XCTAssertEqual(written[0].text, #"{"labels":{"herdr.seen":"1"},"terminal":"t1"}"#)

        await transport.serve(CoreTest.frame(3, CoreTest.event(8, type: "title", data: #"{"title":"a"}"#)
            + CoreTest.event(9, type: "title", data: #"{"title":"b"}"#) + CoreTest.event(10, type: "title", data: #"{"title":"c"}"#)))
        _ = try await recorder.state { $0.terminals["t1"]?.title == "c" }
        await transport.serve(CoreTest.reply(written[0].id, Self.answer("t1")) + CoreTest.frame(3, Self.labels(11, seen: "1")))
        let settled = try await recorder.state { $0.seenWrites.isEmpty }
        XCTAssertEqual(settled.terminals["t1"].map { settled.seenTurn(of: $0) }, 1)
        try await Task.sleep(for: .milliseconds(100))
        let after = try await CoreTest.requests(transport, "terminal.label")
        XCTAssertEqual(after.count, 1)
    }

    /// A write core refuses is taken back. It isn't written again for the terminal's other changes, which could come
    /// with every frame of its title, but at its next turn.
    func testAFailedSeenWriteIsTakenBackAndWrittenAgainAtTheNextTurn() async throws {
        let (transport, recorder, _) = try await following(
            [HerdrCoreAgentsTests.record("t1", word: "idle", turn: 2, seen: "1")],
            looking: ["t1"]
        )
        let shared = try await recorder.state { $0.seenWrites == ["t1": 2] }
        XCTAssertEqual(shared.terminals["t1"].map { shared.seenTurn(of: $0) }, 2)
        let written = try await CoreTest.waitForRequests(transport, "terminal.label") { $0.count >= 1 }
        await transport.serve(CoreTest.frame(0, Self.refusal(written[0].id)))
        let takenBack = try await recorder.state { $0.seenWrites.isEmpty }
        XCTAssertEqual(takenBack.terminals["t1"].map { takenBack.seenTurn(of: $0) }, 1)

        await transport.serve(CoreTest.frame(3, CoreTest.event(6, type: "title", data: #"{"title":"a"}"#) + CoreTest.event(7, type: "title", data: #"{"title":"b"}"#)))
        _ = try await recorder.state { $0.terminals["t1"]?.title == "b" }
        try await Task.sleep(for: .milliseconds(100))
        let unchanged = try await CoreTest.requests(transport, "terminal.label")
        XCTAssertEqual(unchanged.count, 1)

        await transport.serve(CoreTest.frame(3, CoreTest.event(8, type: "status", data: #"{"status":{"app":"labagent","state":"working"}}"#)
            + CoreTest.event(9, type: "status", data: #"{"status":{"app":"labagent","state":"idle"}}"#)
            + CoreTest.event(10, type: "turn", data: #"{"state":"idle","turn":3}"#)))
        let again = try await CoreTest.waitForRequests(transport, "terminal.label") { $0.count >= 2 }
        XCTAssertEqual(again[1].text, #"{"labels":{"herdr.seen":"3"},"terminal":"t1"}"#)
    }

    /// Core sends back this phone's write and another client's "mark unread" right after it, in one read: the write
    /// is settled, the lower label counts, and the screen still on the agent doesn't overrule it.
    func testAMarkUnreadRightAfterTheWriteCameBackCounts() async throws {
        let (transport, recorder, _) = try await following(
            [HerdrCoreAgentsTests.record("t1", word: "idle", turn: 5, seen: "4")],
            looking: ["t1"]
        )
        let written = try await CoreTest.waitForRequests(transport, "terminal.label") { $0.count >= 1 }
        await transport.serve(CoreTest.reply(written[0].id, Self.answer("t1"))
            + CoreTest.frame(3, Self.labels(6, seen: "5") + Self.labels(7, seen: "4")))
        let unread = try await recorder.state { $0.seenWrites.isEmpty }
        XCTAssertEqual(unread.terminals["t1"]?.labels["herdr.seen"], "4")
        XCTAssertEqual(unread.terminals["t1"].map { unread.seenTurn(of: $0) }, 4)
        try await Task.sleep(for: .milliseconds(100))
        let calls = try await CoreTest.requests(transport, "terminal.label")
        XCTAssertEqual(calls.count, 1)
    }

    /// A lower `herdr.seen` that comes before core sends this phone's write back changes nothing: the write still
    /// counts until its own label settles it.
    func testALowerSeenBeforeTheWriteComesBackChangesNothing() async throws {
        let (transport, recorder, _) = try await following(
            [HerdrCoreAgentsTests.record("t1", word: "idle", turn: 5, seen: "3")],
            looking: ["t1"]
        )
        _ = try await CoreTest.waitForRequests(transport, "terminal.label") { $0.count >= 1 }
        await transport.serve(CoreTest.frame(3, Self.labels(6, seen: "4")))
        let lower = try await recorder.state { $0.terminals["t1"]?.labels["herdr.seen"] == "4" }
        XCTAssertEqual(lower.seenWrites, ["t1": 5])
        XCTAssertEqual(lower.terminals["t1"].map { lower.seenTurn(of: $0) }, 5)

        await transport.serve(CoreTest.frame(3, Self.labels(7, seen: "5")))
        let settled = try await recorder.state { $0.seenWrites.isEmpty }
        XCTAssertEqual(settled.terminals["t1"].map { settled.seenTurn(of: $0) }, 5)
    }

    /// A `missed` can't say whether its snapshot holds this connection's write: the labels in it decide again, and
    /// the count of misses goes up.
    func testAMissedLetsItsLabelsDecideAgain() async throws {
        let (transport, recorder, _) = try await following(
            [HerdrCoreAgentsTests.record("t1", word: "idle", turn: 5, seen: "3")],
            looking: ["t1"]
        )
        _ = try await recorder.state { $0.seenWrites == ["t1": 5] }
        let record = HerdrCoreAgentsTests.record("t1", word: "idle", turn: 5, seen: "3")
        await transport.serve(CoreTest.frame(3, #"{"jsonrpc":"2.0","method":"missed","params":{"seq":9,"terminals":[\#(record)]}}"# + "\n"))
        let missed = try await recorder.state { $0.misses == 1 }
        XCTAssertEqual(missed.seenWrites, [:])
        XCTAssertEqual(missed.terminals["t1"].map { missed.seenTurn(of: $0) }, 3)
    }

    /// Only an agent's turn is shared, and only to raise it: a terminal that reports nothing gets none, nor one seen at
    /// its turn already; one with no label gets one, so a terminal started elsewhere joins.
    func testOnlyAnAgentsTurnIsSharedAndAMissingLabelIsSet() async throws {
        let (transport, recorder, _) = try await following([
            HerdrCoreAgentsTests.record("t1", turn: 3),
            HerdrCoreAgentsTests.record("t2", word: "idle"),
            HerdrCoreAgentsTests.record("t3", word: "idle", turn: 4, seen: "4"),
        ], looking: ["t1", "t2", "t3"])
        _ = try await recorder.state { $0.seenWrites == ["t2": 0] }
        let written = try await CoreTest.waitForRequests(transport, "terminal.label") { $0.count >= 1 }
        XCTAssertEqual(written[0].text, #"{"labels":{"herdr.seen":"0"},"terminal":"t2"}"#)
        try await Task.sleep(for: .milliseconds(100))
        let calls = try await CoreTest.requests(transport, "terminal.label")
        XCTAssertEqual(calls.count, 1)
    }

    /// Another client's "mark unread" isn't overruled while the agent stays in sight; looked at again later, it is
    /// raised again.
    func testLookingAgainRaisesItAgain() async throws {
        let (transport, recorder, live) = try await following(
            [HerdrCoreAgentsTests.record("t1", word: "idle", turn: 2, seen: "1")],
            looking: []
        )
        try await Task.sleep(for: .milliseconds(100))
        let unseen = try await CoreTest.requests(transport, "terminal.label")
        XCTAssertEqual(unseen.count, 0, "nobody looks")
        live.look(at: ["t1"])
        let first = try await CoreTest.waitForRequests(transport, "terminal.label") { $0.count >= 1 }
        await transport.serve(CoreTest.reply(first[0].id, Self.answer("t1")) + CoreTest.frame(3, Self.labels(6, seen: "2")))
        _ = try await recorder.state { $0.seenWrites.isEmpty && $0.terminals["t1"]?.labels["herdr.seen"] == "2" }
        await transport.serve(CoreTest.frame(3, Self.labels(7, seen: "1")))
        _ = try await recorder.state { $0.terminals["t1"]?.labels["herdr.seen"] == "1" }
        try await Task.sleep(for: .milliseconds(100))
        let kept = try await CoreTest.requests(transport, "terminal.label")
        XCTAssertEqual(kept.count, 1)

        live.look(at: [])
        // Only the newest look waits for the connection to take it: one away and back before it took the first
        // wasn't a look away.
        try await Task.sleep(for: .milliseconds(100))
        live.look(at: ["t1"])
        let again = try await CoreTest.waitForRequests(transport, "terminal.label") { $0.count >= 2 }
        XCTAssertEqual(again[1].text, #"{"labels":{"herdr.seen":"2"},"terminal":"t1"}"#)
    }

    // MARK: - Helpers

    /// A connection opened, followed with `looking`, and subscribed with `records`, whose layout reads are answered.
    private func following(
        _ records: [String],
        looking: Set<String>
    ) async throws -> (FakeBridgeTransport, CoreTestWatcher, HerdrCoreLive.Following) {
        let transport = FakeBridgeTransport()
        let connection = HerdrCoreConnection(transport: transport, clock: ManualClock())
        addTeardownBlock { await connection.close() }
        await transport.serve(try CoreTest.hello())
        _ = try await connection.open()
        let live = try await HerdrCoreLive.follow(connection)
        live.look(at: looking)
        let recorder = CoreTestWatcher(live.states)
        addTeardownBlock { recorder.task.cancel() }
        await transport.serve(CoreTest.subscribed(records)
            + CoreTest.reply(2, #"{"value":{"spaces":[]},"version":1}"#))
        _ = try await recorder.state { $0.document != nil }
        return (transport, recorder, live)
    }

    /// Every label t1 has, as a `labels` event carries them.
    private static func labels(_ seq: UInt64, seen: String) -> String {
        CoreTest.event(seq, type: "labels", data: #"{"labels":{"herdr.seen":"\#(seen)"}}"#)
    }

    private static func answer(_ terminal: String) -> String {
        HerdrCoreAgentsTests.record(terminal)
    }

    private static func refusal(_ id: UInt64) -> String {
        #"{"error":{"code":-32000,"data":{"hint":"","kind":"not_found"},"message":"no terminal"},"id":\#(id),"jsonrpc":"2.0"}"#
    }
}
