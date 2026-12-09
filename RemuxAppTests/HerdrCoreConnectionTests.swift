import Foundation
import Synchronization
import XCTest
@testable import Remux

/// One framed connection to core over an in-memory bridge: the recorded 0.1.22 conversation replayed, and made-up
/// streams for what a recording can't hold on demand.
final class HerdrCoreConnectionTests: XCTestCase {
    /// Long enough that no outcome depends on scheduling delays.
    private let relaxed = HerdrCoreConnection.Timing(reply: .seconds(60), subscription: .seconds(60))

    // MARK: - Opening

    func testTheOpeningWriteCarriesTheHelloThenTheQueuedCalls() async throws {
        let transport = FakeBridgeTransport()
        let connection = HerdrCoreConnection(transport: transport, timing: relaxed)
        let list = try await connection.call("terminal.list", HerdrCoreNoParams(), returning: CoreTestNamed.self)
        let subscription = try await connection.subscribe(snapshot: CoreTestSnapshot.self, event: CoreTestEvent.self)
        await transport.serve(try CoreTest.hello())
        let hello = try await connection.open()
        XCTAssertEqual(hello.version, "0.1.22")

        let opening = try await transport.written(0)
        XCTAssertEqual(opening, HerdrCoreWire.hello
            + CoreTest.frame(0, #"{"id":1,"jsonrpc":"2.0","method":"terminal.list","params":{}}"#)
            + CoreTest.frame(0, #"{"id":2,"jsonrpc":"2.0","method":"events.subscribe","params":{}}"#))

        await transport.serve(CoreTest.reply(1, #"{"name":"list"}"#))
        let listed = try await list.value
        XCTAssertEqual(listed.name, "list")
        let doc = try await connection.call("doc.get", CoreTestNamed(name: "herdr-app"), returning: CoreTestNamed.self)
        let next = try await transport.written(1)
        XCTAssertEqual(next, CoreTest.frame(0, #"{"id":3,"jsonrpc":"2.0","method":"doc.get","params":{"name":"herdr-app"}}"#))
        await transport.finishServing()
        await Self.assertThrows(HerdrCoreConnectionError.closed) { _ = try await doc.value }
        await Self.assertThrows(HerdrCoreConnectionError.closed) { _ = try await subscription.value }
    }

    func testGivingUpOnTheOpeningEndsTheConnection() async throws {
        let transport = FakeBridgeTransport()
        let ends = EndRecorder()
        let connection = HerdrCoreConnection(transport: transport, timing: relaxed, onEnd: ends.record)
        let list = try await connection.call("terminal.list", HerdrCoreNoParams(), returning: CoreTestNamed.self)
        let opening = Task { try await connection.open() }
        _ = try await transport.written(0)
        opening.cancel()
        await Self.assertThrows(CancellationError.self) { _ = try await opening.value }
        await Self.assertThrows(HerdrCoreConnectionError.closed) { _ = try await list.value }
        let closes = await transport.closes
        XCTAssertEqual(closes, [.givenUpWhileOpening])
        // Joins the teardown, which reports the end last.
        await connection.close()
        XCTAssertEqual(ends.reasons, [.closed])
    }

    func testARefusedHelloFailsTheOpenAndTheQueuedCalls() async throws {
        let transport = FakeBridgeTransport()
        let ends = EndRecorder()
        let connection = HerdrCoreConnection(transport: transport, timing: relaxed, onEnd: ends.record)
        let list = try await connection.call("terminal.list", HerdrCoreNoParams(), returning: CoreTestNamed.self)
        await transport.serve(Array((#"{"error":{"code":-32000,"data":{"hint":"this core speaks generation 2","kind":"unsupported_generation"},"message":"protocol generation 1 not supported"},"id":0,"jsonrpc":"2.0"}"# + "\n").utf8))
        let refusal = HerdrCoreConnectionError.refused(HerdrCoreCallError(
            code: -32000, kind: "unsupported_generation", message: "protocol generation 1 not supported", hint: "this core speaks generation 2"
        ))
        await Self.assertThrows(refusal) { _ = try await connection.open() }
        await Self.assertThrows(refusal) { _ = try await list.value }
        let closes = await transport.closes
        XCTAssertEqual(closes, [.finished])
        // Joins the teardown, which reports the end last.
        await connection.close()
        XCTAssertEqual(ends.reasons, [refusal])
    }

    func testAHelloMustAnswerItsIdAndOfferWhatRemuxCalls() async throws {
        let cases: [([UInt8], String)] = [
            (try CoreTest.hello(id: 3), "its first reply isn't the hello's"),
            (try CoreTest.hello { $0["methods"] = ($0["methods"] as? [String] ?? []).filter { $0 != "events.subscribe" } }, "it lacks events.subscribe"),
        ]
        for (line, reason) in cases {
            let transport = FakeBridgeTransport()
            let connection = HerdrCoreConnection(transport: transport, timing: relaxed)
            await transport.serve(line)
            await Self.assertThrows(HerdrCoreConnectionError.incompatible(reason)) { _ = try await connection.open() }
        }
    }

    // MARK: - The recorded conversation

    /// The recording's two attaches and its subscription, made once the hello has answered, with every frame where
    /// core sent it, whatever the read sizes. The recording numbered its hello 1; Remux numbers it 0, so its ids are
    /// read one lower.
    func testReplaysTheRecordedConversationTheSameWhateverTheReadSizes() async throws {
        let recording = try CoreRecording.load()
        let stream = try Self.numberedFromZero(recording)
        let hello = recording.expected.server.lines[0].length
        let whole = try await replay(stream, helloLength: hello, inChunksOf: stream.count)
        for size in [1, 7, 64] {
            let chunked = try await replay(stream, helloLength: hello, inChunksOf: size)
            XCTAssertEqual(chunked, whole, "read \(size) bytes at a time")
        }

        let payloads = recording.expected.server.frames.map(\.bytes)
        let first = CoreTestAttachReply(channel: 1, terminal: .init(address: "t1", cols: 60, rows: 12), automaticInput: true, resizeNotifications: false)
        let recorded = recording.expected.hello
        XCTAssertEqual(whole, Replayed(
            version: recorded.version,
            core: HerdrCoreHello.Core(id: recorded.core_id, name: recorded.core_name),
            methods: Set(recorded.methods),
            attaches: [first, CoreTestAttachReply(channel: 2, terminal: first.terminal, automaticInput: true, resizeNotifications: false)],
            streams: [
                [.data(payloads[1]), .closed(nil)],
                [.data(payloads[4]), .data(payloads[5]), .data(payloads[6]), .data(payloads[7]), .data(payloads[10]), .closed(nil)],
            ],
            snapshot: CoreTestSnapshot(seq: 5, terminals: [.init(address: "t1")]),
            notifications: [
                .event(CoreTestEvent(seq: 6, type: "size", terminal: "t1")),
                .event(CoreTestEvent(seq: 7, type: "size", terminal: "t1")),
            ],
            notificationsEnd: .closed,
            ends: [.closed],
            closes: [.finished]
        ))
    }

    private struct Replayed: Equatable {
        let version: String
        let core: HerdrCoreHello.Core
        let methods: Set<String>
        let attaches: [CoreTestAttachReply]
        let streams: [[HerdrCoreStreamEvent]]
        let snapshot: CoreTestSnapshot
        let notifications: [HerdrCoreNotification<CoreTestSnapshot, CoreTestEvent>]
        let notificationsEnd: HerdrCoreConnectionError?
        let ends: [HerdrCoreConnectionError]
        let closes: [HerdrBridgeCloseCause]
    }

    private func replay(_ stream: [UInt8], helloLength: Int, inChunksOf size: Int) async throws -> Replayed {
        let transport = FakeBridgeTransport()
        let ends = EndRecorder()
        let connection = HerdrCoreConnection(transport: transport, timing: relaxed, onEnd: ends.record)
        await transport.serve(Array(stream[..<helloLength]), inChunksOf: size)
        let hello = try await connection.open()
        let first = try await connection.attach(CoreTestAttachParams(terminal: "t1", cols: 60, rows: 12), returning: CoreTestAttachReply.self)
        let second = try await connection.attach(CoreTestAttachParams(terminal: "t1", cols: 60, rows: 12, history: 50), returning: CoreTestAttachReply.self)
        let subscribing = try await connection.subscribe(snapshot: CoreTestSnapshot.self, event: CoreTestEvent.self)
        await transport.serve(Array(stream[helloLength...]), inChunksOf: size)
        await transport.finishServing()
        let attaches = [try await first.value, try await second.value]
        let subscription = try await subscribing.value
        var streams: [[HerdrCoreStreamEvent]] = []
        for attachment in attaches {
            let (events, end) = try await Self.drain(attachment.events)
            XCTAssertNil(end, "a stream core closed finishes")
            streams.append(events)
        }
        let (notifications, notificationsEnd) = try await Self.drain(subscription.notifications)
        // Joins the teardown, which reports the end last.
        await connection.close()
        return Replayed(
            version: hello.version,
            core: hello.core,
            methods: hello.methods,
            attaches: attaches.map(\.reply),
            streams: streams,
            snapshot: subscription.snapshot,
            notifications: notifications,
            notificationsEnd: notificationsEnd,
            ends: ends.reasons,
            closes: await transport.closes
        )
    }

    // MARK: - Replies

    func testRepliesReachTheirCallsInWhateverOrderTheyCome() async throws {
        let (transport, connection) = try await opened()
        let one = try await connection.call("terminal.get", CoreTestNamed(name: "t1"), returning: CoreTestNamed.self)
        let two = try await connection.call("terminal.get", CoreTestNamed(name: "t2"), returning: CoreTestNamed.self)
        await transport.serve(CoreTest.reply(2, #"{"name":"two"}"#))
        await transport.serve(CoreTest.reply(1, #"{"name":"one"}"#))
        let answers = [try await one.value.name, try await two.value.name]
        XCTAssertEqual(answers, ["one", "two"])
    }

    func testAnErrorReplyFailsOnlyItsCall() async throws {
        let (transport, connection) = try await opened()
        let missing = try await connection.call("terminal.get", CoreTestNamed(name: "t9"), returning: CoreTestNamed.self)
        let present = try await connection.call("terminal.get", CoreTestNamed(name: "t1"), returning: CoreTestNamed.self)
        await transport.serve(CoreTest.frame(0, #"{"error":{"code":-32000,"data":{"hint":"see `hc ls --all`","kind":"not_found"},"message":"no terminal t9"},"id":1,"jsonrpc":"2.0"}"#))
        await transport.serve(CoreTest.reply(2, #"{"name":"t1"}"#))
        do {
            _ = try await missing.value
            XCTFail("answered")
        } catch let error as HerdrCoreCallError {
            XCTAssertEqual(error, HerdrCoreCallError(code: -32000, kind: "not_found", message: "no terminal t9", hint: "see `hc ls --all`"))
        }
        let name = try await present.value.name
        XCTAssertEqual(name, "t1")
        let later = try await connection.call("terminal.get", CoreTestNamed(name: "t1"), returning: CoreTestNamed.self)
        await transport.serve(CoreTest.reply(3, #"{"name":"still open"}"#))
        let laterName = try await later.value.name
        XCTAssertEqual(laterName, "still open")
    }

    /// A result Remux can't read fails its call alone; a channel it names is closed, and what came early on it
    /// is dropped.
    func testAChannelResultThatDoesntReadFailsAloneAndClosesItsChannel() async throws {
        let ends = EndRecorder()
        let (transport, connection) = try await opened(onEnd: ends.record)
        let subscribing = try await connection.subscribe(snapshot: CoreTestSnapshot.self, event: CoreTestEvent.self)
        await transport.serve(CoreTest.frame(3, CoreTest.event(6)))
        await transport.serve(CoreTest.reply(1, #"{"channel":3,"seq":"five","terminals":[]}"#))
        let unreadable = HerdrCoreWireError.invalidMessage("the result of events.subscribe")
        await Self.assertThrows(unreadable) { _ = try await subscribing.value }

        let attaching = try await connection.attach(CoreTestAttachParams(terminal: "t1", cols: 60, rows: 12), returning: CoreTestAttachReply.self)
        await transport.serve(CoreTest.reply(2, #"{"channel":4,"terminal":"t1"}"#))
        await Self.assertThrows(HerdrCoreWireError.invalidMessage("the result of terminal.attach")) { _ = try await attaching.value }

        let written = try await CoreTest.waitForWritten(transport) { $0.contains(.close(3)) && $0.contains(.close(4)) }
        XCTAssertEqual(written.filter { $0.kind == .close }, [.close(3), .close(4)])
        let later = try await connection.call("terminal.get", CoreTestNamed(name: "t1"), returning: CoreTestNamed.self)
        await transport.serve(CoreTest.reply(3, #"{"name":"still open"}"#))
        let name = try await later.value.name
        XCTAssertEqual(name, "still open")
        XCTAssertEqual(ends.reasons, [])
    }

    // MARK: - Frames before their channel's announcement

    /// `events.subscribe` opens its channel unpaused, so events can go out before its answer (`api.rs`
    /// `events_subscribe`). They follow the snapshot, in order, a line split across two of them included.
    func testEventsBeforeTheSubscriptionsAnswerAreHeldThenFollowTheSnapshot() async throws {
        let (transport, connection) = try await opened()
        let subscribing = try await connection.subscribe(snapshot: CoreTestSnapshot.self, event: CoreTestEvent.self)
        let early = Array((CoreTest.event(6) + CoreTest.event(7)).utf8)
        let cut = early.count - 20
        await transport.serve(CoreTest.frame(3, Array(early[..<cut])))
        await transport.serve(CoreTest.frame(3, Array(early[cut...])))
        await transport.serve(CoreTest.reply(1, #"{"channel":3,"seq":5,"terminals":[]}"#))
        await transport.serve(CoreTest.frame(3, CoreTest.event(8)))
        await transport.finishServing()
        let subscription = try await subscribing.value
        XCTAssertEqual(subscription.snapshot.seq, 5)
        let (notifications, end) = try await Self.drain(subscription.notifications)
        XCTAssertEqual(notifications.map(\.seq), [6, 7, 8])
        XCTAssertEqual(end, .closed)
    }

    func testFramesForAChannelNothingIsOpeningAreDropped() async throws {
        let (transport, connection) = try await opened()
        await transport.serve(CoreTest.frame(4, "before"))
        // The read after that one: the frame has been taken.
        _ = await transport.waitForReads(3)
        let attaching = try await connection.attach(CoreTestAttachParams(terminal: "t1", cols: 60, rows: 12), returning: CoreTestAttachReply.self)
        await transport.serve(CoreTest.reply(1, Self.attachResult(channel: 4)) + CoreTest.frame(4, "after"))
        await transport.finishServing()
        let (events, _) = try await Self.drain(try await attaching.value.events)
        XCTAssertEqual(events, [.data(Array("after".utf8))])
    }

    /// A failed attach across machines closes the channel it made before its error goes (`remote/viewers.rs`
    /// `attach`), so held frames can belong to a channel no reply announces. Core never numbers a channel twice
    /// (`wire.rs` `Conn::new_channel`); this stream does, to show the leftovers are gone.
    func testHeldFramesForAChannelNeverAnnouncedAreDiscarded() async throws {
        let (transport, connection) = try await opened()
        let failing = try await connection.attach(CoreTestAttachParams(terminal: "far/t1", cols: 60, rows: 12), returning: CoreTestAttachReply.self)
        await transport.serve(CoreTest.frame(5, "stray") + HerdrCoreFrame.close(5).bytes)
        await transport.serve(CoreTest.frame(0, #"{"error":{"code":-32000,"data":{"hint":"","kind":"unavailable"},"message":"lost the line"},"id":1,"jsonrpc":"2.0"}"#))
        await Self.assertThrows(HerdrCoreCallError(code: -32000, kind: "unavailable", message: "lost the line", hint: "")) {
            _ = try await failing.value
        }
        let attaching = try await connection.attach(CoreTestAttachParams(terminal: "t1", cols: 60, rows: 12), returning: CoreTestAttachReply.self)
        await transport.serve(CoreTest.reply(2, Self.attachResult(channel: 5)) + CoreTest.frame(5, "mine"))
        await transport.finishServing()
        let (events, _) = try await Self.drain(try await attaching.value.events)
        XCTAssertEqual(events, [.data(Array("mine".utf8))])
    }

    // MARK: - Cancellation

    func testAnAttachGivenUpBeforeItsReplyHasItsChannelClosed() async throws {
        let (transport, connection) = try await opened()
        _ = try await connection.attach(CoreTestAttachParams(terminal: "t1", cols: 60, rows: 12), returning: CoreTestAttachReply.self)
        let cancelled = try await connection.attach(CoreTestAttachParams(terminal: "t2", cols: 60, rows: 12), returning: CoreTestAttachReply.self)
        let waiter = Task { try await cancelled.value }
        waiter.cancel()
        await Self.assertThrows(CancellationError.self) { _ = try await waiter.value }

        await transport.serve(CoreTest.reply(1, Self.attachResult(channel: 4)))
        await transport.serve(CoreTest.reply(2, Self.attachResult(channel: 5)))
        let written = try await CoreTest.waitForWritten(transport) { $0.contains(.close(4)) && $0.contains(.close(5)) }
        XCTAssertEqual(Set(written.filter { $0.kind == .close }.map(\.channel)), [4, 5])
    }

    /// An observer's grid comes as RESIZE ahead of the paint it applies to, and a program's end as CLOSE with its
    /// reason (`runtime.rs` `finish`).
    func testAnAttachStreamCarriesItsGridItsBytesAndItsEndInOrder() async throws {
        let (transport, connection) = try await opened()
        let attaching = try await connection.attach(CoreTestAttachParams(terminal: "t1", cols: 60, rows: 12), returning: CoreTestAttachReply.self)
        await transport.serve(CoreTest.reply(1, Self.attachResult(channel: 4)))
        let attachment = try await attaching.value
        let end = #"{"exit_code":3,"finished_ms":1795817933490,"reason":"exited","signal":null}"#
        await transport.serve(HerdrCoreFrame.resize(4, columns: 300, rows: 2).bytes + CoreTest.frame(4, "paint")
            + HerdrCoreFrame(channel: 4, kind: .close, payload: Array(end.utf8)).bytes)
        let (events, finish) = try await Self.drain(attachment.events)
        XCTAssertEqual(events, [
            .resize(columns: 300, rows: 2),
            .data(Array("paint".utf8)),
            .closed(HerdrCoreStreamEnd(reason: "exited", exitCode: 3, signal: nil)),
        ])
        XCTAssertNil(finish)
    }

    /// A typing viewer hears its terminal's new grid only in the subscription's `size` event (`viewers.rs`
    /// `apply_size`): it reaches each stream of that terminal between the bytes read before it and those after, and
    /// no other terminal's.
    func testASizeEventReachesItsTerminalsStreamsBetweenTheBytesAroundIt() async throws {
        let (transport, connection) = try await opened()
        let subscribing = try await connection.subscribe(snapshot: HerdrCoreTerminalSnapshot.self, event: HerdrCoreEvent.self)
        await transport.serve(CoreTest.reply(1, #"{"channel":3,"seq":5,"terminals":[]}"#))
        let subscription = try await subscribing.value
        let first = try await connection.attach(CoreTestAttachParams(terminal: "t1", cols: 60, rows: 12), returning: CoreTestAttachReply.self)
        await transport.serve(CoreTest.reply(2, Self.attachResult(channel: 4)))
        let second = try await connection.attach(CoreTestAttachParams(terminal: "t1", cols: 60, rows: 12), returning: CoreTestAttachReply.self)
        await transport.serve(CoreTest.reply(3, Self.attachResult(channel: 5)))
        let other = try await connection.attach(CoreTestAttachParams(terminal: "t2", cols: 60, rows: 12), returning: CoreTestAttachReply.self)
        await transport.serve(CoreTest.reply(4, #"{"automatic_input":true,"channel":6,"resize_notifications":false,"terminal":{"address":"t2","cols":60,"rows":12}}"#))
        let streams = [try await first.value, try await second.value, try await other.value].map(\.events)

        let sized = CoreTest.event(6, type: "size", terminal: "t1", data: #"{"cols":132,"rows":40}"#)
        await transport.serve(CoreTest.frame(4, "before") + CoreTest.frame(6, "t2 before")
            + CoreTest.frame(3, sized)
            + CoreTest.frame(4, "after") + CoreTest.frame(5, "after") + CoreTest.frame(6, "t2 after")
            + [4, 5, 6].flatMap { HerdrCoreFrame(channel: $0, kind: .close, payload: []).bytes })
        var heard: [[HerdrCoreStreamEvent]] = []
        for stream in streams {
            heard.append(try await Self.drain(stream).0)
        }

        withExtendedLifetime(subscription) {}
        XCTAssertEqual(heard, [
            [.data(Array("before".utf8)), .resize(columns: 132, rows: 40), .data(Array("after".utf8)), .closed(nil)],
            [.resize(columns: 132, rows: 40), .data(Array("after".utf8)), .closed(nil)],
            [.data(Array("t2 before".utf8)), .data(Array("t2 after".utf8)), .closed(nil)],
        ])
    }

    /// A stream its reader lets go of closes its channel at once, with nothing more from core needed.
    func testAStreamItsReaderDropsIsClosedAtOnce() async throws {
        let (transport, connection) = try await opened()
        let attaching = try await connection.attach(CoreTestAttachParams(terminal: "t1", cols: 60, rows: 12), returning: CoreTestAttachReply.self)
        await transport.serve(CoreTest.reply(1, Self.attachResult(channel: 4)))
        _ = try await attaching.value
        let afterAttach = try await CoreTest.waitForWritten(transport) { $0.contains(.close(4)) }
        XCTAssertEqual(afterAttach.filter { $0.kind == .close }, [.close(4)])

        let subscribing = try await connection.subscribe(snapshot: CoreTestSnapshot.self, event: CoreTestEvent.self)
        await transport.serve(CoreTest.reply(2, #"{"channel":5,"seq":0,"terminals":[]}"#))
        _ = try await subscribing.value
        let afterSubscription = try await CoreTest.waitForWritten(transport) { $0.contains(.close(5)) }
        XCTAssertEqual(afterSubscription.filter { $0.kind == .close }, [.close(4), .close(5)])
    }

    // MARK: - Ending

    func testACutMidFrameEndsTheConnectionOnceAndFailsEverything() async throws {
        let ends = EndRecorder()
        let (transport, connection) = try await opened(onEnd: ends.record)
        let subscription = try await subscribed(transport, connection, id: 1, seq: 5)
        let attaching = try await connection.attach(CoreTestAttachParams(terminal: "t1", cols: 60, rows: 12), returning: CoreTestAttachReply.self)
        await transport.serve(CoreTest.reply(2, Self.attachResult(channel: 4)))
        let attachment = try await attaching.value
        let waiting = try await connection.call("terminal.list", HerdrCoreNoParams(), returning: CoreTestNamed.self)
        await transport.serve(Array(CoreTest.frame(4, "cut short").prefix(12)))
        await transport.finishServing()

        let truncated = HerdrCoreConnectionError.wire(.truncated)
        await Self.assertThrows(truncated) { _ = try await waiting.value }
        let (_, attachEnd) = try await Self.drain(attachment.events)
        XCTAssertEqual(attachEnd, truncated)
        let (_, eventsEnd) = try await Self.drain(subscription.notifications)
        XCTAssertEqual(eventsEnd, truncated)
        let closes = await transport.closes
        XCTAssertEqual(closes, [.finished])
        // Joins the teardown, which reports the end last.
        await connection.close()
        XCTAssertEqual(ends.reasons, [truncated])
        let late = try await connection.call("terminal.list", HerdrCoreNoParams(), returning: CoreTestNamed.self)
        await Self.assertThrows(truncated) { _ = try await late.value }
        XCTAssertFalse(connection.send(.data(4, Array("k".utf8))))
    }

    func testAWriteFailureAloneEndsTheConnection() async throws {
        let ends = EndRecorder()
        let (transport, connection) = try await opened(onEnd: ends.record)
        await transport.failWrites(with: HerdrBridgeError.channel("gone"))
        let waiting = try await connection.call("terminal.list", HerdrCoreNoParams(), returning: CoreTestNamed.self)
        let failed = HerdrCoreConnectionError.bridge(.channel("gone"))
        await Self.assertThrows(failed) { _ = try await waiting.value }
        let closes = await transport.closes
        XCTAssertEqual(closes, [.finished], "the bridge knows its own channel failed")
        // Joins the teardown, which reports the end last.
        await connection.close()
        XCTAssertEqual(ends.reasons, [failed])
    }

    /// Whoever hears of the end may reconnect at once, so nothing hears of it while the bridge is still closing: not
    /// a waiting call, not a call made meanwhile, not `onEnd`.
    func testNothingHearsOfTheEndUntilTheBridgeHasClosed() async throws {
        let transport = ClosingTransport(holdingClose: true)
        let heard = Flags()
        let connection = HerdrCoreConnection(transport: transport, timing: relaxed) { _ in
            heard.append(transport.hasClosed)
        }
        await transport.inner.serve(try CoreTest.hello())
        _ = try await connection.open()
        let waiting = try await connection.call("terminal.list", HerdrCoreNoParams(), returning: CoreTestNamed.self)
        let failures = Flags()
        let waiter = Task {
            do { _ = try await waiting.value } catch { failures.append(transport.hasClosed) }
        }
        await transport.inner.finishServing()
        try await transport.waitForCloseToStart()
        let late = try await connection.call("terminal.list", HerdrCoreNoParams(), returning: CoreTestNamed.self)
        let lateFailures = Flags()
        let lateWaiter = Task {
            do { _ = try await late.value } catch { lateFailures.append(transport.hasClosed) }
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(failures.values, [], "the waiting call heard while the bridge was closing")
        XCTAssertEqual(lateFailures.values, [], "a call made meanwhile heard while the bridge was closing")
        XCTAssertEqual(heard.values, [], "onEnd heard while the bridge was closing")

        await transport.release()
        await waiter.value
        await lateWaiter.value
        XCTAssertEqual(failures.values, [true])
        XCTAssertEqual(lateFailures.values, [true])
        XCTAssertEqual(heard.values, [true])
    }

    func testAnEndingDuringTheTeardownWaitsForIt() async throws {
        let transport = ClosingTransport(holdingClose: true)
        let connection = HerdrCoreConnection(transport: transport, timing: relaxed)
        await transport.inner.serve(try CoreTest.hello())
        _ = try await connection.open()
        let first = Task { await connection.close() }
        try await transport.waitForCloseToStart()
        let returned = Flags()
        let second = Task {
            await connection.close()
            returned.append(true)
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(returned.values, [], "a second close returned while the bridge was still closing")
        await transport.release()
        await first.value
        await second.value
        XCTAssertEqual(returned.values, [true])
        let started = await transport.closesStarted
        XCTAssertEqual(started, 1)
    }

    /// Only a hello out and unanswered leaves the path in doubt.
    func testTheBridgeHearsWhetherTheHelloWasOutWhenTheConnectionIsGivenUp() async throws {
        let unopened = FakeBridgeTransport()
        let unopenedConnection = HerdrCoreConnection(transport: unopened, timing: relaxed)
        await unopenedConnection.close()
        // A cancelled opener hears that it was cancelled, even when the connection had already ended.
        let late = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await unopenedConnection.open()
        }
        await Self.assertThrows(CancellationError.self) { _ = try await late.value }
        let unopenedCloses = await unopened.closes
        let unopenedWrites = await unopened.writtenCount
        XCTAssertEqual(unopenedCloses, [.finished])
        XCTAssertEqual(unopenedWrites, 0)

        let cancelledFirst = FakeBridgeTransport()
        let cancelledConnection = HerdrCoreConnection(transport: cancelledFirst, timing: relaxed)
        let cancelledOpening = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await cancelledConnection.open()
        }
        await Self.assertThrows(CancellationError.self) { _ = try await cancelledOpening.value }
        let cancelledCloses = await cancelledFirst.closes
        let cancelledWrites = await cancelledFirst.writtenCount
        XCTAssertEqual(cancelledCloses, [.finished])
        XCTAssertEqual(cancelledWrites, 0, "nothing was written")

        let unanswered = FakeBridgeTransport()
        let unansweredConnection = HerdrCoreConnection(transport: unanswered, timing: relaxed)
        let opening = Task { try await unansweredConnection.open() }
        _ = try await unanswered.written(0)
        await unansweredConnection.close()
        await Self.assertThrows(HerdrCoreConnectionError.closed) { _ = try await opening.value }
        let unansweredCloses = await unanswered.closes
        XCTAssertEqual(unansweredCloses, [.givenUpWhileOpening])

        let (answered, answeredConnection) = try await opened()
        await answeredConnection.close()
        let answeredCloses = await answered.closes
        XCTAssertEqual(answeredCloses, [.finished])
    }

    func testTheConnectionEndsOnceHoweverManyWaysItEnds() async throws {
        let ends = EndRecorder()
        let (transport, connection) = try await opened(onEnd: ends.record)
        let waiting = try await connection.call("terminal.list", HerdrCoreNoParams(), returning: CoreTestNamed.self)
        await transport.failWrites(with: HerdrBridgeError.channel("gone"))
        async let closing: Void = connection.close()
        async let eof: Void = transport.finishServing()
        connection.send(.data(0, Array("{}".utf8)))
        _ = await (closing, eof)
        await connection.close()
        // Room for a second ending to show itself.
        try await Task.sleep(for: .milliseconds(100))

        let reasons = ends.reasons
        XCTAssertEqual(reasons.count, 1)
        let reason = try XCTUnwrap(reasons.first)
        await Self.assertThrows(reason) { _ = try await waiting.value }
        let closes = await transport.closes
        XCTAssertEqual(closes.count, 1)
    }

    // MARK: - Credit

    /// The event channel gets Herdr's desktop's head start as it opens, then a frame's credit once its reader has
    /// taken every notification the frame completes (`hc.rs` `subscribe`, `window.rs`). A frame that completes none,
    /// here the start of a long line, is credited without waiting, so the line can finish. An attach stream is
    /// credited only as its reader says, once a batch is owed, and nothing once it's closed.
    func testEventsAreCreditedAHeadStartThenAsTakenAndAnAttachAsItsReaderSays() async throws {
        let (transport, connection) = try await opened()
        let subscription = try await subscribed(transport, connection, id: 1, seq: 0)
        let attaching = try await connection.attach(CoreTestAttachParams(terminal: "t1", cols: 60, rows: 12), returning: CoreTestAttachReply.self)
        await transport.serve(CoreTest.reply(2, Self.attachResult(channel: 4)))
        // Held, since a stream nobody reads is closed.
        let attachment = try await attaching.value

        let long = Array(#"{"jsonrpc":"2.0","method":"event","params":{"data":{"title":""#.utf8)
            + [UInt8](repeating: UInt8(ascii: "a"), count: 150_000)
            + Array(#""},"seq":1,"terminal":"t1","type":"title"}}"#.utf8) + [0x0A]
        let start = Array(long[..<70_000])
        let rest = Array(long[70_000...]) + Array(CoreTest.event(2).utf8)
        await transport.serve(CoreTest.frame(3, start))
        await transport.serve(CoreTest.frame(3, rest))
        await transport.serve(CoreTest.frame(4, [UInt8](repeating: 0x41, count: 90_000)))
        let sync = try await connection.call("terminal.get", CoreTestNamed(name: "t1"), returning: CoreTestNamed.self)
        await transport.serve(CoreTest.reply(3, #"{"name":"t1"}"#))
        _ = try await sync.value
        connection.send(.focus(9, focused: true))
        let untaken = try await CoreTest.waitForWritten(transport) { $0.last == .focus(9, focused: true) }
        XCTAssertEqual(untaken.filter { $0.kind == .credit }, [
            .credit(3, count: UInt32(HerdrCoreWire.eventsHeadStart)), .credit(3, count: 70_000),
        ], "the line's end waits for its reader")

        var notifications = subscription.notifications.makeAsyncIterator()
        let first = try await notifications.next()
        XCTAssertEqual(first?.seq, 1)
        connection.send(.focus(7, focused: true))
        let halfTaken = try await CoreTest.waitForWritten(transport) { $0.last == .focus(7, focused: true) }
        XCTAssertEqual(halfTaken.filter { $0.kind == .credit }.count, 2, "the frame's second event is still unread")
        let second = try await notifications.next()
        XCTAssertEqual(second?.seq, 2)
        connection.credit(4, bytes: 10_000)
        connection.credit(4, bytes: 60_000)
        connection.credit(4, bytes: 5)
        await connection.closeChannel(4)
        connection.credit(4, bytes: 70_000)
        connection.send(.focus(8, focused: true))
        let written = try await CoreTest.waitForWritten(transport) { $0.last == .focus(8, focused: true) }
        XCTAssertEqual(written.filter { $0.kind == .credit }, [
            .credit(3, count: UInt32(HerdrCoreWire.eventsHeadStart)), .credit(3, count: 70_000),
            .credit(3, count: UInt32(rest.count)), .credit(4, count: 70_000),
        ])
        withExtendedLifetime(attachment) {}
    }

    // MARK: - Silence

    /// A call core doesn't answer in time, counted from the call whatever arrives meanwhile, fails alone: the
    /// connection, its subscription and its other calls go on.
    func testACallCoreDoesntAnswerInTimeFailsAlone() async throws {
        let clock = ManualClock()
        let ends = EndRecorder()
        let (transport, connection) = try await opened(clock: clock, onEnd: ends.record)
        let subscription = try await subscribed(transport, connection, id: 1, seq: 5)
        let slow = try await connection.call("terminal.list", HerdrCoreNoParams(), returning: CoreTestNamed.self)
        let patient = try await connection.call("terminal.get", CoreTestNamed(name: "far/t1"), returning: CoreTestNamed.self, timeout: .seconds(30))
        clock.advance(by: .seconds(9))
        await transport.serve(CoreTest.frame(3, CoreTest.heartbeat(5)))
        // The read after the hello, the subscription's answer and the heartbeat: the heartbeat has been taken.
        _ = await transport.waitForReads(4)
        clock.advance(by: .seconds(2))
        await Self.assertThrows(HerdrCoreNoReply(method: "terminal.list")) { _ = try await slow.value }

        await transport.serve(CoreTest.reply(3, #"{"name":"far/t1"}"#) + CoreTest.reply(2, #"{"name":"late"}"#))
        let name = try await patient.value.name
        XCTAssertEqual(name, "far/t1")
        await transport.serve(CoreTest.frame(3, CoreTest.event(6)))
        await transport.finishServing()
        let (notifications, end) = try await Self.drain(subscription.notifications)
        XCTAssertEqual(notifications.map(\.seq), [6])
        XCTAssertEqual(end, .closed)
        // Joins the teardown, which finishes the stream before it reports the end.
        await connection.close()
        XCTAssertEqual(ends.reasons, [.closed], "only the stream's end ended it")
    }

    /// An attach core never answers leaves the path in doubt, as a subscribe does: its running out ends the connection,
    /// and the attach fails with that, so the link comes back on a new one.
    func testAnAttachCoreDoesntAnswerInTimeEndsTheConnection() async throws {
        let clock = ManualClock()
        let ends = EndRecorder()
        let (transport, connection) = try await opened(clock: clock, onEnd: ends.record)
        let attaching = try await connection.attach(CoreTestAttachParams(terminal: "t1", cols: 60, rows: 12), returning: CoreTestAttachReply.self)
        clock.advance(by: .seconds(9))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(ends.reasons, [], "still waiting at 9 s")
        clock.advance(by: .seconds(2))
        await Self.assertThrows(HerdrCoreConnectionError.unresponsive) { _ = try await attaching.value }
        let closes = await transport.closes
        XCTAssertEqual(closes, [.unresponsive])
        // Joins the teardown, which reports the end last.
        await connection.close()
        XCTAssertEqual(ends.reasons, [.unresponsive])
    }

    /// An attach asked to fail alone, as a load of earlier output's is, fails alone when core doesn't answer in time:
    /// the connection and its subscription stay. The channel core's late answer opens is closed, and nothing else runs
    /// out on its account.
    func testAnAttachThatFailsAloneRunsOutAloneAndTheChannelItsLateAnswerOpensIsClosed() async throws {
        let clock = ManualClock()
        let ends = EndRecorder()
        let (transport, connection) = try await opened(clock: clock, onEnd: ends.record)
        let subscription = try await subscribed(transport, connection, id: 1, seq: 5)
        let attaching = try await connection.attach(
            CoreTestAttachParams(terminal: "t1", cols: 60, rows: 12), returning: CoreTestAttachReply.self, failsAlone: true
        )
        clock.advance(by: .seconds(9))
        await transport.serve(CoreTest.frame(3, CoreTest.heartbeat(5)))
        // The read after the hello, the subscription's answer and the heartbeat: the heartbeat has been taken.
        _ = await transport.waitForReads(4)
        clock.advance(by: .seconds(2))
        await Self.assertThrows(HerdrCoreNoReply(method: "terminal.attach")) { _ = try await attaching.value }

        clock.advance(by: .seconds(20))
        await transport.serve(CoreTest.reply(
            2, #"{"automatic_input":true,"channel":6,"resize_notifications":false,"terminal":{"address":"t1","cols":60,"rows":12}}"#
        ))
        let written = try await CoreTest.waitForWritten(transport) { $0.contains(.close(6)) }
        XCTAssertEqual(written.filter { $0.kind == .close }, [.close(6)])
        await transport.serve(CoreTest.frame(3, CoreTest.event(6)))
        await transport.finishServing()
        let (notifications, end) = try await Self.drain(subscription.notifications)
        XCTAssertEqual(notifications.map(\.seq), [6])
        XCTAssertEqual(end, .closed)
        // Joins the teardown, which reports the end last.
        await connection.close()
        XCTAssertEqual(ends.reasons, [.closed], "only the stream's end ended it")
    }

    /// The hello has 20 s, as long as `connect` may take to start a core.
    func testAHelloCoreDoesntAnswerInTimeEndsTheConnection() async throws {
        let clock = ManualClock()
        let ends = EndRecorder()
        let transport = FakeBridgeTransport()
        let connection = HerdrCoreConnection(transport: transport, clock: clock, onEnd: ends.record)
        let opening = Task { try await connection.open() }
        _ = try await transport.written(0)
        clock.advance(by: .seconds(19))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(ends.reasons, [], "still waiting at 19 s")
        clock.advance(by: .seconds(2))
        await Self.assertThrows(HerdrCoreConnectionError.unresponsive) { _ = try await opening.value }
        let closes = await transport.closes
        XCTAssertEqual(closes, [.unresponsive])
        // Joins the teardown, which reports the end last.
        await connection.close()
        XCTAssertEqual(ends.reasons, [.unresponsive])
    }

    /// Calls queued with the hello don't run out while it waits; if it runs out, the connection ends, and they fail
    /// with that, not one by one.
    func testTheHellosRunningOutEndsTheConnectionAheadOfTheCallsQueuedWithIt() async throws {
        let clock = ManualClock()
        let transport = FakeBridgeTransport()
        let connection = HerdrCoreConnection(transport: transport, clock: clock)
        var queued: [HerdrCoreCall<CoreTestNamed>] = []
        for name in ["t1", "t2", "t3", "t4"] {
            queued.append(try await connection.call("terminal.get", CoreTestNamed(name: name), returning: CoreTestNamed.self))
        }
        let opening = Task { try await connection.open() }
        _ = try await transport.written(0)
        clock.advance(by: .seconds(11))
        try await Task.sleep(for: .milliseconds(50))
        clock.advance(by: .seconds(10))
        await Self.assertThrows(HerdrCoreConnectionError.unresponsive) { _ = try await opening.value }
        for call in queued {
            await Self.assertThrows(HerdrCoreConnectionError.unresponsive) { _ = try await call.value }
        }
    }

    /// Core reads no call before the hello, so a call queued with it counts its time from the hello's answer.
    func testACallQueuedWithTheHelloCountsItsTimeFromTheAnswer() async throws {
        let clock = ManualClock()
        let ends = EndRecorder()
        let transport = FakeBridgeTransport()
        let connection = HerdrCoreConnection(transport: transport, clock: clock, onEnd: ends.record)
        addTeardownBlock { await connection.close() }
        let list = try await connection.call("terminal.list", HerdrCoreNoParams(), returning: CoreTestNamed.self)
        let opening = Task { try await connection.open() }
        _ = try await transport.written(0)
        clock.advance(by: .seconds(15))
        await transport.serve(try CoreTest.hello())
        _ = try await opening.value
        let failed = Flags()
        let waiter = Task {
            do { _ = try await list.value } catch { failed.append(error is HerdrCoreNoReply) }
        }
        clock.advance(by: .seconds(9))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(failed.values, [], "24 s after it was queued, 9 s after the hello's answer")
        clock.advance(by: .seconds(2))
        await waiter.value
        XCTAssertEqual(failed.values, [true])
        XCTAssertEqual(ends.reasons, [], "only the call failed")
    }

    /// A subscription core never answers leaves the path in doubt: its running out ends the connection, and the bridge
    /// hears that.
    func testASubscribeCoreDoesntAnswerInTimeEndsTheConnection() async throws {
        let clock = ManualClock()
        let ends = EndRecorder()
        let (transport, connection) = try await opened(clock: clock, onEnd: ends.record)
        let subscribing = try await connection.subscribe(snapshot: CoreTestSnapshot.self, event: CoreTestEvent.self)
        clock.advance(by: .seconds(11))
        await Self.assertThrows(HerdrCoreConnectionError.unresponsive) { _ = try await subscribing.value }
        let closes = await transport.closes
        XCTAssertEqual(closes, [.unresponsive])
        // Joins the teardown, which reports the end last.
        await connection.close()
        XCTAssertEqual(ends.reasons, [.unresponsive])
    }

    /// The deadline sleeps until the soonest wait and wakes for nothing else: not while idle, and not for a call
    /// already answered.
    func testTheDeadlineWakesOnlyForTheSoonestWait() async throws {
        let clock = RecordingClock()
        let ends = EndRecorder()
        let transport = FakeBridgeTransport()
        let connection = HerdrCoreConnection(transport: transport, clock: clock, onEnd: ends.record)
        // The hello's answer waits until its deadline's sleep is recorded, and the idle record until that sleep's
        // cancellation is, so no record of it can land after.
        let hello = clock.now + .seconds(20)
        let opening = Task { try await connection.open() }
        let helloArmed = await clock.sleeps { $0 == [RecordingClock.Sleep(until: hello, outcome: .running)] }
        XCTAssertEqual(helloArmed, [RecordingClock.Sleep(until: hello, outcome: .running)], "the hello's deadline armed")
        await transport.serve(try CoreTest.hello())
        _ = try await opening.value
        let idle = await clock.sleeps { $0 == [RecordingClock.Sleep(until: hello, outcome: .cancelled)] }
        XCTAssertEqual(idle, [RecordingClock.Sleep(until: hello, outcome: .cancelled)], "the hello's deadline cancelled")
        clock.advance(by: .seconds(3600))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(clock.recorded, idle, "nothing ran while nothing was awaited")
        XCTAssertEqual(idle.filter { $0.outcome == .completed }, [])

        // Held, since a subscription its reader lets go of is closed.
        let subscription = try await subscribed(transport, connection, id: 1, seq: 5)
        // A call made a second after the subscribe has a deadline no sleep of the subscribe's can share.
        clock.advance(by: .seconds(1))
        let now = clock.now
        let call = try await connection.call("terminal.get", CoreTestNamed(name: "t1"), returning: CoreTestNamed.self)
        let callArmed = await clock.sleeps { $0.contains { $0.until == now + .seconds(10) && $0.outcome == .running } }
        XCTAssertTrue(callArmed.contains { $0.until == now + .seconds(10) && $0.outcome == .running }, "the call's deadline armed")
        await transport.serve(CoreTest.reply(2, #"{"name":"t1"}"#))
        _ = try await call.value
        let rearmed = await clock.sleeps { $0.filter { $0.outcome == .running }.map(\.until) == [now + .seconds(45)] }
        XCTAssertEqual(rearmed.filter { $0.outcome == .running }.map(\.until), [now + .seconds(45)], "only the subscription's")

        clock.advance(by: .seconds(11))
        try await Task.sleep(for: .milliseconds(50))
        let after = clock.recorded
        XCTAssertEqual(after.filter { $0.outcome == .running }.map(\.until), [now + .seconds(45)])
        XCTAssertEqual(after.filter { $0.outcome == .completed }, [], "nothing woke at the call's ten seconds")
        XCTAssertEqual(ends.reasons, [])
        withExtendedLifetime(subscription) {}
    }

    /// Said one way and then the other many times before the connection takes any, the last word counts.
    func testTheLastWordOnTheAppCounts() async throws {
        let clock = RecordingClock()
        let ends = EndRecorder()
        let (transport, connection) = try await opened(clock: clock, onEnd: ends.record)
        let subscription = try await subscribed(transport, connection, id: 1, seq: 5)
        for _ in 0..<20 {
            connection.setAppActive(false)
            connection.setAppActive(true)
        }
        connection.setAppActive(false)
        _ = await clock.sleeps { $0.allSatisfy { $0.outcome != .running } }
        clock.advance(by: .seconds(3600))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(ends.reasons, [], "the subscription's silence ran out behind the app")

        for _ in 0..<20 {
            connection.setAppActive(true)
            connection.setAppActive(false)
        }
        connection.setAppActive(true)
        let resumed = clock.now
        _ = await clock.sleeps { $0.contains { $0.until == resumed + .seconds(45) && $0.outcome == .running } }
        clock.advance(by: .seconds(46))
        let (_, end) = try await Self.drain(subscription.notifications)
        XCTAssertEqual(end, .unresponsive)
        await connection.close()
    }

    /// In the background nothing runs out; back in front, every wait starts over.
    func testInTheBackgroundNothingRunsOutAndInFrontEveryWaitStartsOver() async throws {
        let clock = RecordingClock()
        let ends = EndRecorder()
        let (transport, connection) = try await opened(clock: clock, onEnd: ends.record)
        let subscription = try await subscribed(transport, connection, id: 1, seq: 5)
        let waiting = try await connection.call("terminal.list", HerdrCoreNoParams(), returning: CoreTestNamed.self)
        let failed = Flags()
        let waiter = Task {
            do { _ = try await waiting.value } catch { failed.append(error is HerdrCoreNoReply) }
        }
        connection.setAppActive(false)
        _ = await clock.sleeps { $0.allSatisfy { $0.outcome != .running } }
        clock.advance(by: .seconds(3600))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(failed.values, [], "nothing ran out in the background")
        XCTAssertEqual(ends.reasons, [])

        let resumed = clock.now
        connection.setAppActive(true)
        _ = await clock.sleeps { $0.contains { $0.until == resumed + .seconds(10) && $0.outcome == .running } }
        clock.advance(by: .seconds(9))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(failed.values, [], "the call's wait started over in front")
        clock.advance(by: .seconds(2))
        await waiter.value
        XCTAssertEqual(failed.values, [true])
        clock.advance(by: .seconds(30))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(ends.reasons, [], "the subscription's silence started over in front too")
        clock.advance(by: .seconds(5))
        let (_, end) = try await Self.drain(subscription.notifications)
        XCTAssertEqual(end, .unresponsive)
        // Joins the teardown, which reports the end last.
        await connection.close()
        XCTAssertEqual(ends.reasons, [.unresponsive])
    }

    func testASubscriptionLastsWhileHeartbeatsComeAndEndsWhenTheyStop() async throws {
        let clock = ManualClock()
        let ends = EndRecorder()
        let (transport, connection) = try await opened(clock: clock, onEnd: ends.record)
        let subscription = try await subscribed(transport, connection, id: 1, seq: 5)
        clock.advance(by: .seconds(44))
        await transport.serve(CoreTest.frame(3, CoreTest.heartbeat(5)))
        // The read after the hello, the subscription's answer and the heartbeat: the heartbeat has been taken.
        _ = await transport.waitForReads(4)
        clock.advance(by: .seconds(44))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(ends.reasons, [], "the heartbeat 44 s in moved the deadline on")
        clock.advance(by: .seconds(2))
        let (_, end) = try await Self.drain(subscription.notifications)
        XCTAssertEqual(end, .unresponsive)
        let closes = await transport.closes
        XCTAssertEqual(closes, [.unresponsive])
    }

    // MARK: - Helpers

    private func opened<C: Clock>(
        clock: C = ContinuousClock(),
        onEnd: @escaping @Sendable (HerdrCoreConnectionError) -> Void = { _ in }
    ) async throws -> (FakeBridgeTransport, HerdrCoreConnection) where C.Instant == ContinuousClock.Instant {
        let transport = FakeBridgeTransport()
        let timing = HerdrCoreConnection.Timing(reply: .seconds(10), subscription: .seconds(45))
        let connection = HerdrCoreConnection(transport: transport, timing: timing, clock: clock, onEnd: onEnd)
        await transport.serve(try CoreTest.hello())
        _ = try await connection.open()
        return (transport, connection)
    }

    /// A subscription on channel 3 whose snapshot is at `seq`; `id` is the call's.
    private func subscribed(
        _ transport: FakeBridgeTransport,
        _ connection: HerdrCoreConnection,
        id: UInt64,
        seq: UInt64
    ) async throws -> HerdrCoreSubscription<CoreTestSnapshot, CoreTestEvent> {
        let subscribing = try await connection.subscribe(snapshot: CoreTestSnapshot.self, event: CoreTestEvent.self)
        await transport.serve(CoreTest.reply(id, #"{"channel":3,"seq":\#(seq),"terminals":[]}"#))
        return try await subscribing.value
    }

    /// The recorded server stream with every reply's id one lower, in place: the hello's 1 and the calls' 2 to 4
    /// are each one digit, so every recorded length holds.
    private static func numberedFromZero(_ recording: CoreRecording) throws -> [UInt8] {
        var stream = recording.server
        let prefix = Array(#"{"id":"#.utf8)
        let replies = [recording.expected.server.lines[0].offset]
            + recording.expected.server.frames.filter { $0.channel == 0 }.map { $0.offset + HerdrCoreWire.headerLength }
        for start in replies {
            XCTAssertEqual(Array(stream[start..<(start + prefix.count)]), prefix)
            let digit = start + prefix.count
            XCTAssertTrue((UInt8(ascii: "1")...UInt8(ascii: "9")).contains(stream[digit]))
            XCTAssertEqual(stream[digit + 1], UInt8(ascii: ","))
            stream[digit] -= 1
        }
        return stream
    }

    private static func attachResult(channel: UInt32) -> String {
        #"{"automatic_input":true,"channel":\#(channel),"resize_notifications":false,"terminal":{"address":"t1","cols":60,"rows":12}}"#
    }

    private struct TimedOut: Error {}

    /// Everything a stream yields and how it ended (nil when it finished), within five seconds.
    private static func drain<Stream: AsyncSequence & Sendable>(
        _ stream: Stream
    ) async throws -> ([Stream.Element], HerdrCoreConnectionError?) where Stream.Element: Sendable {
        try await withThrowingTaskGroup(of: ([Stream.Element], HerdrCoreConnectionError?).self) { group in
            group.addTask {
                var elements: [Stream.Element] = []
                do {
                    for try await element in stream {
                        elements.append(element)
                    }
                    return (elements, nil)
                } catch let error as HerdrCoreConnectionError {
                    return (elements, error)
                }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                throw TimedOut()
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    private static func assertThrows<E: Error & Equatable>(
        _ expected: E,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("didn't throw", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? E, expected, "\(error)", file: file, line: line)
        }
    }

    private static func assertThrows<E: Error>(
        _ expected: E.Type,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("didn't throw", file: file, line: line)
        } catch {
            XCTAssertTrue(error is E, "\(error)", file: file, line: line)
        }
    }
}

private struct CoreTestNamed: Codable, Sendable {
    let name: String
}

/// A `ManualClock` that records every sleep begun on it: until when, and whether it ran out, was cancelled, or still
/// runs.
private final class RecordingClock: Clock {
    enum Outcome: Equatable {
        case running, completed, cancelled
    }

    struct Sleep: Equatable {
        let until: ContinuousClock.Instant
        var outcome: Outcome
    }

    private let base = ManualClock()
    private let sleeps = Mutex<[Sleep]>([])

    var recorded: [Sleep] { sleeps.withLock { $0 } }
    var now: ContinuousClock.Instant { base.now }
    var minimumResolution: Duration { .zero }

    func advance(by duration: Duration) {
        base.advance(by: duration)
    }

    func sleep(until deadline: ContinuousClock.Instant, tolerance: Duration? = nil) async throws {
        let index = sleeps.withLock { sleeps in
            sleeps.append(Sleep(until: deadline, outcome: .running))
            return sleeps.count - 1
        }
        do {
            try await base.sleep(until: deadline, tolerance: tolerance)
            sleeps.withLock { $0[index].outcome = .completed }
        } catch {
            sleeps.withLock { $0[index].outcome = .cancelled }
            throw error
        }
    }

    /// The sleeps once they satisfy `done`, or after two seconds.
    func sleeps(until done: ([Sleep]) -> Bool) async -> [Sleep] {
        for _ in 0..<200 where !done(recorded) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return recorded
    }
}

/// Values recorded from any thread, in order.
private final class Flags: Sendable {
    private let recorded = Mutex<[Bool]>([])

    var values: [Bool] { recorded.withLock { $0 } }

    func append(_ value: Bool) {
        recorded.withLock { $0.append(value) }
    }
}

/// A `FakeBridgeTransport` that says when its close has finished, and can hold a close until released.
private actor ClosingTransport: HerdrBridgeTransport {
    let inner = FakeBridgeTransport()
    private nonisolated let closed = Mutex(false)
    private var holding: Bool
    private var held: CheckedContinuation<Void, Never>?
    private(set) var closesStarted = 0

    init(holdingClose: Bool = false) {
        holding = holdingClose
    }

    nonisolated var hasClosed: Bool { closed.withLock { $0 } }

    func read() async throws -> [UInt8]? {
        try await inner.read()
    }

    func write(_ bytes: [UInt8]) async throws {
        try await inner.write(bytes)
    }

    func close(_ cause: HerdrBridgeCloseCause) async {
        closesStarted += 1
        if holding {
            await withCheckedContinuation { held = $0 }
        }
        await inner.close(cause)
        closed.withLock { $0 = true }
    }

    func release() {
        holding = false
        held?.resume()
        held = nil
    }

    struct CloseNeverStarted: Error {}

    /// Returns once a close has started; throws if none has after two seconds.
    func waitForCloseToStart() async throws {
        for _ in 0..<200 where closesStarted == 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard closesStarted > 0 else { throw CloseNeverStarted() }
    }
}

/// Every reason a connection's `onEnd` heard.
private final class EndRecorder: Sendable {
    private let heard = Mutex<[HerdrCoreConnectionError]>([])

    var reasons: [HerdrCoreConnectionError] { heard.withLock { $0 } }

    func record(_ reason: HerdrCoreConnectionError) {
        heard.withLock { $0.append(reason) }
    }
}

private extension HerdrCoreNotification {
    var seq: UInt64 {
        switch self {
        case .event(let event): event.seq
        case .missed(let snapshot): snapshot.seq
        }
    }
}
