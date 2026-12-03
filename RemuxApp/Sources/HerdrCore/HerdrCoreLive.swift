import Foundation

/// A core's terminals and its layout document, kept current over one connection as Herdr's desktop keeps its own (app
/// `window.rs`, its events loop; `mirror_sync.rs`).
enum HerdrCoreLive {
    struct State: Equatable, Sendable {
        var terminals: HerdrCoreTerminals
        /// The layout document as last read; nil until a read succeeds. A read that fails later leaves it, as the
        /// desktop goes on showing the layout it has (`window.rs` `documents_updated`).
        var document: HerdrCoreLayoutDocument?
        /// Why the latest read of the document failed; nil while none has finished, and once one succeeds.
        var documentFailure: HerdrCoreDocumentFailure?
    }

    /// Subscribes to `connection`'s events and yields the state from the subscription's snapshot on, again whenever it
    /// changes. Each state is whole, and an iteration that falls behind gets only the newest. The stream throws what
    /// ended the connection, or why the subscription failed. Cancelling the task that iterates it, or releasing the
    /// stream, stops the work and closes the events channel; leaving the loop alone doesn't.
    static func states(of connection: HerdrCoreConnection) -> AsyncThrowingStream<State, Error> {
        let (states, continuation) = AsyncThrowingStream.makeStream(of: State.self, bufferingPolicy: .bufferingNewest(1))
        let task = Task {
            do {
                let subscription = try await connection.subscribe(
                    snapshot: HerdrCoreTerminalSnapshot.self,
                    event: HerdrCoreEvent.self
                ).value
                let keeper = Keeper(connection: connection, snapshot: subscription.snapshot, continuation: continuation)
                try await keeper.run(subscription.notifications)
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return states
    }
}

/// The one owner of a stream's state: it applies each notification as it is taken, while the document's reads run
/// beside them.
private actor Keeper {
    private nonisolated let connection: HerdrCoreConnection
    private let continuation: AsyncThrowingStream<HerdrCoreLive.State, Error>.Continuation
    private var state: HerdrCoreLive.State
    /// Reads of the document asked for. One read runs at a time, and the asks that come while it runs make one more
    /// read after it (app `window.rs` `flush_documents`, `mirror_sync.rs` `Slot::ready`).
    private nonisolated let reads: AsyncStream<Void>
    private nonisolated let readAgain: AsyncStream<Void>.Continuation

    init(
        connection: HerdrCoreConnection,
        snapshot: HerdrCoreTerminalSnapshot,
        continuation: AsyncThrowingStream<HerdrCoreLive.State, Error>.Continuation
    ) {
        self.connection = connection
        self.continuation = continuation
        state = HerdrCoreLive.State(terminals: HerdrCoreTerminals(snapshot))
        (reads, readAgain) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    /// Throws what ended the notifications, or `CancellationError`.
    func run(_ notifications: HerdrCoreNotifications<HerdrCoreTerminalSnapshot, HerdrCoreEvent>) async throws {
        continuation.yield(state)
        // The first read goes once the subscription has answered: core runs calls side by side, so a read sent with
        // the subscription could miss a change the snapshot's events then don't bring (app `window.rs`, `subscribe()`
        // and then the read).
        readAgain.yield()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for await _ in self.reads {
                    let read = try await HerdrCoreLayoutDocument.read(on: self.connection)
                    await self.took(read)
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

    private func take(_ notification: HerdrCoreTerminalNotification) {
        if state.terminals.apply(notification) { continuation.yield(state) }
        // A snapshot holds no documents, and a document's event carries no value, so either means reading it again,
        // whichever document or machine it names (app `hc.rs` `EventLines::push`).
        switch notification {
        case .missed:
            readAgain.yield()
        case .event(let event):
            if case .document = event.change { readAgain.yield() }
        }
    }

    private func took(_ read: Result<HerdrCoreLayoutDocument, HerdrCoreDocumentFailure>) {
        switch read {
        case .success(let document):
            // As the desktop takes a read: one at the version it holds, with nothing failed since, changes nothing
            // (app `window.rs` `documents_updated`).
            guard document.version != state.document?.version || state.documentFailure != nil else { return }
            state.document = document
            state.documentFailure = nil
        case .failure(let failure):
            state.documentFailure = failure
            // An unanswered read is asked again at once, where the desktop asks on its next round. A refusal waits for
            // the next change, as a document that doesn't read does there (app `mirror_sync.rs` `rpc_error`,
            // `Slot::ready`): core refuses a local `doc.get` only for a bad name (core `api/doc.rs` `doc_get`), which
            // asking again can't mend.
            if failure == .noReply { readAgain.yield() }
        }
        continuation.yield(state)
    }
}
