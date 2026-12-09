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

        await transport.serve(CoreTest.frame(3, CoreTest.event(6, type: "status", data: #"{"status":{"app":"labagent","state":"working"}}"#)))
        try await HerdrCoreLinkTests.wait(link, "work") { $0.agents["t1"]?.status == .working }
        await transport.serve(CoreTest.frame(3, CoreTest.event(7, type: "status", data: #"{"status":{"app":"labagent","state":"done"},"status_ms":1796386830000}"#)
            + CoreTest.event(8, type: "turn", data: #"{"state":"done","turn":1}"#)))
        try await HerdrCoreLinkTests.wait(link, "the turn") { $0.agents["t1"]?.turn == 1 }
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
        let first = try await CoreTest.waitForRequests(transport, "terminal.label") { $0.count >= 1 }
        XCTAssertEqual(first.map(\.text), [#"{"labels":{"herdr.seen":"2"},"terminal":"t1"}"#])
        try await HerdrCoreLinkTests.wait(link, "seen") { $0.agents["t1"]?.seenTurn == 2 }
        XCTAssertEqual(link.agents["t1"]?.status, .idle)
        XCTAssertEqual(link.agents["t2"]?.status, .done)

        link.see(["t2"])
        let second = try await CoreTest.waitForRequests(transport, "terminal.label") { $0.count >= 2 }
        XCTAssertEqual(second.last?.text, #"{"labels":{"herdr.seen":"4"},"terminal":"t2"}"#)
        try await HerdrCoreLinkTests.wait(link, "seen") { $0.agents["t2"]?.status == .idle }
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
        await transport.serve(try CoreTest.hello() + CoreTest.subscribed([
            HerdrCoreAgentsTests.record("t1", word: "idle", turn: 5, seen: "3"),
        ]))
        try await HerdrCoreLinkTests.wait(link, "the agent") { $0.agents["t1"] != nil }
        try await Task.sleep(for: .milliseconds(100))
        let calls = try await CoreTest.requests(transport, "terminal.label")
        XCTAssertEqual(calls.map(\.text), [])
        XCTAssertEqual(link.agents["t1"]?.status, .done)
        XCTAssertEqual(link.agents["t1"]?.seenTurn, 3)
        link.close()
    }

    /// A pin goes to core as the desktop writes it, and shows once core sends the label back; a terminal that isn't
    /// live isn't pinned.
    func testAPinShowsOnceCoreSendsItBack() async throws {
        let (link, transport, _) = try await connectedLink([HerdrCoreAgentsTests.record("t1", word: "idle")])
        async let pinned = link.pin("t1", true)
        let calls = try await CoreTest.waitForRequests(transport, "terminal.label") { $0.count >= 1 }
        XCTAssertEqual(calls[0].text, #"{"labels":{"herdr.pinned":"1"},"terminal":"t1"}"#)
        XCTAssertEqual(link.agents["t1"]?.isPinned, false)
        await transport.serve(CoreTest.reply(calls[0].id, HerdrCoreAgentsTests.record("t1")))
        let took = await pinned
        XCTAssertTrue(took)
        await transport.serve(CoreTest.frame(3, CoreTest.event(6, type: "labels", data: #"{"labels":{"herdr.pinned":"1"}}"#)))
        try await HerdrCoreLinkTests.wait(link, "the pin") { $0.agents["t1"]?.isPinned == true }

        async let unpinned = link.pin("t1", false)
        let unpinning = try await CoreTest.waitForRequests(transport, "terminal.label") { $0.count >= 2 }
        XCTAssertEqual(unpinning[1].text, #"{"labels":{"herdr.pinned":""},"terminal":"t1"}"#)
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
        let subscribe = try await CoreTest.request(transport, "events.subscribe", index: 1)
        let finished = HerdrCoreAgentsTests.record("t1", word: "idle", turn: 1, seen: "0", space: "s")
        await transport.serve(CoreTest.reply(subscribe.id, #"{"channel":5,"seq":9,"terminals":[\#(finished)]}"#))
        try await HerdrCoreLinkTests.wait(link, "the snapshot") { $0.agents["t1"]?.turn == 1 }
        XCTAssertEqual(link.agents["t1"]?.status, .done)
        XCTAssertEqual(heard.alerts, [], "what happened away alerted")

        await transport.serve(CoreTest.frame(5, CoreTest.event(10, type: "status", data: #"{"status":{"app":"labagent","state":"blocked"}}"#)))
        try await HerdrCoreLinkTests.wait(link, "the block") { $0.agents["t1"]?.status == .blocked }
        XCTAssertEqual(heard.alerts, [[HerdrCoreAgentAlert(terminal: "t1", status: .blocked)]])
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
        await transport.serve(try CoreTest.hello() + CoreTest.subscribed(records))
        try await HerdrCoreLinkTests.wait(link, "the snapshot") { $0.live?.terminals.all.count == records.count }
        return (link, transport, heard)
    }
}
