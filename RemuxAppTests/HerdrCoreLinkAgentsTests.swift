import Foundation
import XCTest
@testable import Remux

/// The agents a link keeps from each state of its connections, what it says should alert, and the labels it writes:
/// the seen turn of what a person looks at, and pins.
@MainActor
final class HerdrCoreLinkAgentsTests: XCTestCase {
    /// The agents follow each state; an alert comes after the owner hears the state that brings it, and the first
    /// state alerts for nothing.
    func testAgentsFollowTheStatesAndAlertsComeAfterTheirState() async throws {
        let (link, transport, heard) = try await connectedLink([
            HerdrCoreAgentsTests.record("t1", word: "blocked", turn: 0, seen: "0", space: "s"),
        ])
        XCTAssertEqual(link.agents["t1"]?.status, .blocked)
        XCTAssertEqual(heard.alerts, [])

        await transport.serve(CoreTest.frame(3, Self.event(6, "status", #"{"status":{"app":"labagent","state":"working"}}"#)))
        try await Self.wait(link, "work") { $0.agents["t1"]?.status == .working }
        await transport.serve(CoreTest.frame(3, Self.event(7, "status", #"{"status":{"app":"labagent","state":"done"},"status_ms":1796386830000}"#)
            + Self.event(8, "turn", #"{"state":"done","turn":1}"#)))
        try await Self.wait(link, "the turn") { $0.agents["t1"]?.turn == 1 }
        XCTAssertEqual(heard.alerts, [[HerdrCoreAgentAlert(terminal: "t1", status: .done)]])
        XCTAssertEqual(Array(heard.order.suffix(2)), ["change", "alert"], "after the change that brought it")
        XCTAssertEqual(
            link.agents["t1"],
            HerdrCoreAgent(
                status: .done, since: Date(timeIntervalSince1970: 1_796_386_830), turn: 1, seenTurn: 0, isPinned: false, parent: nil
            )
        )
        link.close()
    }

    /// What a person looks at, said before the connection, has its turn shared from the first state; said while
    /// connected, at once.
    func testSeeSharesTheTurnOfWhatAPersonLooksAt() async throws {
        let (link, transport, _) = try await connectedLink([
            HerdrCoreAgentsTests.record("t1", word: "idle", turn: 2, seen: "1"),
            HerdrCoreAgentsTests.record("t2", word: "idle", turn: 4, seen: "3"),
        ], looking: ["t1"])
        let first = try await Self.waitForLabelCalls(transport, 1)
        XCTAssertEqual(first.map(\.params), [#"{"labels":{"herdr.seen":"2"},"terminal":"t1"}"#])
        try await Self.wait(link, "seen") { $0.agents["t1"]?.seenTurn == 2 }
        XCTAssertEqual(link.agents["t1"]?.status, .idle)
        XCTAssertEqual(link.agents["t2"]?.status, .done)

        link.see(["t2"])
        let second = try await Self.waitForLabelCalls(transport, 2)
        XCTAssertEqual(second.last?.params, #"{"labels":{"herdr.seen":"4"},"terminal":"t2"}"#)
        try await Self.wait(link, "seen") { $0.agents["t2"]?.status == .idle }
        link.close()
    }

    /// A person who looks away while the connection opens has looked at nothing by the snapshot: a turn nobody saw
    /// stays unseen on every client.
    func testLookingAwayWhileTheConnectionOpensSharesNothing() async throws {
        let opener = FakeOpener()
        let transport = await opener.bridge()
        let link = HerdrCoreLink { try await opener.open() }
        link.see(["t1"])
        link.open()
        // The hello's write went with the subscription: the connection is opening.
        _ = try await transport.written(0)
        link.see([])
        await transport.serve(try CoreTest.hello() + Self.subscribed([
            HerdrCoreAgentsTests.record("t1", word: "idle", turn: 5, seen: "3"),
        ]))
        try await Self.wait(link, "the agent") { $0.agents["t1"] != nil }
        try await Task.sleep(for: .milliseconds(100))
        let calls = try await Self.labelCalls(transport)
        XCTAssertEqual(calls.map(\.params), [])
        XCTAssertEqual(link.agents["t1"]?.status, .done)
        XCTAssertEqual(link.agents["t1"]?.seenTurn, 3)
        link.close()
    }

    /// A pin goes to core as the desktop writes it, and shows once core sends the label back; a terminal that isn't
    /// live isn't pinned.
    func testAPinShowsOnceCoreSendsItBack() async throws {
        let (link, transport, _) = try await connectedLink([HerdrCoreAgentsTests.record("t1", word: "idle")])
        async let pinned = link.pin("t1", true)
        let calls = try await Self.waitForLabelCalls(transport, 1)
        XCTAssertEqual(calls[0].params, #"{"labels":{"herdr.pinned":"1"},"terminal":"t1"}"#)
        XCTAssertEqual(link.agents["t1"]?.isPinned, false)
        await transport.serve(CoreTest.reply(calls[0].id, HerdrCoreAgentsTests.record("t1")))
        let took = await pinned
        XCTAssertTrue(took)
        await transport.serve(CoreTest.frame(3, Self.event(6, "labels", #"{"labels":{"herdr.pinned":"1"}}"#)))
        try await Self.wait(link, "the pin") { $0.agents["t1"]?.isPinned == true }

        async let unpinned = link.pin("t1", false)
        let unpinning = try await Self.waitForLabelCalls(transport, 2)
        XCTAssertEqual(unpinning[1].params, #"{"labels":{"herdr.pinned":""},"terminal":"t1"}"#)
        await transport.serve(CoreTest.frame(0, #"{"error":{"code":-32000,"data":{"hint":"","kind":"not_found"},"message":"gone"},"id":\#(unpinning[1].id),"jsonrpc":"2.0"}"#))
        let refused = await unpinned
        XCTAssertFalse(refused)
        XCTAssertEqual(link.agents["t1"]?.isPinned, true)

        let nobody = await link.pin("t9", true)
        XCTAssertFalse(nobody)
        link.close()
    }

    /// What happened while the app was away alerts for nothing on return: the snapshot of the subscription made again
    /// says what is so, as a connection's first does. The states after it alert again.
    func testWhatHappenedWhileTheAppWasAwayAlertsForNothing() async throws {
        let (link, transport, heard) = try await connectedLink([
            HerdrCoreAgentsTests.record("t1", word: "working", turn: 0, seen: "0", space: "s"),
        ])
        link.pause()
        try await CoreTest.waitForWritten(transport) { $0.contains(.close(3)) }
        link.resume()
        var again: [Call] = []
        for _ in 0..<200 where again.isEmpty {
            again = try await Self.calls("events.subscribe", transport).dropFirst().map { $0 }
            if again.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        }
        let subscribe = try XCTUnwrap(again.first)
        let finished = HerdrCoreAgentsTests.record("t1", word: "idle", turn: 1, seen: "0", space: "s")
        await transport.serve(CoreTest.reply(subscribe.id, #"{"channel":5,"seq":9,"terminals":[\#(finished)]}"#))
        try await Self.wait(link, "the snapshot") { $0.agents["t1"]?.turn == 1 }
        XCTAssertEqual(link.agents["t1"]?.status, .done)
        XCTAssertEqual(heard.alerts, [], "what happened away alerted")

        await transport.serve(CoreTest.frame(5, Self.event(10, "status", #"{"status":{"app":"labagent","state":"blocked"}}"#)))
        try await Self.wait(link, "the block") { $0.agents["t1"]?.status == .blocked }
        XCTAssertEqual(heard.alerts, [[HerdrCoreAgentAlert(terminal: "t1", status: .blocked)]])
        link.close()
    }

    /// The agents go with the terminals when a hello names another core.
    func testAConnectionToAnotherCoreDropsTheAgents() async throws {
        let opener = FakeOpener()
        let first = await opener.bridge()
        let second = await opener.bridge()
        let link = HerdrCoreLink { try await opener.open() }
        link.open()
        await first.serve(try CoreTest.hello() + Self.subscribed([HerdrCoreAgentsTests.record("t1", word: "idle")]))
        try await Self.wait(link, "the agent") { $0.agents["t1"] != nil }
        await first.finishServing()
        try await Self.wait(link, "failure") { if case .failed = $0.state { true } else { false } }

        link.retry()
        await second.serve(try CoreTest.hello { $0["core"] = ["id": "another", "name": "elsewhere"] })
        try await Self.wait(link, "the other core") { if case .connected = $0.state { true } else { false } }
        XCTAssertNil(link.agents["t1"])
        link.close()
    }

    // MARK: - Helpers

    /// What the owner heard, in order.
    private final class Heard {
        var alerts: [[HerdrCoreAgentAlert]] = []
        var order: [String] = []
    }

    private func connectedLink(
        _ records: [String],
        looking: Set<String> = []
    ) async throws -> (HerdrCoreLink, FakeBridgeTransport, Heard) {
        let opener = FakeOpener()
        let transport = await opener.bridge()
        let link = HerdrCoreLink { try await opener.open() }
        let heard = Heard()
        link.onChange = { heard.order.append("change") }
        link.onAlert = {
            heard.alerts.append($0)
            heard.order.append("alert")
        }
        link.see(looking)
        link.open()
        await transport.serve(try CoreTest.hello() + Self.subscribed(records))
        try await Self.wait(link, "the snapshot") { $0.live?.terminals.all.count == records.count }
        return (link, transport, heard)
    }

    private static func subscribed(_ records: [String]) -> [UInt8] {
        CoreTest.reply(1, #"{"channel":3,"seq":5,"terminals":[\#(records.joined(separator: ","))]}"#)
    }

    private static func event(_ seq: UInt64, _ type: String, _ data: String) -> String {
        #"{"jsonrpc":"2.0","method":"event","params":{"data":\#(data),"seq":\#(seq),"terminal":"t1","type":"\#(type)"}}"# + "\n"
    }

    private struct NotYet: Error {}

    /// Waits up to two seconds for `done`.
    private static func wait(_ link: HerdrCoreLink, _ what: String, _ done: (HerdrCoreLink) -> Bool) async throws {
        for _ in 0..<200 {
            if done(link) { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("no \(what): \(link.state)")
        throw NotYet()
    }

    private struct Call {
        let id: UInt64
        let params: String
    }

    /// Every `terminal.label` written, in order.
    private static func labelCalls(_ transport: FakeBridgeTransport) async throws -> [Call] {
        try await calls("terminal.label", transport)
    }

    /// Every call of `method` written, in order.
    private static func calls(_ method: String, _ transport: FakeBridgeTransport) async throws -> [Call] {
        try await CoreTest.writtenFrames(transport).filter { $0.channel == 0 && $0.kind == .data }.compactMap {
            let request = try HerdrCoreJSON(parsing: $0.payload)
            guard case .string(method)? = request["method"], case .number(let id)? = request["id"],
                  let params = request["params"]
            else { return nil }
            return Call(id: UInt64(id) ?? 0, params: String(decoding: params.bytes, as: UTF8.self))
        }
    }

    /// The `terminal.label` calls once there are `count`, waiting up to two seconds.
    private static func waitForLabelCalls(_ transport: FakeBridgeTransport, _ count: Int) async throws -> [Call] {
        var calls: [Call] = []
        for _ in 0..<200 {
            calls = try await labelCalls(transport)
            if calls.count >= count { return calls }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("\(calls.count) terminal.label calls, not \(count)")
        return calls
    }
}
