import Foundation

/// A core's terminals and its layout document, kept current over one connection as Herdr's desktop keeps its own (app
/// `window.rs`, its events loop; `mirror_sync.rs`), and the layout's edits, written on it.
enum HerdrCoreLive {
    struct State: Equatable, Sendable {
        var terminals: HerdrCoreTerminals
        /// The layout document as last read or written; nil until a read succeeds. A read that fails later leaves it,
        /// as the desktop goes on showing the layout it has (`window.rs` `documents_updated`).
        var document: HerdrCoreLayoutDocument?
        /// Why the latest read of the document failed; nil while none has finished, and once one succeeds.
        var documentFailure: HerdrCoreDocumentFailure?
    }

    /// One connection's states, and where its layout edits go.
    struct Following: Sendable {
        /// The state from the subscription's snapshot on, again whenever it changes. Each state is whole, and an
        /// iteration that falls behind gets only the newest. It throws what ended the connection, or why the
        /// subscription failed. Cancelling the task that iterates it, or releasing it, stops the work and closes the
        /// events channel; leaving the loop alone doesn't.
        let states: AsyncThrowingStream<State, Error>
        fileprivate let keeper: Keeper

        /// Writes `edit`, made in `layout`, after the read or write running now: in the layout as last read or
        /// written, at its version, unless a read since brought another screen's. The states follow what came of it.
        /// Returns once core has answered, or the connection ended.
        func write(_ edit: HerdrCoreLayoutDocument.Edit, in layout: HerdrCoreLayoutDocument) async -> HerdrCoreLayoutWrite {
            await keeper.write(edit, in: layout)
        }
    }

    /// Subscribes to `connection`'s events and asks for the layout document before it returns, so on a connection not
    /// yet open both go in the hello's write.
    static func follow(_ connection: HerdrCoreConnection) async throws -> Following {
        let subscribing = try await connection.subscribe(snapshot: HerdrCoreTerminalSnapshot.self, event: HerdrCoreEvent.self)
        // The layout comes with the snapshot, a round trip sooner than from the read that follows the subscription's
        // answer, which the desktop makes alone.
        let early = try await HerdrCoreLayoutDocument.read(on: connection)
        let (states, continuation) = AsyncThrowingStream.makeStream(of: State.self, bufferingPolicy: .bufferingNewest(1))
        let keeper = Keeper(connection: connection, continuation: continuation)
        let task = Task {
            do {
                let subscription = try await subscribing.value
                try await keeper.run(subscription, early: early)
            } catch {
                continuation.finish(throwing: error)
            }
            await keeper.end()
        }
        continuation.onTermination = { _ in task.cancel() }
        return Following(states: states, keeper: keeper)
    }
}

/// What came of an edit of the layout. An edit is never written twice: one core didn't take is dropped, as the
/// desktop drops it (app `mirror_sync.rs` `round`, `window.rs` `documents_updated`).
enum HerdrCoreLayoutWrite: Equatable, Sendable {
    /// Core holds it.
    case written
    /// It changes nothing in the layout, so nothing was written, as the desktop writes only a layout that differs from
    /// the one stored (app `window.rs` `flush_documents`).
    case unchanged
    /// Core holds a layout without it, changed elsewhere since it was made; that layout is shown.
    case changedElsewhere
    /// What it names isn't in the layout, or the layout wasn't read.
    case notFound
    /// Core refused it for another reason than a newer layout, and holds the one shown.
    case refused(HerdrCoreCallError)
    /// The write wasn't answered, and the read after it found the layout as it was, or wasn't answered either: nothing
    /// is known to have changed, and core's next change of the layout says whether it took the write late.
    case unanswered
    /// The connection ended first: the next connection's read says whether core holds it.
    case ended
}

/// The one owner of a stream's state: it applies each notification as it is taken, while the document's reads and
/// writes run beside them.
private actor Keeper {
    private struct Pending {
        let edit: HerdrCoreLayoutDocument.Edit
        /// The layout it was made in.
        let layout: HerdrCoreLayoutDocument
        let answer: CheckedContinuation<HerdrCoreLayoutWrite, Never>
    }

    private nonisolated let connection: HerdrCoreConnection
    private let continuation: AsyncThrowingStream<HerdrCoreLive.State, Error>.Continuation
    /// Nil until the subscription's snapshot.
    private var state: HerdrCoreLive.State?
    /// The version of the layout a read last brought, the newest not this connection's own write: an edit made in an
    /// older layout was overtaken by another screen's.
    private var readVersion: UInt64 = 0
    /// One read or write of the document runs at a time, as the desktop's one request per machine does (app
    /// `mirror_sync.rs`, `Slot::pending`). The asks for a read that come while one runs make one more read after it
    /// (app `window.rs` `flush_documents`, `Slot::ready`); edits go in order, each before a read asked, as the
    /// desktop's flush writes before it reads.
    private var isReadAsked = false
    private var edits: [Pending] = []
    private var isEnded = false
    private nonisolated let work: AsyncStream<Void>
    private nonisolated let wake: AsyncStream<Void>.Continuation

    init(connection: HerdrCoreConnection, continuation: AsyncThrowingStream<HerdrCoreLive.State, Error>.Continuation) {
        self.connection = connection
        self.continuation = continuation
        (work, wake) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    /// Throws what ended the notifications, or `CancellationError`. `early`, a read asked with the subscription, is
    /// taken first.
    func run(
        _ subscription: HerdrCoreSubscription<HerdrCoreTerminalSnapshot, HerdrCoreEvent>,
        early: HerdrCoreLayoutDocument.Read
    ) async throws {
        state = HerdrCoreLive.State(terminals: HerdrCoreTerminals(subscription.snapshot))
        yield()
        // The read that counts goes once the subscription has answered, as the desktop's does (app `window.rs`,
        // `subscribe()` and then the read): core runs calls side by side, so the early read could miss a change the
        // snapshot's events then don't bring. One read runs at a time, so it goes once the early one is taken, and
        // a later read never finds an older version.
        askRead()
        let notifications = subscription.notifications
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                await self.took(try await early.result)
                for await _ in self.work {
                    while let next = await self.next() {
                        switch next {
                        case .read:
                            let read = try await HerdrCoreLayoutDocument.read(on: self.connection)
                            await self.took(try await read.result)
                        case .write(let pending):
                            let outcome: HerdrCoreLayoutWrite
                            do {
                                outcome = try await self.perform(pending.edit, in: pending.layout)
                            } catch {
                                pending.answer.resume(returning: .ended)
                                throw error
                            }
                            pending.answer.resume(returning: outcome)
                        }
                    }
                }
            }
            group.addTask {
                for try await notification in notifications {
                    await self.take(notification)
                }
                // Core closes an events channel only when its subscriber does.
                throw HerdrCoreConnectionError.closed
            }
            defer { group.cancelAll() }
            try await group.next()
        }
        // Only a cancelled read loop ends without throwing.
        throw CancellationError()
    }

    /// Answers the edits still waiting: the connection ended before they went.
    func end() {
        isEnded = true
        for pending in edits { pending.answer.resume(returning: .ended) }
        edits.removeAll()
    }

    func write(_ edit: HerdrCoreLayoutDocument.Edit, in layout: HerdrCoreLayoutDocument) async -> HerdrCoreLayoutWrite {
        guard !isEnded else { return .ended }
        return await withCheckedContinuation { answer in
            edits.append(Pending(edit: edit, layout: layout, answer: answer))
            wake.yield()
        }
    }

    private enum Work {
        case read
        case write(Pending)
    }

    private func next() -> Work? {
        if !edits.isEmpty { return .write(edits.removeFirst()) }
        guard isReadAsked else { return nil }
        isReadAsked = false
        return .read
    }

    private func askRead() {
        isReadAsked = true
        wake.yield()
    }

    private func yield() {
        if let state { continuation.yield(state) }
    }

    private func take(_ notification: HerdrCoreTerminalNotification) {
        if state?.terminals.apply(notification) == true { yield() }
        // A snapshot holds no documents, and a document's event carries no value, so `missed` and a change to the
        // layout mean reading it again. The desktop reads again for any document on any machine, each of which it
        // mirrors (app `hc.rs` `EventLines::push`); Remux holds this core's layout alone.
        switch notification {
        case .missed:
            askRead()
        case .event(let event):
            if case .document(HerdrCoreLayoutDocument.name, nil) = event.change { askRead() }
        }
    }

    private func took(_ read: Result<HerdrCoreLayoutDocument, HerdrCoreDocumentFailure>) {
        switch read {
        case .success(let document):
            // As the desktop takes a read: one at the version it holds, with nothing failed since, changes nothing
            // (app `window.rs` `documents_updated`).
            guard document.version != state?.document?.version || state?.documentFailure != nil else { return }
            state?.document = document
            state?.documentFailure = nil
            readVersion = document.version
        case .failure(let failure):
            state?.documentFailure = failure
            // An unanswered read is asked again at once, where the desktop asks on its next round. A refusal waits for
            // the next change, as a document that doesn't read does there (app `mirror_sync.rs` `rpc_error`,
            // `Slot::ready`): core refuses a local `doc.get` only for a bad name (core `api/doc.rs` `doc_get`), which
            // asking again can't mend.
            if failure == .noReply { askRead() }
        }
        yield()
    }

    /// Takes a layout this connection wrote, or read back as it wrote it, which overtakes no edit made before it.
    private func wrote(_ document: HerdrCoreLayoutDocument) {
        state?.document = document
        yield()
    }

    /// Writes `edit`, made in `layout`, as the desktop writes its own (app `mirror_sync.rs` `round`): in the layout as
    /// last read or written, at its version. What core holds then is what's shown: the written layout at once, as the
    /// desktop takes its own write (`Outcome::Written`); after a conflict, or a write whose fate isn't known, what core
    /// holds now, read straight away, as the desktop's next read takes it. Throws only what ended the connection.
    private func perform(_ edit: HerdrCoreLayoutDocument.Edit, in layout: HerdrCoreLayoutDocument) async throws -> HerdrCoreLayoutWrite {
        // The desktop writes only a layout it has read (app `window.rs` `flush_documents`, `Slot::available`).
        guard state?.documentFailure == nil, let stored = state?.document else { return .notFound }
        // A read since the edit was made brought another screen's layout: the edit is dropped, as the desktop drops
        // what it hasn't sent when a read replaces its layout, and says so unless that layout is what the edit meant
        // (app `window.rs` `documents_updated`). This connection's own writes since don't overtake it.
        if layout.version < readVersion {
            guard let meant = layout.applying(edit) else { return .notFound }
            if meant == layout.value { return .unchanged }
            return stored.value == meant ? .written : .changedElsewhere
        }
        // An edit that leaves a layout Remux can't read isn't written.
        guard let value = stored.applying(edit), let edited = try? HerdrCoreLayoutDocument(value: value, version: stored.version)
        else { return .notFound }
        guard value != stored.value else { return .unchanged }
        let call = try await HerdrCoreLayoutDocument.write(value, at: stored.version, on: connection)
        do {
            wrote(edited.at(try await call.value.version))
            return .written
        } catch let refusal as HerdrCoreCallError where refusal.kind != "conflict" {
            // Core left the layout as it was, which is the one shown.
            return .refused(refusal)
        } catch is HerdrCoreCallError, is HerdrCoreNoReply, is DecodingError {
            let read = try await HerdrCoreLayoutDocument.read(on: connection)
            let result = try await read.result
            // Still at the version written at: the write hasn't changed it, and nothing else has. A conflict always
            // finds another version.
            guard case .success(let now) = result, now.version != stored.version else {
                took(result)
                return .unanswered
            }
            // The desktop says the layout changed elsewhere only when what core holds isn't what it meant to write
            // (app `window.rs` `documents_updated`).
            guard now.value != value else {
                wrote(now)
                return .written
            }
            took(result)
            return .changedElsewhere
        }
    }
}
