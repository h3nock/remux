import Foundation
import Synchronization
import XCTest
@testable import Remux

/// The terminals and layout document one connection keeps, over an in-memory bridge: when the document is read, how
/// reads queue, which read is taken, and how the stream ends. Calls are numbered from 1 after the hello: the
/// subscription is 1, and the document's reads 2 on.
final class HerdrCoreLiveTests: XCTestCase {
    private static let first = #"{"spaces":[{"id":"s","name":"work","tabs":[]}]}"#
    private static let second = #"{"spaces":[{"id":"s","name":"play","tabs":[]}]}"#

    // MARK: - When the document is read

    func testTheDocumentIsReadOnceTheSubscriptionHasAnswered() async throws {
        let (transport, connection) = try await opened()
        let watcher = Watcher(HerdrCoreLive.states(of: connection))
        try await Self.waitForCalls(transport, ["events.subscribe"])
        // Room for a read sent beside the subscription to be written.
        try await Task.sleep(for: .milliseconds(100))
        let calls = try await Self.calls(transport)
        XCTAssertEqual(calls.map(\.method), ["events.subscribe"])

        await transport.serve(Self.subscribed(seq: 5, terminals: ["t1"]))
        let subscribed = try await watcher.state { $0.terminals.all.count == 1 }
        XCTAssertNil(subscribed.document)
        XCTAssertNil(subscribed.documentFailure)
        let read = try await Self.waitForCalls(transport, ["events.subscribe", "doc.get"])
        XCTAssertEqual(read.last?.params, ["name": "herdr-app"])

        await transport.serve(Self.reply(2, Self.result(version: 3, Self.first)))
        let read2 = try await watcher.state { $0.document != nil }
        XCTAssertEqual(read2.document?.spaces.map(\.name), ["work"])
        XCTAssertEqual(read2.document?.version, 3)
        XCTAssertNil(read2.documentFailure)
        XCTAssertEqual(read2.terminals.live.map(\.address), ["t1"])
    }

    /// Every document event, whichever document or machine it names, and every `missed`, mean reading again.
    func testTheDocumentIsReadAgainAfterEveryDocumentEventAndMissed() async throws {
        let (transport, connection, watcher) = try await following(version: 1, Self.first)
        await transport.serve(Self.frame(3, #"{"jsonrpc":"2.0","method":"event","params":{"data":{"name":"notes","version":9},"machine":"rohan","seq":6,"type":"doc"}}"# + "\n"))
        try await Self.waitForCalls(transport, Self.reads(2))
        await transport.serve(Self.reply(3, Self.result(version: 2, Self.second)))
        _ = try await watcher.state { $0.document?.version == 2 }

        await transport.serve(Self.frame(3, Self.missed(9, terminals: ["t7"])))
        let missed = try await watcher.state { $0.terminals.all.map(\.address) == ["t7"] }
        XCTAssertEqual(missed.document?.version, 2)
        try await Self.waitForCalls(transport, Self.reads(3))
        withExtendedLifetime(connection) {}
    }

    /// One read at a time: whatever asks for one while a read runs makes one more read after it, and no more.
    func testAsksDuringAReadMakeOneMoreRead() async throws {
        let (transport, connection, watcher) = try await following(version: 1, Self.first)
        await transport.serve(Self.frame(3, Self.docEvent(6)))
        try await Self.waitForCalls(transport, Self.reads(2))
        await transport.serve(Self.frame(3, Self.docEvent(7) + Self.docEvent(8) + Self.missed(9, terminals: ["t1"])))
        _ = try await watcher.state { $0.terminals.all.map(\.address) == ["t1"] }
        try await Task.sleep(for: .milliseconds(100))
        let during = try await Self.calls(transport)
        XCTAssertEqual(during.map(\.method), Self.reads(2))

        await transport.serve(Self.reply(3, Self.result(version: 2, Self.second)))
        try await Self.waitForCalls(transport, Self.reads(3))
        await transport.serve(Self.reply(4, Self.result(version: 3, Self.first)))
        _ = try await watcher.state { $0.document?.version == 3 }
        try await Task.sleep(for: .milliseconds(100))
        let after = try await Self.calls(transport)
        XCTAssertEqual(after.map(\.method), Self.reads(3))
        withExtendedLifetime(connection) {}
    }

    /// A read at the version held changes nothing; one at another version replaces the document.
    func testAReadIsTakenWhenItsVersionDiffers() async throws {
        let (transport, connection, watcher) = try await following(version: 1, Self.first)
        await transport.serve(Self.frame(3, Self.docEvent(6)))
        try await Self.waitForCalls(transport, Self.reads(2))
        await transport.serve(Self.reply(3, Self.result(version: 1, Self.second)))
        // The next read is asked for only once the last one was taken.
        await transport.serve(Self.frame(3, Self.docEvent(7)))
        try await Self.waitForCalls(transport, Self.reads(3))
        let same = try await watcher.state { _ in true }
        XCTAssertEqual(same.document?.spaces.map(\.name), ["work"])

        await transport.serve(Self.reply(4, Self.result(version: 2, Self.second)))
        let other = try await watcher.state { $0.document?.version == 2 }
        XCTAssertEqual(other.document?.spaces.map(\.name), ["play"])
        withExtendedLifetime(connection) {}
    }

    // MARK: - What doesn't fit

    /// An event whose data doesn't fit its type, as another core version may write it for a machine core added,
    /// changes nothing, and the connection goes on.
    func testAnEventWhoseDataDoesntFitIsIgnored() async throws {
        let (transport, connection, watcher) = try await following(version: 1, Self.first)
        await transport.serve(Self.frame(3, #"{"jsonrpc":"2.0","method":"event","params":{"data":{"cols":"wide","rows":30},"seq":6,"terminal":"t1","type":"size"}}"# + "\n"))
        await transport.serve(Self.frame(3, Self.titleEvent(7, "t1", "vim")))
        let titled = try await watcher.state { $0.terminals["t1"]?.title == "vim" }
        XCTAssertEqual(titled.terminals["t1"].map { [$0.columns, $0.rows] }, [80, 24])
        withExtendedLifetime(connection) {}
    }

    // MARK: - Failed reads

    /// A document the desktop couldn't read fails the document alone: the last one read stays, the terminals go on,
    /// and the next change reads it again.
    func testADocumentThatDoesntReadFailsAlone() async throws {
        let (transport, connection, watcher) = try await following(version: 1, Self.first)
        await transport.serve(Self.frame(3, Self.docEvent(6)))
        try await Self.waitForCalls(transport, Self.reads(2))
        await transport.serve(Self.reply(3, Self.result(version: 2, #"{"spaces":[{"tabs":[{"root":{"type":"grid"}}]}]}"#)))
        let failed = try await watcher.state { $0.documentFailure != nil }
        guard case .unreadable = failed.documentFailure else { return XCTFail("\(String(describing: failed.documentFailure))") }
        XCTAssertEqual(failed.document?.spaces.map(\.name), ["work"])

        await transport.serve(Self.frame(3, Self.titleEvent(7, "t1", "vim")))
        let titled = try await watcher.state { $0.terminals["t1"]?.title == "vim" }
        XCTAssertNotNil(titled.documentFailure)
        try await Task.sleep(for: .milliseconds(100))
        let calls = try await Self.calls(transport)
        XCTAssertEqual(calls.map(\.method), Self.reads(2), "no read until the next change")

        await transport.serve(Self.frame(3, Self.docEvent(8)))
        try await Self.waitForCalls(transport, Self.reads(3))
        await transport.serve(Self.reply(4, Self.result(version: 3, Self.second)))
        let read = try await watcher.state { $0.document?.version == 3 }
        XCTAssertNil(read.documentFailure)
        withExtendedLifetime(connection) {}
    }

    /// A read core doesn't answer in time is asked again; one it refuses waits for the next change.
    func testAnUnansweredReadIsAskedAgainAndARefusedOneIsNot() async throws {
        let clock = ManualClock()
        let (transport, connection) = try await opened(clock: clock)
        let watcher = Watcher(HerdrCoreLive.states(of: connection))
        try await Self.waitForCalls(transport, ["events.subscribe"])
        await transport.serve(Self.subscribed(seq: 5, terminals: ["t1"]))
        try await Self.waitForCalls(transport, Self.reads(1))
        clock.advance(by: .seconds(11))
        let unanswered = try await watcher.state { $0.documentFailure != nil }
        XCTAssertEqual(unanswered.documentFailure, .noReply)
        try await Self.waitForCalls(transport, Self.reads(2))

        let refusal = HerdrCoreCallError(code: -32000, kind: "unavailable", message: "busy", hint: "")
        await transport.serve(Self.frame(0, #"{"error":{"code":-32000,"data":{"hint":"","kind":"unavailable"},"message":"busy"},"id":3,"jsonrpc":"2.0"}"#))
        _ = try await watcher.state { $0.documentFailure == .refused(refusal) }
        try await Task.sleep(for: .milliseconds(100))
        let calls = try await Self.calls(transport)
        XCTAssertEqual(calls.map(\.method), Self.reads(2))
    }

    // MARK: - The end

    func testTheStreamEndsWithTheConnectionsReason() async throws {
        let (transport, connection, watcher) = try await following(version: 1, Self.first)
        await transport.serve(Array(Self.frame(3, Self.docEvent(6)).prefix(5)))
        await transport.finishServing()
        let end = try await watcher.end()
        XCTAssertEqual(end as? HerdrCoreConnectionError, .wire(.truncated))
        withExtendedLifetime(connection) {}
    }

    func testARefusedSubscriptionEndsTheStreamWithoutReading() async throws {
        let (transport, connection) = try await opened()
        let watcher = Watcher(HerdrCoreLive.states(of: connection))
        try await Self.waitForCalls(transport, ["events.subscribe"])
        await transport.serve(Self.frame(0, #"{"error":{"code":-32000,"data":{"hint":"","kind":"internal"},"message":"no"},"id":1,"jsonrpc":"2.0"}"#))
        let end = try await watcher.end()
        XCTAssertEqual(end as? HerdrCoreCallError, HerdrCoreCallError(code: -32000, kind: "internal", message: "no", hint: ""))
        let calls = try await Self.calls(transport)
        XCTAssertEqual(calls.map(\.method), ["events.subscribe"])
    }

    func testEndingTheIterationClosesTheEventsChannel() async throws {
        let (transport, connection, watcher) = try await following(version: 1, Self.first)
        watcher.task.cancel()
        let frames = try await Self.waitForFrames(transport) { $0.contains(.close(3)) }
        XCTAssertEqual(frames.filter { $0.kind == .close }, [.close(3)])
        withExtendedLifetime(connection) {}
    }

    // MARK: - Helpers

    /// Closed when the test ends, so nothing it started, the manual clock's polling sleep included, outlives it.
    private func opened(clock: ManualClock = ManualClock()) async throws -> (FakeBridgeTransport, HerdrCoreConnection) {
        let transport = FakeBridgeTransport()
        let connection = HerdrCoreConnection(transport: transport, clock: clock)
        addTeardownBlock { await connection.close() }
        await transport.serve(try Self.hello())
        _ = try await connection.open()
        return (transport, connection)
    }

    /// A stream subscribed with t1 and t2 live, whose first read found `document` at `version`.
    private func following(
        version: UInt64,
        _ document: String
    ) async throws -> (FakeBridgeTransport, HerdrCoreConnection, Watcher) {
        let (transport, connection) = try await opened()
        let watcher = Watcher(HerdrCoreLive.states(of: connection))
        try await Self.waitForCalls(transport, ["events.subscribe"])
        await transport.serve(Self.subscribed(seq: 5, terminals: ["t1", "t2"]))
        try await Self.waitForCalls(transport, Self.reads(1))
        await transport.serve(Self.reply(2, Self.result(version: version, document)))
        _ = try await watcher.state { $0.document?.version == version }
        return (transport, connection, watcher)
    }

    /// The methods called: the subscription, then `count` reads of the document.
    private static func reads(_ count: Int) -> [String] {
        ["events.subscribe"] + Array(repeating: "doc.get", count: count)
    }

    private static func subscribed(seq: UInt64, terminals: [String]) -> [UInt8] {
        let records = terminals.map { HerdrCoreTerminalsTests.record($0) }.joined(separator: ",")
        return reply(1, #"{"channel":3,"seq":\#(seq),"terminals":[\#(records)]}"#)
    }

    private static func result(version: UInt64, _ value: String) -> String {
        #"{"value":\#(value),"version":\#(version)}"#
    }

    private static func missed(_ seq: UInt64, terminals: [String]) -> String {
        let records = terminals.map { HerdrCoreTerminalsTests.record($0) }.joined(separator: ",")
        return #"{"jsonrpc":"2.0","method":"missed","params":{"seq":\#(seq),"terminals":[\#(records)]}}"# + "\n"
    }

    private static func titleEvent(_ seq: UInt64, _ terminal: String, _ title: String) -> String {
        #"{"jsonrpc":"2.0","method":"event","params":{"data":{"title":"\#(title)"},"seq":\#(seq),"terminal":"\#(terminal)","type":"title"}}"# + "\n"
    }

    private static func docEvent(_ seq: UInt64) -> String {
        #"{"jsonrpc":"2.0","method":"event","params":{"data":{"name":"herdr-app","version":\#(seq)},"seq":\#(seq),"type":"doc"}}"# + "\n"
    }

    /// The recorded hello reply, answering id 0.
    private static func hello() throws -> [UInt8] {
        let recording = try CoreRecording.load()
        let line = Data(recording.server[..<(recording.expected.server.lines[0].length - 1)])
        var reply = try XCTUnwrap(try JSONSerialization.jsonObject(with: line) as? [String: Any])
        reply["id"] = 0
        return Array(try JSONSerialization.data(withJSONObject: reply)) + [0x0A]
    }

    private static func reply(_ id: UInt64, _ result: String) -> [UInt8] {
        frame(0, #"{"id":\#(id),"jsonrpc":"2.0","result":\#(result)}"#)
    }

    private static func frame(_ channel: UInt32, _ text: String) -> [UInt8] {
        HerdrCoreFrame.data(channel, Array(text.utf8)).bytes
    }

    private struct Call: Decodable {
        let id: UInt64
        let method: String
        let params: [String: String]
    }

    /// Every call written after the hello, in order.
    private static func calls(_ transport: FakeBridgeTransport) async throws -> [Call] {
        try await frames(transport).filter { $0.channel == 0 && $0.kind == .data }.map {
            try JSONDecoder().decode(Call.self, from: Data($0.payload))
        }
    }

    private static func frames(_ transport: FakeBridgeTransport) async throws -> [HerdrCoreFrame] {
        var bytes: [UInt8] = []
        for index in 0..<(await transport.writtenCount) {
            bytes += try await transport.written(index)
        }
        guard !bytes.isEmpty else { return [] }
        return try CoreRecording.split(bytes, inChunksOf: bytes.count).frames
    }

    /// The calls once their methods are `methods`, waiting up to two seconds.
    @discardableResult
    private static func waitForCalls(_ transport: FakeBridgeTransport, _ methods: [String]) async throws -> [Call] {
        for _ in 0..<200 {
            let called = try await calls(transport)
            if called.map(\.method) == methods { return called }
            try await Task.sleep(for: .milliseconds(10))
        }
        let called = try await calls(transport)
        XCTFail("called \(called.map(\.method)), not \(methods)")
        return called
    }

    private static func waitForFrames(
        _ transport: FakeBridgeTransport,
        until done: ([HerdrCoreFrame]) -> Bool
    ) async throws -> [HerdrCoreFrame] {
        for _ in 0..<200 {
            let written = try await frames(transport)
            if done(written) { return written }
            try await Task.sleep(for: .milliseconds(10))
        }
        return try await frames(transport)
    }
}

/// The newest state a stream gave, and how it ended.
private final class Watcher: Sendable {
    struct NotYet: Error {}

    private final class Seen: Sendable {
        let latest = Mutex<HerdrCoreLive.State?>(nil)
        /// Nil until the stream ends; then what it threw, or nil when it finished.
        let ending = Mutex<(any Error)??>(nil)
    }

    private let seen: Seen
    let task: Task<Void, Never>

    init(_ states: AsyncThrowingStream<HerdrCoreLive.State, Error>) {
        let seen = Seen()
        self.seen = seen
        task = Task {
            do {
                for try await state in states {
                    seen.latest.withLock { $0 = state }
                }
                seen.ending.withLock { $0 = .some(nil) }
            } catch {
                seen.ending.withLock { $0 = .some(error) }
            }
        }
    }

    /// The newest state once it satisfies `done`, waiting up to two seconds.
    func state(_ done: (HerdrCoreLive.State) -> Bool) async throws -> HerdrCoreLive.State {
        for _ in 0..<200 {
            if let state = seen.latest.withLock({ $0 }), done(state) { return state }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("no such state: \(String(describing: seen.latest.withLock { $0 }))")
        throw NotYet()
    }

    /// What ended the stream, nil when it finished, waiting up to two seconds.
    func end() async throws -> (any Error)? {
        for _ in 0..<200 {
            if let end = seen.ending.withLock({ $0 }) { return end }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("the stream didn't end")
        throw NotYet()
    }
}
