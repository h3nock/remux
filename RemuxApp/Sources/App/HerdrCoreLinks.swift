import Foundation

/// The Herdr core link of each saved server, shared by whatever uses it: the first use opens it and the last one to
/// end closes it. A use is a screen that shows the server's sessions, held while it's there, or a refresh, held until
/// the link lists or fails. Its owner hears every change of every link.
///
/// A link that fails stays failed while it's used, until a refresh retries it; a screen never retries by itself.
/// While the app isn't in front, every link is closed and the uses wait.
@MainActor
final class HerdrCoreLinks {
    /// On the main actor, so whatever it holds of its owner is let go there.
    typealias Opener = @MainActor @Sendable (SavedServer.ID) async throws -> any HerdrBridgeTransport

    private final class Entry {
        var link: HerdrCoreLink
        var uses = 0
        /// Refreshes waiting for the link to list or fail.
        var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

        init(link: HerdrCoreLink) {
            self.link = link
        }
    }

    private let open: Opener
    private let onChange: @MainActor (SavedServer.ID, HerdrCoreLink) -> Void
    private var entries: [SavedServer.ID: Entry] = [:]
    private var isActive = true

    /// `open` runs `herdr-core connect` on the server; `onChange` hears a link after each change of it.
    init(open: @escaping Opener, onChange: @escaping @MainActor (SavedServer.ID, HerdrCoreLink) -> Void) {
        self.open = open
        self.onChange = onChange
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

    /// Opens the server's link again after a failure, or a closed one that is used, as a tap on a session asks; a
    /// link that is connecting or connected stays as it is. Nothing opens while the app isn't in front.
    func retry(_ serverID: SavedServer.ID) {
        guard isActive, let entry = entries[serverID], entry.uses > 0 else { return }
        switch entry.link.state {
        case .idle: entry.link.open()
        case .failed: entry.link.retry()
        case .connecting, .connected: break
        }
    }

    /// Uses the server's link until it lists or fails, opening it or retrying it after a failure. Returns at once
    /// while the app isn't in front, or when the calling task is cancelled.
    func list(_ serverID: SavedServer.ID) async {
        let entry = take(serverID)
        defer { give(serverID) }
        guard isActive else { return }
        switch entry.link.state {
        case .idle: entry.link.open()
        case .failed: entry.link.retry()
        case .connecting, .connected: break
        }
        await settled(serverID)
    }

    /// In front, the links in use open; behind, every link closes, and the uses wait for the app to come back.
    func setActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
        for entry in entries.values {
            if active {
                if entry.uses > 0 { entry.link.open() }
            } else {
                entry.link.close()
            }
        }
    }

    /// The server's settings are changing: its link ends, and a new one takes the uses. The new one stays closed until
    /// a refresh opens it, which is once the address and the credential saved agree.
    func reset(_ serverID: SavedServer.ID) {
        guard let entry = entries[serverID] else { return }
        entry.link.onChange = nil
        entry.link.close()
        entry.link = makeLink(serverID)
    }

    /// The server is gone: its link ends, and its uses end with nothing to give back.
    func remove(_ serverID: SavedServer.ID) {
        guard let entry = entries.removeValue(forKey: serverID) else { return }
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
        if entry.uses == 0 { entry.link.close() }
    }

    private func makeLink(_ serverID: SavedServer.ID) -> HerdrCoreLink {
        let open = open
        let link = HerdrCoreLink { try await open(serverID) }
        link.onChange = { [weak self, weak link] in
            guard let self, let link else { return }
            self.changed(serverID, link)
        }
        return link
    }

    private func changed(_ serverID: SavedServer.ID, _ link: HerdrCoreLink) {
        if let entry = entries[serverID], entry.link === link, Self.isSettled(link) {
            let waiters = entry.waiters
            entry.waiters.removeAll()
            for waiter in waiters.values { waiter.resume() }
        }
        onChange(serverID, link)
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
