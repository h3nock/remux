import Foundation
import Synchronization

/// Why a connection to core ended.
enum HerdrCoreConnectionError: Error, Equatable, LocalizedError {
    /// The bridge failed as it reports it: the program missing on the server, or the SSH channel.
    case bridge(HerdrBridgeError)
    /// The stream failed another way; the text is for the person.
    case transport(String)
    case wire(HerdrCoreWireError)
    /// Core refused the hello.
    case refused(HerdrCoreCallError)
    /// Core's hello says it can't serve Remux.
    case incompatible(String)
    case unsupportedVersion(String)
    /// Nothing came from core in time.
    case unresponsive
    /// The stream ended, or its owner closed the connection.
    case closed

    var errorDescription: String? {
        switch self {
        case .bridge(let error): error.errorDescription
        case .transport(let detail): detail
        case .wire(let error): error.errorDescription
        case .refused(let error): "Herdr Core refused the connection: \(error.message)"
        case .incompatible(let reason): "This Herdr Core can't serve Remux: \(reason)."
        case .unsupportedVersion(let version): BackendProblem.unsupportedVersion(version).message(for: .herdrCore)
        case .unresponsive: "Herdr Core stopped responding."
        case .closed: "The connection to Herdr Core ended."
        }
    }
}

/// Core didn't answer one call in time; the connection goes on.
struct HerdrCoreNoReply: Error, Equatable, LocalizedError {
    let method: String

    var errorDescription: String? { "Herdr Core didn't answer \(method) in time." }
}

/// A call core has been asked, to wait on once.
struct HerdrCoreCall<Value: Sendable>: Sendable {
    fileprivate let values: AsyncThrowingStream<Value, Error>

    /// Core's result. Throws its refusal (`HerdrCoreCallError`), `HerdrCoreNoReply` when it didn't come in time for a
    /// call that opens no channel, what ended the connection, or `CancellationError` when the waiting task is
    /// cancelled. A call given up whose result opens a channel has that channel closed when the result comes.
    var value: Value {
        get async throws {
            for try await value in values { return value }
            throw CancellationError()
        }
    }
}

/// What an attach stream carries, in the order core sent it.
enum HerdrCoreStreamEvent: Equatable, Sendable {
    /// Terminal bytes, which the reader credits once consumed (`HerdrCoreConnection.credit(_:bytes:)`).
    case data([UInt8])
    /// The terminal's grid changed: it applies before the data after it. Core sends it on the stream to an observer
    /// whose attach confirmed `resize_notifications`, and a typing viewer hears it only from a subscription's `size`
    /// event (`viewers.rs` `apply_size`), which the connection puts here where it reads it, between the bytes read
    /// before it and those after.
    case resize(columns: UInt16, rows: UInt16)
    /// Core ended the stream; nothing follows. Nil when it gave no reason it could read.
    case closed(HerdrCoreStreamEnd?)
}

/// Why core ended a stream: how the terminal's program ended (`runtime.rs` `finish`).
struct HerdrCoreStreamEnd: Decodable, Equatable, Sendable {
    /// `exited`, `killed`, `server_stop`, `signaled` and so on, as a terminal record's `reason`.
    let reason: String
    let exitCode: Int32?
    let signal: Int32?

    private enum CodingKeys: String, CodingKey {
        case reason, signal
        case exitCode = "exit_code"
    }
}

struct HerdrCoreAttachment<Reply: HerdrCoreChannelReply>: Sendable {
    let reply: Reply
    /// The channel's stream. It finishes after `.closed`, and throws what ended the connection if that came first.
    let events: AsyncThrowingStream<HerdrCoreStreamEvent, Error>
}

struct HerdrCoreSubscription<Snapshot: HerdrCoreSequenced, Event: HerdrCoreSequenced>: Sendable {
    let snapshot: Snapshot
    /// The changes after `snapshot`, in order; throws what ended the connection.
    let notifications: HerdrCoreNotifications<Snapshot, Event>
}

/// A subscription's notifications, each credited to core as its reader takes it, as Herdr's desktop credits events
/// as its loop reads them (`window.rs`). A reader that falls behind holds core back rather than a queue here; core
/// then drops what it holds for one `missed` (`events.rs` `deliver_event`).
struct HerdrCoreNotifications<Snapshot: HerdrCoreSequenced, Event: HerdrCoreSequenced>: AsyncSequence, Sendable {
    typealias Element = HerdrCoreNotification<Snapshot, Event>

    /// Each notification, with the bytes taking it credits.
    fileprivate let base: AsyncThrowingStream<(Element, Int), Error>
    fileprivate let credit: @Sendable (Int) -> Void

    struct AsyncIterator: AsyncIteratorProtocol {
        fileprivate var base: AsyncThrowingStream<(Element, Int), Error>.AsyncIterator
        fileprivate let credit: @Sendable (Int) -> Void

        mutating func next() async throws -> Element? {
            guard let (notification, bytes) = try await base.next() else { return nil }
            if bytes > 0 { credit(bytes) }
            return notification
        }
    }

    func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(base: base.makeAsyncIterator(), credit: credit)
    }
}

/// One framed connection to a core over one bridge: the hello, calls on channel 0, and the channels they
/// open. It owns the bridge from the start, and only it closes it.
///
/// Everything goes out through one locked outbox, in the order it was queued, from any thread without waiting for
/// the actor; one writer hands the bridge everything queued in one write. Calls queued before `open()` go in the
/// hello's write, behind it. One reader routes what comes back: replies by id, since core runs calls side by side
/// (`server.rs` `read_frames`), and each channel's frames to its stream in order.
///
/// It ends once, however it ends (`close()`, the bridge's end or failure, bytes that aren't core's, a refused
/// hello, or a hello, a subscribe, an attach or a subscription that waits too long): the bridge closes, then every
/// waiting call fails, every stream finishes, `onEnd` hears why and its tasks stop.
actor HerdrCoreConnection {
    struct Timing: Sendable {
        /// How long core has to answer the hello. `connect` may wait up to 15 s for a core that is stopping to let go,
        /// and as long again for the one it starts (core `client.rs` `connect_starting`); core's own SSH link to
        /// another machine gives the hello 20 s (core `machines.rs` `dial_once`). Nothing else runs out meanwhile, since
        /// core reads no call before it, and the calls queued with it count their own time from its answer.
        var hello: Duration = .seconds(20)
        /// How long core has to answer a call, counted from the call. A call that opens a channel ends the connection
        /// by running out: core answers a subscribe at once, and an attach to a terminal on this computer, the only
        /// ones Remux lists, as soon as it has queued the first paint (`viewers.rs` `attach`), so one never answered
        /// leaves the path in doubt, and the link comes back on a new connection (`HerdrCoreLinks`). Another call's
        /// fails that call alone, as in Herdr's desktop (`hc.rs` `call_timeout`), as does an attach asked to
        /// (`attach(_:returning:timeout:failsAlone:)`).
        var reply: Duration = .seconds(10)
        /// Silence that ends the connection while a subscription is open: three of the heartbeats core sends a
        /// quiet subscription (`server.rs` `heartbeat_every`, 15 s).
        var subscription: Duration = .seconds(45)
    }

    private struct Pending {
        let method: String
        let decode: HerdrCoreRPC.ResultDecoder
        /// For a call whose result opens a channel: what receives the channel's frames, and what the call returns.
        let open: ((any Sendable) -> Opened)?
        /// Hands the caller its result or its failure; false when the caller has gone.
        let complete: (Result<any Sendable, Error>) -> Bool
        let budget: Duration
        /// Its running out ends the connection: the hello's, and a call's that opens a channel, unless it fails alone.
        let vital: Bool
        /// A call that opens a channel and ran out alone: its caller has had the failure, and it waits on for core's
        /// answer only to close the channel that answer opens.
        var isAbandoned = false
        var queuedAt: ContinuousClock.Instant
        var due: ContinuousClock.Instant { queuedAt + budget }
    }

    private struct Opened {
        let channel: UInt32
        let receiver: Receiver
        let result: any Sendable
    }

    private enum Receiver {
        /// An attach stream, and the address of its terminal.
        case stream(AsyncThrowingStream<HerdrCoreStreamEvent, Error>.Continuation, terminal: String)
        case events(any EventReceiver)

        var isEvents: Bool {
            if case .events = self { return true }
            return false
        }

        func finish(throwing error: Error?) {
            switch self {
            case .stream(let continuation, _): continuation.finish(throwing: error)
            case .events(let receiver): receiver.finish(throwing: error)
            }
        }
    }

    /// What waits to be written and what each open channel is owed, under one lock, so frames and credit go out
    /// in the order they were queued.
    private struct Outbox {
        var bytes = HerdrCoreWire.hello
        /// Bytes consumed on each open channel and not yet credited.
        var owed: [UInt32: Int] = [:]
        var isClosed = false
        /// The writer has taken the bytes the hello is in, so it may be on its way.
        var helloTaken = false

        mutating func queue(_ frame: HerdrCoreFrame) -> Bool {
            guard !isClosed else { return false }
            frame.append(to: &bytes)
            return true
        }

        mutating func credit(_ channel: UInt32, _ count: Int) -> Bool {
            guard !isClosed, let before = owed[channel] else { return false }
            let total = before + count
            guard total >= HerdrCoreWire.creditBatch else {
                owed[channel] = total
                return false
            }
            owed[channel] = 0
            HerdrCoreFrame.credit(channel, count: UInt32(clamping: total)).append(to: &bytes)
            return true
        }

        mutating func take() -> [UInt8] {
            let taken = bytes
            bytes = []
            if !taken.isEmpty { helloTaken = true }
            return taken
        }
    }

    private nonisolated let transport: any HerdrBridgeTransport
    private let timing: Timing
    private let now: @Sendable () -> ContinuousClock.Instant
    private let sleep: @Sendable (ContinuousClock.Instant) async throws -> Void
    private let onEnd: @Sendable (HerdrCoreConnectionError) -> Void
    private nonisolated let outbox = Mutex(Outbox())
    private nonisolated let writes: AsyncStream<Void>
    private nonisolated let wakeWriter: AsyncStream<Void>.Continuation
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()
    private let decoder = JSONDecoder()

    private var splitter = HerdrCoreFrameSplitter()
    private var framed = false
    private var nextID: UInt64 = 1
    private var pending: [UInt64: Pending] = [:]
    private var receivers: [UInt32: Receiver] = [:]
    /// Frames for channels not announced yet, in order, kept only while a call that opens a channel waits for its
    /// reply. Bounded by core: it sends a channel nobody has credited no more than its window.
    private var early: [UInt32: [HerdrCoreFrame]] = [:]
    private var ending: HerdrCoreConnectionError?
    private var teardown: Task<Void, Never>?
    private var reader: Task<Void, Never>?
    private var writer: Task<Void, Never>?
    /// The one deadline, sleeping until `armedDue`.
    private var deadline: Task<Void, Never>?
    private var armedDue: ContinuousClock.Instant?
    private var lastHeard: ContinuousClock.Instant
    /// Whether the app is in front, as `setAppActive` was last told: each time the actor takes it, it takes the
    /// newest, whatever order the calls reach it in.
    private nonisolated let toldAppActive = Mutex(true)
    private var appActive = true

    /// `onEnd` hears once why the connection ended, however it ended, once its bridge has closed.
    init<C: Clock>(
        transport: any HerdrBridgeTransport,
        timing: Timing = Timing(),
        clock: C = ContinuousClock(),
        onEnd: @escaping @Sendable (HerdrCoreConnectionError) -> Void = { _ in }
    ) where C.Instant == ContinuousClock.Instant {
        self.transport = transport
        self.timing = timing
        self.onEnd = onEnd
        now = { clock.now }
        sleep = { try await clock.sleep(until: $0, tolerance: nil) }
        lastHeard = clock.now
        (writes, wakeWriter) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    // MARK: - Opening

    /// Writes the hello and every call queued before it, in one write, and returns core's hello once it is checked:
    /// it must answer id 0, speak generation 1, switch to framed mode, and offer what Remux uses. A refused or
    /// unfit hello ends the connection, and the queued calls fail with why. Cancelling it ends the connection and
    /// throws `CancellationError`, however far the opening got.
    func open() async throws -> HerdrCoreHello {
        precondition(reader == nil, "A connection opens once.")
        if Task.isCancelled {
            await close()
            throw CancellationError()
        }
        let hello: HerdrCoreCall<HerdrCoreHello> = register(
            HerdrCoreWire.helloID,
            method: "hello",
            budget: timing.hello,
            vital: true,
            decode: { try $0.decode(HerdrCoreHello.self, forKey: .result) }
        )
        lastHeard = now()
        writer = Task { await self.writeQueued() }
        reader = Task { await self.readUntilEnd() }
        wakeWriter.yield()
        updateDeadline()
        do {
            let answered = try await withTaskCancellationHandler {
                try await hello.value
            } onCancel: {
                Task { await self.close() }
            }
            guard !Task.isCancelled else { throw CancellationError() }
            return answered
        } catch {
            // The ending a cancellation starts can reach the hello before the cancellation does.
            guard Task.isCancelled else { throw error }
            await close()
            throw CancellationError()
        }
    }

    /// Ends the connection and returns once it has ended, as `onEnd` then hears.
    func close() async {
        await end(.closed, cause: nil)
    }

    // MARK: - Calls

    /// Asks core `method` behind everything queued before it, without waiting for the answer. `timeout` replaces
    /// `Timing.reply` for a call core itself lets run longer, as one it forwards to another machine
    /// (`config.rs` `machine_timeout`, 30 s unless set).
    func call<Value: Decodable & Sendable>(
        _ method: String,
        _ params: some Encodable & Sendable,
        returning: Value.Type = Value.self,
        timeout: Duration? = nil
    ) throws -> HerdrCoreCall<Value> {
        precondition(
            method != "terminal.attach" && method != "events.subscribe",
            "\(method) opens a channel: use attach() or subscribe(), which take the channel's frames from the first."
        )
        return try request(method, payload: encoded(method, params), timeout: timeout, decode: { try $0.decode(Value.self, forKey: .result) })
    }

    /// As `call(_:_:returning:timeout:)`, with params that go as they are written, such as a document's own JSON,
    /// which an `Encodable` would reorder and respell.
    func call<Value: Decodable & Sendable>(
        _ method: String,
        json params: HerdrCoreJSON,
        returning: Value.Type = Value.self,
        timeout: Duration? = nil
    ) throws -> HerdrCoreCall<Value> {
        // As the encoder writes a request: its keys sorted.
        let envelope = HerdrCoreJSON.object([
            .init(key: "id", value: .number(String(nextID))),
            .init(key: "jsonrpc", value: .string("2.0")),
            .init(key: "method", value: .string(method)),
            .init(key: "params", value: params),
        ])
        return try request(method, payload: envelope.bytes, timeout: timeout, decode: { try $0.decode(Value.self, forKey: .result) })
    }

    /// Subscribes to every change, unfiltered, so each event reaches it in order (`HerdrCoreEventReader`). The
    /// channel opens unpaused, so events can come before the answer (`api.rs` `events_subscribe`); they are held
    /// and follow the snapshot. Its channel is credited `HerdrCoreWire.eventsHeadStart` as it opens, then as its
    /// reader takes each notification (`HerdrCoreNotifications`), so it's read as it comes: what isn't taken holds
    /// back core's events and the heartbeats the subscription's silence rule listens for (`server.rs` `heartbeat`).
    /// An answer that doesn't come in time ends the connection.
    func subscribe<Snapshot: HerdrCoreSequenced, Event: HerdrCoreSequenced>(
        snapshot: Snapshot.Type,
        event: Event.Type,
        timeout: Duration? = nil
    ) throws -> HerdrCoreCall<HerdrCoreSubscription<Snapshot, Event>> {
        let decode = Self.opening(HerdrCoreSubscribed<Snapshot>.self)
        let payload = try encoded("events.subscribe", HerdrCoreNoParams())
        return try request("events.subscribe", payload: payload, timeout: timeout, decode: decode, open: { [weak self] value in
            let subscribed = value as! HerdrCoreSubscribed<Snapshot>
            let channel = subscribed.channel
            let (base, continuation) = AsyncThrowingStream<(HerdrCoreNotification<Snapshot, Event>, Int), Error>
                .makeStream()
            self?.closeWhenAbandoned(continuation, channel: channel)
            let notifications = HerdrCoreNotifications(base: base, credit: { [weak self] in self?.credit(channel, bytes: $0) })
            return Opened(
                channel: channel,
                receiver: .events(EventChannel(reader: HerdrCoreEventReader(after: subscribed.snapshot), continuation: continuation)),
                result: HerdrCoreSubscription(snapshot: subscribed.snapshot, notifications: notifications)
            )
        })
    }

    /// Attaches to a terminal, once `open()` has returned. Its stream gets no credit but what its reader gives
    /// (`credit(_:bytes:)`), so a stream nobody draws stops at core's window. It carries the terminal's grid as this
    /// connection's subscription tells it, from the reply on. An answer that doesn't come in time ends the connection,
    /// unless the attach `failsAlone`: then it alone fails, with `HerdrCoreNoReply`, and the channel a late answer
    /// opens is closed. One may where the subscription's silence (`Timing.subscription`) still ends a connection whose
    /// path has gone, as for a load of earlier output.
    func attach<Reply: HerdrCoreAttachReply>(
        _ params: some Encodable & Sendable,
        returning: Reply.Type,
        timeout: Duration? = nil,
        failsAlone: Bool = false
    ) throws -> HerdrCoreCall<HerdrCoreAttachment<Reply>> {
        // Core sets a typing viewer's size before it answers (`viewers.rs` `attach`), and a remembered address may
        // name another program on another core.
        precondition(
            framed || ending != nil,
            "attach() must wait for open(): an attach resizes its terminal, and only the hello says which core this is."
        )
        let payload = try encoded("terminal.attach", params)
        return try request("terminal.attach", payload: payload, timeout: timeout, failsAlone: failsAlone, decode: Self.opening(Reply.self), open: { [weak self] value in
            let reply = value as! Reply
            let (events, continuation) = AsyncThrowingStream<HerdrCoreStreamEvent, Error>.makeStream()
            self?.closeWhenAbandoned(continuation, channel: reply.channel)
            return Opened(
                channel: reply.channel,
                receiver: .stream(continuation, terminal: reply.address),
                result: HerdrCoreAttachment(reply: reply, events: events)
            )
        })
    }

    /// Decodes a channel-opening call's result. One that isn't its type still names the channel core opened where
    /// it can, so that channel is closed instead of left streaming to nobody.
    private static func opening<Reply: HerdrCoreChannelReply>(_ type: Reply.Type) -> HerdrCoreRPC.ResultDecoder {
        { container in
            do {
                return try container.decode(Reply.self, forKey: .result)
            } catch {
                guard let opened = try? container.decode(OpenedChannel.self, forKey: .result) else { throw error }
                throw UnreadableOpening(channel: opened.channel)
            }
        }
    }

    private struct OpenedChannel: Decodable {
        let channel: UInt32
    }

    private struct UnreadableOpening: Error {
        let channel: UInt32
    }

    /// A stream its reader drops, or stops reading, closes its channel. Core never numbers a channel twice
    /// (`wire.rs` `Conn::new_channel`), so a close that lands late can't close another.
    private nonisolated func closeWhenAbandoned<Element: Sendable>(
        _ continuation: AsyncThrowingStream<Element, Error>.Continuation,
        channel: UInt32
    ) {
        continuation.onTermination = { [weak self] termination in
            guard case .cancelled = termination else { return }
            Task { await self?.closeChannel(channel) }
        }
    }

    /// The next call's request, `method` with `params`.
    private func encoded(_ method: String, _ params: some Encodable) throws -> [UInt8] {
        try [UInt8](encoder.encode(HerdrCoreRPC.Request(id: nextID, method: method, params: params)))
    }

    /// Queues `payload`, the request of the call numbered `nextID`. One that opens a channel ends the connection if it
    /// runs out (`Timing.reply`), unless it `failsAlone`.
    private func request<Value: Sendable>(
        _ method: String,
        payload: [UInt8],
        timeout: Duration?,
        failsAlone: Bool = false,
        decode: @escaping HerdrCoreRPC.ResultDecoder,
        open: ((any Sendable) -> Opened)? = nil
    ) throws -> HerdrCoreCall<Value> {
        // Core ends the connection on a longer frame, so only this call is refused, as core refuses its own
        // (`remote.rs` `call_into`).
        guard payload.count <= HerdrCoreWire.maximumPayload else {
            throw HerdrCoreWireError.frameTooLarge(payload.count)
        }
        let budget = timeout ?? timing.reply
        let call: HerdrCoreCall<Value> = register(
            nextID, method: method, budget: budget, vital: open != nil && !failsAlone, decode: decode, open: open
        )
        nextID += 1
        if ending == nil {
            send(.data(0, payload))
            updateDeadline()
        }
        return call
    }

    private func register<Value: Sendable>(
        _ id: UInt64,
        method: String,
        budget: Duration,
        vital: Bool,
        decode: @escaping HerdrCoreRPC.ResultDecoder,
        open: ((any Sendable) -> Opened)? = nil
    ) -> HerdrCoreCall<Value> {
        let (values, continuation) = AsyncThrowingStream<Value, Error>.makeStream()
        if let ending {
            // Like every call that was waiting, it hears of the end once the bridge has closed.
            let teardown = self.teardown
            Task {
                await teardown?.value
                continuation.finish(throwing: ending)
            }
        } else {
            pending[id] = Pending(
                method: method,
                decode: decode,
                open: open,
                complete: { result in
                    switch result {
                    case .success(let value):
                        defer { continuation.finish() }
                        if case .terminated = continuation.yield(value as! Value) { return false }
                        return true
                    case .failure(let error):
                        continuation.finish(throwing: error)
                        return true
                    }
                },
                budget: budget,
                vital: vital,
                queuedAt: now()
            )
        }
        return HerdrCoreCall(values: values)
    }

    // MARK: - Sending on channels

    /// Queues a frame behind everything queued before it, without waiting. False after the connection ended, or
    /// for a payload longer than core takes, which would end the connection.
    @discardableResult
    nonisolated func send(_ frame: HerdrCoreFrame) -> Bool {
        guard frame.payload.count <= HerdrCoreWire.maximumPayload else { return false }
        let queued = outbox.withLock { $0.queue(frame) }
        if queued { wakeWriter.yield() }
        return queued
    }

    /// `bytes` of an open channel were consumed: core is credited once `HerdrCoreWire.creditBatch` is owed.
    nonisolated func credit(_ channel: UInt32, bytes: Int) {
        if outbox.withLock({ $0.credit(channel, bytes) }) { wakeWriter.yield() }
    }

    /// Leaves a channel: its stream finishes, and its bytes still on their way are dropped. Core detaches it and
    /// answers with an empty CLOSE (`server.rs` `read_frames`).
    func closeChannel(_ channel: UInt32) {
        guard let receiver = receivers.removeValue(forKey: channel) else { return }
        receiver.finish(throwing: nil)
        early[channel] = nil
        outbox.withLock { _ = $0.owed.removeValue(forKey: channel) }
        send(.close(channel))
        updateDeadline()
    }

    // MARK: - Writing and reading

    private nonisolated func writeQueued() async {
        for await _ in writes {
            let bytes = outbox.withLock { $0.take() }
            guard !bytes.isEmpty else { continue }
            do {
                try await transport.write(bytes)
            } catch {
                await end(Self.connectionError(error), cause: .finished)
                return
            }
        }
    }

    private func readUntilEnd() async {
        do {
            while ending == nil {
                guard let chunk = try await transport.read() else {
                    throw splitter.isEmpty ? HerdrCoreConnectionError.closed : .wire(.truncated)
                }
                guard ending == nil else { return }
                lastHeard = now()
                splitter.append(chunk)
                if !framed {
                    guard let line = try splitter.nextLine() else { continue }
                    try receiveHello(line)
                    framed = true
                }
                while ending == nil, let frame = try splitter.nextFrame() {
                    try receive(frame)
                }
            }
        } catch {
            await end(Self.connectionError(error), cause: .finished)
        }
    }

    /// The plain-mode line answers the hello alone; core reads what follows it as frames.
    private func receiveHello(_ line: [UInt8]) throws {
        let reply = try decodeReply(line, what: "the hello")
        guard reply.id == HerdrCoreWire.helloID, let outcome = reply.outcome else {
            throw HerdrCoreConnectionError.incompatible("its first reply isn't the hello's")
        }
        switch outcome {
        case .error(let error):
            throw HerdrCoreConnectionError.refused(error)
        case .result(.failure):
            throw HerdrCoreConnectionError.incompatible("its hello isn't core's")
        case .result(.success(let value)):
            let hello = value as! HerdrCoreHello
            if let error = hello.incompatibility { throw error }
            _ = pending.removeValue(forKey: HerdrCoreWire.helloID)?.complete(.success(hello))
            // Core reads no call before the hello, so the calls waiting count their time from its answer.
            let answered = now()
            for id in pending.keys {
                pending[id]?.queuedAt = answered
            }
            updateDeadline()
        }
    }

    private func receive(_ frame: HerdrCoreFrame) throws {
        if frame.channel == 0 {
            if frame.kind == .data { try receiveReply(frame.payload) }
            return
        }
        guard let receiver = receivers[frame.channel] else {
            if isOpeningAChannel { early[frame.channel, default: []].append(frame) }
            return
        }
        switch (receiver, frame.kind) {
        case (.events(let events), .data):
            let read = try events.receive(frame.payload, using: decoder)
            credit(frame.channel, bytes: read.unread)
            for size in read.sizes {
                deliver(size)
            }
        case (.stream(let stream, _), .data):
            stream.yield(.data(frame.payload))
        case (.stream(let stream, _), .resize) where frame.payload.count == 4:
            let payload = frame.payload
            stream.yield(.resize(
                columns: UInt16(payload[0]) | UInt16(payload[1]) << 8,
                rows: UInt16(payload[2]) | UInt16(payload[3]) << 8
            ))
        case (_, .close):
            receivers[frame.channel] = nil
            outbox.withLock { _ = $0.owed.removeValue(forKey: frame.channel) }
            if case .stream(let stream, _) = receiver {
                // The stream is over whatever its reason says.
                let end = frame.payload.isEmpty ? nil : try? decoder.decode(HerdrCoreStreamEnd.self, from: Data(frame.payload))
                stream.yield(.closed(end))
            }
            receiver.finish(throwing: nil)
            updateDeadline()
        default:
            break
        }
    }

    /// A grid core gave a terminal reaches each of its attach streams before the bytes read after it, so a typing
    /// viewer's terminal changes grid where core's own screen did, as closely as core's turns between channels allow
    /// (`wire.rs` `Outbox::next_frame`). A stream opened later starts from its attach's grid.
    private func deliver(_ size: HerdrCoreTerminalSize) {
        for case .stream(let stream, let terminal) in receivers.values where terminal == size.terminal {
            stream.yield(.resize(columns: size.columns, rows: size.rows))
        }
    }

    private func receiveReply(_ payload: [UInt8]) throws {
        let reply = try decodeReply(payload, what: "a reply")
        guard let id = reply.id, let outcome = reply.outcome, let call = pending.removeValue(forKey: id) else { return }
        defer {
            if !isOpeningAChannel { early.removeAll() }
            updateDeadline()
        }
        switch outcome {
        case .error(let error):
            _ = call.complete(.failure(error))
        case .result(.failure(let error)):
            // One record core describes differently fails its own call, not every pane on the connection.
            if let unreadable = error as? UnreadableOpening {
                early[unreadable.channel] = nil
                send(.close(unreadable.channel))
            }
            _ = call.complete(.failure(HerdrCoreWireError.invalidMessage("the result of \(call.method)")))
        case .result(.success(let value)):
            guard let open = call.open else {
                _ = call.complete(.success(value))
                return
            }
            let opened = open(value)
            receivers[opened.channel] = opened.receiver
            outbox.withLock { $0.owed[opened.channel] = 0 }
            if call.complete(.success(opened.result)) {
                if opened.receiver.isEvents { credit(opened.channel, bytes: HerdrCoreWire.eventsHeadStart) }
                for frame in early.removeValue(forKey: opened.channel) ?? [] {
                    try receive(frame)
                }
            } else {
                // Its caller gave up, but core opened the channel all the same.
                closeChannel(opened.channel)
            }
        }
    }

    private func decodeReply(_ payload: [UInt8], what: String) throws -> HerdrCoreRPC.Reply {
        decoder.userInfo[HerdrCoreRPC.resultDecoders] = pending.mapValues(\.decode)
        decoder.userInfo[HerdrCoreRPC.reply] = payload
        defer { decoder.userInfo[HerdrCoreRPC.reply] = nil }
        do {
            return try decoder.decode(HerdrCoreRPC.Reply.self, from: Data(payload))
        } catch {
            throw HerdrCoreWireError.invalidMessage(what)
        }
    }

    /// A call that opens a channel waits for its reply, so frames for a channel not announced yet may be its.
    /// An abandoned attach's channel sends nothing before its answer: core opens it paused until the answer is out
    /// (`viewers.rs` `attach`, `server.rs`).
    private var isOpeningAChannel: Bool {
        pending.values.contains { $0.open != nil && !$0.isAbandoned }
    }

    // MARK: - Deadlines

    /// In the background no wait runs out: a suspended phone reads nothing, and its silence isn't core's. Back in
    /// front, every wait starts over, so a reply already waiting unread isn't taken for silence, as Herdr's endpoint
    /// connection does (`HerdrConnection.setAppActive`). Said from anywhere without waiting, the hello still on its way
    /// included; the newest call counts.
    nonisolated func setAppActive(_ active: Bool) {
        toldAppActive.withLock { $0 = active }
        Task { await takeAppActive() }
    }

    private func takeAppActive() {
        let active = toldAppActive.withLock { $0 }
        guard active != appActive else { return }
        appActive = active
        if active {
            let resumed = now()
            lastHeard = resumed
            for id in pending.keys {
                pending[id]?.queuedAt = resumed
            }
        }
        updateDeadline()
    }

    /// When the soonest wait runs out: a call's answer, or a subscription's silence. Nil while nothing is awaited.
    /// Until the hello is answered only its wait runs, since core reads nothing else before it.
    private var nextDue: ContinuousClock.Instant? {
        if let hello = pending[HerdrCoreWire.helloID] { return hello.due }
        var due: ContinuousClock.Instant?
        for call in pending.values where !call.isAbandoned {
            due = min(due ?? call.due, call.due)
        }
        if receivers.values.contains(where: \.isEvents) {
            let silence = lastHeard + timing.subscription
            due = min(due ?? silence, silence)
        }
        return due
    }

    /// Arms the one deadline for the soonest wait whenever what is awaited changes. Bytes arriving only move a
    /// subscription's silence later, which the deadline finds when it wakes.
    private func updateDeadline() {
        let due = ending == nil && reader != nil && appActive ? nextDue : nil
        guard due != armedDue else { return }
        deadline?.cancel()
        armedDue = due
        deadline = due == nil ? nil : Task { await self.runDeadline() }
    }

    private func runDeadline() async {
        while !Task.isCancelled, ending == nil, let due = nextDue {
            armedDue = due
            if now() < due {
                try? await sleep(due)
            } else {
                await expireDue()
            }
        }
        guard !Task.isCancelled else { return }
        deadline = nil
        armedDue = nil
    }

    /// A subscription's silence, or an unanswered hello, subscribe or attach, ends the connection, ahead of any call due
    /// with it; another call that has waited too long fails alone.
    private func expireDue() async {
        let now = now()
        if receivers.values.contains(where: \.isEvents), lastHeard + timing.subscription <= now {
            return await end(.unresponsive, cause: .unresponsive)
        }
        if pending.values.contains(where: { $0.vital && $0.due <= now }) {
            return await end(.unresponsive, cause: .unresponsive)
        }
        for (id, call) in pending where call.due <= now && !call.isAbandoned {
            // One that opens a channel waits on, so the channel a late answer opens is closed (`receiveReply`).
            if call.open != nil { pending[id]?.isAbandoned = true } else { pending[id] = nil }
            _ = call.complete(.failure(HerdrCoreNoReply(method: call.method)))
        }
    }

    // MARK: - Ending

    /// The bridge closes before anyone hears of the end: an invalidating close hands the SSH connection back as
    /// not reusable before it returns (`HerdrSSHBridge.close`), so a reconnect that follows can't be given it. An
    /// ending that comes meanwhile waits for the same teardown.
    ///
    /// A nil `cause` is the owner giving up, which leaves the path in doubt only while the hello may be on its way
    /// and is unanswered. That is read as the outbox closes, in the same lock, since the writer takes the hello off
    /// the actor until then.
    private func end(_ reason: HerdrCoreConnectionError, cause: HerdrBridgeCloseCause?) async {
        if let teardown { return await teardown.value }
        ending = reason
        let helloTaken = outbox.withLock { outbox in
            outbox.isClosed = true
            outbox.bytes = []
            outbox.owed = [:]
            return outbox.helloTaken
        }
        let cause = cause ?? (helloTaken && !framed ? .givenUpWhileOpening : .finished)
        wakeWriter.finish()
        let calls = Array(pending.values)
        let ended = Array(receivers.values)
        pending.removeAll()
        receivers.removeAll()
        early.removeAll()
        // The bridge's close is what ends a read or a write waiting on it; the tasks stop after it, since one of
        // them may be running this.
        let tasks = [reader, writer, deadline]
        deadline = nil
        armedDue = nil
        let teardown = Task {
            await transport.close(cause)
            for call in calls {
                _ = call.complete(.failure(reason))
            }
            for receiver in ended {
                receiver.finish(throwing: reason)
            }
            onEnd(reason)
            for task in tasks {
                task?.cancel()
            }
        }
        self.teardown = teardown
        await teardown.value
    }

    private static func connectionError(_ error: Error) -> HerdrCoreConnectionError {
        switch error {
        case let error as HerdrCoreConnectionError: error
        case let error as HerdrCoreWireError: .wire(error)
        case let error as HerdrBridgeError: .bridge(error)
        case let error as LocalizedError: .transport(error.errorDescription ?? "The connection to Herdr Core failed.")
        default: .transport("The connection to Herdr Core failed: \(String(describing: error)).")
        }
    }
}

/// An events channel's reader and its subscriber, as the connection holds them whatever their types.
private protocol EventReceiver: AnyObject {
    /// Delivers what `payload` completes. Returns the bytes no notification carries to its reader, which are
    /// credited now, and the grids the notifications give terminals, in order.
    func receive(_ payload: [UInt8], using decoder: JSONDecoder) throws -> (unread: Int, sizes: [HerdrCoreTerminalSize])
    func finish(throwing error: Error?)
}

private final class EventChannel<Snapshot: HerdrCoreSequenced, Event: HerdrCoreSequenced>: EventReceiver {
    private var reader: HerdrCoreEventReader<Snapshot, Event>
    private let continuation: AsyncThrowingStream<(HerdrCoreNotification<Snapshot, Event>, Int), Error>.Continuation

    init(
        reader: HerdrCoreEventReader<Snapshot, Event>,
        continuation: AsyncThrowingStream<(HerdrCoreNotification<Snapshot, Event>, Int), Error>.Continuation
    ) {
        self.reader = reader
        self.continuation = continuation
    }

    /// The frame's bytes ride the last notification it completes, so they're credited once its reader has taken
    /// them all, as Herdr's desktop credits a frame after applying it (`window.rs`). A frame that completes none,
    /// the start of a long line or heartbeats, is credited without waiting for the reader, so a line longer than the
    /// window can finish.
    func receive(_ payload: [UInt8], using decoder: JSONDecoder) throws -> (unread: Int, sizes: [HerdrCoreTerminalSize]) {
        var held: HerdrCoreNotification<Snapshot, Event>?
        var sizes: [HerdrCoreTerminalSize] = []
        defer { if let held { continuation.yield((held, payload.count)) } }
        try reader.take(payload, using: decoder) { notification in
            if let held { continuation.yield((held, 0)) }
            held = notification
            sizes += notification.sizes
        }
        return (held == nil ? payload.count : 0, sizes)
    }

    func finish(throwing error: Error?) {
        continuation.finish(throwing: error)
    }
}
