import Foundation

/// The Herdr core link of each saved server, shared by whatever uses it: the first use opens it and the last one to
/// end closes it. A use is a screen that shows the server's sessions, held while it's there, or a refresh, held until
/// the link lists or fails. Its owner hears every change of every link.
///
/// A link whose connection worked and then failed is opened again here, once per computer for Home and every session
/// of it, while a screen uses it and the app is in front, as core's own client over SSH comes back to another machine
/// (core `remote.rs` `supervise`): at once after a connection that stayed up, else after a wait that doubles from
/// 250 ms to 30 s with each failed try. What the person must fix isn't tried again (`retries(after:)`), and neither is
/// a link that never connected: both stay failed with why until a refresh or a tap retries them. The app coming to the
/// front, the network becoming usable again and a tap run a waiting retry now and start the waits over.
///
/// While the app is away every link is paused (`HerdrCoreLink.pause()`): it keeps its connection, or goes on opening
/// one, and core sends nothing on it, so coming back costs a subscription instead of a new connection. Back in front,
/// each resumes; one that failed meanwhile, or before, opens again unless it waits for the person. A connection that
/// died while away is found by the SSH pool's check on return, and comes back as any other that fails.
@MainActor
final class HerdrCoreLinks {
    /// On the main actor, so whatever it holds of its owner is let go there.
    typealias Opener = @MainActor @Sendable (SavedServer.ID) async throws -> any HerdrBridgeTransport

    /// When a failed link is opened again by itself.
    struct RetryTiming: Sendable {
        /// The wait after a failed try, doubling with each one in a row up to `longest`, as core waits to dial another
        /// machine again (`remote.rs` `supervise`, `reconnect_max`).
        var first: Duration = .milliseconds(250)
        var longest: Duration = .seconds(30)
        /// A connection that ends sooner than this after it connected counts as a failed try, so a computer that
        /// connects and drops straight away isn't dialled again in a tight loop. Core redials at once after any
        /// connection that answered and has no such guard; this is the Herdr TUI session's
        /// (`HerdrScreenModel.RecoveryTiming.stable`).
        var stable: Duration = .seconds(60)
    }

    private final class Entry {
        var link: HerdrCoreLink
        var uses = 0
        /// Of `uses`, the refreshes, which show no screen.
        var refreshes = 0
        /// Refreshes waiting for the link to list or fail.
        var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        /// A connection of the link worked since its uses began, so a failure is one to come back from.
        var hasConnected = false
        /// The link's current connection and when it connected.
        var connected: (generation: UInt64, at: ContinuousClock.Instant)?
        /// Failed tries since the last connection that stayed up, which set the next wait.
        var failures = 0
        /// The wait before the link opens again, while it is failed.
        var retry: Task<Void, Never>?

        init(link: HerdrCoreLink) {
            self.link = link
        }

        func cancelRetry() {
            retry?.cancel()
            retry = nil
        }
    }

    private let open: Opener
    private let onChange: @MainActor (SavedServer.ID, HerdrCoreLink) -> Void
    private let onAlert: @MainActor (SavedServer.ID, [HerdrCoreAgentAlert]) -> Void
    private let timing: RetryTiming
    private let now: @Sendable () -> ContinuousClock.Instant
    private let sleep: @Sendable (ContinuousClock.Instant) async throws -> Void
    private var entries: [SavedServer.ID: Entry] = [:]
    private var isActive = true

    /// `open` runs `herdr-core connect` on the server; `onChange` hears a link after each change of it, and `onAlert`
    /// its alerts (`HerdrCoreLink.onAlert`), whichever link the server has by then.
    init<C: Clock>(
        open: @escaping Opener,
        timing: RetryTiming = RetryTiming(),
        clock: C = ContinuousClock(),
        onChange: @escaping @MainActor (SavedServer.ID, HerdrCoreLink) -> Void,
        onAlert: @escaping @MainActor (SavedServer.ID, [HerdrCoreAgentAlert]) -> Void = { _, _ in }
    ) where C.Instant == ContinuousClock.Instant {
        self.open = open
        self.onChange = onChange
        self.onAlert = onAlert
        self.timing = timing
        now = { clock.now }
        sleep = { try await clock.sleep(until: $0, tolerance: nil) }
    }

    /// Uses the server's link until the calling task is cancelled.
    func hold(_ serverID: SavedServer.ID) async {
        _ = use(serverID)
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(3600))
        }
        release(serverID)
    }

    /// Uses the server's link from now until `release(_:)`, as an open session does, and returns it. The use is taken
    /// before this returns, so a screen that lets the link go as the session opens doesn't close it in between.
    func use(_ serverID: SavedServer.ID) -> HerdrCoreLink {
        let entry = take(serverID)
        if isActive { entry.link.open() }
        return entry.link
    }

    /// Ends a use `use(_:)` took.
    func release(_ serverID: SavedServer.ID) {
        give(serverID)
    }

    /// The server's link now, while something uses it.
    func link(_ serverID: SavedServer.ID) -> HerdrCoreLink? {
        entries[serverID]?.link
    }

    /// Something other than a refresh uses the server's link: a screen that shows its sessions, or an open session.
    func isHeld(_ serverID: SavedServer.ID) -> Bool {
        entries[serverID].map { $0.uses > $0.refreshes } ?? false
    }

    /// Opens the server's link again after a failure, or a closed one that is used, as a tap on a session asks, and the
    /// waits start over; a link that is connecting or connected stays as it is. Nothing opens while the app isn't in
    /// front.
    func retry(_ serverID: SavedServer.ID) {
        guard isActive, let entry = entries[serverID], entry.uses > 0 else { return }
        entry.failures = 0
        switch entry.link.state {
        case .idle: entry.link.open()
        case .failed: entry.link.retry()
        case .connecting, .connected: break
        }
    }

    /// Every link waiting to be opened again opens now, and its waits start over: the network became usable again, or
    /// the app came to the front.
    func retryWaiting() {
        guard isActive else { return }
        for (serverID, entry) in entries where entry.retry != nil {
            GhosttyRuntimeTrace.flowEvent(Self.flow(serverID), event: "retryNow")
            entry.failures = 0
            entry.link.retry()
        }
    }

    /// The server's link lost a connection that worked and is coming back by itself: it waits to open again, opens, or
    /// waits for the app to come back to the front. False for a link that is connected, paused included, one that never
    /// connected, and one that waits for the person.
    func isReconnecting(_ serverID: SavedServer.ID) -> Bool {
        guard let entry = entries[serverID], entry.hasConnected else { return false }
        return switch entry.link.state {
        case .connected, .idle: false
        case .failed(let error): entry.retry != nil || !isActive && Self.retries(after: error)
        case .connecting: true
        }
    }

    /// Uses the server's link until it lists or fails, opening it or retrying it after a failure. Returns at once
    /// while the app isn't in front, or when the calling task is cancelled.
    func list(_ serverID: SavedServer.ID) async {
        let entry = take(serverID)
        entry.refreshes += 1
        defer {
            give(serverID)
            entry.refreshes -= 1
        }
        guard isActive else { return }
        switch entry.link.state {
        case .idle: entry.link.open()
        case .failed: entry.link.retry()
        case .connecting, .connected: break
        }
        await settled(serverID)
    }

    /// Behind, every link pauses, and a waiting retry is dropped; in front again, every link resumes, and those in use
    /// that are closed or failed open, their waits starting over. One that waits for the person stays failed, so coming
    /// back doesn't try again what they must fix; a tap or a refresh does. Back in front from a moment that paused
    /// nothing, such as Control Center over the app, a waiting retry runs now.
    func setActive(_ active: Bool) {
        guard active != isActive else {
            if active { retryWaiting() }
            return
        }
        isActive = active
        for (serverID, entry) in entries {
            GhosttyRuntimeTrace.flowEvent(Self.flow(serverID), event: active ? "resume" : "pause")
            guard active else {
                entry.cancelRetry()
                entry.link.pause()
                continue
            }
            entry.failures = 0
            entry.link.resume()
            guard entry.uses > 0 else { continue }
            switch entry.link.state {
            case .idle: entry.link.open()
            case .failed: if !Self.waitsForThePerson(entry.link) { entry.link.retry() }
            case .connecting, .connected: break
            }
        }
    }

    /// The server's settings are changing: its link ends, and a new one takes the uses. The new one stays closed until
    /// a refresh opens it, which is once the address and the credential saved agree.
    func reset(_ serverID: SavedServer.ID) {
        guard let entry = entries[serverID] else { return }
        entry.cancelRetry()
        entry.link.onChange = nil
        entry.link.close()
        entry.link = makeLink(serverID)
        entry.hasConnected = false
        entry.connected = nil
        entry.failures = 0
    }

    /// The server is gone: its link ends, and its uses end with nothing to give back.
    func remove(_ serverID: SavedServer.ID) {
        guard let entry = entries.removeValue(forKey: serverID) else { return }
        entry.cancelRetry()
        entry.link.onChange = nil
        entry.link.close()
        for waiter in entry.waiters.values { waiter.resume() }
    }

    private func take(_ serverID: SavedServer.ID) -> Entry {
        let entry = entries[serverID] ?? {
            let entry = Entry(link: makeLink(serverID))
            entries[serverID] = entry
            return entry
        }()
        entry.uses += 1
        GhosttyRuntimeTrace.flowEvent(Self.flow(serverID), event: "use", fields: ["uses": "\(entry.uses)"])
        return entry
    }

    private func give(_ serverID: SavedServer.ID) {
        guard let entry = entries[serverID] else { return }
        entry.uses -= 1
        GhosttyRuntimeTrace.flowEvent(Self.flow(serverID), event: "release", fields: ["uses": "\(entry.uses)"])
        guard entry.uses == 0 else { return }
        entry.cancelRetry()
        entry.link.close()
        entry.hasConnected = false
        entry.failures = 0
    }

    private func makeLink(_ serverID: SavedServer.ID) -> HerdrCoreLink {
        let open = open
        let link = HerdrCoreLink { try await open(serverID) }
        link.onChange = { [weak self, weak link] in
            guard let self, let link else { return }
            self.changed(serverID, link)
        }
        link.onAlert = { [weak self, weak link] alerts in
            guard let self, let link, self.entries[serverID]?.link === link else { return }
            self.onAlert(serverID, alerts)
        }
        return link
    }

    /// Whether a link opens again is decided before anyone hears of the change, so a screen hearing of a failure knows
    /// whether it is coming back.
    private func changed(_ serverID: SavedServer.ID, _ link: HerdrCoreLink) {
        if let entry = entries[serverID], entry.link === link {
            follow(entry, serverID)
            if Self.isSettled(link) {
                let waiters = entry.waiters
                entry.waiters.removeAll()
                for waiter in waiters.values { waiter.resume() }
            }
        }
        onChange(serverID, link)
    }

    /// Notes when each connection connected, and after a failure waits to open the link again, while something other
    /// than a refresh uses it: a refresh's use ends with the failure.
    private func follow(_ entry: Entry, _ serverID: SavedServer.ID) {
        // Any change ends a wait: a connection, an attempt someone else started, a close, or a failure decided below.
        entry.cancelRetry()
        guard case .failed(let error) = entry.link.state else {
            if case .connected(let connected) = entry.link.state {
                if entry.connected?.generation != connected.generation {
                    entry.connected = (connected.generation, now())
                    entry.hasConnected = true
                    GhosttyRuntimeTrace.flowEvent(Self.flow(serverID), event: "connected", fields: [
                        "generation": "\(connected.generation)", "core": connected.hello.core.id,
                    ])
                }
            } else {
                entry.connected = nil
            }
            return
        }
        let stayedUp = entry.connected.map { now() - $0.at >= timing.stable } ?? false
        entry.connected = nil
        let holders = entry.uses - entry.waiters.count
        guard isActive, holders > 0, entry.hasConnected, Self.retries(after: error) else { return }
        // At once after a connection that stayed up, as core dials again at once: most drops are a restart there.
        entry.failures = stayedUp ? 0 : entry.failures + 1
        let delay = stayedUp ? Duration.zero : backoff(entry.failures)
        GhosttyRuntimeTrace.flowEvent(Self.flow(serverID), event: "retryWaits", fields: [
            "delay": "\(delay)", "failures": "\(entry.failures)",
        ])
        let due = now() + delay
        let link = entry.link
        let sleep = sleep
        entry.retry = Task { [weak self] in
            try? await sleep(due)
            guard !Task.isCancelled, let self, self.isActive, let entry = self.entries[serverID], entry.link === link,
                  entry.uses > 0
            else { return }
            entry.retry = nil
            GhosttyRuntimeTrace.flowEvent(Self.flow(serverID), event: "retry")
            link.retry()
        }
    }

    /// `first`, doubled for each failed try after the first, up to `longest`.
    private func backoff(_ failures: Int) -> Duration {
        var delay = timing.first
        for _ in 1..<max(failures, 1) {
            delay = min(delay * 2, timing.longest)
        }
        return min(delay, timing.longest)
    }

    /// Failed with what the person must fix.
    private static func waitsForThePerson(_ link: HerdrCoreLink) -> Bool {
        if case .failed(let error) = link.state { !retries(after: error) } else { false }
    }

    /// Whether a link that failed with `error` may open again by itself. Not when the person must act first: sign in,
    /// a host key, a setting, a Tailscale check, herdr-core missing or not starting, a core that can't serve Remux, or
    /// a connection they cancelled. Core's own link to another machine waits minutes after a failed sign-in for the
    /// same reason, a ban (`remote.rs` `supervise`). Everything else is a connection that broke or a computer not
    /// reached yet, `connect` included when it couldn't reach a core that was stopping or starting. Sorted as the
    /// session's screen tells the failure (`HerdrCoreScreenModel.reason(linkFailedWith:on:)`).
    nonisolated static func retries(after error: any Error) -> Bool {
        switch error {
        case let failure as HerdrCoreProgramFailure:
            switch failure {
            case .notFound, .couldNotStart: false
            case .connect, .failed: true
            }
        case let error as HerdrCoreConnectionError:
            switch error {
            case .refused, .incompatible: false
            case .bridge, .transport, .wire, .unresponsive, .closed: true
            }
        default:
            switch GhosttyTerminalDisconnectReasonClassifier.transportStartFailure(error).kind {
            case .transportIO, .serverUnreachable, .remoteExit, .runtime, .unknown:
                true
            case .authentication, .verificationExpired, .hostKey, .profile, .invalidSettings, .backendUnavailable,
                 .userClosed, .sessionEnded:
                false
            }
        }
    }

    private func settled(_ serverID: SavedServer.ID) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled, let entry = entries[serverID], !Self.isSettled(entry.link) else {
                    return continuation.resume()
                }
                entry.waiters[id] = continuation
            }
        } onCancel: {
            Task { @MainActor in self.entries[serverID]?.waiters.removeValue(forKey: id)?.resume() }
        }
    }

    /// Listed, failed, or closed: nothing more comes for a refresh to wait on.
    private static func isSettled(_ link: HerdrCoreLink) -> Bool {
        switch link.state {
        case .idle, .failed: true
        case .connecting: false
        case .connected: link.listed != nil
        }
    }

    static func flow(_ serverID: SavedServer.ID) -> String {
        "herdrCore.link.\(serverID.uuidString)"
    }
}

extension HerdrCoreListing {
    /// As discovery lists a server's sessions: each space, then each terminal in none, by its ids.
    var sessions: [DiscoveredSession] {
        spaces.map { DiscoveredSession(name: $0.name, isRunning: true, core: HerdrCoreSessionID(core: core, place: .space($0.id))) }
            + terminals.map {
                DiscoveredSession(name: $0.name, isRunning: true, core: HerdrCoreSessionID(core: core, place: .terminal($0.address)))
            }
    }
}
