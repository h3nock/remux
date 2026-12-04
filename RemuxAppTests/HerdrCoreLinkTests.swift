import Foundation
import XCTest
@testable import Remux

/// The link to one computer's core over in-memory bridges: one attempt at a time, what it publishes, how it fails and
/// is retried, and that nothing from an attempt it left changes it.
@MainActor
final class HerdrCoreLinkTests: XCTestCase {
    fileprivate static let layout = #"{"spaces":[{"id":"s","name":"work","tabs":[]}]}"#

    /// `connect` for the default core, the program kept out of the login shell as every backend's is.
    func testTheCommandRunsConnectWithNoSession() {
        let program = "/opt/herdr's core/herdr-core; touch pwned"
        let command = HerdrCoreLink.command(program: program)
        XCTAssertTrue(command.hasPrefix("exec /bin/sh -c '"))
        XCTAssertTrue(command.hasSuffix(#"exec "$resolved" connect' sh "# + RemoteShellArgument.octalEncoded(program)))
        XCTAssertFalse(command.contains(program))
        XCTAssertFalse(command.contains("HC_SESSION"))
        XCTAssertEqual(command.filter { $0 == "'" }.count, 4)
    }

    func testOpeningRunsConnectOnceWithTheSubscriptionAndAReadInTheHellosWrite() async throws {
        let opener = FakeOpener()
        let transport = await opener.bridge()
        let link = Self.link(opener)
        guard case .idle = link.state else { return XCTFail("\(link.state)") }
        link.open()
        link.open()
        guard case .connecting = link.state else { return XCTFail("\(link.state)") }

        let first = try await transport.written(0)
        XCTAssertEqual(first, HerdrCoreWire.hello
            + CoreTest.frame(0, #"{"id":1,"jsonrpc":"2.0","method":"events.subscribe","params":{}}"#)
            + CoreTest.frame(0, #"{"id":2,"jsonrpc":"2.0","method":"doc.get","params":{"name":"herdr-app"}}"#))

        await transport.serve(try CoreTest.hello() + Self.subscribed(terminals: ["t1"]))
        let connected = try await Self.connected(link)
        XCTAssertEqual(connected.generation, 1)
        XCTAssertEqual(connected.hello.version, "0.1.22")
        try await Self.wait(link, "the snapshot") { $0.live?.terminals.all.map(\.address) == ["t1"] }
        try await Self.serveDocument(transport, version: 3)
        try await Self.wait(link, "the layout") { $0.live?.document?.version == 3 }
        let opened = await opener.opened
        XCTAssertEqual(opened, 1)
        link.close()
    }

    func testAFailedOpeningStaysFailedUntilRetried() async throws {
        let opener = FakeOpener()
        await opener.fail(HerdrBridgeError.channel("refused"))
        let transport = await opener.bridge()
        let link = Self.link(opener)
        link.open()
        let reason = try await Self.failure(link)
        XCTAssertEqual(reason as? HerdrBridgeError, .channel("refused"))
        link.open()
        try await Task.sleep(for: .milliseconds(100))
        let afterFailure = await opener.opened
        XCTAssertEqual(afterFailure, 1, "nothing opens again by itself")

        link.retry()
        await transport.serve(try CoreTest.hello() + Self.subscribed(terminals: []))
        let connected = try await Self.connected(link)
        XCTAssertEqual(connected.generation, 2)
        link.retry()
        try await Task.sleep(for: .milliseconds(50))
        let opened = await opener.opened
        XCTAssertEqual(opened, 2, "a retry while connected does nothing")
        link.close()
    }

    /// `connect` prints why it failed as JSON on its error output; the link says it in core's words, as the desktop does.
    func testConnectsOwnFailureIsShownInCoresWords() async throws {
        let printed = #"{"error":{"hint":"use letters, digits, - _ .","kind":"usage","message":"HC_SESSION \"a/b\" can't be a folder name"}}"#
        let reason = try await failure(endingWith: .program(.failed(printed)))
        XCTAssertEqual(reason as? HerdrCoreProgramFailure, .connect(
            kind: "usage", message: #"HC_SESSION "a/b" can't be a folder name"#, hint: "use letters, digits, - _ ."
        ))
        XCTAssertEqual(reason.localizedDescription, "HC_SESSION \"a/b\" can't be a folder name\n\nuse letters, digits, - _ .")

        let missing = try await failure(endingWith: .program(.notFound))
        XCTAssertEqual(missing as? HerdrCoreProgramFailure, .notFound)
        XCTAssertEqual(missing.localizedDescription, "Remux couldn't find herdr-core on this server.")

        let other = try await failure(endingWith: .program(.failed("Segmentation fault")))
        XCTAssertEqual(other.localizedDescription, "herdr-core failed: Segmentation fault")
    }

    /// A bridge whose program has ended fails writes with the program's failure, so a connection that hears of the
    /// end from a write first still says it in core's words.
    func testConnectsOwnFailureHeardFromAWriteIsShownInCoresWords() async throws {
        let printed = #"{"error":{"hint":"stop it first","kind":"unavailable","message":"the core is stopping"}}"#
        let ended = HerdrBridgeError.program(.failed(printed))
        let opener = FakeOpener()
        let transport = await opener.bridge()
        await transport.failWrites(with: ended)
        let link = Self.link(opener)
        link.open()
        let reason = try await Self.failure(link)
        await transport.finishServing(throwing: ended)
        XCTAssertEqual(reason as? HerdrCoreProgramFailure, .connect(
            kind: "unavailable", message: "the core is stopping", hint: "stop it first"
        ))
        XCTAssertEqual(reason.localizedDescription, "the core is stopping\n\nstop it first")
    }

    /// A connection that ends leaves the link failed with why; the terminals stay until the next connection's snapshot,
    /// which a retry brings with a new generation.
    func testAConnectionThatEndsLeavesTheLinkFailedAndARetryConnectsAgain() async throws {
        let opener = FakeOpener()
        let first = await opener.bridge()
        let second = await opener.bridge()
        let link = Self.link(opener)
        link.open()
        await first.serve(try CoreTest.hello() + Self.subscribed(terminals: ["t1"]))
        try await Self.wait(link, "the snapshot") { $0.live?.terminals.all.map(\.address) == ["t1"] }

        await first.finishServing()
        let reason = try await Self.failure(link)
        XCTAssertEqual(reason as? HerdrCoreConnectionError, .closed)
        XCTAssertEqual(link.live?.terminals.all.map(\.address), ["t1"])

        link.retry()
        await second.serve(try CoreTest.hello())
        let connected = try await Self.connected(link)
        XCTAssertEqual(connected.generation, 2)
        XCTAssertEqual(link.live?.terminals.all.map(\.address), ["t1"], "the same core: kept until its snapshot")
        await second.serve(Self.subscribed(terminals: ["t2"]))
        try await Self.wait(link, "the new snapshot") { $0.live?.terminals.all.map(\.address) == ["t2"] }
        link.close()
    }

    func testAConnectionToAnotherCoreDropsTheTerminalsHeld() async throws {
        let opener = FakeOpener()
        let first = await opener.bridge()
        let second = await opener.bridge()
        let link = Self.link(opener)
        link.open()
        await first.serve(try CoreTest.hello() + Self.subscribed(terminals: ["t1"]))
        try await Self.wait(link, "the snapshot") { $0.live != nil }
        await first.finishServing()
        _ = try await Self.failure(link)

        link.retry()
        await second.serve(try CoreTest.hello { $0["core"] = ["id": "another", "name": "elsewhere"] })
        let connected = try await Self.connected(link)
        XCTAssertEqual(connected.hello.core.id, "another")
        XCTAssertNil(link.live)
        link.close()
    }

    /// Core refusing the subscription fails the link, which closes the connection first, so a retry can't overlap it.
    func testARefusedSubscriptionClosesTheConnectionBeforeTheLinkFails() async throws {
        let opener = FakeOpener()
        let transport = await opener.bridge()
        let link = Self.link(opener)
        link.open()
        await transport.serve(try CoreTest.hello() + CoreTest.frame(0, #"{"error":{"code":-32000,"data":{"hint":"","kind":"internal"},"message":"no"},"id":1,"jsonrpc":"2.0"}"#))
        let reason = try await Self.failure(link)
        XCTAssertEqual(reason as? HerdrCoreCallError, HerdrCoreCallError(code: -32000, kind: "internal", message: "no", hint: ""))
        let closes = await transport.closes
        XCTAssertEqual(closes, [.finished])
    }

    /// An attempt the link left, here by closing while its bridge was still opening, waits for nothing and changes
    /// nothing: the next attempt opens only after it has closed what it opened.
    func testALateResultFromAnAttemptLeftChangesNothing() async throws {
        let opener = FakeOpener()
        let late = await opener.bridge()
        let current = await opener.bridge()
        await opener.hold()
        let link = Self.link(opener)
        link.open()
        try await opener.waitForOpenings(1)
        link.close()
        guard case .idle = link.state else { return XCTFail("\(link.state)") }
        link.open()
        try await Task.sleep(for: .milliseconds(50))
        let whileHeld = await opener.opened
        XCTAssertEqual(whileHeld, 1, "one attempt at a time")

        await opener.release()
        try await opener.waitForOpenings(2)
        let lateCloses = await late.closes
        XCTAssertEqual(lateCloses, [.finished])
        let lateWrites = await late.writtenCount
        XCTAssertEqual(lateWrites, 0)
        await current.serve(try CoreTest.hello())
        let connected = try await Self.connected(link)
        XCTAssertEqual(connected.generation, 2)
        link.close()
    }

    /// Closing while the hello waits ends that attempt at once, so opening again doesn't wait out the hello.
    func testClosingWhileTheHelloWaitsLetsTheNextAttemptOpenAtOnce() async throws {
        let opener = FakeOpener()
        let first = await opener.bridge()
        let second = await opener.bridge()
        let link = Self.link(opener)
        link.open()
        _ = try await first.written(0)
        link.close()
        guard case .idle = link.state else { return XCTFail("\(link.state)") }
        link.open()
        try await opener.waitForOpenings(2)
        let closes = await first.closes
        XCTAssertEqual(closes.count, 1, "the first bridge closed before the second opened")
        await second.serve(try CoreTest.hello())
        let connected = try await Self.connected(link)
        XCTAssertEqual(connected.generation, 2)
        link.close()
    }

    func testAnAttemptClosedBeforeItStartsRunsNothingOnTheServer() async throws {
        let opener = FakeOpener()
        let bridge = await opener.bridge()
        let link = Self.link(opener)
        link.open()
        link.close()
        link.open()
        await bridge.serve(try CoreTest.hello())
        let connected = try await Self.connected(link)
        XCTAssertEqual(connected.generation, 2)
        let opened = await opener.opened
        XCTAssertEqual(opened, 1, "the attempt that was closed never ran connect")
        link.close()
    }

    func testClosingWhileConnectedClosesTheConnection() async throws {
        let opener = FakeOpener()
        let first = await opener.bridge()
        let second = await opener.bridge()
        let link = Self.link(opener)
        link.open()
        await first.serve(try CoreTest.hello() + Self.subscribed(terminals: ["t1"]))
        _ = try await Self.connected(link)
        link.close()
        guard case .idle = link.state else { return XCTFail("\(link.state)") }
        link.open()
        try await opener.waitForOpenings(2)
        let closes = await first.closes
        XCTAssertEqual(closes, [.finished])
        await second.serve(try CoreTest.hello())
        let connected = try await Self.connected(link)
        XCTAssertEqual(connected.generation, 2)
        link.close()
    }

    // MARK: - Helpers

    fileprivate static func link(_ opener: FakeOpener) -> HerdrCoreLink {
        HerdrCoreLink { try await opener.open() }
    }

    /// The reason a link fails with when its only bridge ends with `error`.
    private func failure(endingWith error: HerdrBridgeError) async throws -> any Error {
        let opener = FakeOpener()
        let transport = await opener.bridge()
        let link = Self.link(opener)
        link.open()
        _ = try await transport.written(0)
        await transport.finishServing(throwing: error)
        return try await Self.failure(link)
    }

    fileprivate static func subscribed(terminals: [String]) -> [UInt8] {
        let records = terminals.map { HerdrCoreTerminalsTests.record($0) }.joined(separator: ",")
        return CoreTest.reply(1, #"{"channel":3,"seq":5,"terminals":[\#(records)]}"#)
    }

    fileprivate struct Call: Decodable {
        let id: UInt64
        let method: String
    }

    /// Answers every read of the document asked so far with `layout` at `version`.
    fileprivate static func serveDocument(_ transport: FakeBridgeTransport, version: UInt64) async throws {
        var reads: [Call] = []
        for _ in 0..<200 where reads.isEmpty {
            reads = try await CoreTest.writtenFrames(transport).filter { $0.channel == 0 && $0.kind == .data }
                .map { try JSONDecoder().decode(Call.self, from: Data($0.payload)) }
                .filter { $0.method == "doc.get" }
            if reads.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        }
        for read in reads {
            await transport.serve(CoreTest.reply(read.id, #"{"value":\#(layout),"version":\#(version)}"#))
        }
    }

    fileprivate struct NotYet: Error {}

    /// Waits up to two seconds for `done`.
    fileprivate static func wait(_ link: HerdrCoreLink, _ what: String, _ done: (HerdrCoreLink) -> Bool) async throws {
        for _ in 0..<200 {
            if done(link) { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("no \(what): \(link.state)")
        throw NotYet()
    }

    fileprivate static func connected(_ link: HerdrCoreLink) async throws -> HerdrCoreLink.Connected {
        var found: HerdrCoreLink.Connected?
        try await wait(link, "connection") {
            if case .connected(let connected) = $0.state { found = connected }
            return found != nil
        }
        return try XCTUnwrap(found)
    }

    fileprivate static func failure(_ link: HerdrCoreLink) async throws -> any Error {
        var found: (any Error)?
        try await wait(link, "failure") {
            if case .failed(let reason) = $0.state { found = reason }
            return found != nil
        }
        return try XCTUnwrap(found)
    }
}

/// Hands each opening the next bridge or failure it was given, counting the openings. While held, an opening waits
/// until released.
private actor FakeOpener {
    private enum Outcome {
        case bridge(FakeBridgeTransport)
        case failure(any Error)
    }

    private var outcomes: [Outcome] = []
    private var holding = false
    private var held: [CheckedContinuation<Void, Never>] = []
    private(set) var opened = 0

    /// The next opening's bridge.
    func bridge() -> FakeBridgeTransport {
        let transport = FakeBridgeTransport()
        outcomes.append(.bridge(transport))
        return transport
    }

    /// The next opening fails with `error`.
    func fail(_ error: any Error) {
        outcomes.append(.failure(error))
    }

    func hold() {
        holding = true
    }

    func release() {
        holding = false
        held.forEach { $0.resume() }
        held.removeAll()
    }

    func open() async throws -> any HerdrBridgeTransport {
        opened += 1
        if holding { await withCheckedContinuation { held.append($0) } }
        switch outcomes.removeFirst() {
        case .bridge(let transport): return transport
        case .failure(let error): throw error
        }
    }

    struct TooFew: Error {}

    func waitForOpenings(_ count: Int) async throws {
        for _ in 0..<200 where opened < count {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard opened >= count else { throw TooFew() }
    }
}

/// One link per server shared by its uses: who opens it, who closes it, what a refresh waits for, and the app
/// leaving the front.
@MainActor
final class HerdrCoreLinksTests: XCTestCase {
    private let server = UUID()

    /// Two screens showing one computer run `connect` once and subscribe once; the link closes when the last one
    /// leaves.
    func testUsesShareOneLinkWhichTheLastOneCloses() async throws {
        let opener = FakeOpener()
        let transport = await opener.bridge()
        let links = Self.links(opener)
        let first = Task { await links.hold(server) }
        let second = Task { await links.hold(server) }
        await transport.serve(try CoreTest.hello() + HerdrCoreLinkTests.subscribed(terminals: ["t1"]))
        try await Self.waitUntil { (try? await Self.subscriptions(transport)) == 1 }
        try await Task.sleep(for: .milliseconds(50))
        let subscriptions = try await Self.subscriptions(transport)
        XCTAssertEqual(subscriptions, 1)

        first.cancel()
        await first.value
        let stillOpen = await transport.closes
        XCTAssertEqual(stillOpen, [], "one use is left")
        second.cancel()
        await second.value
        try await Self.waitUntil { await transport.closes == [.finished] }
        let opened = await opener.opened
        XCTAssertEqual(opened, 1)
    }

    /// A refresh uses the link until it has listed, the layout's first read answered, and then lets go, so it
    /// keeps nothing open by itself; what it listed stays with whoever hears the link.
    func testAListUsesTheLinkUntilItListsAndLetsGo() async throws {
        let opener = FakeOpener()
        let transport = await opener.bridge()
        let heard = Heard()
        let links = HerdrCoreLinks(open: { _ in try await opener.open() }) { _, link in
            if let listed = link.listed { heard.listings.append(HerdrCoreListing(core: listed.core, live: listed.live)) }
        }
        let listing = Task { await links.list(server) }
        await transport.serve(try CoreTest.hello() + HerdrCoreLinkTests.subscribed(terminals: ["t1"]))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(heard.listings.isEmpty, "not listed before the layout's read answers")
        try await HerdrCoreLinkTests.serveDocument(transport, version: 3)
        await listing.value
        XCTAssertEqual(heard.listings.last?.spaces.map(\.name), ["work"])
        try await Self.waitUntil { await transport.closes == [.finished] }
    }

    /// A failed link stays failed while a screen uses it, and isn't opened again by itself; a refresh retries it.
    func testAFailedLinkWaitsForARefreshToRetryIt() async throws {
        let opener = FakeOpener()
        await opener.fail(HerdrBridgeError.channel("refused"))
        let transport = await opener.bridge()
        let links = Self.links(opener)
        let screen = Task { await links.hold(server) }
        try await opener.waitForOpenings(1)
        try await Task.sleep(for: .milliseconds(100))
        var opened = await opener.opened
        XCTAssertEqual(opened, 1, "the screen doesn't retry")

        let refresh = Task { await links.list(server) }
        try await opener.waitForOpenings(2)
        await transport.serve(try CoreTest.hello() + HerdrCoreLinkTests.subscribed(terminals: []))
        try await HerdrCoreLinkTests.serveDocument(transport, version: 1)
        await refresh.value
        let anotherRefresh = Task { await links.list(server) }
        await anotherRefresh.value
        opened = await opener.opened
        XCTAssertEqual(opened, 2, "a refresh of a listed link opens nothing")
        screen.cancel()
        await screen.value
    }

    /// Behind, every link closes and its uses wait; in front again, the links in use open.
    func testLeavingTheFrontClosesTheLinksAndComingBackReopensThoseInUse() async throws {
        let opener = FakeOpener()
        let first = await opener.bridge()
        let second = await opener.bridge()
        let links = Self.links(opener)
        let screen = Task { await links.hold(server) }
        await first.serve(try CoreTest.hello() + HerdrCoreLinkTests.subscribed(terminals: []))
        try await opener.waitForOpenings(1)
        links.setActive(false)
        try await Self.waitUntil { await first.isClosed }
        let refresh = Task { await links.list(server) }
        await refresh.value
        var opened = await opener.opened
        XCTAssertEqual(opened, 1, "nothing opens behind")
        links.setActive(true)
        try await opener.waitForOpenings(2)
        screen.cancel()
        await screen.value
        try await Self.waitUntil { await second.isClosed }
        opened = await opener.opened
        XCTAssertEqual(opened, 2)
    }

    /// While a server's settings are being saved its link is closed even with its page on screen: opening then
    /// would sign in to the old address with the new credential. The refresh after the save opens it.
    func testAResetLinkStaysClosedUntilARefreshOpensIt() async throws {
        let opener = FakeOpener()
        let first = await opener.bridge()
        let second = await opener.bridge()
        let links = Self.links(opener)
        let screen = Task { await links.hold(server) }
        await first.serve(try CoreTest.hello() + HerdrCoreLinkTests.subscribed(terminals: []))
        try await opener.waitForOpenings(1)
        links.reset(server)
        try await Self.waitUntil { await first.isClosed }
        try await Task.sleep(for: .milliseconds(50))
        var opened = await opener.opened
        XCTAssertEqual(opened, 1, "nothing opens during the save")
        let refresh = Task { await links.list(server) }
        await second.serve(try CoreTest.hello() + HerdrCoreLinkTests.subscribed(terminals: []))
        try await HerdrCoreLinkTests.serveDocument(second, version: 3)
        await refresh.value
        opened = await opener.opened
        XCTAssertEqual(opened, 2)
        let closed = await second.isClosed
        XCTAssertFalse(closed, "the page still uses it")
        screen.cancel()
        await screen.value
        try await Self.waitUntil { await second.isClosed }
    }

    /// A refresh cancelled while it waits lets go at once.
    func testACancelledListLetsGo() async throws {
        let opener = FakeOpener()
        let transport = await opener.bridge()
        let links = Self.links(opener)
        let refresh = Task { await links.list(server) }
        try await opener.waitForOpenings(1)
        refresh.cancel()
        await refresh.value
        // Given up while it opened: whether the path works is unknown.
        try await Self.waitUntil { await transport.closes == [.givenUpWhileOpening] }
    }

    // MARK: - Helpers

    private static func links(_ opener: FakeOpener) -> HerdrCoreLinks {
        HerdrCoreLinks(open: { _ in try await opener.open() }) { _, _ in }
    }

    private static func subscriptions(_ transport: FakeBridgeTransport) async throws -> Int {
        try await CoreTest.writtenFrames(transport).filter { method($0) == "events.subscribe" }.count
    }

    private static func method(_ frame: HerdrCoreFrame) -> String? {
        guard frame.channel == 0, frame.kind == .data else { return nil }
        return try? JSONDecoder().decode(HerdrCoreLinkTests.Call.self, from: Data(frame.payload)).method
    }

    private struct Late: Error {}

    @MainActor
    private final class Heard {
        var listings: [HerdrCoreListing] = []
    }

    private static func waitUntil(_ done: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await done() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("not in time")
        throw Late()
    }
}
