import Foundation

/// A computer's page as one list: every session on the computer, the ones this phone opened first, newest first, then
/// the rest by name; narrowed to one kind by the page's filter and to the names that hold every word typed into its
/// search.
struct ServerSessionList: Equatable {
    enum Row: Identifiable, Equatable {
        /// A session this phone opened: its record.
        case saved(SavedWorkspace)
        /// A session its computer lists that this phone never opened.
        case found(AvailableSessionSwitcherItem)

        enum ID: Hashable {
            case saved(SavedWorkspace.ID)
            case found(RemoteSessionIdentity)
        }

        var id: ID {
            switch self {
            case .saved(let workspace): .saved(workspace.id)
            case .found(let session): .found(session.id)
            }
        }

        var name: String {
            switch self {
            case .saved(let workspace): workspace.sessionName
            case .found(let session): session.name
            }
        }

        var backend: SessionBackend {
            switch self {
            case .saved(let workspace): workspace.backend
            case .found(let session): session.id.locator.backend
            }
        }
    }

    /// The kinds the filter offers besides All, in discovery's order: those of the computer's sessions, and none while
    /// they are all of one kind.
    let kinds: [SessionBackend]
    /// The kind the list is narrowed to: the one chosen, while the filter offers it.
    let kind: SessionBackend?
    /// What is typed into the search, with the spaces around it left out; empty while nothing is typed.
    let query: String
    let rows: [Row]

    /// Home counts the same two groups as the unfiltered page. The projection already excludes saved sessions
    /// from `found`, and connected sessions are part of the total.
    static func homeSummary(
        saved: [SavedWorkspace],
        found: [AvailableSessionSwitcherItem],
        connected: Int,
        discovery: ServerSessionDiscovery,
        isOffline: Bool = false
    ) -> String {
        let count = saved.count + found.count
        if count == 0 {
            // An incomplete list cannot confirm that the computer has no sessions.
            if isOffline || discovery.isIdle || discovery.isLoading || discovery.notices.isServerUnchecked { return "" }
            if ServerSessionDiscovery.backends.contains(where: {
                discovery[$0].phase == .failed && discovery[$0].problem != .notFound
            }) || discovery.notices.isNoBackendInstalled { return "" }
            return "No sessions"
        }
        let total = count == 1 ? "1 session" : "\(count) sessions"
        return !isOffline && connected > 0 ? "\(total) · \(connected) connected" : total
    }

    /// `saved` in the library's order (newest first) and `found` in the projection's (by name): the list keeps both.
    init(saved: [SavedWorkspace], found: [AvailableSessionSwitcherItem], kind: SessionBackend?, query: String) {
        let all = saved.map(Row.saved) + found.map(Row.found)
        let present = Set(all.map(\.backend))
        let kindsPresent = ServerSessionDiscovery.backends.filter(present.contains)
        let kinds = kindsPresent.count > 1 ? kindsPresent : []
        let kind = kind.flatMap { kinds.contains($0) ? $0 : nil }
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)

        let words = query.split(whereSeparator: \.isWhitespace)
        let rows = all.filter { row in
            (kind == nil || row.backend == kind) && words.allSatisfy { row.name.localizedStandardContains($0) }
        }
        self.kinds = kinds
        self.kind = kind
        self.query = query
        self.rows = rows
    }

    /// No session the list shows matches the search: of the chosen kind, or of any while none is chosen.
    var findsNothing: Bool {
        !query.isEmpty && rows.isEmpty
    }
}

extension ActiveTerminalSession {
    /// A connection can outlive the network path. The offline notice takes precedence over “Connected”.
    func libraryState(isOffline: Bool) -> TerminalRuntimeState? {
        isOffline && runtimeState == .connected ? nil : runtimeState
    }
}

extension ServerCheckFailure {
    var requiresEdit: Bool { self == .signIn || self == .settings }
}

extension ServerDiscoveryNotices {
    func checkMessage(serverName: String) -> String? {
        if hostKey != nil { return "Verify the host key for \(serverName)." }
        switch failure {
        case .unreachable: return "Can’t reach \(serverName)."
        case .failed: return "Couldn’t connect to \(serverName)."
        case .signIn: return "Sign in to \(serverName)."
        case .settings: return "Check the settings for \(serverName)."
        case nil: return nil
        }
    }

    var homeStatus: String? {
        if hostKey != nil { return "Verify Server" }
        switch failure {
        case .unreachable: return "Unreachable"
        case .signIn: return "Sign-In Required"
        case .settings: return "Check Settings"
        case .failed: return "Connection Failed"
        case nil: return nil
        }
    }
}

/// One explanation for the list, even if more than one backend failed.
struct SessionListNotice: Equatable {
    enum Action { case retry, setPaths }
    let message: String
    let action: Action

    init(_ message: String, action: Action = .retry) {
        self.message = message
        self.action = action
    }
}

extension ServerSessionDiscovery {
    func listNotice(serverName: String, saved: [SavedWorkspace], hasRows: Bool) -> SessionListNotice? {
        let notices = self.notices
        // Trust, sign-in and configuration already have specific actions above Sessions.
        guard notices.hostKey == nil, notices.failure?.requiresEdit != true else { return nil }
        if let message = notices.checkMessage(serverName: serverName) {
            return SessionListNotice(hasRows ? "\(message) Sessions may be out of date." : message)
        }
        // Wait for the other listings before attributing a shared outage to one backend.
        guard !isLoading else { return nil }
        if notices.isNoBackendInstalled {
            return SessionListNotice("No tmux, Herdr TUI or Herdr Core installation found.", action: .setPaths)
        }

        // An optional program missing on Automatic is normal unless we have sessions for it.
        let failed = Self.backends.filter { backend in
            let state = self[backend]
            guard state.phase == .failed else { return false }
            if state.problem == .notFound {
                return saved.contains { $0.backend == backend } || !state.sessions.isEmpty
            }
            return true
        }
        guard let backend = failed.first else { return nil }
        if failed.count > 1 {
            let partial = Self.backends.contains { self[$0].phase == .loaded }
            return SessionListNotice(partial ? "Some sessions couldn’t be loaded." : "Couldn’t load sessions.")
        }
        let name = backend.kindName
        if let problem = self[backend].problem {
            if problem.isFixedByPath && backend != .herdrCore {
                return SessionListNotice("Check the path for \(name).", action: .setPaths)
            }
            if case .unsupportedVersion = problem {
                return SessionListNotice("\(name) requires version \(backend.minimumSupportedVersion) or later.")
            }
        }
        return SessionListNotice("Couldn’t load \(name) sessions.")
    }
}
