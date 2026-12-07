@preconcurrency import Citadel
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

    func testOpeningRunsConnectOnceWithTheSubscriptionAReadAndTheHomeFolderInTheHellosWrite() async throws {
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
            + CoreTest.frame(0, #"{"id":2,"jsonrpc":"2.0","method":"doc.get","params":{"name":"herdr-app"}}"#)
            + CoreTest.frame(0, #"{"id":3,"jsonrpc":"2.0","method":"machine.exec","params":{"argv":["/bin/sh","-c","printf %s \"$HOME\""]}}"#))

        await transport.serve(try CoreTest.hello() + Self.subscribed(terminals: ["t1"]))
        let connected = try await Self.connected(link)
        XCTAssertEqual(connected.generation, 1)
        XCTAssertEqual(connected.hello.version, "0.1.22")
        try await Self.wait(link, "the snapshot") { $0.live?.terminals.all.map(\.address) == ["t1"] }
        try await Self.serveDocument(transport, version: 3)
        try await Self.wait(link, "the layout") { $0.live?.document?.version == 3 }
        XCTAssertNil(link.home)
        await transport.serve(Self.ranHome(3, "/Users/can"))
        try await Self.wait(link, "the home folder") { $0.home == "/Users/can" }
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

    // MARK: - Making a space, a tab or a pane

    /// A started terminal, which core may answer before listing it, goes in the layout the link lists, where it was
    /// meant; while the layout listed can't be read, nothing is written, and its labels place it.
    func testAStartedTerminalIsPlacedInTheLayoutListed() async throws {
        let place = HerdrCoreLayoutDocument.Edit.Place.tab(id: "n", name: "docs", space: "s", after: nil)
        let (link, transport) = try await Self.listedLink()
        async let placed = link.place("t9", in: place).value
        let write = try await Self.request(transport, "doc.set")
        let pane = try XCTUnwrap(write.params["value"]?["spaces"]?[0]?["tabs"]?[0]?["root"]?["children"]?[0]?.nodeID)
        XCTAssertNotNil(pane.wholeMatch(of: /p[0-9a-f]{32}/), pane)
        XCTAssertEqual(write.params["value"], try HerdrCoreJSON(parsing: Array(#"{"spaces":[{"id":"s","name":"work","tabs":[{"id":"n","name":"docs","root":{"id":"n","type":"row","children":[{"id":"\#(pane)","type":"block","content":{"terminal":"t9"}}]}}]}]}"#.utf8)))
        XCTAssertEqual(write.params["version"], .number("3"))
        await transport.serve(CoreTest.reply(write.id, #"{"version":4}"#))
        let outcome = await placed
        XCTAssertEqual(outcome, .written)
        link.close()

        let opener = FakeOpener()
        let unreadable = await opener.bridge()
        let other = Self.link(opener)
        other.open()
        _ = try await unreadable.written(0)
        await unreadable.serve(try CoreTest.hello() + Self.subscribed(terminals: ["t1"]) + CoreTest.reply(2, #"{"value":{"spaces":5},"version":3}"#))
        try await Self.wait(other, "the listing") { $0.listed?.live.documentFailure != nil }
        let none = await other.place("t1", in: place).value
        XCTAssertNil(none)
        let writes = try await Self.requests(unreadable, "doc.set")
        XCTAssertEqual(writes.count, 0)
        other.close()
    }

    /// A space starts its terminal as the desktop's `space.new` does, in the folder given, labelled with a new space
    /// and tab, at the grid given, sent before `newSpace` returns; it is made once core answers with the terminal and
    /// lists it running, and meanwhile the layout gets the space after the others, named as given, made for that folder.
    /// Its name is held as being written until core answers that write.
    func testANewSpaceStartsInItsFolderAndIsPlacedAfterTheOthers() async throws {
        let (link, transport) = try await Self.listedLink()
        let making = link.newSpace(named: "notes", in: "/w/a", grid: (80, 24))
        let run = try await Self.request(transport, "terminal.run")
        guard case .string(let space)? = run.params["labels"]?["herdr.space"], case .string(let tab)? = run.params["labels"]?["herdr.tab"]
        else { return XCTFail("\(run.params)") }
        XCTAssertNotNil(space.wholeMatch(of: /sp[0-9a-f]{32}/), space)
        XCTAssertNotNil(tab.wholeMatch(of: /tb[0-9a-f]{32}/), tab)
        XCTAssertEqual(run.params["cwd"], .string("/w/a"))
        XCTAssertEqual(run.params["size"], try HerdrCoreJSON(parsing: Array(#"{"cols":80,"rows":24}"#.utf8)))
        XCTAssertNil(run.params["display"])
        XCTAssertEqual(run.params["keep"], .bool(true))

        await transport.serve(CoreTest.reply(run.id, #"{"address":"t5"}"#) + CoreTest.frame(3, Self.created("t5", space: space, tab: tab)))
        let outcome = await making.value
        let core = try await Self.connected(link).hello.core.id
        XCTAssertEqual(outcome, .made(HerdrCoreSessionID(core: core, place: .space(space)), terminal: "t5", folder: "/w/a"))
        XCTAssertEqual(link.namesBeingWritten, [space: "notes"])
        let write = try await Self.request(transport, "doc.set")
        let pane = try XCTUnwrap(write.params["value"]?["spaces"]?[1]?["tabs"]?[0]?["root"]?["children"]?[0]?.nodeID)
        XCTAssertEqual(write.params["value"], try HerdrCoreJSON(parsing: Array(#"{"spaces":[{"id":"s","name":"work","tabs":[]},{"id":"\#(space)","name":"notes","folder":"/w/a","tabs":[{"id":"\#(tab)","name":"","root":{"id":"\#(tab)","type":"row","children":[{"id":"\#(pane)","type":"block","content":{"terminal":"t5"}}]}}]}]}"#.utf8)))
        await transport.serve(CoreTest.reply(write.id, #"{"version":4}"#))
        try await Self.wait(link, "the write answered") { $0.namesBeingWritten.isEmpty }
        XCTAssertEqual(link.listed?.live.document?.spaces.last?.name, "notes")
        let runs = try await Self.requests(transport, "terminal.run")
        XCTAssertEqual(runs.count, 1)
        link.close()
    }

    /// With no folder, a space starts in the home folder core said with the hello, else asks it then; where core
    /// doesn't say it, nothing starts and the space says why.
    func testANewSpaceWithNoFolderStartsInTheHomeFolder() async throws {
        let (link, transport) = try await Self.listedLink()
        await transport.serve(Self.ranHome(3, "/Users/can"))
        try await Self.wait(link, "the home folder") { $0.home == "/Users/can" }
        let made = link.newSpace(named: "", in: nil)
        let run = try await Self.request(transport, "terminal.run")
        XCTAssertEqual(run.params["cwd"], .string("/Users/can"))
        XCTAssertNil(run.params["size"])
        await transport.serve(CoreTest.frame(0, #"{"error":{"code":-32000,"data":{"hint":"","kind":"spawn_failed"},"message":"no shell"},"id":\#(run.id),"jsonrpc":"2.0"}"#))
        let refused = await made.value
        XCTAssertEqual(refused, .failed("Herdr core didn't start the terminal: no shell"))
        link.close()

        let (unknown, second) = try await Self.listedLink()
        await second.serve(Self.ranHome(3, "", code: 1))
        let asked = unknown.newSpace(named: "", in: nil)
        let ask = try await Self.request(second, "machine.exec", index: 1)
        await second.serve(Self.ranHome(ask.id, "/home/can"))
        let started = try await Self.request(second, "terminal.run")
        XCTAssertEqual(started.params["cwd"], .string("/home/can"))
        guard case .string(let space)? = started.params["labels"]?["herdr.space"],
              case .string(let tab)? = started.params["labels"]?["herdr.tab"] else { return XCTFail("\(started.params)") }
        await second.serve(CoreTest.reply(started.id, #"{"address":"t5"}"#) + CoreTest.frame(3, Self.created("t5", space: space, tab: tab)))
        guard case .made = await asked.value else { return XCTFail("no space") }
        let write = try await Self.request(second, "doc.set")
        XCTAssertEqual(write.params["value"]?["spaces"]?[1]?["folder"], .string("/home/can"))
        XCTAssertEqual(unknown.home, "/home/can")
        unknown.close()

        let (homeless, third) = try await Self.listedLink()
        let failed = homeless.newSpace(named: "", in: nil)
        let again = try await Self.request(third, "machine.exec", index: 1)
        await third.serve(Self.ranHome(again.id, "", code: 127))
        let outcome = await failed.value
        XCTAssertEqual(outcome, .failed("No session was made: Herdr core didn't say where its home folder is."))
        let runs = try await Self.requests(third, "terminal.run")
        XCTAssertEqual(runs.count, 0)
        homeless.close()
    }

    /// A start core refuses for good in the folder followed, as it refuses one that is gone, goes once more in the home
    /// folder, as the desktop's does (app `window.rs` `run_following_folder`), with the same labels, and the space is
    /// made for the home folder. One core may still start (a holder that didn't answer), which is unanswered, or one
    /// refused in the home folder itself, isn't asked again.
    func testANewSpaceWhoseFolderIsRefusedStartsInTheHomeFolder() async throws {
        func refusal(_ id: UInt64, _ message: String) -> [UInt8] {
            CoreTest.frame(0, #"{"error":{"code":-32000,"data":{"hint":"check the program name and cwd","kind":"spawn_failed"},"message":"\#(message)"},"id":\#(id),"jsonrpc":"2.0"}"#)
        }
        func homeLink() async throws -> (HerdrCoreLink, FakeBridgeTransport) {
            let (link, transport) = try await Self.listedLink()
            await transport.serve(Self.ranHome(3, "/Users/can"))
            try await Self.wait(link, "the home folder") { $0.home == "/Users/can" }
            return (link, transport)
        }

        let (link, transport) = try await homeLink()
        let made = link.newSpace(named: "", in: "/w/gone")
        let first = try await Self.request(transport, "terminal.run")
        XCTAssertEqual(first.params["cwd"], .string("/w/gone"))
        await transport.serve(refusal(first.id, "No such file or directory (os error 2)"))
        let second = try await Self.request(transport, "terminal.run", index: 1)
        XCTAssertEqual(second.params["cwd"], .string("/Users/can"))
        XCTAssertEqual(second.params["labels"], first.params["labels"])
        guard case .string(let space)? = second.params["labels"]?["herdr.space"],
              case .string(let tab)? = second.params["labels"]?["herdr.tab"] else { return XCTFail("\(second.params)") }
        await transport.serve(CoreTest.reply(second.id, #"{"address":"t5"}"#) + CoreTest.frame(3, Self.created("t5", space: space, tab: tab)))
        guard case .made(_, _, folder: "/Users/can") = await made.value else { return XCTFail("no space made in the home folder") }
        let write = try await Self.request(transport, "doc.set")
        XCTAssertEqual(write.params["value"]?["spaces"]?[1]?["folder"], .string("/Users/can"))
        link.close()

        for (folder, message) in [("/w/slow", "the holder did not answer"), ("/Users/can", "no shell")] {
            let (link, transport) = try await homeLink()
            let made = link.newSpace(named: "", in: folder)
            let run = try await Self.request(transport, "terminal.run")
            await transport.serve(refusal(run.id, message))
            let outcome = await made.value
            if folder == "/w/slow" {
                // Core keeps that terminal pending, so whether the space came is its listing's to say.
                guard case .unanswered(let session) = outcome, case .string(let space)? = run.params["labels"]?["herdr.space"]
                else { return XCTFail("\(outcome)") }
                XCTAssertEqual(session.place, .space(space))
            } else {
                XCTAssertEqual(outcome, .failed("Herdr core didn't start the terminal: \(message)"))
            }
            let runs = try await Self.requests(transport, "terminal.run")
            XCTAssertEqual(runs.count, 1, folder)
            link.close()
        }
    }

    /// While the link isn't connected and listed, a space asks nothing and says why.
    func testANewSpaceWhileNotConnectedAsksNothing() async throws {
        let opener = FakeOpener()
        let transport = await opener.bridge()
        let link = Self.link(opener)
        let idle = await link.newSpace(named: "", in: "/w").value
        XCTAssertEqual(idle, .failed("No session was made: not connected to Herdr core."))
        link.open()
        _ = try await transport.written(0)
        let connecting = await link.newSpace(named: "", in: "/w").value
        XCTAssertEqual(connecting, .failed("No session was made: not connected to Herdr core."))
        let runs = try await Self.requests(transport, "terminal.run")
        XCTAssertEqual(runs.count, 0)
        link.close()
    }

    /// A space whose terminal core lists ended as it answers the start: nothing goes in the layout, and no space is
    /// made, for the reason the desktop gives.
    func testANewSpaceWhoseTerminalFailsToStartSaysWhyAndIsNotPlaced() async throws {
        let (link, transport) = try await Self.listedLink()
        let made = link.newSpace(named: "", in: "/w/a")
        let run = try await Self.request(transport, "terminal.run")
        guard case .string(let space)? = run.params["labels"]?["herdr.space"], case .string(let tab)? = run.params["labels"]?["herdr.tab"]
        else { return XCTFail("\(run.params)") }
        let finished = CoreTest.event(7, type: "finished", terminal: "t5", data: #"{"exit_code":3,"finished_ms":1500,"reason":"exited","signal":null}"#)
        await transport.serve(CoreTest.frame(3, Self.created("t5", space: space, tab: tab)) + CoreTest.frame(3, finished))
        try await Self.wait(link, "the terminal ended") { $0.listed?.live.terminals["t5"]?.isLive == false }
        await transport.serve(CoreTest.reply(run.id, #"{"address":"t5"}"#))

        let read = try await Self.request(transport, "terminal.read")
        XCTAssertEqual(read.params["terminal"], .string("t5"))
        await transport.serve(CoreTest.reply(read.id, #"{"complete":true,"how":"screen","text":"no shell here\n\n"}"#))
        let outcome = await made.value
        XCTAssertEqual(outcome, .failed("Terminal failed to start (exit code 3): no shell here"))
        let writes = try await Self.requests(transport, "doc.set").count
        XCTAssertEqual(writes, 0)
        let starts = try await Self.requests(transport, "terminal.run").count
        XCTAssertEqual(starts, 1)
        link.close()
    }

    /// A space whose terminal ends while the layout takes it: once core holds the space, it goes from the layout again,
    /// whole, as the desktop takes out a pane whose terminal ended (`check_closed`).
    func testANewSpaceWhoseTerminalEndsWhileItIsPlacedIsTakenOutAgain() async throws {
        let (link, transport) = try await Self.listedLink()
        let made = link.newSpace(named: "", in: "/w/a")
        let run = try await Self.request(transport, "terminal.run")
        guard case .string(let space)? = run.params["labels"]?["herdr.space"], case .string(let tab)? = run.params["labels"]?["herdr.tab"]
        else { return XCTFail("\(run.params)") }
        await transport.serve(CoreTest.reply(run.id, #"{"address":"t5"}"#) + CoreTest.frame(3, Self.created("t5", space: space, tab: tab)))
        guard case .made = await made.value else { return XCTFail("no space") }
        let placement = try await Self.request(transport, "doc.set")
        let finished = CoreTest.event(7, type: "finished", terminal: "t5", data: #"{"exit_code":3,"finished_ms":1500,"reason":"exited","signal":null}"#)
        await transport.serve(CoreTest.frame(3, finished))
        try await Self.wait(link, "the terminal ended") { $0.listed?.live.terminals["t5"]?.isLive == false }
        await transport.serve(CoreTest.reply(placement.id, #"{"version":4}"#))

        let tidy = try await Self.request(transport, "doc.set", index: 1)
        XCTAssertEqual(tidy.params["version"], .number("4"))
        XCTAssertEqual(tidy.params["value"], try HerdrCoreJSON(parsing: Array(#"{"spaces":[{"id":"s","name":"work","tabs":[]}]}"#.utf8)))
        await transport.serve(CoreTest.reply(tidy.id, #"{"version":5}"#))
        try await Self.wait(link, "the space gone again") { $0.listed?.live.document?.version == 5 }
        let starts = try await Self.requests(transport, "terminal.run").count
        XCTAssertEqual(starts, 1)
        link.close()
    }

    /// The connection ends after core answered the start, before core listed the terminal: the space is made, for the
    /// next connection's listing to say, and nothing goes again, nor in the layout of a connection that ended.
    func testANewSpaceWhoseConnectionEndsBeforeItIsListedIsMade() async throws {
        let (link, transport) = try await Self.listedLink()
        let core = try await Self.connected(link).hello.core.id
        let made = link.newSpace(named: "", in: "/w/a")
        let run = try await Self.request(transport, "terminal.run")
        guard case .string(let space)? = run.params["labels"]?["herdr.space"] else { return XCTFail("\(run.params)") }
        await transport.serve(CoreTest.reply(run.id, #"{"address":"t5"}"#))
        await transport.finishServing()

        let outcome = await made.value
        XCTAssertEqual(outcome, .made(HerdrCoreSessionID(core: core, place: .space(space)), terminal: "t5", folder: "/w/a"))
        try await Task.sleep(for: .milliseconds(100))
        let writes = try await Self.requests(transport, "doc.set").count
        XCTAssertEqual(writes, 0)
        let starts = try await Self.requests(transport, "terminal.run").count
        XCTAssertEqual(starts, 1)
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

    /// Core's event that `address` started for tab `tab` of space `space`, after the subscription's snapshot.
    static func created(_ address: String, space: String, tab: String) -> String {
        let record = HerdrCoreTerminalsTests.record(address).replacingOccurrences(
            of: #""labels":{}"#,
            with: #""labels":{"herdr.seen":"0","herdr.space":"\#(space)","herdr.tab":"\#(tab)"}"#
        )
        return CoreTest.event(6, type: "created", terminal: address, data: record)
    }

    fileprivate static func subscribed(terminals: [String]) -> [UInt8] {
        let records = terminals.map { HerdrCoreTerminalsTests.record($0) }.joined(separator: ",")
        return CoreTest.reply(1, #"{"channel":3,"seq":5,"terminals":[\#(records)]}"#)
    }

    fileprivate struct Call: Decodable {
        let id: UInt64
        let method: String
    }

    /// Core's answer to `machine.exec` call `id` of a program that printed `home`, as core 0.1.23 answers it.
    static func ranHome(_ id: UInt64, _ home: String, code: Int = 0) -> [UInt8] {
        let stdout = Data(home.utf8).base64EncodedString()
        return CoreTest.reply(id, #"{"code":\#(code),"ms":4,"signal":null,"stderr":"","stdout":"\#(stdout)","timed_out":false,"truncated":false}"#)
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

    /// A link connected to the default core, listing t1 and `layout` at version 3 from both reads a connection makes,
    /// so a write goes at once; core hasn't answered the hello's ask for the home folder, call 3.
    fileprivate static func listedLink() async throws -> (HerdrCoreLink, FakeBridgeTransport) {
        let opener = FakeOpener()
        let transport = await opener.bridge()
        let link = link(opener)
        link.open()
        _ = try await transport.written(0)
        await transport.serve(try CoreTest.hello() + subscribed(terminals: ["t1"]))
        for index in 0..<2 {
            let read = try await request(transport, "doc.get", index: index)
            await transport.serve(CoreTest.reply(read.id, #"{"value":\#(layout),"version":3}"#))
        }
        try await wait(link, "the layout") { $0.editableLayout?.version == 3 }
        return (link, transport)
    }

    struct Request {
        let id: UInt64
        let params: HerdrCoreJSON
    }

    /// The requests of `method` written so far.
    static func requests(_ transport: FakeBridgeTransport, _ method: String) async throws -> [Request] {
        try await CoreTest.writtenFrames(transport).filter { $0.channel == 0 && $0.kind == .data }.compactMap { frame in
            let request = try HerdrCoreJSON(parsing: frame.payload)
            guard request["method"] == .string(method), case .number(let id)? = request["id"], let id = UInt64(id) else { return nil }
            return Request(id: id, params: request["params"] ?? .null)
        }
    }

    /// The `index`th request of `method`, once written.
    static func request(_ transport: FakeBridgeTransport, _ method: String, index: Int = 0) async throws -> Request {
        for _ in 0..<200 {
            let found = try await requests(transport, method)
            if found.count > index { return found[index] }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("no \(method) #\(index)")
        throw NotYet()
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

private extension HerdrCoreJSON {
    subscript(index: Int) -> HerdrCoreJSON? {
        guard case .array(let items) = self, items.indices.contains(index) else { return nil }
        return items[index]
    }
}

/// Hands each opening the next bridge or failure it was given, counting the openings. While held, an opening waits
/// until released.
actor FakeOpener {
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
            if let listed = link.listed { heard.listings.append(HerdrCoreListing(core: listed.core, live: listed.live, home: link.home)) }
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

    /// A link that never connected stays failed while a screen uses it, so a first open says why; a refresh retries it.
    func testALinkThatNeverConnectedWaitsForARefreshToRetryIt() async throws {
        let opener = FakeOpener()
        await opener.fail(HerdrBridgeError.channel("refused"))
        let transport = await opener.bridge()
        let clock = ManualClock()
        let links = Self.links(opener, clock: clock)
        let screen = Task { await links.hold(server) }
        try await opener.waitForOpenings(1)
        try await Self.waitUntil { Self.isFailed(links.link(server)) }
        clock.advance(by: .seconds(600))
        try await Task.sleep(for: .milliseconds(100))
        var opened = await opener.opened
        XCTAssertEqual(opened, 1, "a link that never connected opened again by itself")
        XCTAssertFalse(links.isReconnecting(server))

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

    // MARK: - The app away

    /// Behind, a link keeps its connection and ends its subscription, so core sends it nothing; what it listed stays,
    /// and it lists nothing more until it resumes. In front again it subscribes and reads the layout again on that
    /// connection, and lists from the new snapshot.
    func testLeavingPausesTheLinkAndComingBackSubscribesAgainOnTheSameConnection() async throws {
        let opener = FakeOpener()
        let transport = await opener.bridge()
        let links = Self.links(opener)
        let screen = Task { await links.hold(server) }
        await transport.serve(try CoreTest.hello() + HerdrCoreLinkTests.subscribed(terminals: ["t1"]))
        try await HerdrCoreLinkTests.serveDocument(transport, version: 3)
        try await Self.waitUntil { links.link(server)?.listed != nil }

        links.setActive(false)
        try await CoreTest.waitForWritten(transport) { $0.contains(.close(3)) }
        XCTAssertNil(links.link(server)?.listed)
        XCTAssertEqual(links.link(server)?.live?.terminals.all.map(\.address), ["t1"], "what it listed went")
        XCTAssertEqual(Self.generation(links.link(server)), 1)
        XCTAssertFalse(links.isReconnecting(server))
        let refresh = Task { await links.list(server) }
        await refresh.value
        try await Task.sleep(for: .milliseconds(50))
        var subscriptions = try await Self.subscribeIDs(transport)
        XCTAssertEqual(subscriptions.count, 1, "subscribed again behind the app")
        let closed = await transport.isClosed
        XCTAssertFalse(closed, "the connection went")

        links.setActive(true)
        try await Self.waitUntil { (try? await Self.subscribeIDs(transport))?.count == 2 }
        subscriptions = try await Self.subscribeIDs(transport)
        await Self.serveSubscription(transport, subscriptions[1], channel: 5, terminals: ["t2"])
        try await Self.waitUntil { links.link(server)?.listed?.live.terminals.all.map(\.address) == ["t2"] }
        XCTAssertEqual(Self.generation(links.link(server)), 1)
        let opened = await opener.opened
        XCTAssertEqual(opened, 1, "coming back opened a new connection")
        screen.cancel()
        await screen.value
        try await Self.waitUntil { await transport.isClosed }
    }

    /// A close agreed to as the link comes back, its subscription's first listing still to come, can't be asked now:
    /// it is refused as not connected, and nothing is sent, then or once the listing comes.
    func testACloseWhileTheLinkComesBackSendsNothing() async throws {
        let opener = FakeOpener()
        let transport = await opener.bridge()
        let links = Self.links(opener)
        let screen = Task { await links.hold(server) }
        await transport.serve(try CoreTest.hello() + HerdrCoreLinkTests.subscribed(terminals: ["t1"]))
        try await HerdrCoreLinkTests.serveDocument(transport, version: 3)
        try await Self.waitUntil { links.link(server)?.listed != nil }
        let link = try XCTUnwrap(links.link(server))
        let asked = try link.closePlan(.space("s")).get()
        let core = try XCTUnwrap(link.listed?.core)

        links.setActive(false)
        try await CoreTest.waitForWritten(transport) { $0.contains(.close(3)) }
        links.setActive(true)
        try await Self.waitUntil { (try? await Self.subscribeIDs(transport))?.count == 2 }
        XCTAssertNil(link.listed)
        let closing = Task { await link.close(asked, on: core) }
        try await Task.sleep(for: .milliseconds(50))
        let subscriptions = try await Self.subscribeIDs(transport)
        await Self.serveSubscription(transport, subscriptions[1], channel: 5, terminals: ["t1"])
        try await Self.waitUntil { link.listed != nil }
        try await Task.sleep(for: .milliseconds(100))
        let sent = try await CoreTest.writtenFrames(transport).compactMap(Self.method)
        XCTAssertFalse(sent.contains("doc.set"), "the close went once the listing came")
        XCTAssertFalse(sent.contains("terminal.kill"))
        screen.cancel()
        await screen.value
        let outcome = await closing.value
        XCTAssertEqual(outcome, .refused(.disconnected))
    }

    /// A link still opening when the app leaves finishes opening behind it, and isn't opened again on return: the
    /// subscription that went with the hello is left, and closed once core answers it, and the link subscribes on
    /// return on the connection it opened.
    func testALinkOpeningWhenTheAppLeavesFinishesOpeningAndIsntOpenedAgain() async throws {
        let opener = FakeOpener()
        let transport = await opener.bridge()
        let links = Self.links(opener)
        let screen = Task { await links.hold(server) }
        _ = try await transport.written(0)

        links.setActive(false)
        await transport.serve(try CoreTest.hello() + HerdrCoreLinkTests.subscribed(terminals: ["t1"]))
        try await Self.waitUntil { Self.generation(links.link(server)) == 1 }
        try await CoreTest.waitForWritten(transport) { $0.contains(.close(3)) }
        XCTAssertNil(links.link(server)?.listed)

        links.setActive(true)
        try await Self.waitUntil { (try? await Self.subscribeIDs(transport))?.count == 2 }
        let subscriptions = try await Self.subscribeIDs(transport)
        await Self.serveSubscription(transport, subscriptions[1], channel: 5, terminals: ["t1"])
        try await Self.waitUntil { links.link(server)?.listed != nil }
        let opened = await opener.opened
        XCTAssertEqual(opened, 1)
        screen.cancel()
        await screen.value
    }

    /// A connection that ended while the app was away, as one the SSH pool's check closes on return, fails the
    /// subscription the link makes again; the link comes back from that as from any drop, at once after a connection
    /// that stayed up.
    func testAConnectionThatEndedWhileAwayFailsOnReturnAndComesBack() async throws {
        let opener = FakeOpener()
        let first = await opener.bridge()
        let second = await opener.bridge()
        let clock = ManualClock()
        let links = Self.links(opener, clock: clock)
        let screen = try await connectedScreen(links, on: first)
        clock.advance(by: HerdrCoreLinks.RetryTiming().stable)

        links.setActive(false)
        await first.finishServing()
        try await Task.sleep(for: .milliseconds(50))
        var opened = await opener.opened
        XCTAssertEqual(opened, 1, "opened again behind the app")

        links.setActive(true)
        try await opener.waitForOpenings(2)
        await second.serve(try CoreTest.hello() + HerdrCoreLinkTests.subscribed(terminals: []))
        try await Self.waitUntil { Self.generation(links.link(server)) == 2 }
        opened = await opener.opened
        XCTAssertEqual(opened, 2)
        screen.cancel()
        await screen.value
    }

    /// A link whose opening fails behind the app isn't tried again there; back in front it opens again, as a link
    /// that failed before the app left does.
    func testALinkThatFailsWhileAwayOpensAgainOnReturn() async throws {
        let opener = FakeOpener()
        await opener.fail(RemuxSSHConnectError.unreachable(underlying: POSIXError(.EHOSTUNREACH)))
        let second = await opener.bridge()
        await opener.hold()
        let clock = ManualClock()
        let links = Self.links(opener, clock: clock)
        let screen = Task { await links.hold(server) }
        try await opener.waitForOpenings(1)

        links.setActive(false)
        await opener.release()
        try await Self.waitUntil { Self.isFailed(links.link(server)) }
        clock.advance(by: .seconds(600))
        try await Task.sleep(for: .milliseconds(50))
        var opened = await opener.opened
        XCTAssertEqual(opened, 1, "tried again behind the app")

        links.setActive(true)
        try await opener.waitForOpenings(2)
        await second.serve(try CoreTest.hello() + HerdrCoreLinkTests.subscribed(terminals: []))
        try await Self.waitUntil { Self.generation(links.link(server)) == 2 }
        opened = await opener.opened
        XCTAssertEqual(opened, 2)
        screen.cancel()
        await screen.value
    }

    /// Back and away again before the link went on: it subscribes to nothing behind the app, and subscribes once the
    /// app is back.
    func testAwayAgainBeforeTheLinkWentOnSubscribesToNothing() async throws {
        let opener = FakeOpener()
        let transport = await opener.bridge()
        let links = Self.links(opener)
        let screen = Task { await links.hold(server) }
        await transport.serve(try CoreTest.hello() + HerdrCoreLinkTests.subscribed(terminals: ["t1"]))
        try await HerdrCoreLinkTests.serveDocument(transport, version: 1)
        try await Self.waitUntil { links.link(server)?.listed != nil }
        links.setActive(false)
        try await CoreTest.waitForWritten(transport) { $0.contains(.close(3)) }
        // The link waits to resume.
        try await Task.sleep(for: .milliseconds(50))

        links.setActive(true)
        links.setActive(false)
        try await Task.sleep(for: .milliseconds(100))
        let subscriptions = try await Self.subscribeIDs(transport)
        XCTAssertEqual(subscriptions.count, 1, "subscribed behind the app")

        links.setActive(true)
        try await Self.waitUntil { (try? await Self.subscribeIDs(transport))?.count == 2 }
        screen.cancel()
        await screen.value
    }

    /// A link put in use while the app is away isn't opened behind it; back in front it opens.
    func testALinkUsedWhileAwayOpensOnReturn() async throws {
        let opener = FakeOpener()
        let transport = await opener.bridge()
        let links = Self.links(opener)
        links.setActive(false)
        let screen = Task { await links.hold(server) }
        try await Task.sleep(for: .milliseconds(50))
        let opened = await opener.opened
        XCTAssertEqual(opened, 0, "opened behind the app")

        links.setActive(true)
        try await opener.waitForOpenings(1)
        await transport.serve(try CoreTest.hello() + HerdrCoreLinkTests.subscribed(terminals: ["t1"]))
        try await HerdrCoreLinkTests.serveDocument(transport, version: 1)
        try await Self.waitUntil { links.link(server)?.listed != nil }
        screen.cancel()
        await screen.value
    }

    /// Quick flips between behind and in front leave one subscription on core: each one the link leaves is closed,
    /// one core answers after the link left it included, whichever way the flips meet the link's own steps.
    func testQuickFlipsLeaveOneSubscription() async throws {
        let opener = FakeOpener()
        let transport = await opener.bridge()
        let links = Self.links(opener)
        let screen = Task { await links.hold(server) }
        await transport.serve(try CoreTest.hello() + HerdrCoreLinkTests.subscribed(terminals: ["t1"]))
        try await Self.waitUntil { links.link(server)?.live != nil }

        links.setActive(false)
        links.setActive(true)
        try await Self.waitUntil { (try? await Self.subscribeIDs(transport))?.count == 2 }
        // Before core answers the subscription made on return.
        links.setActive(false)
        links.setActive(true)
        try await Task.sleep(for: .milliseconds(100))
        // Core answers each subscription, each on a channel of its own.
        var answered: [UInt64: UInt32] = [1: 3]
        for _ in 0..<2 {
            for id in try await Self.subscribeIDs(transport) where answered[id] == nil {
                let channel = UInt32(3 + 2 * answered.count)
                answered[id] = channel
                await Self.serveSubscription(transport, id, channel: channel, terminals: ["t1"])
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        try await Self.waitUntil { links.link(server)?.listed != nil }
        let open = Set(answered.values).subtracting(try await Self.closedChannels(transport))
        XCTAssertEqual(open.count, 1, "subscriptions open on core: \(open), of \(answered)")
        screen.cancel()
        await screen.value
    }

    /// Only a screen or an open session holds a link; a refresh's use, which lets go once the link has listed, doesn't,
    /// even as the link lists for it, so what is shown of a held link alone isn't shown for a refresh.
    func testARefreshAloneDoesntHoldTheLink() async throws {
        let opener = FakeOpener()
        let transport = await opener.bridge()
        let heard = Heard()
        let links = HerdrCoreLinks(open: { _ in try await opener.open() }) { serverID, link in
            if link.listed != nil { heard.held.append(heard.links?.isHeld(serverID) ?? true) }
        }
        heard.links = links
        let refresh = Task { await links.list(server) }
        await transport.serve(try CoreTest.hello() + HerdrCoreLinkTests.subscribed(terminals: ["t1"]))
        try await HerdrCoreLinkTests.serveDocument(transport, version: 3)
        await refresh.value
        XCTAssertFalse(heard.held.isEmpty)
        XCTAssertFalse(heard.held.contains(true), "a refresh held the link")
        XCTAssertFalse(links.isHeld(server))

        _ = await opener.bridge()
        let screen = Task { await links.hold(server) }
        try await Self.waitUntil { links.isHeld(server) }
        screen.cancel()
        await screen.value
        XCTAssertFalse(links.isHeld(server))
    }

    /// The owner hears the alerts of the server's link, whichever link it has: once settings make it a new one, the
    /// old one's are nobody's.
    func testAlertsAreHeardFromTheServersLinkOnly() async throws {
        let opener = FakeOpener()
        let heard = Heard()
        let links = HerdrCoreLinks(open: { _ in try await opener.open() }, onChange: { _, _ in }) { _, alerts in
            heard.alerts.append(alerts)
        }
        _ = await opener.bridge()
        let first = links.use(server)
        let alert = HerdrCoreAgentAlert(terminal: "t1", status: .blocked)
        first.onAlert?([alert])
        XCTAssertEqual(heard.alerts, [[alert]])
        links.reset(server)
        first.onAlert?([alert])
        links.link(server)?.onAlert?([alert])
        XCTAssertEqual(heard.alerts, [[alert], [alert]])
        links.release(server)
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

    // MARK: - Coming back by itself

    /// A connection that stayed up and ends is dialled again at once, as core dials another machine again at once after
    /// a line that worked ("most drops are a restart there").
    func testAConnectionThatStayedUpIsOpenedAgainAtOnce() async throws {
        let opener = FakeOpener()
        let first = await opener.bridge()
        let second = await opener.bridge()
        let clock = ManualClock()
        let links = Self.links(opener, clock: clock)
        let screen = try await connectedScreen(links, on: first)
        clock.advance(by: HerdrCoreLinks.RetryTiming().stable)

        await first.finishServing()
        try await opener.waitForOpenings(2)
        XCTAssertTrue(links.isReconnecting(server))
        await second.serve(try CoreTest.hello() + HerdrCoreLinkTests.subscribed(terminals: []))
        try await Self.waitUntil { Self.generation(links.link(server)) == 2 }
        XCTAssertFalse(links.isReconnecting(server))
        screen.cancel()
        await screen.value
    }

    /// After a failed try the link waits 250 ms, doubling with each failed try in a row up to 30 s, as core waits to
    /// dial another machine again.
    func testFailedTriesWaitLongerEachTimeUpToThirtySeconds() async throws {
        let opener = FakeOpener()
        let first = await opener.bridge()
        let waits: [Duration] = [.milliseconds(250), .milliseconds(500), .seconds(1), .seconds(2), .seconds(4),
                                 .seconds(8), .seconds(16), .seconds(30), .seconds(30)]
        for _ in 0...waits.count {
            await opener.fail(RemuxSSHConnectError.unreachable(underlying: POSIXError(.EHOSTUNREACH)))
        }
        let clock = ManualClock()
        let links = Self.links(opener, clock: clock)
        let screen = try await connectedScreen(links, on: first)
        clock.advance(by: HerdrCoreLinks.RetryTiming().stable)
        await first.finishServing()
        try await opener.waitForOpenings(2)

        var opened = 2
        for wait in waits {
            try await Self.waitUntil { Self.isFailed(links.link(server)) && links.isReconnecting(server) }
            clock.advance(by: wait - .milliseconds(1))
            try await Task.sleep(for: .milliseconds(30))
            let early = await opener.opened
            XCTAssertEqual(early, opened, "opened again before \(wait)")
            clock.advance(by: .milliseconds(1))
            opened += 1
            try await opener.waitForOpenings(opened)
        }
        screen.cancel()
        await screen.value
    }

    /// A computer that connects and drops straight away isn't dialled again in a tight loop: a connection that didn't
    /// stay up counts as a failed try.
    func testAConnectionThatDropsStraightAwayWaitsAsAFailedTry() async throws {
        let opener = FakeOpener()
        let first = await opener.bridge()
        let second = await opener.bridge()
        let third = await opener.bridge()
        let clock = ManualClock()
        let links = Self.links(opener, clock: clock)
        let screen = try await connectedScreen(links, on: first)

        await first.finishServing()
        try await Self.waitUntil { Self.isFailed(links.link(server)) }
        clock.advance(by: .milliseconds(249))
        try await Task.sleep(for: .milliseconds(30))
        var opened = await opener.opened
        XCTAssertEqual(opened, 1, "a connection that dropped straight away was dialled again at once")
        clock.advance(by: .milliseconds(1))
        try await opener.waitForOpenings(2)

        await second.serve(try CoreTest.hello() + HerdrCoreLinkTests.subscribed(terminals: []))
        try await Self.waitUntil { Self.generation(links.link(server)) == 2 }
        await second.finishServing()
        try await Self.waitUntil { Self.isFailed(links.link(server)) }
        clock.advance(by: .milliseconds(499))
        try await Task.sleep(for: .milliseconds(30))
        opened = await opener.opened
        XCTAssertEqual(opened, 2, "the second drop in a row waited no longer than the first")
        clock.advance(by: .milliseconds(1))
        try await opener.waitForOpenings(3)
        _ = third
        screen.cancel()
        await screen.value
    }

    /// What the person must fix isn't tried again, after a connection that worked too: the link says why until a tap
    /// or a refresh.
    func testWhatThePersonMustFixIsNotTriedAgain() async throws {
        let failures: [any Error] = [
            SSHClientError.allAuthenticationOptionsFailed,
            TrustedHostStoreError.staleHostKeyTrust(host: "lab"),
            HerdrCoreConnectionError.bridge(.program(.notFound)),
            HerdrCoreConnectionError.incompatible("its protocol is newer"),
        ]
        for failure in failures {
            let opener = FakeOpener()
            let first = await opener.bridge()
            await opener.fail(failure)
            let clock = ManualClock()
            let links = Self.links(opener, clock: clock)
            let screen = try await connectedScreen(links, on: first)
            clock.advance(by: HerdrCoreLinks.RetryTiming().stable)
            await first.finishServing()
            try await opener.waitForOpenings(2)
            try await Self.waitUntil { Self.isFailed(links.link(server)) }
            XCTAssertFalse(links.isReconnecting(server), "\(failure)")
            clock.advance(by: .seconds(600))
            try await Task.sleep(for: .milliseconds(50))
            let opened = await opener.opened
            XCTAssertEqual(opened, 2, "\(failure) was tried again")
            screen.cancel()
            await screen.value
        }
    }

    /// A waiting retry runs now when the app comes back to the front, when the network becomes usable again, and when
    /// the person taps Reconnect; each starts the waits over.
    func testAWaitingRetryRunsNowOnReturnOnANetworkChangeAndOnATap() async throws {
        let opener = FakeOpener()
        let first = await opener.bridge()
        for _ in 0..<8 {
            await opener.fail(RemuxSSHConnectError.unreachable(underlying: POSIXError(.EHOSTUNREACH)))
        }
        let clock = ManualClock()
        let links = Self.links(opener, clock: clock)
        let screen = try await connectedScreen(links, on: first)
        await first.finishServing()
        // Two failed tries in a row: the next waits 500 ms.
        try await Self.waitUntil { Self.isFailed(links.link(server)) }
        clock.advance(by: .milliseconds(250))
        try await opener.waitForOpenings(2)
        try await Self.waitUntil { Self.isFailed(links.link(server)) && links.isReconnecting(server) }

        for kick in [{ links.setActive(true) }, { links.retryWaiting() }, { links.retry(self.server) }] {
            let before = await opener.opened
            kick()
            try await opener.waitForOpenings(before + 1)
            // Started over: the try after this one waits 250 ms again.
            try await Self.waitUntil { Self.isFailed(links.link(server)) && links.isReconnecting(server) }
            clock.advance(by: .milliseconds(250))
            try await opener.waitForOpenings(before + 2)
            try await Self.waitUntil { Self.isFailed(links.link(server)) && links.isReconnecting(server) }
        }
        screen.cancel()
        await screen.value
    }

    /// Behind, a waiting retry is dropped and the link stays failed, coming back with the app; back in front it opens
    /// at once.
    func testLeavingTheFrontDropsAWaitingRetry() async throws {
        let opener = FakeOpener()
        let first = await opener.bridge()
        let second = await opener.bridge()
        let clock = ManualClock()
        let links = Self.links(opener, clock: clock)
        let screen = try await connectedScreen(links, on: first)
        await first.finishServing()
        try await Self.waitUntil { Self.isFailed(links.link(server)) && links.isReconnecting(server) }

        links.setActive(false)
        XCTAssertTrue(links.isReconnecting(server), "a link failed behind the app comes back with it")
        clock.advance(by: .seconds(600))
        try await Task.sleep(for: .milliseconds(50))
        var opened = await opener.opened
        XCTAssertEqual(opened, 1, "a retry ran behind the app")
        links.setActive(true)
        try await opener.waitForOpenings(2)
        await second.serve(try CoreTest.hello() + HerdrCoreLinkTests.subscribed(terminals: []))
        try await Self.waitUntil { Self.generation(links.link(server)) == 2 }
        opened = await opener.opened
        XCTAssertEqual(opened, 2)
        screen.cancel()
        await screen.value
    }

    /// A link stopped on a refused sign-in stays failed behind the app and back in front, so coming back doesn't sign
    /// in again with what was refused; a tap does.
    func testComingBackToTheFrontDoesntTryAgainWhatThePersonMustFix() async throws {
        let opener = FakeOpener()
        let first = await opener.bridge()
        await opener.fail(SSHClientError.allAuthenticationOptionsFailed)
        let clock = ManualClock()
        let links = Self.links(opener, clock: clock)
        let screen = try await connectedScreen(links, on: first)
        clock.advance(by: HerdrCoreLinks.RetryTiming().stable)
        await first.finishServing()
        try await opener.waitForOpenings(2)
        try await Self.waitUntil { Self.isFailed(links.link(server)) }

        links.setActive(false)
        XCTAssertTrue(Self.isFailed(links.link(server)), "behind the app it forgot why it stopped")
        links.setActive(true)
        try await Task.sleep(for: .milliseconds(50))
        var opened = await opener.opened
        XCTAssertEqual(opened, 2, "coming back signed in again")
        XCTAssertTrue(Self.isFailed(links.link(server)))
        XCTAssertFalse(links.isReconnecting(server))

        _ = await opener.bridge()
        links.retry(server)
        try await opener.waitForOpenings(3)
        opened = await opener.opened
        XCTAssertEqual(opened, 3)
        screen.cancel()
        await screen.value
    }

    /// A refresh's use ends with the failure: a link only a refresh uses isn't dialled again.
    func testALinkOnlyARefreshUsesIsNotTriedAgain() async throws {
        let opener = FakeOpener()
        let transport = await opener.bridge()
        let clock = ManualClock()
        let links = Self.links(opener, clock: clock)
        let refresh = Task { await links.list(server) }
        // Connected, the layout not read yet: the refresh still waits.
        await transport.serve(try CoreTest.hello() + HerdrCoreLinkTests.subscribed(terminals: []))
        try await Self.waitUntil { Self.generation(links.link(server)) == 1 }
        await transport.finishServing()
        await refresh.value
        clock.advance(by: .seconds(600))
        try await Task.sleep(for: .milliseconds(50))
        let opened = await opener.opened
        XCTAssertEqual(opened, 1)
    }

    /// Every failure is sorted as the session's screen tells it: what the person must fix isn't tried again; a
    /// connection that broke, a computer not reached, and `connect` failing on a core stopping or starting are.
    func testFailuresAreRetriedAsTheScreenSortsThem() {
        let server = SavedServer(displayName: "Lab", host: "lab.example.test", username: "builder")
        let refusal = HerdrCoreCallError(code: -32000, kind: "internal", message: "no", hint: "")
        let cases: [(any Error, Bool)] = [
            (HerdrCoreConnectionError.closed, true),
            (HerdrCoreConnectionError.unresponsive, true),
            (HerdrCoreConnectionError.transport("reset"), true),
            (HerdrCoreConnectionError.wire(.truncated), true),
            (HerdrCoreConnectionError.bridge(.channel("closed")), true),
            (HerdrCoreConnectionError.bridge(.remoteExit(status: 255, stderr: "")), true),
            (HerdrCoreProgramFailure.connect(kind: "unavailable", message: "the core is stopping", hint: ""), true),
            (HerdrCoreProgramFailure.failed("Killed"), true),
            (refusal, true),
            (HerdrBridgeError.channel("refused"), true),
            (RemuxSSHConnectError.unreachable(underlying: POSIXError(.EHOSTUNREACH)), true),
            (RemuxSSHConnectError.noSSHResponse, true),
            (SecureEnclaveSSHError.unavailableWhileLocked, true),
            (HerdrCoreProgramFailure.notFound, false),
            (HerdrCoreProgramFailure.couldNotStart("permission denied"), false),
            (HerdrCoreConnectionError.incompatible("its protocol is newer"), false),
            (HerdrCoreConnectionError.refused(refusal), false),
            (SSHClientError.allAuthenticationOptionsFailed, false),
            (TrustedHostStoreError.staleHostKeyTrust(host: "lab"), false),
            (TrustedHostStoreError.invalidHostKey, false),
            (TailscaleSSHCheckError.verificationTimedOut, false),
            (RemuxSSHConfigurationError.invalidPort(0), false),
            (CancellationError(), false),
        ]
        let retriedKinds: Set<String> = ["transport_io", "server_unreachable", "remote_exit", "runtime", "unknown"]
        for (error, retried) in cases {
            XCTAssertEqual(HerdrCoreLinks.retries(after: error), retried, "\(error)")
            let kind = HerdrCoreScreenModel.reason(linkFailedWith: error, on: server).kind
            XCTAssertEqual(retriedKinds.contains(kind.traceLabel), retried, "\(error) shows as \(kind)")
        }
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

    private static func links(_ opener: FakeOpener, clock: ManualClock) -> HerdrCoreLinks {
        HerdrCoreLinks(open: { _ in try await opener.open() }, clock: clock) { _, _ in }
    }

    /// A screen holding the server's link, once the link has connected on `transport`.
    private func connectedScreen(_ links: HerdrCoreLinks, on transport: FakeBridgeTransport) async throws -> Task<Void, Never> {
        let server = server
        let screen = Task { await links.hold(server) }
        await transport.serve(try CoreTest.hello() + HerdrCoreLinkTests.subscribed(terminals: []))
        try await Self.waitUntil { Self.generation(links.link(server)) == 1 }
        return screen
    }

    private static func isFailed(_ link: HerdrCoreLink?) -> Bool {
        if case .failed? = link?.state { true } else { false }
    }

    private static func generation(_ link: HerdrCoreLink?) -> UInt64? {
        if case .connected(let connected)? = link?.state { connected.generation } else { nil }
    }

    private static func subscriptions(_ transport: FakeBridgeTransport) async throws -> Int {
        try await CoreTest.writtenFrames(transport).filter { method($0) == "events.subscribe" }.count
    }

    /// The ids of the subscriptions written, in order.
    private static func subscribeIDs(_ transport: FakeBridgeTransport) async throws -> [UInt64] {
        try await CoreTest.writtenFrames(transport).compactMap { frame in
            guard frame.channel == 0, frame.kind == .data,
                  let call = try? JSONDecoder().decode(HerdrCoreLinkTests.Call.self, from: Data(frame.payload)),
                  call.method == "events.subscribe"
            else { return nil }
            return call.id
        }
    }

    /// Answers the subscription `id` with `terminals` on `channel`, and the read of the layout asked with it, the call
    /// after it.
    private static func serveSubscription(_ transport: FakeBridgeTransport, _ id: UInt64, channel: UInt32, terminals: [String]) async {
        let records = terminals.map { HerdrCoreTerminalsTests.record($0) }.joined(separator: ",")
        await transport.serve(CoreTest.reply(id, #"{"channel":\#(channel),"seq":9,"terminals":[\#(records)]}"#)
            + CoreTest.reply(id + 1, #"{"value":\#(HerdrCoreLinkTests.layout),"version":4}"#))
    }

    /// The channels Remux closed.
    private static func closedChannels(_ transport: FakeBridgeTransport) async throws -> Set<UInt32> {
        Set(try await CoreTest.writtenFrames(transport).filter { $0.kind == .close }.map(\.channel))
    }

    private static func method(_ frame: HerdrCoreFrame) -> String? {
        guard frame.channel == 0, frame.kind == .data else { return nil }
        return try? JSONDecoder().decode(HerdrCoreLinkTests.Call.self, from: Data(frame.payload)).method
    }

    private struct Late: Error {}

    @MainActor
    private final class Heard {
        var listings: [HerdrCoreListing] = []
        /// Whether the link was held each time it was heard listed.
        var held: [Bool] = []
        var alerts: [[HerdrCoreAgentAlert]] = []
        weak var links: HerdrCoreLinks?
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
