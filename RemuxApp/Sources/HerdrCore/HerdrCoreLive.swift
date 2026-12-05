import Foundation
import Synchronization

/// A core's terminals and its layout document, kept current over one connection as Herdr's desktop keeps its own (app
/// `window.rs`, its events loop; `mirror_sync.rs`), and the layout's edits and the seen turns of what a person looks
/// at, written on it.
enum HerdrCoreLive {
    struct State: Equatable, Sendable {
        var terminals: HerdrCoreTerminals
        /// The layout document as last read or written; nil until a read succeeds. A read that fails later leaves it,
        /// as the desktop goes on showing the layout it has (`window.rs` `documents_updated`).
        var document: HerdrCoreLayoutDocument?
        /// Why the latest read of the document failed; nil while none has finished, and once one succeeds.
        var documentFailure: HerdrCoreDocumentFailure?
        /// The turns this connection wrote as `herdr.seen` and core hasn't sent back yet, by terminal: they count as
        /// seen from the moment they are written, as the desktop's own do (app `window.rs` `share_seen`,
        /// `written_seen`).
        var seenWrites: [String: UInt64] = [:]
        /// How many times a `missed` replaced the terminals on this connection: what changed between two states that
        /// differ in it is lost.
        var misses: UInt64 = 0
    }

    /// One subscription's states, and where its layout edits and what a person looks at go.
    struct Following: Sendable {
        /// The state from the subscription's snapshot on, again whenever it changes. Each state is whole, and an
        /// iteration that falls behind gets only the newest. It throws what ended the connection, or why the
        /// subscription failed, and finishes without an error once `end()` ended it. Cancelling the task that iterates
        /// it, or releasing it, stops the work and closes the events channel too; leaving the loop alone doesn't.
        let states: AsyncThrowingStream<State, Error>
        fileprivate let keeper: Keeper
        fileprivate let work: Task<Void, Never>

        /// Ends the subscription while its connection goes on: its events channel closes, so core sends it nothing
        /// more, a reply core hasn't sent yet included, and the edits still waiting are `.ended`.
        func end() {
            work.cancel()
        }

        /// Writes `edit`, made in `layout`, after the read or write running now: in the layout as last read or
        /// written, at its version, unless a read since brought another screen's. The states follow what came of it.
        /// Returns once core has answered, or the connection ended.
        func write(_ edit: HerdrCoreLayoutDocument.Edit, in layout: HerdrCoreLayoutDocument) async -> HerdrCoreLayoutWrite {
            await keeper.write(edit, in: layout)
        }

        /// The terminals a person is looking at now, in place of those before; the latest call counts, from the next
        /// state on, the snapshot's included. Each agent among them has its turn shared as seen.
        func look(at terminals: Set<String>) {
            keeper.sight.withLock { $0 = terminals }
            keeper.lookAt.yield()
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
        let work = Task {
            do {
                let subscription = try await subscribing.value
                try await keeper.run(subscription, early: early)
            } catch {
                // Ended, or its reader left: nothing failed.
                continuation.finish(throwing: Task.isCancelled ? nil : error)
            }
            await keeper.end()
        }
        continuation.onTermination = { _ in work.cancel() }
        return Following(states: states, keeper: keeper, work: work)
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
    /// Neither the write nor the read after it was answered: core's next change of the layout says whether it holds it.
    case unanswered
    /// The connection ended first: the next connection's read says whether core holds it.
    case ended
}

/// The one owner of a stream's state: it applies each notification as it is taken, while the document's reads and
/// writes run beside them. Seen writes are decided here too, with each notification: one for a turn on screen goes
/// out in the state that brings the turn, and core's answers are told apart from later labels before states merge.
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
    /// The terminals a person is looking at, as last said: each share reads it, so the newest counts even before
    /// the keeper takes the wake that came with it.
    nonisolated let sight = Mutex<Set<String>>([])
    /// Wakes the keeper to share for what a person looks at now; only the newest waits.
    nonisolated let lookAt: AsyncStream<Void>.Continuation
    private nonisolated let looks: AsyncStream<Void>
    /// The terminals the last share went by.
    private var looking: Set<String> = []
    /// The agents among them whose turn was shared as seen, and that turn, as the desktop keeps them (app `window.rs`
    /// `looked`): once per turn while one stays looked at.
    private var looked: [String: UInt64] = [:]

    init(connection: HerdrCoreConnection, continuation: AsyncThrowingStream<HerdrCoreLive.State, Error>.Continuation) {
        self.connection = connection
        self.continuation = continuation
        (work, wake) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        (looks, lookAt) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    /// Throws what ended the notifications, or `CancellationError`. `early`, a read asked with the subscription, is
    /// taken first.
    func run(
        _ subscription: HerdrCoreSubscription<HerdrCoreTerminalSnapshot, HerdrCoreEvent>,
        early: HerdrCoreLayoutDocument.Read
    ) async throws {
        state = HerdrCoreLive.State(terminals: HerdrCoreTerminals(subscription.snapshot))
        share()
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
            group.addTask {
                // Never finished while the keeper lives, so only a cancellation ends it.
                for await _ in self.looks {
                    await self.lookChanged()
                }
            }
            defer { group.cancelAll() }
            try await group.next()
        }
        // Only a cancelled loop ends without throwing.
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
        var changed = state?.terminals.apply(notification) == true
        // A snapshot holds no documents, and a document's event carries no value, so `missed` and a change to the
        // layout mean reading it again. The desktop reads again for any document on any machine, each of which it
        // mirrors (app `hc.rs` `EventLines::push`); Remux holds this core's layout alone.
        switch notification {
        case .missed:
            askRead()
            state?.misses += 1
            // A snapshot can't tell whether it holds this connection's seen writes: its labels decide again, as the
            // desktop's do after one (app `window.rs`, `take_seen`'s `resynced`).
            state?.seenWrites.removeAll()
            changed = true
        case .event(let event):
            if case .document(HerdrCoreLayoutDocument.name, nil) = event.change { askRead() }
            if let terminal = event.terminal, let written = state?.seenWrites[terminal], event.settles(seenWrite: written) {
                state?.seenWrites[terminal] = nil
                changed = true
            }
        }
        if share() { changed = true }
        if changed { yield() }
    }

    private func lookChanged() {
        if share() { yield() }
    }

    /// Shares the turn of each agent a person is looking at as `herdr.seen`, as the desktop shares it (app `window.rs`
    /// `share_seen`; docs/labels.md): once per turn while it stays looked at, so a client that marks it unread isn't
    /// overruled by a screen nobody watches, and only to raise it, or to set it where no client has. It counts as
    /// seen at once, before core answers. Whether the state changed.
    @discardableResult
    private func share() -> Bool {
        guard let terminals = state?.terminals else { return false }
        let sight = sight.withLock { $0 }
        if sight != looking {
            looking = sight
            // Looked away from, a terminal is shared again when it is looked at again.
            looked = looked.filter { sight.contains($0.key) }
        }
        var changed = false
        for address in looking {
            guard let terminal = terminals[address], terminal.isLive, terminal.agentWord != nil,
                  looked[address] != terminal.turn
            else { continue }
            looked[address] = terminal.turn
            if let seen = state?.seenTurn(of: terminal), seen >= terminal.turn { continue }
            state?.seenWrites[address] = terminal.turn
            changed = true
            let turn = terminal.turn
            let connection = connection
            Task {
                do {
                    try await HerdrCoreLabel.write([HerdrCoreLabel.seen: String(turn)], on: address, over: connection)
                } catch {
                    self.seenFailed(address, turn)
                }
            }
        }
        return changed
    }

    /// A seen write core didn't take, or didn't answer in time, is taken back, unless a label core sent back since
    /// has settled it. Unlike the desktop, which tries again on its next half-second round while the agent is in
    /// sight, it is written again only at the agent's next turn, or once it is looked at again: Remux has no round,
    /// and a write per change of the terminal could be one per frame of its title.
    private func seenFailed(_ terminal: String, _ turn: UInt64) {
        guard state?.seenWrites[terminal] == turn else { return }
        state?.seenWrites[terminal] = nil
        yield()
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
            guard case .success(let now) = result else {
                took(result)
                return .unanswered
            }
            // The desktop says the layout changed elsewhere whenever what core holds isn't what it meant to write, after
            // a conflict and after a write core never answered alike (app `window.rs` `documents_updated`).
            guard now.value != value else {
                wrote(now)
                return .written
            }
            took(result)
            return .changedElsewhere
        }
    }
}
