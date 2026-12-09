import Foundation
import Synchronization
import XCTest
@testable import Remux

/// The terminals and layout document one connection keeps, over an in-memory bridge: when the document is read, how
/// reads queue, which read is taken, and how the stream ends. Calls are numbered from 1 after the hello: the
/// subscription is 1, the read asked with it 2, and the reads after it 3 on.
final class HerdrCoreLiveTests: XCTestCase {
    private static let first = #"{"spaces":[{"id":"s","name":"work","tabs":[]}]}"#
    private static let second = #"{"spaces":[{"id":"s","name":"play","tabs":[]}]}"#

    // MARK: - When the document is read

    /// On a connection not yet open, the subscription and a read of the document are queued before the stream is
    /// returned, so they go in the hello's write, and the layout comes with the snapshot.
    func testTheSubscriptionAndAReadGoInTheHellosWrite() async throws {
        let transport = FakeBridgeTransport()
        let connection = HerdrCoreConnection(transport: transport, clock: ManualClock())
        addTeardownBlock { await connection.close() }
        let watcher = Watcher(try await HerdrCoreLive.follow(connection).states)
        await transport.serve(try CoreTest.hello())
        _ = try await connection.open()
        let opening = try await transport.written(0)
        XCTAssertEqual(opening, HerdrCoreWire.hello
            + CoreTest.frame(0, #"{"id":1,"jsonrpc":"2.0","method":"events.subscribe","params":{}}"#)
            + CoreTest.frame(0, #"{"id":2,"jsonrpc":"2.0","method":"doc.get","params":{"name":"herdr-app"}}"#))
        await transport.serve(Self.subscribed(seq: 5, terminals: ["t1"]) + CoreTest.reply(2, Self.result(version: 3, Self.first)))
        let shown = try await watcher.state { $0.document != nil }
        XCTAssertEqual(shown.document?.version, 3)
        XCTAssertEqual(shown.terminals.live.map(\.address), ["t1"])
        try await Self.waitForCalls(transport, Self.reads(2))
    }

    /// The read that counts follows the subscription's answer, as the desktop's does, once the read asked with the
    /// subscription is taken; a newer version from it replaces the early one.
    func testTheDocumentIsReadAgainOnceTheSubscriptionAndTheEarlyReadHaveAnswered() async throws {
        let (transport, connection) = try await opened()
        let watcher = Watcher(try await HerdrCoreLive.follow(connection).states)
        let asked = try await Self.waitForCalls(transport, Self.reads(1))
        XCTAssertEqual(asked.last?.params, #"{"name":"herdr-app"}"#)

        await transport.serve(Self.subscribed(seq: 5, terminals: ["t1"]))
        let subscribed = try await watcher.state { $0.terminals.all.count == 1 }
        XCTAssertNil(subscribed.document)
        XCTAssertNil(subscribed.documentFailure)
        // Room for a read asked before the early one is taken to be written.
        try await Task.sleep(for: .milliseconds(100))
        let waiting = try await Self.calls(transport)
        XCTAssertEqual(waiting.map(\.method), Self.reads(1))

        await transport.serve(CoreTest.reply(2, Self.result(version: 3, Self.first)))
        let early = try await watcher.state { $0.document != nil }
        XCTAssertEqual(early.document?.version, 3)
        XCTAssertNil(early.documentFailure)
        let again = try await Self.waitForCalls(transport, Self.reads(2))
        XCTAssertEqual(again.last?.params, #"{"name":"herdr-app"}"#)

        await transport.serve(CoreTest.reply(3, Self.result(version: 4, Self.second)))
        let read = try await watcher.state { $0.document?.version == 4 }
        XCTAssertEqual(read.document?.spaces.map(\.name), ["play"])
        XCTAssertEqual(read.terminals.live.map(\.address), ["t1"])
    }

    /// An early read that fails still leaves the read after the subscription to bring the document.
    func testARefusedEarlyReadLeavesTheReadAfterTheSubscription() async throws {
        let (transport, connection) = try await opened()
        let watcher = Watcher(try await HerdrCoreLive.follow(connection).states)
        try await Self.waitForCalls(transport, Self.reads(1))
        await transport.serve(Self.subscribed(seq: 5, terminals: ["t1"])
            + CoreTest.frame(0, #"{"error":{"code":-32000,"data":{"hint":"","kind":"unavailable"},"message":"busy"},"id":2,"jsonrpc":"2.0"}"#))
        _ = try await watcher.state { $0.documentFailure != nil }
        try await Self.waitForCalls(transport, Self.reads(2))
        await transport.serve(CoreTest.reply(3, Self.result(version: 3, Self.first)))
        let read = try await watcher.state { $0.document?.version == 3 }
        XCTAssertNil(read.documentFailure)
    }

    /// A change to this core's layout and every `missed` mean reading again. Another document, or another machine's
    /// layout, is none of what Remux holds: no read.
    func testTheLayoutIsReadAgainAfterItsOwnEventAndMissed() async throws {
        let (transport, watcher, _) = try await following(version: 1, Self.first)
        await transport.serve(CoreTest.frame(3, #"{"jsonrpc":"2.0","method":"event","params":{"data":{"name":"notes","version":9},"seq":6,"type":"doc"}}"# + "\n"))
        await transport.serve(CoreTest.frame(3, #"{"jsonrpc":"2.0","method":"event","params":{"data":{"name":"herdr-app","version":9},"machine":"rohan","seq":7,"type":"doc"}}"# + "\n"))
        // The events come in order: once the title is in, the two before it have been taken.
        await transport.serve(CoreTest.frame(3, #"{"jsonrpc":"2.0","method":"event","params":{"data":{"title":"vim"},"seq":8,"terminal":"t1","type":"title"}}"# + "\n"))
        _ = try await watcher.state { $0.terminals["t1"]?.title == "vim" }
        try await Task.sleep(for: .milliseconds(100))
        let before = try await Self.calls(transport)
        XCTAssertEqual(before.map(\.method), Self.reads(2))

        await transport.serve(CoreTest.frame(3, Self.docEvent(9)))
        try await Self.waitForCalls(transport, Self.reads(3))
        await transport.serve(CoreTest.reply(4, Self.result(version: 2, Self.second)))
        _ = try await watcher.state { $0.document?.version == 2 }

        await transport.serve(CoreTest.frame(3, CoreTest.missed(10, terminals: ["t7"])))
        let missed = try await watcher.state { $0.terminals.all.map(\.address) == ["t7"] }
        XCTAssertEqual(missed.document?.version, 2)
        try await Self.waitForCalls(transport, Self.reads(4))
    }

    /// One read at a time: whatever asks for one while a read runs makes one more read after it, and no more.
    func testAsksDuringAReadMakeOneMoreRead() async throws {
        let (transport, watcher, _) = try await following(version: 1, Self.first)
        await transport.serve(CoreTest.frame(3, Self.docEvent(6)))
        try await Self.waitForCalls(transport, Self.reads(3))
        await transport.serve(CoreTest.frame(3, Self.docEvent(7) + Self.docEvent(8) + CoreTest.missed(9, terminals: ["t1"])))
        _ = try await watcher.state { $0.terminals.all.map(\.address) == ["t1"] }
        try await Task.sleep(for: .milliseconds(100))
        let during = try await Self.calls(transport)
        XCTAssertEqual(during.map(\.method), Self.reads(3))

        await transport.serve(CoreTest.reply(4, Self.result(version: 2, Self.second)))
        try await Self.waitForCalls(transport, Self.reads(4))
        await transport.serve(CoreTest.reply(5, Self.result(version: 3, Self.first)))
        _ = try await watcher.state { $0.document?.version == 3 }
        try await Task.sleep(for: .milliseconds(100))
        let after = try await Self.calls(transport)
        XCTAssertEqual(after.map(\.method), Self.reads(4))
    }

    /// A read at the version held changes nothing; one at another version replaces the document.
    func testAReadIsTakenWhenItsVersionDiffers() async throws {
        let (transport, watcher, _) = try await following(version: 1, Self.first)
        await transport.serve(CoreTest.frame(3, Self.docEvent(6)))
        try await Self.waitForCalls(transport, Self.reads(3))
        await transport.serve(CoreTest.reply(4, Self.result(version: 1, Self.second)))
        // The next read is asked for only once the last one was taken.
        await transport.serve(CoreTest.frame(3, Self.docEvent(7)))
        try await Self.waitForCalls(transport, Self.reads(4))
        let same = try await watcher.state { _ in true }
        XCTAssertEqual(same.document?.spaces.map(\.name), ["work"])

        await transport.serve(CoreTest.reply(5, Self.result(version: 2, Self.second)))
        let other = try await watcher.state { $0.document?.version == 2 }
        XCTAssertEqual(other.document?.spaces.map(\.name), ["play"])
    }

    // MARK: - Failed reads

    /// A document the desktop couldn't read fails the document alone: the last one read stays, the terminals go on,
    /// and the next change reads it again.
    func testADocumentThatDoesntReadFailsAlone() async throws {
        let (transport, watcher, _) = try await following(version: 1, Self.first)
        await transport.serve(CoreTest.frame(3, Self.docEvent(6)))
        try await Self.waitForCalls(transport, Self.reads(3))
        await transport.serve(CoreTest.reply(4, Self.result(version: 2, #"{"spaces":[{"tabs":[{"root":{"type":"grid"}}]}]}"#)))
        let failed = try await watcher.state { $0.documentFailure != nil }
        guard case .unreadable = failed.documentFailure else { return XCTFail("\(String(describing: failed.documentFailure))") }
        XCTAssertEqual(failed.document?.spaces.map(\.name), ["work"])

        await transport.serve(CoreTest.frame(3, #"{"jsonrpc":"2.0","method":"event","params":{"data":{"title":"vim"},"seq":7,"terminal":"t1","type":"title"}}"# + "\n"))
        let titled = try await watcher.state { $0.terminals["t1"]?.title == "vim" }
        XCTAssertNotNil(titled.documentFailure)
        try await Task.sleep(for: .milliseconds(100))
        let calls = try await Self.calls(transport)
        XCTAssertEqual(calls.map(\.method), Self.reads(3), "no read until the next change")

        await transport.serve(CoreTest.frame(3, Self.docEvent(8)))
        try await Self.waitForCalls(transport, Self.reads(4))
        await transport.serve(CoreTest.reply(5, Self.result(version: 3, Self.second)))
        let read = try await watcher.state { $0.document?.version == 3 }
        XCTAssertNil(read.documentFailure)
    }

    /// A read core doesn't answer in time is asked again; one it refuses waits for the next change.
    func testAnUnansweredReadIsAskedAgainAndARefusedOneIsNot() async throws {
        let clock = ManualClock()
        let (transport, connection) = try await opened(clock: clock)
        let watcher = Watcher(try await HerdrCoreLive.follow(connection).states)
        try await Self.waitForCalls(transport, Self.reads(1))
        await transport.serve(Self.subscribed(seq: 5, terminals: ["t1"]) + CoreTest.reply(2, Self.result(version: 1, Self.first)))
        try await Self.waitForCalls(transport, Self.reads(2))
        clock.advance(by: .seconds(11))
        let unanswered = try await watcher.state { $0.documentFailure != nil }
        XCTAssertEqual(unanswered.documentFailure, .noReply)
        try await Self.waitForCalls(transport, Self.reads(3))

        let refusal = HerdrCoreCallError(code: -32000, kind: "unavailable", message: "busy", hint: "")
        await transport.serve(CoreTest.frame(0, #"{"error":{"code":-32000,"data":{"hint":"","kind":"unavailable"},"message":"busy"},"id":4,"jsonrpc":"2.0"}"#))
        _ = try await watcher.state { $0.documentFailure == .refused(refusal) }
        try await Task.sleep(for: .milliseconds(100))
        let calls = try await Self.calls(transport)
        XCTAssertEqual(calls.map(\.method), Self.reads(3))
    }

    // MARK: - Writes

    /// A tab without a name, and a float that would read back as an integer through Foundation.
    private static let tabbed = #"{"spaces":[{"id":"s","name":"work","tabs":[{"id":"t","root":{"children":[],"id":"r","type":"row"}}]}],"view":1.0}"#
    private static let renamedTab = #"{"spaces":[{"id":"s","name":"work","tabs":[{"id":"t","root":{"children":[],"id":"r","type":"row"},"name":"build"}]}],"view":1.0}"#
    /// Another screen's: the space renamed.
    private static let elsewhere = #"{"spaces":[{"id":"s","name":"play","tabs":[{"id":"t","root":{"children":[],"id":"r","type":"row"}}]}],"view":1.0}"#
    private static let renamedBoth = #"{"spaces":[{"id":"s","name":"mine","tabs":[{"id":"t","root":{"children":[],"id":"r","type":"row"},"name":"build"}]}],"view":1.0}"#

    /// An edit goes as the document read, edited, at the version read, in a request as every other is written; core's
    /// answer is taken at once, with no read.
    func testAnEditIsWrittenAtTheVersionReadAndTakenAtOnce() async throws {
        let (transport, watcher, live) = try await following(version: 7, Self.tabbed)
        let layout = try Self.layout(7, Self.tabbed)
        async let outcome = live.write(.renameTab(id: "t", name: " build "), in: layout)
        try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set"])
        let requests = try await CoreTest.writtenFrames(transport).filter { $0.channel == 0 && $0.kind == .data }
        XCTAssertEqual(
            String(decoding: try XCTUnwrap(requests.last).payload, as: UTF8.self),
            #"{"id":4,"jsonrpc":"2.0","method":"doc.set","params":{"name":"herdr-app","value":\#(Self.renamedTab),"version":7}}"#
        )

        await transport.serve(CoreTest.reply(4, #"{"version":8}"#))
        let written = await outcome
        XCTAssertEqual(written, .written)
        let state = try await watcher.state { $0.document?.version == 8 }
        XCTAssertEqual(state.document?.spaces.first?.tabs.first?.name, "build")
        XCTAssertEqual(state.document?.value, try HerdrCoreJSON(parsing: Array(Self.renamedTab.utf8)))
        try await Task.sleep(for: .milliseconds(100))
        let calls = try await Self.calls(transport)
        XCTAssertEqual(calls.map(\.method), Self.reads(2) + ["doc.set"])
    }

    /// A layout changed since it was read drops the edit, as the desktop drops it: the one core holds is read at once
    /// and shown, and the edit isn't written again.
    func testAConflictDropsTheEditAndShowsTheStoredLayout() async throws {
        let (transport, watcher, live) = try await following(version: 7, Self.tabbed)
        let layout = try Self.layout(7, Self.tabbed)
        async let outcome = live.write(.renameSpace(id: "s", name: "mine"), in: layout)
        try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set"])
        await transport.serve(CoreTest.frame(0, Self.conflict(4)))
        try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set", "doc.get"])
        await transport.serve(CoreTest.reply(5, Self.result(version: 9, Self.second)))
        let dropped = await outcome
        XCTAssertEqual(dropped, .changedElsewhere)
        let state = try await watcher.state { $0.document?.version == 9 }
        XCTAssertEqual(state.document?.spaces.map(\.name), ["play"])
        try await Task.sleep(for: .milliseconds(100))
        let calls = try await Self.calls(transport)
        XCTAssertEqual(calls.map(\.method), Self.reads(2) + ["doc.set", "doc.get"])
    }

    /// A conflict with a layout that holds the edit already, in whatever order, isn't a change elsewhere, as the
    /// desktop compares what it meant to write with what core holds.
    func testAConflictWithTheEditAlreadyStoredIsWritten() async throws {
        let (transport, watcher, live) = try await following(version: 7, Self.tabbed)
        let layout = try Self.layout(7, Self.tabbed)
        async let outcome = live.write(.renameTab(id: "t", name: "build"), in: layout)
        try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set"])
        await transport.serve(CoreTest.frame(0, Self.conflict(4)))
        try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set", "doc.get"])
        let reordered = #"{"view":1.0,"spaces":[{"tabs":[{"name":"build","root":{"type":"row","id":"r","children":[]},"id":"t"}],"name":"work","id":"s"}]}"#
        await transport.serve(CoreTest.reply(5, Self.result(version: 9, reordered)))
        let stored = await outcome
        XCTAssertEqual(stored, .written)
        _ = try await watcher.state { $0.document?.version == 9 }
    }

    /// Another refusal leaves the layout as core holds it, which is the one shown, and isn't written again.
    func testARefusedEditIsDropped() async throws {
        let (transport, watcher, live) = try await following(version: 7, Self.tabbed)
        let layout = try Self.layout(7, Self.tabbed)
        async let outcome = live.write(.renameTab(id: "t", name: "build"), in: layout)
        try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set"])
        await transport.serve(CoreTest.frame(0, #"{"error":{"code":-32602,"data":{"hint":"","kind":"invalid_params"},"message":"too large"},"id":4,"jsonrpc":"2.0"}"#))
        let refused = await outcome
        XCTAssertEqual(refused, .refused(HerdrCoreCallError(code: -32602, kind: "invalid_params", message: "too large", hint: "")))
        let state = try await watcher.state { _ in true }
        XCTAssertEqual(state.document?.version, 7)
        XCTAssertEqual(state.document?.spaces.first?.tabs.first?.name, "")
        try await Task.sleep(for: .milliseconds(100))
        let calls = try await Self.calls(transport)
        XCTAssertEqual(calls.map(\.method), Self.reads(2) + ["doc.set"])
    }

    /// A write core doesn't answer in time isn't written again: the layout core holds, read straight away as the
    /// desktop's next read reads it, says what happened, and so do the reads its changes ask for.
    func testAnUnansweredWriteIsntRepeated() async throws {
        let clock = ManualClock()
        let (transport, watcher, live) = try await following(version: 7, Self.tabbed, clock: clock)
        let layout = try Self.layout(7, Self.tabbed)
        async let outcome = live.write(.renameTab(id: "t", name: "build"), in: layout)
        try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set"])
        clock.advance(by: .seconds(11))
        try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set", "doc.get"])
        await transport.serve(CoreTest.reply(5, Self.result(version: 8, Self.renamedTab)))
        let landed = await outcome
        XCTAssertEqual(landed, .written)
        _ = try await watcher.state { $0.document?.version == 8 }

        // Its late answer is no one's; the change it made is read, not written.
        await transport.serve(CoreTest.reply(4, #"{"version":8}"#) + CoreTest.frame(3, Self.docEvent(8)))
        try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set", "doc.get", "doc.get"])
        await transport.serve(CoreTest.reply(6, Self.result(version: 8, Self.renamedTab)))
        try await Task.sleep(for: .milliseconds(100))
        let calls = try await Self.calls(transport)
        XCTAssertEqual(calls.map(\.method), Self.reads(2) + ["doc.set", "doc.get", "doc.get"])
        let state = try await watcher.state { _ in true }
        XCTAssertEqual(state.document?.spaces.first?.tabs.first?.name, "build")
    }

    /// One write at a time. An edit made before the one ahead of it was written goes in the layout that write left, at
    /// the version it left: a connection's own writes overtake nothing.
    func testEditsGoOneAtATimeEachAtTheVersionBefore() async throws {
        let (transport, watcher, live) = try await following(version: 7, Self.tabbed)
        let layout = try Self.layout(7, Self.tabbed)
        async let first = live.write(.renameTab(id: "t", name: "build"), in: layout)
        try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set"])
        async let second = live.write(.renameSpace(id: "s", name: "mine"), in: layout)
        try await Task.sleep(for: .milliseconds(100))
        let waiting = try await Self.calls(transport)
        XCTAssertEqual(waiting.map(\.method), Self.reads(2) + ["doc.set"])

        await transport.serve(CoreTest.reply(4, #"{"version":8}"#))
        let calls = try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set", "doc.set"])
        XCTAssertEqual(calls.last?.params, #"{"name":"herdr-app","value":\#(Self.renamedBoth),"version":8}"#)
        await transport.serve(CoreTest.reply(5, #"{"version":9}"#))
        let outcomes = await [first, second]
        XCTAssertEqual(outcomes, [.written, .written])
        let state = try await watcher.state { $0.document?.version == 9 }
        XCTAssertEqual(state.document?.spaces.map(\.name), ["mine"])
    }

    /// A write core doesn't answer, or answers in a way Remux can't read, after which core holds the layout as it was,
    /// is dropped with the desktop's notice (app `window.rs` `documents_updated`): the screen shows what core holds,
    /// and says the edit isn't in it. The connection goes on.
    func testAnUnansweredWriteTheLayoutDoesntHoldIsDropped() async throws {
        for unreadable in [false, true] {
            let clock = ManualClock()
            let (transport, watcher, live) = try await following(version: 7, Self.tabbed, clock: clock)
            let layout = try Self.layout(7, Self.tabbed)
            async let outcome = live.write(.renameTab(id: "t", name: "build"), in: layout)
            try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set"])
            if unreadable {
                await transport.serve(CoreTest.reply(4, #"{"version":"eight"}"#))
            } else {
                clock.advance(by: .seconds(11))
            }
            try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set", "doc.get"])
            await transport.serve(CoreTest.reply(5, Self.result(version: 7, Self.tabbed)))
            let dropped = await outcome
            XCTAssertEqual(dropped, .changedElsewhere, "unreadable: \(unreadable)")
            let state = try await watcher.state { _ in true }
            XCTAssertEqual(state.document?.version, 7)
            XCTAssertEqual(state.document?.spaces.first?.tabs.first?.name, "")
        }
    }

    /// An edit waiting while a read brings another screen's layout is dropped unwritten, as the desktop drops what it
    /// hasn't sent when a read replaces its layout, and says the layout changed elsewhere.
    func testAnEditOvertakenByAnotherScreensLayoutIsntWritten() async throws {
        let (transport, watcher, live) = try await following(version: 7, Self.tabbed)
        await transport.serve(CoreTest.frame(3, Self.docEvent(8)))
        try await Self.waitForCalls(transport, Self.reads(3))
        let layout = try Self.layout(7, Self.tabbed)
        async let outcome = live.write(.renameTab(id: "t", name: "build"), in: layout)
        await transport.serve(CoreTest.reply(4, Self.result(version: 8, Self.elsewhere)))
        let dropped = await outcome
        XCTAssertEqual(dropped, .changedElsewhere)
        let state = try await watcher.state { $0.document?.version == 8 }
        XCTAssertEqual(state.document?.spaces.map(\.name), ["play"])
        try await Task.sleep(for: .milliseconds(100))
        let calls = try await Self.calls(transport)
        XCTAssertEqual(calls.map(\.method), Self.reads(3))
    }

    /// An edit overtaken by a layout that holds it already says nothing, and writes nothing.
    func testAnEditOvertakenByALayoutHoldingItIsWritten() async throws {
        let (transport, _, live) = try await following(version: 7, Self.tabbed)
        await transport.serve(CoreTest.frame(3, Self.docEvent(8)))
        try await Self.waitForCalls(transport, Self.reads(3))
        await transport.serve(CoreTest.reply(4, Self.result(version: 8, Self.renamedTab)))
        let layout = try Self.layout(7, Self.tabbed)
        let outcome = await live.write(.renameTab(id: "t", name: "build"), in: layout)
        XCTAssertEqual(outcome, .written)
        try await Task.sleep(for: .milliseconds(100))
        let calls = try await Self.calls(transport)
        XCTAssertEqual(calls.map(\.method), Self.reads(3))
    }

    /// A read that finds the version the edit was made in overtakes nothing: the edit is written at that version.
    func testAnEditWaitingBehindAReadOfItsOwnVersionIsWritten() async throws {
        let (transport, _, live) = try await following(version: 7, Self.tabbed)
        await transport.serve(CoreTest.frame(3, Self.docEvent(8)))
        try await Self.waitForCalls(transport, Self.reads(3))
        let layout = try Self.layout(7, Self.tabbed)
        async let outcome = live.write(.renameTab(id: "t", name: "build"), in: layout)
        await transport.serve(CoreTest.reply(4, Self.result(version: 7, Self.tabbed)))
        let calls = try await Self.waitForCalls(transport, Self.reads(3) + ["doc.set"])
        XCTAssertEqual(calls.last?.params, #"{"name":"herdr-app","value":\#(Self.renamedTab),"version":7}"#)
        await transport.serve(CoreTest.reply(5, #"{"version":8}"#))
        let written = await outcome
        XCTAssertEqual(written, .written)
    }

    /// Terminal t3, started for a new tab n of space s, placed in that tab after t, and that tab in `tabbed` and in
    /// `elsewhere`.
    private static let started = HerdrCoreCloseTests.record("t3", labels: [HerdrCoreLabel.space: "s", HerdrCoreLabel.tab: "n"])
    private static let placement = HerdrCoreLayoutDocument.Edit.place(terminal: "t3", pane: "p", in: .tab(id: "n", name: "", space: "s", after: "t"))
    private static let placedTab = #"{"id":"n","name":"","root":{"id":"n","type":"row","children":[{"id":"p","type":"block","content":{"terminal":"t3"}}]}}"#
    private static let placed = tabbed.replacingOccurrences(of: #""type":"row"}}]"#, with: #""type":"row"}},\#(placedTab)]"#)
    private static let placedElsewhere = elsewhere.replacingOccurrences(of: #""type":"row"}}]"#, with: #""type":"row"}},\#(placedTab)]"#)

    /// A terminal's placement overtaken by another screen's layout is made in that layout and written at its version:
    /// dropped, the terminal would stay where its labels place it.
    func testAPlacementOvertakenByAnotherScreensLayoutIsWrittenInIt() async throws {
        let (transport, watcher, live) = try await following(version: 7, Self.tabbed, extra: [Self.started])
        await transport.serve(CoreTest.frame(3, Self.docEvent(8)))
        try await Self.waitForCalls(transport, Self.reads(3))
        let layout = try Self.layout(7, Self.tabbed)
        async let outcome = live.write(Self.placement, in: layout)
        await transport.serve(CoreTest.reply(4, Self.result(version: 8, Self.elsewhere)))
        let calls = try await Self.waitForCalls(transport, Self.reads(3) + ["doc.set"])
        XCTAssertEqual(calls.last?.params, #"{"name":"herdr-app","value":\#(Self.placedElsewhere),"version":8}"#)
        await transport.serve(CoreTest.reply(5, #"{"version":9}"#))
        let written = await outcome
        XCTAssertEqual(written, .written)
        let state = try await watcher.state { $0.document?.version == 9 }
        XCTAssertEqual(state.document?.spaces.first?.tabs.map(\.id), ["t", "n"])
    }

    /// A placement core refuses as written at a version the layout is no longer at is made again in the layout core
    /// holds then, and written at its version.
    func testAPlacementInAConflictIsMadeAgainInTheLayoutCoreHolds() async throws {
        let (transport, watcher, live) = try await following(version: 7, Self.tabbed, extra: [Self.started])
        let layout = try Self.layout(7, Self.tabbed)
        async let outcome = live.write(Self.placement, in: layout)
        let first = try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set"])
        XCTAssertEqual(first.last?.params, #"{"name":"herdr-app","value":\#(Self.placed),"version":7}"#)
        await transport.serve(CoreTest.frame(0, Self.conflict(4)))
        try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set", "doc.get"])
        await transport.serve(CoreTest.reply(5, Self.result(version: 9, Self.elsewhere)))
        let calls = try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set", "doc.get", "doc.set"])
        XCTAssertEqual(calls.last?.params, #"{"name":"herdr-app","value":\#(Self.placedElsewhere),"version":9}"#)
        await transport.serve(CoreTest.reply(6, #"{"version":10}"#))
        let written = await outcome
        XCTAssertEqual(written, .written)
        let state = try await watcher.state { $0.document?.version == 10 }
        XCTAssertEqual(state.document?.spaces.map(\.name), ["play"])
    }

    /// A placement core doesn't answer in time isn't written again, as no write is: it may have landed under the layout
    /// read after it.
    func testAnUnansweredPlacementIsntWrittenAgain() async throws {
        let clock = ManualClock()
        let (transport, _, live) = try await following(version: 7, Self.tabbed, clock: clock, extra: [Self.started])
        let layout = try Self.layout(7, Self.tabbed)
        async let outcome = live.write(Self.placement, in: layout)
        try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set"])
        clock.advance(by: .seconds(11))
        try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set", "doc.get"])
        await transport.serve(CoreTest.reply(5, Self.result(version: 8, Self.elsewhere)))
        let landed = await outcome
        XCTAssertEqual(landed, .changedElsewhere)
        try await Task.sleep(for: .milliseconds(100))
        let calls = try await Self.calls(transport)
        XCTAssertEqual(calls.map(\.method), Self.reads(2) + ["doc.set", "doc.get"])
    }

    /// A placement is written only while its terminal runs and is labelled for the tab it goes in, as the desktop
    /// adopts only such a one (app `window.rs` `adoptable`): not made again after a conflict once another screen
    /// closed or parked it, nor written at all once its program ended.
    func testAPlacementIsWrittenOnlyWhileItsTerminalRunsAndIsLabelledThere() async throws {
        for change in ["closed", "parked"] {
            let started = HerdrCoreCloseTests.record("t3", labels: [HerdrCoreLabel.space: "s", HerdrCoreLabel.tab: "b"])
            let adopted = Self.twoTabs.replacingOccurrences(
                of: #""id":"p2","type":"block"}]"#,
                with: #""id":"p2","type":"block"},{"content":{"terminal":"t3"},"id":"p3","type":"block"}]"#
            )
            let (transport, watcher, live) = try await following(version: 7, adopted, extra: [started])
            let split = HerdrCoreLayoutDocument.Edit.place(terminal: "t3", pane: "new", in: .split(pane: "p2", axis: .column, container: "c"))
            let layout = try Self.layout(7, adopted)
            async let outcome = live.write(split, in: layout)
            let written = Self.reads(2) + ["doc.set"]
            try await Self.waitForCalls(transport, written)
            await transport.serve(CoreTest.frame(0, Self.conflict(4)))
            try await Self.waitForCalls(transport, written + ["doc.get"])
            if change == "parked" {
                let labels = #"{"jsonrpc":"2.0","method":"event","params":{"data":{"labels":{}},"seq":6,"terminal":"t3","type":"labels"}}"# + "\n"
                await transport.serve(CoreTest.frame(3, labels))
                _ = try await watcher.state { $0.terminals["t3"]?.labels.isEmpty == true }
            } else {
                await transport.serve(CoreTest.frame(3, Self.finished("t3", seq: 6)))
                _ = try await watcher.state { $0.terminals["t3"]?.isLive == false }
            }
            // Another screen took its pane out.
            await transport.serve(CoreTest.reply(5, Self.result(version: 8, Self.twoTabs)))
            let placed = await outcome
            XCTAssertEqual(placed, .notFound, change)
            let state = try await watcher.state { $0.document?.version == 8 }
            XCTAssertEqual(state.document?.spaces.first?.tabs.last?.root.terminals, ["t2"], change)
            try await Task.sleep(for: .milliseconds(100))
            let calls = try await Self.calls(transport)
            XCTAssertEqual(calls.map(\.method), written + ["doc.get"], change)
            live.end()
        }

        let ended = HerdrCoreCloseTests.record("t3", state: "finished", reason: "exited", labels: [HerdrCoreLabel.space: "s", HerdrCoreLabel.tab: "n"])
        let (transport, _, live) = try await following(version: 7, Self.tabbed, extra: [ended])
        let placed = await live.write(Self.placement, in: try Self.layout(7, Self.tabbed))
        XCTAssertEqual(placed, .notFound)
        XCTAssertNil(HerdrCoreScreenModel.message(placed))
        try await Task.sleep(for: .milliseconds(100))
        let calls = try await Self.calls(transport)
        XCTAssertEqual(calls.map(\.method), Self.reads(2))
    }

    /// An edit that leaves the layout as it is isn't written, as the desktop writes only a layout that differs from the
    /// one stored, and says nothing.
    func testAnEditThatChangesNothingIsntWritten() async throws {
        let (transport, _, live) = try await following(version: 7, Self.tabbed)
        let layout = try Self.layout(7, Self.tabbed)
        let unnamed = await live.write(.renameTab(id: "t", name: " "), in: layout)
        let same = await live.write(.renameSpace(id: "s", name: "work "), in: layout)
        XCTAssertEqual([unnamed, same], [.unchanged, .unchanged])
        XCTAssertNil(HerdrCoreScreenModel.message(.unchanged))
        try await Task.sleep(for: .milliseconds(100))
        let calls = try await Self.calls(transport)
        XCTAssertEqual(calls.map(\.method), Self.reads(2))
    }

    /// An edit of what isn't in the layout isn't written.
    func testAnEditOfWhatIsntThereIsntWritten() async throws {
        let (transport, _, live) = try await following(version: 7, Self.tabbed)
        let layout = try Self.layout(7, Self.tabbed)
        let outcome = await live.write(.renameTab(id: "gone", name: "x"), in: layout)
        XCTAssertEqual(outcome, .notFound)
        try await Task.sleep(for: .milliseconds(100))
        let calls = try await Self.calls(transport)
        XCTAssertEqual(calls.map(\.method), Self.reads(2))
    }

    /// A write the connection ends under, or one asked after, is ended: the next connection's read says what core holds.
    func testAWriteTheConnectionEndsUnderIsEnded() async throws {
        let (transport, watcher, live) = try await following(version: 7, Self.tabbed)
        let layout = try Self.layout(7, Self.tabbed)
        async let outcome = live.write(.renameTab(id: "t", name: "build"), in: layout)
        try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set"])
        await transport.finishServing()
        let ended = await outcome
        XCTAssertEqual(ended, .ended)
        _ = try await watcher.end()
        let after = await live.write(.renameTab(id: "t", name: "x"), in: layout)
        XCTAssertEqual(after, .ended)
    }

    // MARK: - Closing

    /// Space s: tab a holds t1, tab b holds t2.
    private static let twoTabs = #"{"spaces":[{"id":"s","name":"work","tabs":[{"id":"a","name":"","root":{"children":[{"content":{"terminal":"t1"},"id":"p1","type":"block"}],"id":"a","type":"row"}},{"id":"b","name":"","root":{"children":[{"content":{"terminal":"t2"},"id":"p2","type":"block"}],"id":"b","type":"row"}}]}]}"#
    private static let oneTab = #"{"spaces":[{"id":"s","name":"work","tabs":[{"id":"b","name":"","root":{"children":[{"content":{"terminal":"t2"},"id":"p2","type":"block"}],"id":"b","type":"row"}}]}]}"#

    /// A close agreed to is worked out again and takes its part out of the layout first; once core holds that, each of
    /// its terminals is asked to end, once, and leaves the listing in the same state as its tab.
    func testACloseWritesTheLayoutThenEndsItsTerminalsOnce() async throws {
        let (transport, watcher, live) = try await following(version: 7, Self.twoTabs)
        let asked = try HerdrCoreClosePlan(.tab(id: "a", holding: "t1"), in: try await watcher.state { _ in true })
        async let outcome = live.close(asked)
        let written = try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set"])
        XCTAssertEqual(written.last?.params, #"{"name":"herdr-app","value":\#(Self.oneTab),"version":7}"#)
        try await Task.sleep(for: .milliseconds(100))
        let beforeAnswer = try await Self.calls(transport)
        XCTAssertEqual(beforeAnswer.map(\.method), Self.reads(2) + ["doc.set"], "a kill went before core held the layout")

        await transport.serve(CoreTest.reply(4, #"{"version":8}"#))
        let killed = try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set", "terminal.kill"])
        XCTAssertEqual(killed.last?.params, #"{"terminal":"t1"}"#)
        let closing = try await watcher.state { $0.document?.version == 8 }
        XCTAssertEqual(closing.closing, ["t1"])
        XCTAssertEqual(HerdrCoreListing(core: "c", live: closing, home: nil).spaces.map { $0.tabs.map(\.terminals) }, [[["t2"]]])

        await transport.serve(CoreTest.reply(5, HerdrCoreTerminalsTests.record("t1", state: "finished")))
        let done = await outcome
        XCTAssertEqual(done, .closed(asked, refused: [:]))
        await transport.serve(CoreTest.frame(3, Self.finished("t1", seq: 6)))
        let ended = try await watcher.state { $0.terminals["t1"]?.isLive == false }
        XCTAssertEqual(ended.closing, [], "a terminal that ended stays closing")
    }

    /// A space's close names the session it takes off in the state that takes the layout without the space, until
    /// core has answered its kills, and its answer names the plan carried out.
    func testASpacesCloseNamesTheSessionItTookOffUntilItsKillsAreAnswered() async throws {
        let (transport, watcher, live) = try await following(version: 7, Self.twoTabs)
        let asked = try HerdrCoreClosePlan(.space("s"), in: try await watcher.state { _ in true })
        XCTAssertEqual(asked.place, .space("s"))
        async let outcome = live.close(asked)
        try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set"])
        await transport.serve(CoreTest.reply(4, #"{"version":8}"#))
        let taken = try await watcher.state { $0.document?.version == 8 }
        XCTAssertEqual(taken.closed, [.space("s")])
        XCTAssertEqual(taken.closing, ["t1", "t2"])
        try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set", "terminal.kill", "terminal.kill"])
        await transport.serve(CoreTest.reply(5, HerdrCoreTerminalsTests.record("t1", state: "finished")))
        await transport.serve(CoreTest.reply(6, HerdrCoreTerminalsTests.record("t2", state: "finished")))
        let done = await outcome
        XCTAssertEqual(done, .closed(asked, refused: [:]))
        _ = try await watcher.state { $0.closed.isEmpty }
    }

    /// A kill core doesn't answer in time isn't asked again: the terminal is listed again where it is, and core's
    /// events say whether it ended after all.
    func testAnUnansweredKillIsntAskedAgain() async throws {
        let clock = ManualClock()
        let (transport, watcher, live) = try await following(version: 7, Self.twoTabs, clock: clock)
        let asked = try HerdrCoreClosePlan(.tab(id: "a", holding: "t1"), in: try await watcher.state { _ in true })
        async let outcome = live.close(asked)
        try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set"])
        await transport.serve(CoreTest.reply(4, #"{"version":8}"#))
        try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set", "terminal.kill"])
        _ = try await watcher.state { $0.closing == ["t1"] }
        clock.advance(by: .seconds(11))
        let done = await outcome
        XCTAssertEqual(done, .closed(asked, refused: [:]))
        _ = try await watcher.state { $0.closing.isEmpty }
        try await Task.sleep(for: .milliseconds(100))
        let calls = try await Self.calls(transport)
        XCTAssertEqual(calls.map(\.method), Self.reads(2) + ["doc.set", "terminal.kill"])
    }

    /// A kill core refuses is said, and its terminal listed again.
    func testARefusedKillIsSaid() async throws {
        let (transport, watcher, live) = try await following(version: 7, Self.twoTabs)
        let asked = try HerdrCoreClosePlan(.tab(id: "a", holding: "t1"), in: try await watcher.state { _ in true })
        async let outcome = live.close(asked)
        try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set"])
        await transport.serve(CoreTest.reply(4, #"{"version":8}"#))
        try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set", "terminal.kill"])
        await transport.serve(CoreTest.frame(0, #"{"error":{"code":-32000,"data":{"hint":"","kind":"internal"},"message":"no"},"id":5,"jsonrpc":"2.0"}"#))
        let done = await outcome
        XCTAssertEqual(done, .closed(asked, refused: ["t1": HerdrCoreCallError(code: -32000, kind: "internal", message: "no", hint: "")]))
        let state = try await watcher.state { $0.closing.isEmpty }
        XCTAssertEqual(state.document?.version, 8)
    }

    /// Worked out again, a close that would now end more than the person agreed to changes nothing.
    func testACloseThatGrewSinceItWasAskedChangesNothing() async throws {
        let (transport, watcher, live) = try await following(version: 7, Self.twoTabs)
        var before = try await watcher.state { _ in true }
        before.document = try Self.layout(6, #"{"spaces":[{"id":"s","name":"work","tabs":[{"id":"a","name":"","root":{"children":[{"content":{"terminal":"t1"},"id":"p1","type":"block"}],"id":"a","type":"row"}}]}]}"#)
        let asked = try HerdrCoreClosePlan(.space("s"), in: before)
        XCTAssertEqual(asked.ends, ["t1"])
        let outcome = await live.close(asked)
        guard case .grown(let plan) = outcome else { return XCTFail("closed \(outcome)") }
        XCTAssertEqual(plan.ends, ["t1", "t2"])
        try await Task.sleep(for: .milliseconds(100))
        let calls = try await Self.calls(transport)
        XCTAssertEqual(calls.map(\.method), Self.reads(2))
    }

    /// A layout changed elsewhere before the close's write ends nothing.
    func testAConflictEndsNothing() async throws {
        let (transport, watcher, live) = try await following(version: 7, Self.twoTabs)
        let asked = try HerdrCoreClosePlan(.tab(id: "a", holding: "t1"), in: try await watcher.state { _ in true })
        async let outcome = live.close(asked)
        try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set"])
        await transport.serve(CoreTest.frame(0, Self.conflict(4)))
        try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set", "doc.get"])
        await transport.serve(CoreTest.reply(5, Self.result(version: 9, Self.twoTabs.replacingOccurrences(of: #""name":"work""#, with: #""name":"play""#))))
        let done = await outcome
        XCTAssertEqual(done, .notWritten(.changedElsewhere))
        try await Task.sleep(for: .milliseconds(100))
        let calls = try await Self.calls(transport)
        XCTAssertEqual(calls.map(\.method), Self.reads(2) + ["doc.set", "doc.get"])
        let state = try await watcher.state { _ in true }
        XCTAssertEqual(state.closing, [])
    }

    /// After a conflict, core holding the layout the close meant to write is another screen's doing, which may have
    /// taken the pane out to keep its program running, as parking does: nothing is ended, and the screen says the
    /// layout changed elsewhere.
    func testAConflictWhoseLayoutMatchesEndsNothing() async throws {
        let (transport, watcher, live) = try await following(version: 7, Self.twoTabs)
        let asked = try HerdrCoreClosePlan(.tab(id: "a", holding: "t1"), in: try await watcher.state { _ in true })
        async let outcome = live.close(asked)
        try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set"])
        await transport.serve(CoreTest.frame(0, Self.conflict(4)))
        try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set", "doc.get"])
        await transport.serve(CoreTest.reply(5, Self.result(version: 9, Self.oneTab)))
        try await Task.sleep(for: .milliseconds(100))
        let calls = try await Self.calls(transport)
        XCTAssertEqual(calls.map(\.method), Self.reads(2) + ["doc.set", "doc.get"])
        // A kill that went anyway is answered, so the close can finish and say what came of it.
        if calls.contains(where: { $0.method == "terminal.kill" }) { await transport.serve(CoreTest.reply(6, "{}")) }
        let done = await outcome
        XCTAssertEqual(done, .notWritten(.changedElsewhere))
        let state = try await watcher.state { $0.document?.version == 9 }
        XCTAssertEqual(state.closing, [])
    }

    /// A close's write whose answer was lost ends nothing, even when the layout read back is the one it meant: that
    /// may be another screen's, as a conflict that comes late shows. What core holds is shown, and the screen claims
    /// nothing.
    func testAnUnansweredCloseWriteEndsNothingWhateverTheLayoutHolds() async throws {
        // Read back as the close meant it, which a late conflict leaves with another screen's Park, and otherwise.
        for readBack in [Self.oneTab, Self.twoTabs] {
            let clock = ManualClock()
            let (transport, watcher, live) = try await following(version: 7, Self.twoTabs, clock: clock)
            let asked = try HerdrCoreClosePlan(.tab(id: "a", holding: "t1"), in: try await watcher.state { _ in true })
            async let outcome = live.close(asked)
            try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set"])
            clock.advance(by: .seconds(11))
            try await Self.waitForCalls(transport, Self.reads(2) + ["doc.set", "doc.get"])
            await transport.serve(CoreTest.frame(0, Self.conflict(4)))
            await transport.serve(CoreTest.reply(5, Self.result(version: 8, readBack)))
            try await Task.sleep(for: .milliseconds(100))
            let calls = try await Self.calls(transport)
            XCTAssertEqual(calls.map(\.method), Self.reads(2) + ["doc.set", "doc.get"])
            // A kill that went anyway is answered, so the close can finish and say what came of it.
            if calls.contains(where: { $0.method == "terminal.kill" }) { await transport.serve(CoreTest.reply(6, "{}")) }
            let done = await outcome
            XCTAssertEqual(done, .notWritten(.unanswered), "nothing is claimed of a close core never answered")
            let state = try await watcher.state { $0.document?.version == 8 }
            XCTAssertEqual(state.closing, [])
        }
    }

    /// A terminal its labels placed, which the layout doesn't hold, ends without a write.
    func testATerminalTheLayoutDoesntHoldEndsWithoutAWrite() async throws {
        let labelled = HerdrCoreCloseTests.record("t3", labels: ["herdr.space": "s", "herdr.tab": "b"])
        let (transport, watcher, live) = try await following(version: 7, Self.twoTabs, extra: [labelled])
        let asked = try HerdrCoreClosePlan(.pane("t3"), in: try await watcher.state { _ in true })
        XCTAssertNil(asked.edit)
        async let outcome = live.close(asked)
        let killed = try await Self.waitForCalls(transport, Self.reads(2) + ["terminal.kill"])
        XCTAssertEqual(killed.last?.params, #"{"terminal":"t3"}"#)
        await transport.serve(CoreTest.reply(4, HerdrCoreTerminalsTests.record("t3", state: "finished")))
        let done = await outcome
        XCTAssertEqual(done, .closed(asked, refused: [:]))
    }

    /// A close asked once the subscription has ended sends nothing, and says it couldn't ask.
    func testACloseAskedAfterTheSubscriptionEndedSendsNothing() async throws {
        let (transport, watcher, live) = try await following(version: 7, Self.twoTabs)
        let asked = try HerdrCoreClosePlan(.tab(id: "a", holding: "t1"), in: try await watcher.state { _ in true })
        live.end()
        _ = try await watcher.end()
        let outcome = await live.close(asked)
        XCTAssertEqual(outcome, .refused(.disconnected))
        try await Task.sleep(for: .milliseconds(100))
        let calls = try await Self.calls(transport)
        XCTAssertEqual(calls.map(\.method), Self.reads(2))
    }

    private static func finished(_ terminal: String, seq: UInt64) -> String {
        #"{"jsonrpc":"2.0","method":"event","params":{"data":{"reason":"killed"},"seq":\#(seq),"terminal":"\#(terminal)","type":"finished"}}"# + "\n"
    }

    // MARK: - The end

    func testTheStreamEndsWithTheConnectionsReason() async throws {
        let (transport, watcher, _) = try await following(version: 1, Self.first)
        await transport.serve(Array(CoreTest.frame(3, Self.docEvent(6)).prefix(5)))
        await transport.finishServing()
        let end = try await watcher.end()
        XCTAssertEqual(end as? HerdrCoreConnectionError, .wire(.truncated))
    }

    func testARefusedSubscriptionEndsTheStreamWithNoReadAfterIt() async throws {
        let (transport, connection) = try await opened()
        let watcher = Watcher(try await HerdrCoreLive.follow(connection).states)
        try await Self.waitForCalls(transport, Self.reads(1))
        await transport.serve(CoreTest.frame(0, #"{"error":{"code":-32000,"data":{"hint":"","kind":"internal"},"message":"no"},"id":1,"jsonrpc":"2.0"}"#))
        let end = try await watcher.end()
        XCTAssertEqual(end as? HerdrCoreCallError, HerdrCoreCallError(code: -32000, kind: "internal", message: "no", hint: ""))
        try await Task.sleep(for: .milliseconds(100))
        let calls = try await Self.calls(transport)
        XCTAssertEqual(calls.map(\.method), Self.reads(1))
    }

    func testEndingTheIterationClosesTheEventsChannel() async throws {
        let (transport, watcher, _) = try await following(version: 1, Self.first)
        watcher.task.cancel()
        let frames = try await CoreTest.waitForWritten(transport) { $0.contains(.close(3)) }
        XCTAssertEqual(frames.filter { $0.kind == .close }, [.close(3)])
    }

    /// Ending a subscription closes its events channel and finishes its states without an error, while the connection
    /// goes on; an edit asked after it is ended.
    func testEndingASubscriptionClosesItsChannelAndFinishesItsStates() async throws {
        let (transport, watcher, live) = try await following(version: 7, Self.tabbed)
        live.end()
        let frames = try await CoreTest.waitForWritten(transport) { $0.contains(.close(3)) }
        XCTAssertEqual(frames.filter { $0.kind == .close }, [.close(3)])
        let end = try await watcher.end()
        XCTAssertNil(end)
        let closed = await transport.isClosed
        XCTAssertFalse(closed, "the connection ended with the subscription")
        let after = await live.write(.renameTab(id: "t", name: "x"), in: try Self.layout(7, Self.tabbed))
        XCTAssertEqual(after, .ended)
    }

    /// A subscription ended before core answers it is closed once the answer comes, and the next one on the same
    /// connection follows core from its own snapshot.
    func testASubscriptionEndedBeforeItsAnswerIsClosedWhenTheAnswerComes() async throws {
        let (transport, connection) = try await opened()
        let first = try await HerdrCoreLive.follow(connection)
        let watcher = Watcher(first.states)
        try await Self.waitForCalls(transport, Self.reads(1))
        first.end()
        let end = try await watcher.end()
        XCTAssertNil(end)
        await transport.serve(Self.subscribed(seq: 5, terminals: ["t1"]))
        try await CoreTest.waitForWritten(transport) { $0.contains(.close(3)) }

        let second = Watcher(try await HerdrCoreLive.follow(connection).states)
        try await Self.waitForCalls(transport, Self.reads(1) + Self.reads(1))
        let records = HerdrCoreTerminalsTests.record("t2")
        await transport.serve(CoreTest.reply(3, #"{"channel":5,"seq":9,"terminals":[\#(records)]}"#)
            + CoreTest.reply(4, Self.result(version: 3, Self.first)))
        let state = try await second.state { $0.document != nil }
        XCTAssertEqual(state.terminals.live.map(\.address), ["t2"])
        let closes = try await CoreTest.writtenFrames(transport).filter { $0.kind == .close }
        XCTAssertEqual(closes, [.close(3)])
    }

    // MARK: - Helpers

    /// Closed when the test ends, so nothing it started, the manual clock's polling sleep included, outlives it.
    private func opened(clock: ManualClock = ManualClock()) async throws -> (FakeBridgeTransport, HerdrCoreConnection) {
        let transport = FakeBridgeTransport()
        let connection = HerdrCoreConnection(transport: transport, clock: clock)
        addTeardownBlock { await connection.close() }
        await transport.serve(try CoreTest.hello())
        _ = try await connection.open()
        return (transport, connection)
    }

    /// A stream subscribed with t1 and t2 live, whose two first reads found `document` at `version`.
    private func following(
        version: UInt64,
        _ document: String,
        clock: ManualClock = ManualClock(),
        extra: [String] = []
    ) async throws -> (FakeBridgeTransport, Watcher, HerdrCoreLive.Following) {
        let (transport, connection) = try await opened(clock: clock)
        let live = try await HerdrCoreLive.follow(connection)
        let watcher = Watcher(live.states)
        try await Self.waitForCalls(transport, Self.reads(1))
        let records = (["t1", "t2"].map { HerdrCoreTerminalsTests.record($0) } + extra).joined(separator: ",")
        await transport.serve(CoreTest.reply(1, #"{"channel":3,"seq":5,"terminals":[\#(records)]}"#)
            + CoreTest.reply(2, Self.result(version: version, document)))
        _ = try await watcher.state { $0.document?.version == version }
        try await Self.waitForCalls(transport, Self.reads(2))
        await transport.serve(CoreTest.reply(3, Self.result(version: version, document)))
        return (transport, watcher, live)
    }

    private static func layout(_ version: UInt64, _ value: String) throws -> HerdrCoreLayoutDocument {
        try HerdrCoreLayoutDocument(value: HerdrCoreJSON(parsing: Array(value.utf8)), version: version)
    }

    /// The methods called: the subscription, then `count` reads of the document.
    private static func reads(_ count: Int) -> [String] {
        ["events.subscribe"] + Array(repeating: "doc.get", count: count)
    }

    private static func subscribed(seq: UInt64, terminals: [String]) -> [UInt8] {
        let records = terminals.map { HerdrCoreTerminalsTests.record($0) }.joined(separator: ",")
        return CoreTest.reply(1, #"{"channel":3,"seq":\#(seq),"terminals":[\#(records)]}"#)
    }

    private static func result(version: UInt64, _ value: String) -> String {
        #"{"value":\#(value),"version":\#(version)}"#
    }

    /// Core's refusal of a write at a version the document is no longer at (core `api/doc.rs` `doc_set`).
    private static func conflict(_ id: UInt64) -> String {
        #"{"error":{"code":-32000,"data":{"hint":"read doc.get and retry with its version","kind":"conflict"},"message":"document \"herdr-app\" is at version 9, not 7"},"id":\#(id),"jsonrpc":"2.0"}"#
    }

    private static func docEvent(_ seq: UInt64) -> String {
        #"{"jsonrpc":"2.0","method":"event","params":{"data":{"name":"herdr-app","version":\#(seq)},"seq":\#(seq),"type":"doc"}}"# + "\n"
    }

    private struct Call {
        let method: String
        /// As written.
        let params: String
    }

    /// Every call written after the hello, in order.
    private static func calls(_ transport: FakeBridgeTransport) async throws -> [Call] {
        try await CoreTest.writtenFrames(transport).filter { $0.channel == 0 && $0.kind == .data }.map {
            let request = try HerdrCoreJSON(parsing: $0.payload)
            guard case .string(let method)? = request["method"], let params = request["params"] else { throw Watcher.NotYet() }
            return Call(method: method, params: String(decoding: params.bytes, as: UTF8.self))
        }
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
