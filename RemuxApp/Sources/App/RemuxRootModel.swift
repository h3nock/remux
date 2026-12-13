import Foundation
import SwiftUI

enum SSHPublicKeyInstallDraftError: Error, Equatable, LocalizedError {
    case invalidHost
    case invalidPort
    case invalidUsername
    case invalidPrivateKey

    var errorDescription: String? {
        switch self {
        case .invalidHost:
            "IP or hostname is required."
        case .invalidPort:
            "Port must be between 1 and 65535."
        case .invalidUsername:
            "Username is required."
        case .invalidPrivateKey:
            "Import a valid OpenSSH private key."
        }
    }
}

struct ActiveTerminalSession: Identifiable, Equatable, Sendable {
    let id: SavedWorkspace.ID
    var target: SessionTarget
    var instanceID: UUID
    var runtimeState: TerminalRuntimeState
    var automaticReconnectAttemptedSources: Set<TerminalReconnectSource>

    init(
        target: SessionTarget,
        instanceID: UUID = UUID(),
        runtimeState: TerminalRuntimeState = .connecting,
        automaticReconnectAttemptedSources: Set<TerminalReconnectSource> = []
    ) {
        self.id = target.workspace.id
        self.target = target
        self.instanceID = instanceID
        self.runtimeState = runtimeState
        self.automaticReconnectAttemptedSources = automaticReconnectAttemptedSources
    }

    mutating func replaceRuntime(source: TerminalReconnectSource) {
        instanceID = UUID()
        target.opening = source == .restart ? .create : .attach
        reconnectRuntime(source: source)
    }

    /// A reconnect that keeps the runtime, which opens a new connection itself.
    mutating func reconnectRuntime(source: TerminalReconnectSource) {
        runtimeState = .reconnecting(source)
        if !source.isAutomatic {
            automaticReconnectAttemptedSources.removeAll()
        }
    }

    mutating func applyRuntimeState(_ state: TerminalRuntimeState) {
        runtimeState = state
        if TerminalRuntimeStateProjection.isRootVisibleConnected(state) {
            automaticReconnectAttemptedSources.removeAll()
        }
    }

    mutating func markAutomaticReconnectAttempted(source: TerminalReconnectSource) -> Bool {
        guard source.isAutomatic else { return true }
        return automaticReconnectAttemptedSources.insert(source).inserted
    }
}

struct TerminalRuntimeAttemptKey: Hashable, Sendable {
    let workspaceID: SavedWorkspace.ID
    let instanceID: UUID

    init(workspaceID: SavedWorkspace.ID, instanceID: UUID) {
        self.workspaceID = workspaceID
        self.instanceID = instanceID
    }

    init(session: ActiveTerminalSession) {
        self.init(workspaceID: session.id, instanceID: session.instanceID)
    }
}

/// Why a runtime attempt stops. Ending the session undoes what Remux left on
/// the server (its zooms); a replacement leaves it for the new attempt, which
/// adopts it: from tmux's marks on the server, or from the phone's record of
/// Herdr's.
enum TerminalRuntimeStopReason: Equatable, Sendable {
    case sessionEnded
    case replacedByNewAttempt
}

/// The screen model behind one active session, by the session's backend. The root speaks to both
/// through these operations; the view builds the shared screen over the model's adapter.
@MainActor
enum TerminalRuntime {
    case tmux(TmuxScreenModel)
    case herdr(HerdrScreenModel)
    case herdrCore(HerdrCoreScreenModel)

    var target: SessionTarget {
        switch self {
        case .tmux(let model): model.target
        case .herdr(let model): model.target
        case .herdrCore(let model): model.target
        }
    }

    /// Whether an ended session can be started again by its name: a Herdr core session is one of core's spaces, saved
    /// by its ids, which end with it.
    var canRestart: Bool {
        switch self {
        case .tmux, .herdr: true
        case .herdrCore: false
        }
    }

    /// True when no connection is open or opening, so the root may replace the model.
    var isDisconnected: Bool {
        switch self {
        case .tmux(let model): model.isDisconnected
        case .herdr(let model): model.isDisconnected
        case .herdrCore(let model): model.isDisconnected
        }
    }

    /// Where a preview's file is on the server: an absolute path as printed, a relative one in the current
    /// directory of the pane it was printed in, which tmux reports when asked and Herdr sends as it changes.
    func terminalPreviewPathResolver(
        for candidate: TerminalPreviewCandidate,
        from surfaceID: UUID
    ) -> TerminalPreviewSession.PathResolver {
        switch candidate.target {
        case .localhost:
            // Live targets carry their destination; the session never invokes this resolver for them.
            return { "" }
        case .file(.absolute(let remotePath)):
            return { remotePath }
        case .file(.relative(let path)):
            let relativePath = TerminalPreviewPath.relative(path)
            let currentDirectory = switch self {
            case .tmux(let model): model.paneCurrentDirectory(from: surfaceID)
            case .herdr(let model): model.paneCurrentDirectory(from: surfaceID)
            case .herdrCore(let model): model.paneCurrentDirectory(from: surfaceID)
            }
            return { try relativePath.resolved(relativeTo: try await currentDirectory()) }
        }
    }

    func handleAppLifecyclePhase(_ phase: GhosttyAppLifecyclePhase) {
        switch self {
        case .tmux(let model): model.handleAppLifecyclePhase(phase)
        case .herdr(let model): model.handleAppLifecyclePhase(phase)
        case .herdrCore(let model): model.handleAppLifecyclePhase(phase)
        }
    }

    func applyTerminalSettings(_ settings: TerminalSettings) throws {
        switch self {
        case .tmux(let model): try model.applyTerminalSettings(settings)
        case .herdr(let model): try model.applyTerminalSettings(settings)
        case .herdrCore(let model): try model.applyTerminalSettings(settings)
        }
    }

    /// Whether the root shows this session; only a shown session draws. A Herdr session is also shown
    /// and hidden on the server; a tmux session stays attached either way, and its screen claims the
    /// viewport once selected.
    func setSelected(_ selected: Bool) {
        switch self {
        case .tmux(let model): model.setSelected(selected)
        case .herdr(let model): model.setSelected(selected)
        case .herdrCore(let model): model.setSelected(selected)
        }
    }

    func stop(_ reason: TerminalRuntimeStopReason) async {
        switch self {
        case .tmux(let model): await model.stop(reason)
        case .herdr(let model): await model.stop(reason)
        case .herdrCore(let model): await model.stop(reason)
        }
    }
}

struct ActiveTerminalScreenEntry: Identifiable {
    let id: SavedWorkspace.ID
    let instanceID: UUID
    let runtimeAttemptKey: TerminalRuntimeAttemptKey
    let presentation: GhosttySurfaceScreenPresentation
    let runtime: TerminalRuntime
    let attachmentTransferServiceFactory: @Sendable () -> any GhosttyAttachmentTransferService
    let terminalPreviewClientFactory: @Sendable () -> TerminalPreviewClient?

    init(
        session: ActiveTerminalSession,
        runtime: TerminalRuntime,
        attachmentTransferServiceFactory: @escaping @Sendable () -> any GhosttyAttachmentTransferService,
        terminalPreviewClientFactory: @escaping @Sendable () -> TerminalPreviewClient?
    ) {
        self.id = session.id
        self.instanceID = session.instanceID
        self.runtimeAttemptKey = TerminalRuntimeAttemptKey(session: session)
        self.presentation = GhosttySurfaceScreenPresentation(
            workspaceID: session.target.workspace.id,
            sessionName: session.target.workspace.sessionName,
            serverName: session.target.server.displayName,
            terminalTheme: session.target.terminalSettings.theme,
            toolbarKeys: session.target.terminalSettings.toolbarKeys,
            loadingTitle: TerminalRuntimeStatusPresentation.projection(
                for: session.runtimeState
            ).loadingTitle ?? TerminalRuntimeStatusPresentation.defaultLoadingTitle
        )
        self.runtime = runtime
        self.attachmentTransferServiceFactory = attachmentTransferServiceFactory
        self.terminalPreviewClientFactory = terminalPreviewClientFactory
    }
}

/// A failure shared by the computer's sessions. Sign-in and settings failures need an edit.
enum ServerCheckFailure: Equatable {
    case unreachable
    case signIn
    case settings
    case failed

    init(_ error: any Error) {
        if error is SSHAuthResolverError {
            self = .signIn
            return
        }
        let reason = GhosttyTerminalDisconnectReasonClassifier.transportStartFailure(error)
        switch reason.kind {
        case .authentication: self = .signIn
        case .invalidSettings: self = .settings
        case .serverUnreachable:
            // A refused port or a stalled SSH handshake means the computer did answer.
            self = reason.cause == .connectionRefused || reason.cause == .notResponding ? .failed : .unreachable
        default: self = .failed
        }
    }
}

/// One backend's discovery on one server.
struct SessionDiscoveryState: Equatable {
    enum Phase: Equatable {
        case idle
        case loading
        case loaded
        case failed
    }

    static let idle = SessionDiscoveryState(
        phase: .idle,
        lastSuccessfulSessions: nil,
        hostKeyChallenge: nil,
        problem: nil,
        executablePath: nil
    )

    let phase: Phase
    let lastSuccessfulSessions: [DiscoveredSession]?
    let hostKeyChallenge: SSHHostKeyTrustChallenge?
    /// Why the last refresh failed, when it was the backend's program on the server.
    let problem: BackendProblem?
    /// Where the last refresh found the backend's program, when it listed its sessions.
    let executablePath: String?
    // Retain the last failure while checking again, just as we retain the last list.
    private(set) var checkFailure: ServerCheckFailure? = nil

    var sessions: [DiscoveredSession] {
        lastSuccessfulSessions ?? []
    }

    var sessionNames: [String] {
        sessions.map(\.name)
    }

    var isLoading: Bool {
        phase == .loading
    }

    func startingRefresh() -> Self {
        Self(
            phase: .loading,
            lastSuccessfulSessions: lastSuccessfulSessions,
            hostKeyChallenge: nil,
            problem: nil,
            executablePath: nil,
            checkFailure: checkFailure
        )
    }

    func finishingRefresh(with listing: SessionListing) -> Self {
        Self(
            phase: .loaded,
            lastSuccessfulSessions: listing.sessions,
            hostKeyChallenge: nil,
            problem: nil,
            executablePath: listing.executablePath
        )
    }

    func failingRefresh(
        hostKeyChallenge: SSHHostKeyTrustChallenge? = nil,
        problem: BackendProblem? = nil,
        checkFailure: ServerCheckFailure = .failed
    ) -> Self {
        Self(
            phase: .failed,
            lastSuccessfulSessions: lastSuccessfulSessions,
            hostKeyChallenge: hostKeyChallenge,
            problem: problem,
            executablePath: nil,
            checkFailure: problem == nil && hostKeyChallenge == nil ? checkFailure : nil
        )
    }

    func cancellingRefresh() -> Self {
        if let checkFailure { return failingRefresh(checkFailure: checkFailure) }
        guard let lastSuccessfulSessions else { return .idle }
        return Self(
            phase: .loaded,
            lastSuccessfulSessions: lastSuccessfulSessions,
            hostKeyChallenge: nil,
            problem: nil,
            executablePath: nil
        )
    }

    /// The list without `locator`'s session, which Delete ended: its row leaves on the answer, before the next list.
    func removingSession(_ locator: SessionLocator, on backend: SessionBackend) -> Self {
        guard let lastSuccessfulSessions else { return self }
        return Self(
            phase: phase,
            lastSuccessfulSessions: lastSuccessfulSessions.filter { $0.locator(on: backend) != locator },
            hostKeyChallenge: hostKeyChallenge,
            problem: problem,
            executablePath: executablePath,
            checkFailure: checkFailure
        )
    }

    /// A session that just opened exists and runs, whatever the last list said.
    func confirmingExistingSession(named sessionName: String) -> Self {
        guard var lastSuccessfulSessions else { return self }
        let running = DiscoveredSession(name: sessionName, isRunning: true)
        if let index = lastSuccessfulSessions.firstIndex(where: { $0.name == sessionName }) {
            guard !lastSuccessfulSessions[index].isRunning else { return self }
            lastSuccessfulSessions[index] = running
        } else {
            lastSuccessfulSessions.append(running)
        }
        return Self(
            phase: phase,
            lastSuccessfulSessions: lastSuccessfulSessions,
            hostKeyChallenge: hostKeyChallenge,
            problem: problem,
            executablePath: executablePath,
            checkFailure: checkFailure
        )
    }
}

/// What New Session says of a Herdr core session before Start (`RemuxRootModel.herdrCoreNewSessionStart(on:)`).
struct HerdrCoreNewSessionStart: Equatable {
    /// The folder its terminal starts in, as a shell prompt writes it; nil for the home folder.
    let folder: String?
    /// What it is called until it is named, as the list will call it (`HerdrCoreListing.folderName`).
    let name: String
}

/// Discovery on one server: one state per backend. All run over the server's SSH connection, so a host
/// key to review stops all of them. A refresh lists tmux's and the Herdr TUI's sessions once; Herdr core's follow
/// its link, which lists them again whenever they change while something uses it.
struct ServerSessionDiscovery: Equatable {
    static let idle = ServerSessionDiscovery(tmux: .idle, herdr: .idle, herdrCore: .idle)

    var tmux: SessionDiscoveryState
    var herdr: SessionDiscoveryState
    var herdrCore: SessionDiscoveryState = .idle

    static let backends: [SessionBackend] = [.tmux, .herdr, .herdrCore]

    subscript(backend: SessionBackend) -> SessionDiscoveryState {
        get {
            switch backend {
            case .tmux: tmux
            case .herdr: herdr
            case .herdrCore: herdrCore
            }
        }
        set {
            switch backend {
            case .tmux: tmux = newValue
            case .herdr: herdr = newValue
            case .herdrCore: herdrCore = newValue
            }
        }
    }

    var hostKeyChallenge: SSHHostKeyTrustChallenge? {
        tmux.hostKeyChallenge ?? herdr.hostKeyChallenge ?? herdrCore.hostKeyChallenge
    }

    /// Why the server's backend can't reach the session, as its newest list says: Herdr marks a session it
    /// can't connect to (`connection_error`). Every row that offers a session, discovered or saved, reads
    /// it here, so none offers one that can't open.
    func unavailableReason(of locator: SessionLocator) -> String? {
        session(locator)?.unavailableReason
    }

    /// The session as the server's newest list has it.
    func session(_ locator: SessionLocator) -> DiscoveredSession? {
        self[locator.backend].sessions.first { $0.locator(on: locator.backend) == locator }
    }

    var isLoading: Bool {
        Self.backends.contains { self[$0].isLoading }
    }

    var isIdle: Bool {
        Self.backends.allSatisfy { self[$0].phase == .idle }
    }

    /// A backend whose sessions haven't been listed: discovery hasn't run for it, or a cancelled refresh ended
    /// before its first result. A refresh cancelled between the results leaves some backends listed and the
    /// others idle.
    var hasIdleBackend: Bool {
        Self.backends.contains { self[$0].phase == .idle }
    }

    /// Changes tmux's and the Herdr TUI's states, the ones a refresh lists; Herdr core's follows its link.
    func mappingRefreshed(_ transform: (SessionDiscoveryState) -> SessionDiscoveryState) -> Self {
        Self(tmux: transform(tmux), herdr: transform(herdr), herdrCore: herdrCore)
    }

    var notices: ServerDiscoveryNotices {
        if let hostKeyChallenge {
            return ServerDiscoveryNotices(hostKey: hostKeyChallenge, failure: nil, backendProblems: [:])
        }
        var problems: [SessionBackend: BackendProblem] = [:]
        for backend in Self.backends where self[backend].phase == .failed {
            problems[backend] = self[backend].problem
        }
        // A listing or an error from a program on the computer proves it answered. Core can still be
        // opening, or idle after cancellation, so don't wait on it to report the two SSH checks.
        guard problems.isEmpty, herdrCore.phase != .loaded,
              let tmuxFailure = tmux.checkFailure, let tuiFailure = herdr.checkFailure else {
            return ServerDiscoveryNotices(hostKey: nil, failure: nil, backendProblems: problems)
        }
        let failures = [tmuxFailure, tuiFailure, herdrCore.checkFailure].compactMap { $0 }
        let failure: ServerCheckFailure
        if failures.contains(.signIn) { failure = .signIn }
        else if failures.contains(.settings) { failure = .settings }
        else if failures.allSatisfy({ $0 == .unreachable }) { failure = .unreachable }
        else { failure = .failed }
        return ServerDiscoveryNotices(hostKey: nil, failure: failure, backendProblems: [:])
    }

    var shouldRetryOnReturn: Bool {
        guard hostKeyChallenge == nil,
              !Self.backends.contains(where: { self[$0].checkFailure?.requiresEdit == true }) else { return false }
        // Core can answer independently and clear the server warning while both SSH listings are still stale.
        return hasIdleBackend || (tmux.checkFailure != nil && herdr.checkFailure != nil)
    }
}

struct ServerDiscoveryNotices: Equatable {
    static let none = ServerDiscoveryNotices(hostKey: nil, failure: nil, backendProblems: [:])

    let hostKey: SSHHostKeyTrustChallenge?
    let failure: ServerCheckFailure?
    let backendProblems: [SessionBackend: BackendProblem]

    /// Nothing that can run was found for any backend, on Automatic or at the path set.
    var isNoBackendInstalled: Bool {
        ServerSessionDiscovery.backends.allSatisfy { backendProblems[$0]?.isNotFound == true }
    }

    /// No session on the server could be listed.
    var isServerUnchecked: Bool {
        hostKey != nil || failure != nil
    }

    /// Open Advanced when a path the user can edit needs attention.
    func showsBackendProblem(savedBackends: Set<SessionBackend>) -> Bool {
        isNoBackendInstalled || backendProblems.contains { backend, problem in
            backend != .herdrCore && problem.isFixedByPath && (problem != .notFound || savedBackends.contains(backend))
        }
    }
}

enum SessionReconciliation {
    /// Hides a saved session once its backend's discovery succeeds without listing it. Each backend's
    /// discovery says nothing about the other's sessions.
    static func includesSavedWorkspace(
        _ workspace: SavedWorkspace,
        discoveries: [SavedServer.ID: ServerSessionDiscovery]
    ) -> Bool {
        guard let sessions = discoveries[workspace.serverID]?[workspace.backend].lastSuccessfulSessions else {
            return true
        }
        return sessions.contains { $0.locator(on: workspace.backend) == workspace.locator }
    }
}

@MainActor
final class RemuxRootModel: ObservableObject {
    private struct SessionRefresh {
        let id: UUID
        let task: Task<Void, Never>
    }

    private static let libraryPrewarmServerLimit = 3

    private struct EditServerTrustSnapshot {
        let setupID: UUID
        let serverID: SavedServer.ID
        let identity: TrustedHostIdentity?
    }

    private struct SetupAction: Equatable {
        let id: UUID
        let setupID: UUID
    }

    typealias TerminalScreenModelFactory = @MainActor @Sendable (
        SessionTarget,
        UUID,
        @escaping TmuxScreenModel.TransportFactory,
        @escaping (TerminalRuntimeStateUpdate) -> Void,
        TmuxSessionController.ClientSize?
    ) -> TmuxScreenModel

    enum SetupMode: Equatable {
        case newServer
        case newWorkspace(SavedServer.ID)
        case editServer(SavedServer.ID, reconnectWorkspaceID: SavedWorkspace.ID?)
        case editWorkspace(SavedServer.ID, SavedWorkspace.ID)

        var existingServerID: SavedServer.ID? {
            switch self {
            case .newServer:
                nil
            case .newWorkspace(let serverID), .editServer(let serverID, _), .editWorkspace(let serverID, _):
                serverID
            }
        }

        var existingWorkspaceID: SavedWorkspace.ID? {
            switch self {
            case .newServer, .newWorkspace, .editServer:
                nil
            case .editWorkspace(_, let workspaceID):
                workspaceID
            }
        }
    }

    struct ConnectionSetupState: Equatable {
        enum SubmissionIssue: Equatable {
            case hostKeyTrustRequired(SSHHostKeyTrustChallenge)
            case verificationFailed(String)
            case saveFailed
        }

        var draft: TmuxConnectionDraft
        var validation: TmuxConnectionDraftValidation
        var submissionIssue: SubmissionIssue?
        /// Why New Session's last Start of a Herdr core session left none, in words for the person, until the next Start
        /// or a change to the form.
        var startFailure: String?
        /// The folder of the terminal on screen when New Session began over a Herdr core session on its computer, where a
        /// Herdr core session started from it starts (`RemuxRootModel.herdrCoreFolderInFront(on:)`); nil, the home
        /// folder, for any other.
        var startFolder: String?
        let mode: SetupMode
        /// The draft as the setup began.
        let initialDraft: TmuxConnectionDraft

        init(
            draft: TmuxConnectionDraft,
            validation: TmuxConnectionDraftValidation = .empty,
            submissionIssue: SubmissionIssue? = nil,
            mode: SetupMode
        ) {
            self.draft = draft
            self.validation = validation
            self.submissionIssue = submissionIssue
            self.mode = mode
            self.initialDraft = draft
        }

        /// Whether closing the setup would throw away something entered since it began.
        var hasChanges: Bool { draft != initialDraft }
    }

    enum State: Equatable {
        case loading
        case library
        case terminal(SavedWorkspace.ID)
        case failed(String)
    }

    /// One time a person was taken to an agent in a session; each is a new one.
    struct TerminalReveal: Equatable {
        let session: SavedWorkspace.ID
        let count: UInt64
    }

    @Published private(set) var state: State = .loading {
        didSet { reconcileRuntimeSelection() }
    }
    @Published private(set) var connectionSetup: ConnectionSetupState?
    @Published private(set) var library: ConnectionLibrarySnapshot = .empty
    @Published private(set) var serverOrderSaveFailed = false
    @Published private(set) var terminalSettings: TerminalSettings = .default {
        didSet { Haptic.follow(terminalSettings) }
    }
    @Published private(set) var terminalSettingsSaveFailed = false
    @Published private(set) var activeSessions: [ActiveTerminalSession] = []
    @Published private(set) var isSetupActionInProgress = false
    @Published private(set) var isOffline = false
    @Published private(set) var sessionDiscoveries: [SavedServer.ID: ServerSessionDiscovery] = [:] {
        didSet {
            // A successful refresh or a live Core connection can resolve an outage before the message expires.
            if let retry = pendingSessionRetry, retry.message != nil,
               sessionDiscoveries[retry.session.serverID]?.notices.failure == nil {
                cancelPendingSessionRetry()
            }
        }
    }

    /// A tap owns its progress and temporary result. Discovery still owns the computer's lasting status.
    struct SessionRetry: Equatable {
        let id = UUID()
        let session: RemoteSessionIdentity
        var message: String?

        var isConnecting: Bool { message == nil }

        func matching(_ session: RemoteSessionIdentity) -> Self? {
            self.session == session ? self : nil
        }
    }

    @Published private(set) var pendingSessionRetry: SessionRetry?
    /// The last time a person was taken to an agent in an open session: that session's screen closes what it showed
    /// over its terminal, a file's preview, so the agent is in front and readable. The banner's window has closed
    /// whatever was presented by then (`HerdrNotificationBannerAnchor`); a row is tapped where nothing is.
    @Published private(set) var terminalReveal: TerminalReveal?
    /// What Delete asks before it ends a session on its computer, until the person answers (`answerDeletePrompt`).
    @Published private(set) var deleteQuestion: SessionDeleteQuestion?
    /// Why the last Delete or Remove didn't happen, until the person has read it.
    @Published private(set) var deleteFailure: SessionDeleteFailure?

    /// The notifications of every open Herdr session, and the alerts of each computer's Herdr core agents, shown one
    /// at a time over whatever is on screen.
    let herdrNotifications = HerdrNotificationCenter()
    /// The agents of each computer whose Herdr core link a screen holds.
    let herdrCoreAgents = HerdrCoreAgentStore()

    var setupSessionID: UUID? {
        currentSetupID
    }

    var activeTerminalScreenEntries: [ActiveTerminalScreenEntry] {
        activeSessions.map { session in
            let runtime = terminalRuntime(for: session)
            let serverTarget = runtime.target
            return ActiveTerminalScreenEntry(
                session: session,
                runtime: runtime,
                attachmentTransferServiceFactory: { [dependencies, serverTarget] in
                    dependencies.makeAttachmentTransferService(for: serverTarget)
                },
                terminalPreviewClientFactory: { [dependencies, serverTarget] in
                    dependencies.makeTerminalPreviewClient(for: serverTarget)
                }
            )
        }
    }

    private let dependencies: RemuxAppDependencies
    private let preparedTransportCoordinator: RemuxPreparedTransportCoordinator
    private let librarySSHPrewarmCoordinator: RemuxLibrarySSHPrewarmCoordinator
    private let terminalScreenModelFactory: TerminalScreenModelFactory
    private var terminalRuntimes: [TerminalRuntimeAttemptKey: TerminalRuntime] = [:]
    private var currentAppLifecyclePhase: GhosttyAppLifecyclePhase?
    /// Set on going to the background, cleared by the connection check on return.
    private var hasBeenInBackground = false
    /// Made last in `init`, so what it runs on a usable path can reach the model.
    private var networkPathObserver: (any RemuxNetworkPathObserving)!
    private var currentSetupID: UUID?
    private var activeSetupAction: SetupAction?
    private var editServerTrustSnapshot: EditServerTrustSnapshot?
    private var sessionRefreshes: [SavedServer.ID: SessionRefresh] = [:]
    /// Each saved server's Herdr core link, whose changes are shown in its discovery.
    private lazy var herdrCoreLinks = HerdrCoreLinks(
        open: { @MainActor [weak self] serverID in
            guard let self else { throw CancellationError() }
            return try await self.openHerdrCoreBridge(on: serverID)
        },
        onChange: { [weak self] serverID, link in
            self?.herdrCoreLinkChanged(serverID, link)
        },
        onAlert: { [weak self] serverID, alerts in
            self?.herdrCoreAlerted(serverID, alerts)
        }
    )
    /// The terminal each Herdr core session showed last, which it shows again when it next opens.
    private var herdrCoreShownTerminals: [HerdrCoreSessionID: String] = [:]
    /// The area a terminal has on screen now, whether one is shown or not (`updateTerminalArea`).
    private var terminalArea: (size: CGSize, scale: CGFloat)?
    // Keep the user's order across library reloads, including reads started before a move.
    private var preferredServerOrder: [SavedServer.ID]?
    private var pendingServerOrder: [SavedServer.ID]?
    private var isSavingServerOrder = false

    /// `makeNetworkPathObserver` gets what to run when the path changes; by default the device's.
    init(
        dependencies: RemuxAppDependencies,
        terminalScreenModelFactory: TerminalScreenModelFactory? = nil,
        makeNetworkPathObserver: (
            @escaping @Sendable () -> Void
        ) -> any RemuxNetworkPathObserving = { RemuxNetworkPathObserver(onPathChange: $0) }
    ) {
        self.dependencies = dependencies
        self.preparedTransportCoordinator = RemuxPreparedTransportCoordinator { target in
            dependencies.makeTransport(for: target)
        }
        self.librarySSHPrewarmCoordinator = RemuxLibrarySSHPrewarmCoordinator(
            limit: Self.libraryPrewarmServerLimit,
            authResolver: { server, snapshot in
                try await SSHAuthResolver(
                    credentialStore: dependencies.credentialStore
                ).resolve(server: server, in: snapshot)
            },
            sshConnectionPrewarmer: { target in
                await dependencies.prewarmSSHConnection(for: target)
            }
        )
        self.terminalScreenModelFactory = terminalScreenModelFactory ?? Self.makeDefaultTerminalScreenModel
        herdrNotifications.sessions = { [weak self] source in
            self?.herdrNotificationState(of: source)
        }
        networkPathObserver = makeNetworkPathObserver { [weak self] in
            Task { @MainActor in await self?.networkPathChanged() }
        }
        isOffline = !networkPathObserver.isUsable
    }

    private func networkPathChanged() async {
        isOffline = !networkPathObserver.isUsable
        guard !isOffline else {
            cancelAllSessionRefreshes()
            cancelLibrarySSHPrewarm()
            return
        }
        await dependencies.checkSSHConnections(reason: "network")
        guard !isOffline, currentAppLifecyclePhase != .background else { return }
        herdrCoreLinks.retryWaiting()
        retryUnavailableServers()
    }

    /// Called on navigation or recovery, never on a timer. A fresh launch already checks every server.
    func retryUnavailableServers() {
        guard !isOffline else { return }
        for server in library.servers where sessionDiscovery(for: server.id).shouldRetryOnReturn {
            refreshSessions(for: server.id)
        }
    }

    deinit {
        MainActor.assumeIsolated {
            for refresh in sessionRefreshes.values {
                refresh.task.cancel()
            }
            stopAllTerminalRuntimes()
        }
    }

    func load() async {
        guard setupAllowsLibraryReload else { return }
        do {
#if DEBUG || REMUX_LIVE_UI_TESTING
            try await dependencies.seedDebugConnectionIfRequested()
#endif

            let terminalSettings = try await dependencies.settingsRepository.loadSettings()
            dependencies.applyHostKeyPolicy(allowInsecureRSA: terminalSettings.allowInsecureRSAHostKeys)
            let library = try await dependencies.profileRepository.loadSnapshot()
            guard setupAllowsLibraryReload else { return }
            self.terminalSettings = terminalSettings
            updateLibrary(library)
            state = .library
            scheduleLibrarySSHPrewarm(snapshot: library)
            // Each launch check is registered before load returns, so a later
            // request for the same server joins it instead of repeating it.
            refreshSessions()
        } catch {
            guard setupAllowsLibraryReload else { return }
            transitionToFailed(error)
        }
    }

    func showLibrary() async {
        guard setupAllowsLibraryReload else { return }
        do {
            let terminalSettings = try await dependencies.settingsRepository.loadSettings()
            dependencies.applyHostKeyPolicy(allowInsecureRSA: terminalSettings.allowInsecureRSAHostKeys)
            let library = try await dependencies.profileRepository.loadSnapshot()
            guard setupAllowsLibraryReload else { return }
            self.terminalSettings = terminalSettings
            updateLibrary(library)
            state = .library
            scheduleLibrarySSHPrewarm(snapshot: library)
        } catch {
            guard setupAllowsLibraryReload else { return }
            transitionToFailed(error)
        }
    }

    private var setupAllowsLibraryReload: Bool {
        activeSetupAction == nil && currentSetupID == nil && connectionSetup == nil
    }

    private func updateLibrary(_ snapshot: ConnectionLibrarySnapshot) {
        library = preferredServerOrder.map { snapshot.orderingServers(by: $0) } ?? snapshot
    }

    func moveServers(from offsets: IndexSet, to destination: Int) {
        var ids = library.servers.map(\.id)
        ids.move(fromOffsets: offsets, toOffset: destination)
        guard ids != library.servers.map(\.id) else { return }
        preferredServerOrder = ids
        updateLibrary(library)
        retryServerOrderSave()
    }

    func dismissServerOrderSaveFailure() {
        serverOrderSaveFailed = false
    }

    func retryServerOrderSave() {
        guard let preferredServerOrder else { return }
        serverOrderSaveFailed = false
        pendingServerOrder = preferredServerOrder
        guard !isSavingServerOrder else { return }
        isSavingServerOrder = true
        Task {
            while let order = pendingServerOrder {
                pendingServerOrder = nil
                do {
                    try await dependencies.profileRepository.saveServerOrder(order)
                    serverOrderSaveFailed = false
                } catch {
                    serverOrderSaveFailed = pendingServerOrder == nil
                }
            }
            isSavingServerOrder = false
        }
    }

    func beginNewServer() {
        guard activeSetupAction == nil, currentSetupID == nil else { return }
        currentSetupID = UUID()
        editServerTrustSnapshot = nil
        cancelLibrarySSHPrewarm()
        connectionSetup = ConnectionSetupState(
            draft: TmuxConnectionDraft(),
            mode: .newServer
        )
    }

    @discardableResult
    func beginNewWorkspace(for serverID: SavedServer.ID) -> Bool {
        guard activeSetupAction == nil, currentSetupID == nil else { return false }
        guard let server = library.server(id: serverID) else { return false }

        currentSetupID = UUID()
        editServerTrustSnapshot = nil
        cancelLibrarySSHPrewarm()
        let backend = lastUsedBackend(on: serverID)
        let workspace = SavedWorkspace(
            serverID: serverID,
            backend: backend,
            sessionName: backend.defaultSessionName
        )
        var setup = ConnectionSetupState(
            draft: TmuxConnectionDraft(server: server, workspace: workspace),
            mode: .newWorkspace(serverID)
        )
        setup.startFolder = herdrCoreFolderInFront(on: serverID)
        connectionSetup = setup
        return true
    }

    /// The folder of the terminal a Herdr core session of the server shows, where New Session starts a Herdr core
    /// session made from it, as the desktop's `space.new` starts in the focused pane's folder (app `window.rs`
    /// `new_space`); nil, the home folder, from anything else, as another kind of session has no Herdr core terminal.
    private func herdrCoreFolderInFront(on serverID: SavedServer.ID) -> String? {
        guard case .terminal(let id) = state, let model = herdrCoreModel(of: id), model.target.server.id == serverID
        else { return nil }
        return model.shownFolder
    }

    /// A new session starts on the kind New Session makes there that was most recently opened on its server, else tmux.
    private func lastUsedBackend(on serverID: SavedServer.ID) -> SessionBackend {
        let kinds = newSessionKinds(on: serverID)
        return library.workspaces
            .filter { $0.serverID == serverID && kinds.contains($0.backend) }
            .max { $0.lastOpenedAt < $1.lastOpenedAt }?
            .backend ?? .tmux
    }

    /// The kinds New Session makes on the server: tmux and the Herdr TUI, and Herdr core once its core has listed its
    /// sessions, which it goes on offering while the link drops and comes back.
    func newSessionKinds(on serverID: SavedServer.ID) -> [SessionBackend] {
        let runsCore = sessionDiscovery(for: serverID).herdrCore.lastSuccessfulSessions != nil
        return SessionBackend.namedInRemux + (runsCore ? [.herdrCore] : [])
    }

    /// What New Session says of a Herdr core session it would start on the server now.
    func herdrCoreNewSessionStart(on serverID: SavedServer.ID) -> HerdrCoreNewSessionStart {
        guard let setup = connectionSetup, setup.mode == .newWorkspace(serverID), let folder = setup.startFolder else {
            return HerdrCoreNewSessionStart(folder: nil, name: "~")
        }
        let home = herdrCoreLinks.link(serverID)?.home
        let name = HerdrCoreListing.folderName(folder, home: home)
        return HerdrCoreNewSessionStart(folder: name == "~" ? nil : HerdrCoreListing.shownFolder(folder, home: home), name: name)
    }

    /// The area a terminal has on screen now, whether one is shown or not: the window's, less its safe areas and the
    /// toolbar (`RootView`).
    func updateTerminalArea(size: CGSize, scale: CGFloat) {
        terminalArea = (size, scale)
    }

    /// What a new Herdr core session starts from: the area a terminal has on screen now, which its screen opens with,
    /// measured already, so it attaches without waiting for its view; and the size its terminal starts at
    /// (`HerdrCoreLink.newSpace`), that area's grid and display, so its program never starts at core's own size to be
    /// resized as the screen attaches, which a shell drawing its first prompt then shows as a prompt left at the old
    /// width. A core screen on screen measured there has both; otherwise the runtime the renderer was warmed with
    /// measures the area. Without one for the current settings, core's own size: no runtime is made and no file read
    /// before the start goes.
    private func herdrCoreStartSize() -> (size: HerdrCoreScreenModel.NewSpaceSize?, viewport: (size: CGSize, scale: CGFloat))? {
        guard let area = terminalArea else { return nil }
        if case .terminal(let id) = state, let session = RemuxActiveSessionCollection.session(id, in: activeSessions),
           case .herdrCore(let screen)? = terminalRuntimes[TerminalRuntimeAttemptKey(session: session)],
           let size = screen.newSpaceSize(at: area) {
            return (size, area)
        }
        let measured = GhosttyKitRuntime.measureWarmed(size: area.size, scale: area.scale, terminalSettings: terminalSettings)
        return (measured.map { HerdrCoreScreenModel.NewSpaceSize($0.measurement, colors: $0.colors) }, area)
    }

    func beginEditServer(serverID: SavedServer.ID) async {
        await beginEditServer(serverID: serverID, reconnectWorkspaceID: nil)
    }

    func beginServerRepair(for workspaceID: SavedWorkspace.ID) async {
        guard let workspace = library.workspace(id: workspaceID) else {
            return
        }

        await beginEditServer(serverID: workspace.serverID, reconnectWorkspaceID: workspaceID)
    }

    func beginCredentialRepair(for workspaceID: SavedWorkspace.ID) async {
        guard let workspace = library.workspace(id: workspaceID) else {
            return
        }

        await beginEditServer(serverID: workspace.serverID, reconnectWorkspaceID: workspaceID)
    }

    private func beginEditServer(
        serverID: SavedServer.ID,
        reconnectWorkspaceID: SavedWorkspace.ID?
    ) async {
        guard activeSetupAction == nil, currentSetupID == nil else { return }
        guard let server = library.server(id: serverID) else { return }
        let setupID = UUID()
        currentSetupID = setupID
        editServerTrustSnapshot = nil

        let identity: SSHIdentity
        let credential: SSHCredential?
        do {
            (identity, credential) = try await loadDraftIdentityCredential(for: server)
        } catch {
            guard activeSetupAction == nil, currentSetupID == setupID else { return }
            finishSetupSession(setupID)
            transitionToFailed(error)
            return
        }
        guard activeSetupAction == nil, currentSetupID == setupID else { return }
        let workspace = reconnectWorkspaceID.flatMap { library.workspace(id: $0) }
            ?? library.workspaces(for: serverID).first
            ?? SavedWorkspace(serverID: serverID, sessionName: "")
        do {
            editServerTrustSnapshot = EditServerTrustSnapshot(
                setupID: setupID,
                serverID: serverID,
                identity: try dependencies.trustedHostStore.identity(for: serverID)
            )
        } catch {
            finishSetupSession(setupID)
            transitionToFailed(error)
            return
        }
        cancelLibrarySSHPrewarm()
        connectionSetup = ConnectionSetupState(
            draft: TmuxConnectionDraft(
                server: server,
                workspace: workspace,
                identity: identity,
                credential: credential
            ),
            mode: .editServer(serverID, reconnectWorkspaceID: reconnectWorkspaceID)
        )
    }

    func beginEditWorkspace(serverID: SavedServer.ID, workspaceID: SavedWorkspace.ID) async {
        guard activeSetupAction == nil, currentSetupID == nil else { return }
        guard
            let server = library.server(id: serverID),
            let workspace = library.workspace(id: workspaceID),
            SessionBackend.namedInRemux.contains(workspace.backend)
        else {
            return
        }

        currentSetupID = UUID()
        editServerTrustSnapshot = nil
        cancelLibrarySSHPrewarm()
        connectionSetup = ConnectionSetupState(
            draft: TmuxConnectionDraft(server: server, workspace: workspace),
            mode: .editWorkspace(serverID, workspaceID)
        )
    }

    func updateDraft(_ mutation: (inout TmuxConnectionDraft) -> Void) {
        guard activeSetupAction == nil else { return }
        guard var setup = connectionSetup else { return }
        mutation(&setup.draft)
        setup.submissionIssue = nil
        setup.startFailure = nil
        connectionSetup = setup
    }

    func dismissSetupSubmissionIssue(
        _ issue: ConnectionSetupState.SubmissionIssue
    ) {
        guard activeSetupAction == nil,
              var setup = connectionSetup,
              setup.submissionIssue == issue else {
            return
        }
        setup.submissionIssue = nil
        connectionSetup = setup
    }

    @discardableResult
    func trustNewServerHostKey(
        _ challenge: SSHHostKeyTrustChallenge,
        setupSessionID: UUID?
    ) -> Bool {
        guard activeSetupAction == nil,
              let setupSessionID,
              currentSetupID == setupSessionID,
              var setup = connectionSetup,
              setup.mode == .newServer,
              setup.draft.serverID == challenge.serverID,
              setup.submissionIssue == .hostKeyTrustRequired(challenge) else {
            return false
        }

        do {
            try dependencies.trustedHostStore.trustHostKey(challenge)
            setup.submissionIssue = nil
            connectionSetup = setup
            return true
        } catch {
            setup.submissionIssue = .verificationFailed(error.localizedDescription)
            connectionSetup = setup
            return false
        }
    }

    func publicKeyInstallTarget(
        for draft: TmuxConnectionDraft
    ) throws -> SSHPublicKeyInstallTarget {
        let host = draft.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            throw SSHPublicKeyInstallDraftError.invalidHost
        }
        guard let port = Int(draft.port), (1...65_535).contains(port) else {
            throw SSHPublicKeyInstallDraftError.invalidPort
        }
        let username = draft.username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !username.isEmpty else {
            throw SSHPublicKeyInstallDraftError.invalidUsername
        }
        let privateKey = draft.privateKeyCredential
        guard let inspection = try? privateKey.inspect() else {
            throw SSHPublicKeyInstallDraftError.invalidPrivateKey
        }

        return SSHPublicKeyInstallTarget(
            serverID: draft.serverID,
            host: host,
            port: port,
            username: username,
            privateKey: privateKey,
            publicKeyLine: inspection.publicKeyLine
        )
    }

    func preflightPublicKeyInstallation(
        _ draft: TmuxConnectionDraft,
        setupSessionID: UUID?
    ) async throws -> SSHPublicKeyPreflightOutcome {
        try requireSetupInstallerAccess(setupSessionID)
        return try await dependencies.publicKeyInstaller.preflight(
            publicKeyInstallTarget(for: draft)
        )
    }

    func appendPublicKey(
        _ draft: TmuxConnectionDraft,
        password: String,
        setupSessionID: UUID?
    ) async throws {
        try requireSetupInstallerAccess(setupSessionID)
        try await dependencies.publicKeyInstaller.append(
            publicKeyInstallTarget(for: draft),
            password: password
        )
    }

    func verifyPublicKeyInstallation(
        _ draft: TmuxConnectionDraft,
        setupSessionID: UUID?
    ) async throws {
        try requireSetupInstallerAccess(setupSessionID)
        try await dependencies.publicKeyInstaller.verify(
            publicKeyInstallTarget(for: draft)
        )
    }

    func trustSetupHostKey(
        _ challenge: SSHHostKeyTrustChallenge,
        setupSessionID: UUID?
    ) throws {
        try requireSetupInstallerAccess(setupSessionID)
        try dependencies.trustedHostStore.trustHostKey(challenge)
    }

    private func requireSetupInstallerAccess(_ setupSessionID: UUID?) throws {
        guard activeSetupAction == nil,
              let setupSessionID,
              currentSetupID == setupSessionID,
              connectionSetup != nil else {
            throw CancellationError()
        }
    }

    func cancelSetup() {
        guard let setup = connectionSetup else { return }
        guard let action = beginSetupAction() else { return }
        defer { finishSetupAction(action) }

        switch setup.mode {
        case .newServer:
            dependencies.closeIdleSSHConnections(forServerID: setup.draft.serverID)
            do {
                try dependencies.trustedHostStore.deleteIdentity(for: setup.draft.serverID)
            } catch {
                NSLog(
                    "Remux provisional trusted-host cleanup failed for server %@: %@",
                    setup.draft.serverID.uuidString,
                    String(describing: error)
                )
            }
        case .editServer(let serverID, _):
            do {
                try restoreEditServerTrustSnapshot(
                    for: serverID,
                    setupID: action.setupID
                )
            } catch {
                finishSetupSession(action.setupID)
                transitionToFailed(error)
                return
            }
        default:
            break
        }
        discardEditServerTrustSnapshot(setupID: action.setupID)
        finishSetupSession(action.setupID)
        if state == .library {
            scheduleLibrarySSHPrewarm(snapshot: library)
        }
    }

    @discardableResult
    func saveAndConnect() async -> SavedServer.ID? {
        await submitSetup().value
    }

    /// Start in a setup sheet: saves what the setup says and opens what it made, as the task returned does, with what
    /// `saveAndConnect()` returns. The action is taken before this returns, so a second tap starts nothing, and a Herdr
    /// core New Session's start goes to core then too while its link is listed (`startHerdrCoreSession`), without
    /// waiting for the rest of the tap, such as the keyboard going down.
    func submitSetup() -> Task<SavedServer.ID?, Never> {
        guard let setup = connectionSetup, let action = beginSetupAction() else { return Task { nil } }
        if case .newWorkspace(let serverID) = setup.mode, setup.draft.backend == .herdrCore {
            let starting = startHerdrCoreSession(setup, serverID: serverID, action: action)
            return Task {
                await starting.value
                finishSetupAction(action)
                return nil
            }
        }
        return Task { await save(setup, action: action) }
    }

    private func save(_ setup: ConnectionSetupState, action: SetupAction) async -> SavedServer.ID? {
        defer { finishSetupAction(action) }

        switch setup.mode {
        case .editServer(let serverID, let reconnectWorkspaceID):
            await saveServer(
                setup,
                serverID: serverID,
                reconnectWorkspaceID: reconnectWorkspaceID,
                action: action
            )
            return nil

        case .editWorkspace(let serverID, let workspaceID):
            await saveWorkspace(
                setup,
                serverID: serverID,
                workspaceID: workspaceID,
                action: action
            )
            return nil

        case .newServer:
            return await saveNewServer(setup, action: action)

        case .newWorkspace(let serverID):
            await saveNewWorkspaceAndConnect(setup, serverID: serverID, action: action)
            return nil
        }
    }

    private func saveNewServer(
        _ setup: ConnectionSetupState,
        action: SetupAction
    ) async -> SavedServer.ID? {
        switch TmuxConnectionDraftValidator.validateServer(
            setup.draft,
            existingServerID: nil
        ) {
        case .invalid(let validation):
            connectionSetup = setupWithValidation(validation, from: setup)
            return nil

        case .valid(let submission):
            let identityCredential: SSHIdentityCredentialPair
            do {
                identityCredential = try makeIdentityCredentialPair(from: submission)
            } catch {
                connectionSetup = setupWithValidation(
                    privateKeyValidation(from: error),
                    from: setup
                )
                return nil
            }
            let identity = identityCredential.identity
            let server = submission.savedServer(identityID: identity.id)
            do {
                let sshAuth = try resolvedSSHAuth(
                    from: submission,
                    identityCredential: identityCredential
                )
                // Only SSH is checked: a server is valid without tmux, for
                // example one that runs only Herdr.
                try await dependencies.verifySSHAccess(
                    for: target(
                        server: server,
                        workspace: SavedWorkspace(serverID: server.id, sessionName: ""),
                        sshAuth: sshAuth
                    )
                )
                guard isCurrentSetupAction(action) else { return nil }
                return await persistVerifiedNewServer(
                    server,
                    identityCredential: identityCredential,
                    setup: setup,
                    action: action
                )
            } catch is CancellationError {
                return nil
            } catch TrustedHostStoreError.hostKeyTrustRequired(let challenge) {
                guard isCurrentSetupAction(action) else { return nil }
                connectionSetup = setupWithSubmissionIssue(
                    .hostKeyTrustRequired(challenge),
                    from: setup
                )
                return nil
            } catch {
                guard isCurrentSetupAction(action) else { return nil }
                connectionSetup = setupWithSubmissionIssue(
                    .verificationFailed(Self.connectionFailureMessage(for: error, server: server)),
                    from: setup
                )
                return nil
            }
        }
    }

    private func persistVerifiedNewServer(
        _ server: SavedServer,
        identityCredential: SSHIdentityCredentialPair,
        setup: ConnectionSetupState,
        action: SetupAction
    ) async -> SavedServer.ID? {
        let identity = identityCredential.identity
        var savedCredential = false
        var savedIdentity = false
        var savedServer = false
        do {
            if let credential = identityCredential.credential {
                try await dependencies.credentialStore.saveCredential(
                    credential,
                    identityID: identity.id
                )
                savedCredential = true
            }
            try await dependencies.profileRepository.saveIdentity(identity)
            savedIdentity = true
            try await dependencies.profileRepository.saveServer(server)
            savedServer = true
            updateLibrary(try await dependencies.profileRepository.loadSnapshot())
            guard isCurrentSetupAction(action) else { return nil }
            finishSetupSession(action.setupID)
            refreshSessions(for: server.id)
            scheduleLibrarySSHPrewarm(snapshot: library)
            return server.id
        } catch {
            if !savedServer && savedIdentity {
                do {
                    try await dependencies.profileRepository.deleteIdentity(id: identity.id)
                } catch {
                    NSLog(
                        "Remux new-server identity cleanup failed: %@",
                        String(describing: error)
                    )
                }
            }
            if !savedServer {
                await cleanupCreatedCredential(identity, savedCredential: savedCredential)
                guard isCurrentSetupAction(action) else { return nil }
                NSLog(
                    "Remux new-server persistence failed before server save: %@",
                    String(describing: error)
                )
                connectionSetup = setupWithSubmissionIssue(.saveFailed, from: setup)
                return nil
            }
            transitionToFailed(error)
            return nil
        }
    }

    private func saveServer(
        _ setup: ConnectionSetupState,
        serverID: SavedServer.ID,
        reconnectWorkspaceID: SavedWorkspace.ID?,
        action: SetupAction
    ) async {
        guard isCurrentSetupAction(action) else { return }
        switch TmuxConnectionDraftValidator.validateServer(
            setup.draft,
            existingServerID: serverID
        ) {
        case .invalid(let validation):
            connectionSetup = setupWithValidation(validation, from: setup)

        case .valid(let submission):
            let updatedIdentityCredential: SSHIdentityCredentialPair
            let previousIdentity: SSHIdentity
            do {
                guard let existingServer = library.server(id: serverID) else {
                    throw ConnectionProfileRepositoryError.missingServer(serverID)
                }
                guard let identity = library.identity(id: existingServer.identityID) else {
                    throw SSHAuthResolverError.missingIdentity(existingServer.identityID)
                }
                previousIdentity = identity
                updatedIdentityCredential = try makeUpdatedIdentityCredentialPair(
                    from: submission,
                    existingIdentity: identity
                )
            } catch let error as SSHPrivateKeyInspectionError {
                connectionSetup = setupWithValidation(
                    privateKeyValidation(from: error),
                    from: setup
                )
                return
            } catch {
                failEditServerSave(error, serverID: serverID, action: action)
                return
            }

            do {
                guard library.server(id: serverID) != nil else {
                    throw ConnectionProfileRepositoryError.missingServer(serverID)
                }

                invalidateSessionRefresh(for: serverID)
                herdrCoreLinks.reset(serverID)
                // However this save ends, check the server's sessions again
                // against the profile it leaves saved. A check started during
                // the save would carry the old profile and be dropped as stale.
                // From saving the server until the library is reloaded, the
                // library still has the old profile, and a check would sign in
                // to the old address with the new credential. A save that ends
                // there leaves the app failed, and the next launch checks again.
                var libraryMatchesSavedServer = true
                defer {
                    invalidateSessionRefresh(for: serverID)
                    herdrCoreLinks.reset(serverID)
                    if libraryMatchesSavedServer {
                        refreshSessions(for: serverID)
                    }
                }
                let server = submission.savedServer(identityID: updatedIdentityCredential.identity.id)
                cancelLibrarySSHPrewarm()
                let previousCredential = try await dependencies.credentialStore.loadCredential(
                    identityID: updatedIdentityCredential.identity.id
                )
                guard isCurrentSetupAction(action) else { return }
                try await replaceCredential(
                    updatedIdentityCredential.credential,
                    identityID: updatedIdentityCredential.identity.id
                )
                guard isCurrentSetupAction(action) else {
                    await restoreCredential(
                        previousCredential,
                        identityID: updatedIdentityCredential.identity.id
                    )
                    return
                }
                do {
                    try await dependencies.profileRepository.saveIdentity(
                        updatedIdentityCredential.identity
                    )
                    guard isCurrentSetupAction(action) else {
                        await restoreCredential(
                            previousCredential,
                            identityID: updatedIdentityCredential.identity.id
                        )
                        await restoreIdentity(previousIdentity)
                        return
                    }
                    try await dependencies.profileRepository.saveServer(server)
                    libraryMatchesSavedServer = false
                    guard isCurrentSetupAction(action) else { return }
                    discardEditServerTrustSnapshot(setupID: action.setupID)
                } catch {
                    await restoreCredential(
                        previousCredential,
                        identityID: updatedIdentityCredential.identity.id
                    )
                    await restoreIdentity(previousIdentity)
                    throw error
                }
                let library = try await dependencies.profileRepository.loadSnapshot()
                guard isCurrentSetupAction(action) else { return }
                updateLibrary(library)
                libraryMatchesSavedServer = true
                let updatedSSHAuth = try await resolveSSHAuth(for: server)
                guard isCurrentSetupAction(action) else { return }
                closePreparedTransports(forServerID: server.id)
                dependencies.closeIdleSSHConnections(forServerID: server.id)
                RemuxActiveSessionCollection.refreshServer(
                    server,
                    sshAuth: updatedSSHAuth,
                    in: &activeSessions
                )
                refreshDisconnectedTerminalRuntimes(serverID: server.id)

                guard let reconnectWorkspaceID else {
                    finishSetupSession(action.setupID)
                    scheduleLibrarySSHPrewarm(snapshot: library)
                    return
                }

                guard var workspace = library.workspace(id: reconnectWorkspaceID) else {
                    finishSetupSession(action.setupID)
                    scheduleLibrarySSHPrewarm(snapshot: library)
                    return
                }

                workspace.lastOpenedAt = Date()
                try await dependencies.profileRepository.saveWorkspace(workspace)
                guard isCurrentSetupAction(action) else { return }
                let reloadedLibrary = try await dependencies.profileRepository.loadSnapshot()
                guard isCurrentSetupAction(action) else { return }
                updateLibrary(reloadedLibrary)
                finishSetupSession(action.setupID)
                activate(
                    server: server,
                    workspace: workspace,
                    sshAuth: updatedSSHAuth
                )
            } catch {
                failEditServerSave(error, serverID: serverID, action: action)
            }
        }
    }

    private func failEditServerSave(
        _ error: any Error,
        serverID: SavedServer.ID,
        action: SetupAction
    ) {
        guard isCurrentSetupAction(action) else { return }
        do {
            try restoreEditServerTrustSnapshot(
                for: serverID,
                setupID: action.setupID
            )
        } catch let restoreError {
            NSLog(
                "Remux trusted-host restore failed: %@",
                String(describing: restoreError)
            )
        }
        finishSetupSession(action.setupID)
        transitionToFailed(error)
    }

    private func restoreEditServerTrustSnapshot(
        for serverID: SavedServer.ID,
        setupID: UUID
    ) throws {
        guard let snapshot = editServerTrustSnapshot,
              snapshot.setupID == setupID,
              snapshot.serverID == serverID else {
            return
        }
        try dependencies.trustedHostStore.restoreIdentity(
            snapshot.identity,
            for: serverID
        )
        editServerTrustSnapshot = nil
    }

    private func discardEditServerTrustSnapshot(setupID: UUID) {
        guard editServerTrustSnapshot?.setupID == setupID else { return }
        editServerTrustSnapshot = nil
    }

    private func beginSetupAction() -> SetupAction? {
        guard activeSetupAction == nil, let currentSetupID else { return nil }
        let action = SetupAction(id: UUID(), setupID: currentSetupID)
        activeSetupAction = action
        isSetupActionInProgress = true
        return action
    }

    private func finishSetupAction(_ action: SetupAction) {
        guard activeSetupAction == action else { return }
        activeSetupAction = nil
        isSetupActionInProgress = false
        guard currentSetupID == action.setupID else { return }
        guard connectionSetup != nil else {
            finishSetupSession(action.setupID)
            return
        }
    }

    private func isCurrentSetupAction(_ action: SetupAction) -> Bool {
        activeSetupAction == action && currentSetupID == action.setupID
    }

    private func finishSetupSession(_ setupID: UUID?) {
        guard currentSetupID == setupID else { return }
        connectionSetup = nil
        currentSetupID = nil
        if editServerTrustSnapshot?.setupID == setupID {
            editServerTrustSnapshot = nil
        }
    }

    private func saveNewWorkspaceAndConnect(
        _ setup: ConnectionSetupState,
        serverID: SavedServer.ID,
        action: SetupAction
    ) async {
        guard isCurrentSetupAction(action) else { return }
        switch TmuxConnectionDraftValidator.validateWorkspace(
            setup.draft,
            serverID: serverID,
            existingWorkspaceID: nil
        ) {
        case .invalid(let validation):
            connectionSetup = setupWithValidation(validation, from: setup)

        case .valid(let submission):
            do {
                guard let server = library.server(id: serverID) else {
                    finishSetupSession(action.setupID)
                    if state == .library {
                        scheduleLibrarySSHPrewarm(snapshot: library)
                    }
                    return
                }

                cancelLibrarySSHPrewarm()
                try await dependencies.profileRepository.saveWorkspace(submission.workspace)
                updateLibrary(try await dependencies.profileRepository.loadSnapshot())

                let sshAuth = try await resolveSSHAuth(for: server)

                finishSetupSession(action.setupID)
                activate(
                    server: server,
                    workspace: submission.workspace,
                    sshAuth: sshAuth,
                    opening: .create
                )
            } catch {
                transitionToFailed(error)
            }
        }
    }

    /// New Session's Start for a Herdr core session: a space made on the server's core (`HerdrCoreLink.newSpace`), named
    /// as typed, else by the folder it started in, starting in the setup's `startFolder`, else the home folder, at
    /// `herdrCoreStartSize()`. The start goes now while the server's core link is listed, and the server's sign-in is
    /// read while core answers; otherwise the tap opens the link again if it failed, and the start goes once it lists,
    /// unless the setup moved on meanwhile. The action uses the link until the session's screen does, so it isn't
    /// closed between the sheet's use and the screen's. Once core lists its terminal running, the sheet closes and the
    /// session opens, as a new tmux session does, its screen measured already, so it attaches at once while the layout
    /// takes the space; and once the session is saved, its screen hears the terminal it was made with, which may still
    /// fail to start: the screen says so, and the session goes from the library as a closed space goes
    /// (`HerdrCoreScreenModel.made(with:forget:)`). Otherwise the sheet stays, with what was typed, and says why: the
    /// link failed, core refused the start, or its terminal ended as it started; or core didn't answer, or may start it
    /// yet, and the start isn't asked again.
    private func startHerdrCoreSession(_ setup: ConnectionSetupState, serverID: SavedServer.ID, action: SetupAction) -> Task<Void, Never> {
        guard let server = library.server(id: serverID) else { return Task {} }
        var asking = setup
        asking.startFailure = nil
        connectionSetup = asking
        let start = herdrCoreStartSize()
        let named = setup.draft.herdrCoreSessionName.trimmingCharacters(in: .whitespacesAndNewlines)
        let newSpace = { (link: HerdrCoreLink) in
            link.newSpace(named: named, in: setup.startFolder, grid: start?.size?.grid, display: start?.size?.display)
        }
        let link = herdrCoreLinks.use(serverID)
        let making = link.listed == nil ? nil : newSpace(link)
        let signing = Task { try await resolveSSHAuth(for: server) }
        return Task {
            defer { herdrCoreLinks.release(serverID) }
            let made: HerdrCoreNewSpace
            if let making {
                made = await making.value
            } else {
                await herdrCoreLinks.list(serverID)
                guard isCurrentSetupAction(action) else { return }
                let link = herdrCoreLinks.link(serverID)
                if case .failed(let error)? = link?.state {
                    made = .failed(Self.connectionFailureMessage(for: error, server: server))
                } else {
                    made = await link.map(newSpace)?.value ?? .failed(HerdrCoreNewSpace.disconnected)
                }
            }
            GhosttyRuntimeTrace.flowEvent(HerdrCoreLinks.flow(serverID), event: "newSession", fields: ["outcome": "\(made)"])
            guard isCurrentSetupAction(action) else { return }
            let failure: String
            switch made {
            case .made(let session, let terminal, let folder):
                finishSetupSession(action.setupID)
                let name = named.isEmpty ? HerdrCoreListing.folderName(folder, home: herdrCoreLinks.link(serverID)?.home) : named
                let workspace = SavedWorkspace(serverID: serverID, backend: .herdrCore, sessionName: name, core: session)
                guard let sshAuth = await signIn(server, for: workspace.id, by: { try await signing.value }) else { return }
                await open(server: server, workspace: workspace, sshAuth: sshAuth, startViewport: start?.viewport)
                // Once the session is saved, so that it is forgotten after, not saved again.
                herdrCoreModel(of: workspace.id)?.made(with: terminal) { [weak self] in
                    self?.forgetClosedSpace(workspace.id)
                }
                return
            case .unanswered:
                failure = "Herdr core didn't answer. If the session started, it’s listed with the others."
            case .failed(let reason):
                failure = reason
            }
            guard var current = connectionSetup else { return }
            current.startFailure = failure
            connectionSetup = current
        }
    }

    private func saveWorkspace(
        _ setup: ConnectionSetupState,
        serverID: SavedServer.ID,
        workspaceID: SavedWorkspace.ID,
        action: SetupAction
    ) async {
        guard isCurrentSetupAction(action) else { return }
        switch TmuxConnectionDraftValidator.validateWorkspace(
            setup.draft,
            serverID: serverID,
            existingWorkspaceID: workspaceID
        ) {
        case .invalid(let validation):
            connectionSetup = setupWithValidation(validation, from: setup)

        case .valid(let submission):
            do {
                cancelLibrarySSHPrewarm()
                var workspace = submission.workspace
                if let existing = library.workspace(id: workspaceID) {
                    workspace.lastOpenedAt = existing.lastOpenedAt
                }

                try await dependencies.profileRepository.saveWorkspace(workspace)
                updateLibrary(try await dependencies.profileRepository.loadSnapshot())
                closePreparedTransport(for: workspace.id)
                RemuxActiveSessionCollection.refreshWorkspace(
                    workspace,
                    in: &activeSessions
                )
                finishSetupSession(action.setupID)
                scheduleLibrarySSHPrewarm(snapshot: library)
            } catch {
                transitionToFailed(error)
            }
        }
    }

    private func setupWithValidation(
        _ validation: TmuxConnectionDraftValidation,
        from setup: ConnectionSetupState
    ) -> ConnectionSetupState {
        var updated = setup
        updated.validation = validation
        updated.submissionIssue = nil
        return updated
    }

    private func setupWithSubmissionIssue(
        _ issue: ConnectionSetupState.SubmissionIssue,
        from setup: ConnectionSetupState
    ) -> ConnectionSetupState {
        var updated = setup
        updated.submissionIssue = issue
        return updated
    }

    func connect(to workspaceID: SavedWorkspace.ID) async {
        guard
            let workspace = library.workspace(id: workspaceID),
            let server = library.server(id: workspace.serverID)
        else {
            GhosttyRuntimeTrace.flowEnd(
                sessionOpenFlowID(workspaceID),
                event: "model.connect.missingProfile",
                fields: ["workspaceID": workspaceID.uuidString]
            )
            return
        }

        await connect(server: server, workspace: workspace)
    }

    /// Opens a session that discovery found on a server, through its saved session if there is one.
    func connectToDiscoveredSession(
        _ locator: SessionLocator,
        on serverID: SavedServer.ID
    ) async {
        guard locator.core != nil || !locator.name.isEmpty,
              let server = library.server(id: serverID) else {
            return
        }
        let workspace = library.workspaces(for: serverID).first {
            $0.locator == locator
        } ?? SavedWorkspace(serverID: serverID, backend: locator.backend, sessionName: locator.name, core: locator.core)
        await connect(server: server, workspace: workspace)
    }

    /// Leaving the page abandons navigation, while the shared discovery still updates the list.
    func cancelPendingSessionRetry() {
        if pendingSessionRetry != nil { pendingSessionRetry = nil }
    }

    private func showRetryFailure(_ message: String, for retry: SessionRetry) {
        pendingSessionRetry?.message = message
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard self?.pendingSessionRetry?.id == retry.id else { return }
            self?.pendingSessionRetry = nil
        }
    }

    private func connect(
        server: SavedServer,
        workspace: SavedWorkspace
    ) async {
        cancelPendingSessionRetry()
        let workspaceID = workspace.id
        let notices = discoveryNotices(for: server.id)
        if isOffline || notices.isServerUnchecked {
            if let open = openSession(RemoteSessionIdentity(serverID: server.id, locator: workspace.locator)) {
                showActiveSession(open.id)
                return
            }
            guard !isOffline else {
                Haptic.warning()
                AccessibilityNotification.Announcement("You’re offline").post()
                return
            }
            if notices.failure?.requiresEdit == true {
                let savedID = library.workspace(id: workspaceID)?.id
                await beginEditServer(serverID: server.id, reconnectWorkspaceID: savedID)
                return
            }
            // A tap during a known outage joins the check already on screen. Don't activate or
            // record a stale row unless its backend lists it again.
            if notices.failure == .unreachable {
                let route = state
                let retry = SessionRetry(session: RemoteSessionIdentity(serverID: server.id, locator: workspace.locator))
                pendingSessionRetry = retry
                await refreshSessionsAndWait(for: server.id)
                guard pendingSessionRetry == retry else { return }
                guard !Task.isCancelled, !isOffline, state == route, connectionSetup == nil,
                      library.server(id: server.id) == server else {
                    cancelPendingSessionRetry()
                    return
                }
                let latest = sessionDiscovery(for: server.id)
                if let failure = latest.notices.failure, !failure.requiresEdit {
                    let message = failure == .unreachable
                        ? "Couldn’t reach \(server.displayName)" : "Couldn’t connect to \(server.displayName)"
                    showRetryFailure(message, for: retry)
                    return
                }
                pendingSessionRetry = nil
                guard latest[workspace.backend].phase == .loaded,
                      let listed = latest.session(workspace.locator), listed.unavailableReason == nil else { return }
            }
        }
        let flow = sessionOpenFlowID(workspaceID)
        GhosttyRuntimeTrace.flowEvent(
            flow,
            event: "model.connect.begin",
            fields: ["workspaceID": workspaceID.uuidString]
        )
        switch workspace.backend {
        case .tmux:
            cancelSessionRefreshForInteractiveConnection(serverID: server.id)
        case .herdr, .herdrCore:
            // The bridge shares the server's pooled SSH connection with a running discovery, so the
            // discovery keeps running.
            break
        }

        guard let sshAuth = await signIn(server, for: workspaceID, by: { try await self.resolveSSHAuth(for: server) }) else { return }
        var openedWorkspace = workspace
        // A Herdr core space's name can change, and its rows show it as last listed.
        if let listed = sessionDiscovery(for: server.id).session(workspace.locator) {
            openedWorkspace.sessionName = listed.name
        }
        await open(server: server, workspace: openedWorkspace, sshAuth: sshAuth)
    }

    /// The sign-in a session opens with, as `resolving` reads it; nil once a failure has been taken care of: without
    /// its saved key the server needs another one, which Edit Server takes, and anything else fails as an open does.
    private func signIn(
        _ server: SavedServer,
        for workspaceID: SavedWorkspace.ID,
        by resolving: () async throws -> ResolvedSSHAuth
    ) async -> ResolvedSSHAuth? {
        do {
            return try await resolving()
        } catch SSHAuthResolverError.missingCredential {
            let savedWorkspaceID = library.workspace(id: workspaceID) == nil ? nil : workspaceID
            await beginEditServer(serverID: server.id, reconnectWorkspaceID: savedWorkspaceID)
            return nil
        } catch {
            GhosttyRuntimeTrace.flowEnd(
                sessionOpenFlowID(workspaceID),
                event: "model.connect.authResolutionFailed",
                fields: [
                    "workspaceID": workspaceID.uuidString,
                    "server": server.displayName,
                    "error": String(describing: error),
                ]
            )
            transitionToFailed(error)
            return nil
        }
    }

    /// Activates the session, then saves it as opened now. Activated before the bookkeeping so the screen builds while
    /// lastOpenedAt is saved and the library reloads. The awaits stay sequential in this call so a later delete or edit
    /// cannot interleave with a dangling save and resurrect a removed profile. `startViewport` is the terminal area a
    /// Herdr core session New Session made was started for (`herdrCoreStartSize()`).
    private func open(
        server: SavedServer,
        workspace: SavedWorkspace,
        sshAuth: ResolvedSSHAuth,
        startViewport: (size: CGSize, scale: CGFloat)? = nil
    ) async {
        let flow = sessionOpenFlowID(workspace.id)
        var openedWorkspace = workspace
        openedWorkspace.lastOpenedAt = Date()
        activate(server: server, workspace: openedWorkspace, sshAuth: sshAuth, startViewport: startViewport)

        do {
            try await dependencies.profileRepository.saveProfile(server: server, workspace: openedWorkspace)
            GhosttyRuntimeTrace.flowEvent(
                flow,
                event: "model.connect.profileSaved",
                fields: [
                    "server": server.displayName,
                    "session": openedWorkspace.sessionName,
                ]
            )
            updateLibrary(try await dependencies.profileRepository.loadSnapshot())
            GhosttyRuntimeTrace.flowEvent(flow, event: "model.connect.libraryReloaded")
        } catch {
            // The session is already active; failing to persist
            // bookkeeping must not tear it down.
            GhosttyRuntimeTrace.flowEvent(
                flow,
                event: "model.connect.profileSaveFailed",
                fields: ["error": String(describing: error)]
            )
        }
    }

    func sessionDiscovery(
        for serverID: SavedServer.ID?
    ) -> ServerSessionDiscovery {
        guard let serverID else { return .idle }
        return sessionDiscoveries[serverID] ?? .idle
    }

    func discoveryNotices(for serverID: SavedServer.ID) -> ServerDiscoveryNotices {
        guard library.server(id: serverID) != nil else { return .none }
        return sessionDiscovery(for: serverID).notices
    }

    func refreshSessions() {
        for server in library.servers {
            refreshSessions(for: server.id)
        }
    }

    /// Coalesces launch and explicit refresh requests for one server. A
    /// completed result must still match the server profile it started with;
    /// editing or deleting that server makes the result stale.
    func refreshSessions(for serverID: SavedServer.ID) {
        guard !isOffline, sessionRefreshes[serverID] == nil,
              let server = library.server(id: serverID) else {
            return
        }

        let refreshID = UUID()
        sessionDiscoveries[serverID] = sessionDiscovery(for: serverID)
            .mappingRefreshed { $0.startingRefresh() }
        let task = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.performSessionRefresh(
                for: server,
                refreshID: refreshID
            )
        }
        sessionRefreshes[serverID] = SessionRefresh(id: refreshID, task: task)
    }

    /// A pull starts independent checks. Home needn't wait for the slowest computer's SSH timeout.
    func refreshHome() {
        for server in library.servers {
            let notices = discoveryNotices(for: server.id)
            guard notices.hostKey == nil, notices.failure?.requiresEdit != true else { continue }
            refreshSessions(for: server.id)
        }
    }

    func refreshSessionsAndWait(for serverID: SavedServer.ID) async {
        refreshSessions(for: serverID)
        guard let refresh = sessionRefreshes[serverID] else { return }
        await refresh.task.value
    }

    func trustSessionDiscoveryHostKey(_ challenge: SSHHostKeyTrustChallenge) {
        guard library.server(id: challenge.serverID) != nil,
              sessionDiscovery(for: challenge.serverID).hostKeyChallenge == challenge else {
            return
        }

        do {
            try dependencies.trustedHostStore.trustHostKey(challenge)
            // A check still running began before the key was trusted. Its
            // answers are stale, and it would keep a new check from starting.
            sessionRefreshes.removeValue(forKey: challenge.serverID)?.task.cancel()
            refreshSessions(for: challenge.serverID)
        } catch {
            sessionDiscoveries[challenge.serverID] = sessionDiscovery(
                for: challenge.serverID
            ).mappingRefreshed { $0.failingRefresh() }
        }
    }

    func showActiveSession(_ id: SavedWorkspace.ID) {
        GhosttyRuntimeTrace.flowEvent(
            sessionShowFlowID(id),
            event: "model.showActiveSession.begin",
            fields: ["workspaceID": id.uuidString]
        )
        guard RemuxActiveSessionCollection.containsWorkspace(id, in: activeSessions) else {
            GhosttyRuntimeTrace.flowEnd(
                sessionShowFlowID(id),
                event: "model.showActiveSession.missing",
                fields: ["workspaceID": id.uuidString]
            )
            state = .library
            return
        }

        if !isOffline, RemuxActiveSessionCollection.session(id, in: activeSessions)?.runtimeState.disconnectedReason != nil {
            reconnectActiveSession(id, source: .activeSessionTap)
            GhosttyRuntimeTrace.flowEnd(
                sessionShowFlowID(id),
                event: "model.showActiveSession.reconnect",
                fields: ["workspaceID": id.uuidString]
            )
            return
        }

        state = .terminal(id)
        GhosttyRuntimeTrace.flowEnd(
            sessionShowFlowID(id),
            event: "model.showActiveSession.end",
            fields: ["workspaceID": id.uuidString]
        )
    }

    func reconnectActiveSession(
        _ id: SavedWorkspace.ID,
        source: TerminalReconnectSource
    ) {
        guard let currentSession = RemuxActiveSessionCollection.session(id, in: activeSessions) else {
            state = .library
            return
        }

        GhosttyRuntimeTrace.flowBegin(
            sessionReconnectFlowID(id),
            event: "model.reconnect.begin",
            fields: [
                "source": source.traceLabel,
                "workspaceID": id.uuidString,
            ]
        )
        cancelLibrarySSHPrewarm()
        closePreparedTransport(for: id)
        closePreparedTransports(
            forServerID: currentSession.target.server.id,
            excludingWorkspaceID: id
        )
        // A Herdr model opens the new connection itself, and its panes keep the last frame meanwhile.
        // One made before its server was edited is replaced, as a tmux one is, to take the new profile. A Herdr core
        // model attaches again on its server's shared link, keeping its last picture meanwhile.
        let reconnectedInPlace = switch terminalRuntimes[TerminalRuntimeAttemptKey(session: currentSession)] {
        case .herdr(let model)?:
            Self.opensTheSameHerdrBridge(model.target, currentSession.target) && model.reconnect()
        case .herdrCore(let model)?:
            model.reconnect()
        case .tmux?, nil:
            false
        }
        if reconnectedInPlace {
            var session = currentSession
            session.reconnectRuntime(source: source)
            RemuxActiveSessionCollection.replaceRuntime(with: session, in: &activeSessions)
            state = .terminal(id)
            GhosttyRuntimeTrace.flowEvent(
                sessionReconnectFlowID(id),
                event: "model.reconnect.restarted",
                fields: [
                    "instanceID": session.instanceID.uuidString,
                    "source": source.traceLabel,
                    "workspaceID": id.uuidString,
                ]
            )
            return
        }
        guard let session = RemuxActiveSessionCollection.runtimeReplacementSession(
            workspaceID: id,
            source: source,
            in: activeSessions
        ) else {
            state = .library
            return
        }
        prepareTmuxTransport(for: session.target, reason: .reconnect)
        replaceTerminalRuntime(for: session)
        RemuxActiveSessionCollection.replaceRuntime(with: session, in: &activeSessions)
        state = .terminal(id)
        applyCurrentAppLifecyclePhase(to: session)
        GhosttyRuntimeTrace.flowEvent(
            sessionReconnectFlowID(id),
            event: "model.reconnect.recreated",
            fields: [
                "instanceID": session.instanceID.uuidString,
                "source": source.traceLabel,
                "workspaceID": id.uuidString,
            ]
        )
    }

    /// A tapped notification banner opens its session, at its pane when it names one, as Herdr's client
    /// goes to a notification's pane on its machine; a core agent's opens its terminal, as the desktop's alert
    /// focuses it (app `window.rs` `alert`, `agent.focus`). The banner goes either way.
    func openHerdrNotification(_ banner: HerdrNotificationPolicy.Banner) {
        herdrNotifications.dismiss(banner.id)
        switch banner.origin.source {
        case .session(let workspaceID):
            openHerdrSession(workspaceID, atPane: banner.notification.paneID, bootID: banner.origin.bootID)
        case .computer(let serverID):
            if let terminal = banner.notification.paneID { openHerdrCoreAgent(terminal, on: serverID) }
        }
    }

    /// Opens an agent from a list: a Herdr TUI session's at its pane, a core agent at its terminal.
    func openHerdrAgent(_ session: SessionAgentsProjection.Session, _ agent: HerdrAgentPresentation.Agent) {
        switch session.id {
        case .session(let workspaceID):
            openHerdrSession(workspaceID, atPane: agent.paneID, bootID: session.bootID)
        case .computer(let serverID):
            openHerdrCoreAgent(agent.paneID, on: serverID)
        }
    }

    /// Shows a core agent's terminal in its space, as the desktop goes to an agent (app `window.rs` `focus_agent`):
    /// an open session of the space goes there, and a space not open opens there. The phone attaches to the terminal;
    /// nothing moves on the computer.
    func openHerdrCoreAgent(_ terminal: String, on serverID: SavedServer.ID) {
        guard let space = herdrCoreAgents.computers[serverID]?.agents[terminal]?.space else { return }
        if let session = activeSessions.first(where: { $0.target.server.id == serverID && $0.target.workspace.core == space }) {
            herdrCoreModel(of: session.id)?.show(terminal, by: .agent)
            reveal(session.id)
            showActiveSession(session.id)
            return
        }
        // The space opens at the terminal it showed last.
        herdrCoreShownTerminals[space] = terminal
        Task { await connectToDiscoveredSession(SessionLocator(core: space), on: serverID) }
    }

    /// Pins a core agent to the top of the agents' lists for every client of its computer, or unpins it, as the
    /// desktop's `terminal.pin`. The lists show it once core sends the label back.
    func pinHerdrCoreAgent(_ terminal: String, on serverID: SavedServer.ID, _ pinned: Bool) {
        guard let link = herdrCoreLinks.link(serverID) else { return }
        Task {
            let taken = await link.pin(terminal, pinned)
            GhosttyRuntimeTrace.flowEvent(HerdrCoreLinks.flow(serverID), event: "pin", fields: [
                "terminal": terminal, "pinned": "\(pinned)", "taken": "\(taken)",
            ])
        }
    }

    /// Takes a person to an agent of an open Herdr session: the session, at `paneID` when given, in front of what it
    /// showed over its terminal.
    func openHerdrSession(_ workspaceID: SavedWorkspace.ID, atPane paneID: String?, bootID: String?) {
        guard RemuxActiveSessionCollection.containsWorkspace(workspaceID, in: activeSessions) else { return }
        reveal(workspaceID)
        openHerdrSession(workspaceID, to: paneID.map { .place(.pane($0)) }, bootID: bootID)
    }

    /// A person is taken to an agent in the open session `id`: its screen closes what it shows over its terminal.
    private func reveal(_ id: SavedWorkspace.ID) {
        terminalReveal = TerminalReveal(session: id, count: (terminalReveal?.count ?? 0) &+ 1)
    }

    /// Shows an open Herdr session, taken to `destination` when given: the session goes there once it is on
    /// screen, if what it names is still there on the server boot `bootID` names. The session on screen goes
    /// there at once.
    private func openHerdrSession(_ workspaceID: SavedWorkspace.ID, to destination: HerdrDestination?, bootID: String?) {
        guard RemuxActiveSessionCollection.containsWorkspace(workspaceID, in: activeSessions) else { return }
        if let destination {
            herdrModel(of: workspaceID)?.ask(.go(destination), bootID: bootID)
        }
        showActiveSession(workspaceID)
    }

    /// The workspaces and tabs of an open Herdr session, for the Sessions sheet.
    func herdrPlaces(of workspaceID: SavedWorkspace.ID) -> HerdrSessionPlaces? {
        herdrModel(of: workspaceID)?.places
    }

    /// A Herdr workspace picked in the Sessions sheet, as Herdr's client opens a machine at a workspace.
    /// `bootID` is the server boot the sheet listed it from.
    func openHerdrWorkspace(_ herdrWorkspaceID: String, bootID: String, in workspaceID: SavedWorkspace.ID) {
        openHerdrSession(workspaceID, to: .place(.workspace(herdrWorkspaceID)), bootID: bootID)
    }

    /// New Workspace under a session in the Sessions sheet, beside the workspace this phone has there. A
    /// session not on screen is shown, and the workspace made as part of its show.
    func createHerdrWorkspace(in workspaceID: SavedWorkspace.ID) {
        guard let outline = herdrModel(of: workspaceID)?.places.outline else { return }
        openHerdrSession(
            workspaceID,
            to: .creation(.workspace(source: outline.focusedWorkspaceID)),
            bootID: outline.bootID
        )
    }

    /// What closing a workspace from its row in the Sessions sheet asks: always, as Herdr's client asks. Only
    /// the session on screen offers it, since Herdr refuses commands from a hidden session.
    func herdrWorkspaceCloseConfirmation(
        _ herdrWorkspaceID: String,
        in workspaceID: SavedWorkspace.ID
    ) -> HerdrCloseConfirmation? {
        herdrModelOnScreen(workspaceID)?.places.outline?.closeConfirmation(ofWorkspace: herdrWorkspaceID)
    }

    /// The close the user agreed to, checked as any close is when it goes.
    func closeHerdrWorkspace(confirmed confirmation: HerdrCloseConfirmation, in workspaceID: SavedWorkspace.ID) {
        herdrModelOnScreen(workspaceID)?.ask(confirmation.request, bootID: confirmation.bootID)
    }

    /// What renaming a workspace from its row starts with; only the session on screen offers it.
    func herdrWorkspaceRenameField(_ herdrWorkspaceID: String, in workspaceID: SavedWorkspace.ID) -> TerminalRenameField? {
        herdrModelOnScreen(workspaceID)?.renameField(for: .workspace(herdrWorkspaceID))
    }

    /// A workspace renamed from its row, which the Sessions sheet listed from server boot `bootID`.
    func renameHerdrWorkspace(
        _ herdrWorkspaceID: String,
        to name: String,
        bootID: String,
        in workspaceID: SavedWorkspace.ID
    ) {
        herdrModelOnScreen(workspaceID)?.ask(.rename(.workspace(herdrWorkspaceID), name: name), bootID: bootID)
    }

    private func herdrModelOnScreen(_ workspaceID: SavedWorkspace.ID) -> HerdrScreenModel? {
        guard state == .terminal(workspaceID) else { return nil }
        return herdrModel(of: workspaceID)
    }

    /// The current session's existing notice publisher, observed by the sheet that issues its commands.
    func herdrScreen(of workspaceID: SavedWorkspace.ID) -> HerdrTerminalScreenAdapter? {
        herdrModelOnScreen(workspaceID)?.terminalScreenAdapter
    }

    /// What renaming an open Herdr core session's space from its row starts with, in any list; nil while it can't be
    /// renamed. What comes of it shows on the session's screen.
    func herdrCoreSpaceRenameField(in workspaceID: SavedWorkspace.ID) -> TerminalRenameField? {
        herdrCoreModel(of: workspaceID)?.spaceRenameField
    }

    func renameHerdrCoreSpace(to name: String, in workspaceID: SavedWorkspace.ID) {
        herdrCoreModel(of: workspaceID)?.renameSpace(to: name)
    }

    /// The current Herdr core session's notice publisher, observed by the sheet that issues its commands.
    func herdrCoreScreen(of workspaceID: SavedWorkspace.ID) -> HerdrCoreTerminalScreenAdapter? {
        herdrCoreModelOnScreen(workspaceID)?.terminalScreenAdapter
    }

    private func herdrCoreModelOnScreen(_ workspaceID: SavedWorkspace.ID) -> HerdrCoreScreenModel? {
        guard state == .terminal(workspaceID) else { return nil }
        return herdrCoreModel(of: workspaceID)
    }

    private func herdrCoreModel(of workspaceID: SavedWorkspace.ID) -> HerdrCoreScreenModel? {
        guard let session = RemuxActiveSessionCollection.session(workspaceID, in: activeSessions),
              case .herdrCore(let model)? = terminalRuntimes[TerminalRuntimeAttemptKey(session: session)]
        else { return nil }
        return model
    }

    /// The dot of an open or saved Herdr core session's space, while a core session of its computer is open
    /// (`HerdrCoreAgentStore.computer(_:openIn:)`).
    func herdrCoreAgentDot(ofSession workspaceID: SavedWorkspace.ID) -> HerdrCoreAgentStore.Dot? {
        let workspace = RemuxActiveSessionCollection.session(workspaceID, in: activeSessions)?.target.workspace
            ?? library.workspace(id: workspaceID)
        guard let workspace else { return nil }
        return herdrCoreAgents.computer(workspace.serverID, openIn: activeSessions)?.dot(of: workspace.core)
    }

    /// The same for a session a server lists.
    func herdrCoreAgentDot(of session: RemoteSessionIdentity) -> HerdrCoreAgentStore.Dot? {
        herdrCoreAgents.computer(session.serverID, openIn: activeSessions)?.dot(of: session.locator.core)
    }

    /// Where the agents of the session on screen come from, whose banners don't name it.
    func herdrAgentSources(shownSession workspaceID: SavedWorkspace.ID?) -> Set<HerdrAgentSource> {
        guard let workspaceID else { return [] }
        let server = RemuxActiveSessionCollection.session(workspaceID, in: activeSessions)?.target.server.id
        return Set([.session(workspaceID)] + (server.map { [.computer($0)] } ?? []))
    }

    /// An open Herdr session's agents.
    func herdrAgents(of workspaceID: SavedWorkspace.ID) -> HerdrAgentPresentation? {
        herdrModel(of: workspaceID)?.agents
    }

    /// What the terminal's Home button says of the open Herdr sessions' agents and the core agents Home shows: blocked
    /// while one that isn't on screen needs the user, else done while one has finished, else nothing. A session that
    /// isn't connected counts by its agents' last known states, as the agents' list shows them.
    var waitingAgentStatus: TerminalAgentStatus? {
        let herdr = activeSessions.lazy
            .compactMap { session -> TerminalAgentStatus? in
                guard let model = self.herdrModel(of: session.id) else { return nil }
                let tabOnScreen = model.notificationState.flatMap { $0.isShown ? $0.focusedTabID : nil }
                return model.agents.waitingStatus(tabOnScreen: tabOnScreen)
            }
            .max()
        return [herdr, herdrCoreAgents.waitingStatus(openIn: activeSessions)].compactMap { $0 }.max()
    }

    private func herdrModel(of workspaceID: SavedWorkspace.ID) -> HerdrScreenModel? {
        guard let session = RemuxActiveSessionCollection.session(workspaceID, in: activeSessions),
              case .herdr(let model)? = terminalRuntimes[TerminalRuntimeAttemptKey(session: session)]
        else { return nil }
        return model
    }

    private func herdrNotificationState(of source: HerdrAgentSource) -> HerdrNotificationSessionState? {
        switch source {
        case .session(let workspaceID):
            return herdrModel(of: workspaceID)?.notificationState
        case .computer(let serverID):
            // A banner waiting its turn shows by the rule it came by (`herdrCoreAlerted`).
            guard let computer = herdrCoreAgents.computer(serverID, openIn: activeSessions) else { return nil }
            let looking = herdrCoreAgents.looking(on: serverID)
            return HerdrNotificationSessionState(
                isShown: !looking.isEmpty,
                agentStatuses: Dictionary(
                    computer.agents.agents.map { ($0.address, $0.state.status) },
                    uniquingKeysWith: { first, _ in first }
                ),
                lookedAt: looking
            )
        }
    }

    /// Only the session's current model speaks for it; a replaced one's late events are dropped.
    private func handleHerdrNotification(
        _ event: HerdrScreenModel.NotificationEvent,
        from key: TerminalRuntimeAttemptKey
    ) {
        guard terminalRuntimes[key] != nil,
              let session = RemuxActiveSessionCollection.session(key.workspaceID, in: activeSessions)
        else { return }
        switch event {
        case .received(let notification, let bootID, let place):
            herdrNotifications.receive(notification, from: HerdrNotificationPolicy.Origin(
                source: .session(key.workspaceID),
                sessionName: session.target.workspace.sessionName,
                serverName: session.target.server.displayName,
                bootID: bootID,
                place: place
            ))
        case .serverRestarted:
            herdrNotifications.retire(.session(key.workspaceID))
        case .bell:
            herdrNotifications.ringBell()
        }
    }

    /// Whether two targets reach the same Herdr session the same way. Terminal settings don't count:
    /// a running model takes them live.
    private static func opensTheSameHerdrBridge(_ lhs: SessionTarget, _ rhs: SessionTarget) -> Bool {
        HerdrSessionAddress(lhs) == HerdrSessionAddress(rhs)
            && lhs.workspace.backend == rhs.workspace.backend
            && lhs.sshAuth.authFingerprint == rhs.sshAuth.authFingerprint
    }

    /// A Herdr model's target is fixed when it's made, so the model asks here before each reconnect it
    /// starts by itself. Only the session's current model may reconnect, and only while the saved target
    /// reaches the same Herdr session the same way. When the saved target differs, the root replaces the
    /// model with one for the saved target, which takes over its recovery, and says false.
    private func herdrRuntimeMayReconnectByItself(
        _ model: HerdrScreenModel,
        _ key: TerminalRuntimeAttemptKey
    ) -> Bool {
        guard case .herdr(let current)? = terminalRuntimes[key], current === model,
              var session = RemuxActiveSessionCollection.session(key.workspaceID, in: activeSessions)
        else { return false }
        guard !Self.opensTheSameHerdrBridge(model.target, session.target) else { return true }
        session.replaceRuntime(source: .transportLoss)
        replaceTerminalRuntime(for: session, continuingHerdrRecovery: true)
        RemuxActiveSessionCollection.replaceRuntime(with: session, in: &activeSessions)
        applyCurrentAppLifecyclePhase(to: session)
        return false
    }

    func trustHostKeyAndReconnect(_ id: SavedWorkspace.ID) {
        guard let session = RemuxActiveSessionCollection.session(id, in: activeSessions),
              let challenge = session.runtimeState.disconnectedReason?.hostKeyChallenge else {
            return
        }

        do {
            try dependencies.trustedHostStore.trustHostKey(challenge)
            reconnectActiveSession(id, source: .manualButton)
        } catch {
            transitionToFailed(error)
        }
    }

    @discardableResult
    func handleTerminalRuntimeStateUpdate(
        _ update: TerminalRuntimeStateUpdate
    ) -> ActiveSessionRuntimeTransitionOutcome {
        let outcome = RemuxActiveSessionCollection.applyRuntimeStateUpdate(
            update,
            to: &activeSessions,
            requestedReconnectSource: automaticReconnectSource(for: update)
        )
        traceTerminalRuntimeStateUpdate(update, outcome: outcome)
        switch outcome {
        case .applied(.connected),
             .automaticReconnectStarted(_, .connected),
             .automaticReconnectSkipped(_, .connected):
            if let session = RemuxActiveSessionCollection.session(
                update.workspaceID,
                in: activeSessions
            ) {
                // Only a tmux session has a viewport to claim.
                if case .tmux(let model)? = terminalRuntimes[TerminalRuntimeAttemptKey(session: session)] {
                    claimActiveTmuxViewportIfSelectedAndActive(model, for: session)
                }
                let serverID = session.target.server.id
                let backend = session.target.workspace.backend
                var discovery = sessionDiscovery(for: serverID)
                let previousPhase = discovery[backend].phase
                // Herdr core's list follows its link, and names don't identify its sessions.
                if backend != .herdrCore {
                    discovery[backend] = discovery[backend]
                        .confirmingExistingSession(named: session.target.workspace.sessionName)
                }
                sessionDiscoveries[serverID] = discovery
                if previousPhase == .failed || discovery.hasIdleBackend {
                    refreshSessions(for: serverID)
                }
            }
        case .applied(.disconnected(let reason)) where reason.kind == .sessionEnded:
            // The server's list no longer has it.
            if let session = RemuxActiveSessionCollection.session(update.workspaceID, in: activeSessions) {
                refreshSessions(for: session.target.server.id)
            }
        case .missingSession, .staleInstance, .applied,
             .automaticReconnectStarted, .automaticReconnectSkipped:
            break
        }
        if case .automaticReconnectStarted(let source, _) = outcome {
            reconnectActiveSession(update.workspaceID, source: source)
        }
        return outcome
    }

    func handleAppLifecyclePhase(_ phase: GhosttyAppLifecyclePhase) {
        currentAppLifecyclePhase = phase
        if phase == .background {
            hasBeenInBackground = true
            cancelAllSessionRefreshes()
            herdrCoreAgents.appWentToBackground()
            herdrCoreLinks.setActive(false)
        }
        // A connection can die silently while the app is suspended (the network changed, a router dropped it), and
        // a tmux session would otherwise find out only when TCP gives up, minutes later. Offline, the check waits
        // for the network to come back (the path observer runs it then).
        if phase == .active, hasBeenInBackground, networkPathObserver.isUsable {
            hasBeenInBackground = false
            let dependencies = dependencies
            Task { await dependencies.checkSSHConnections(reason: "foreground") }
        }
        // Resume unfinished checks and give unreachable computers another chance on return.
        if phase == .active {
            herdrCoreLinks.setActive(true)
            retryUnavailableServers()
        }
        let runtimes = Array(terminalRuntimes.values)
        for runtime in runtimes {
            runtime.handleAppLifecyclePhase(phase)
        }

        guard phase == .active,
              connectionSetup == nil,
              case .terminal(let selectedID) = state,
              let session = RemuxActiveSessionCollection.session(
                  selectedID,
                  in: activeSessions
              ),
              case .tmux(let model)? = terminalRuntimes[TerminalRuntimeAttemptKey(session: session)]
        else { return }
        model.terminalScreenAdapter.reclaimActiveTmuxViewport()
    }

    private func claimActiveTmuxViewportIfSelectedAndActive(
        _ model: TmuxScreenModel,
        for session: ActiveTerminalSession
    ) {
        guard currentAppLifecyclePhase == .active,
              connectionSetup == nil,
              state == .terminal(session.id)
        else { return }
        model.terminalScreenAdapter.claimActiveTmuxViewportIfNeeded()
    }

    func disconnectActiveSession(_ id: SavedWorkspace.ID) {
        // Fallback selection follows the order users see in the switcher
        // and library, not internal activation order.
        let displayedIndex = RemuxActiveSessionCollection.sortedForDisplay(activeSessions)
            .firstIndex { $0.id == id }
        closePreparedTransport(for: id)
        stopTerminalRuntimes(workspaceID: id)
        RemuxActiveSessionCollection.removeWorkspace(id, from: &activeSessions)

        guard case .terminal(let selectedID) = state, selectedID == id else {
            return
        }

        let remaining = RemuxActiveSessionCollection.sortedForDisplay(activeSessions)
        if let displayedIndex, !remaining.isEmpty {
            state = .terminal(remaining[min(displayedIndex, remaining.count - 1)].id)
            return
        }

        state = .library
        scheduleLibrarySSHPrewarm(snapshot: library)
    }

    /// A Herdr core session the person closed, once its core took the close: it goes as Disconnect takes it. A space
    /// leaves the library too, as core holds the layout without it: a program in it still ending, which a Herdr window
    /// houses again under the same space meanwhile, is then listed as any session, not as the one closed. A terminal
    /// in no space keeps its entry: its close lands as its kill is asked, and a kill core refuses leaves it running.
    func leaveClosedSession(_ id: SavedWorkspace.ID) {
        disconnectActiveSession(id)
        forgetClosedSpace(id)
    }

    /// The saved entry of a Herdr core session whose space is gone from core's layout.
    private func forgetClosedSpace(_ id: SavedWorkspace.ID) {
        guard let workspace = library.workspace(id: id), case .space? = workspace.core?.place else { return }
        Task {
            do {
                try await dependencies.profileRepository.deleteWorkspace(id: id)
                updateLibrary(try await dependencies.profileRepository.loadSnapshot())
            } catch {
                // Kept, the entry shows while its computer lists the space, as before the close.
                GhosttyRuntimeTrace.flowEvent(
                    HerdrCoreLinks.flow(workspace.serverID),
                    event: "closedSpaceForgetFailed",
                    fields: ["error": String(describing: error)]
                )
            }
        }
    }

    func deleteServer(_ id: SavedServer.ID) async {
        do {
            let deletedServer = library.server(id: id)
            invalidateSessionRefresh(for: id)
            herdrCoreLinks.remove(id)
            herdrCoreAgents.drop(id)
            herdrNotifications.retire(.computer(id))
            try await dependencies.profileRepository.deleteServer(id: id)
            try dependencies.trustedHostStore.deleteIdentity(for: id)
            var snapshot = try await dependencies.profileRepository.loadSnapshot()
            if let identityID = deletedServer?.identityID,
               !snapshot.servers.contains(where: { $0.identityID == identityID }) {
                if let identity = library.identity(id: identityID) ?? snapshot.identity(id: identityID) {
                    try await dependencies.credentialStore.deleteCredential(
                        identityID: identity.id
                    )
                }
                try await dependencies.profileRepository.deleteIdentity(id: identityID)
                snapshot = try await dependencies.profileRepository.loadSnapshot()
            }
            closePreparedTransports(forServerID: id)
            dependencies.closeIdleSSHConnections(forServerID: id)
            stopTerminalRuntimes(serverID: id)
            RemuxActiveSessionCollection.removeServer(id, from: &activeSessions)
            updateLibrary(snapshot)
            state = .library
            scheduleLibrarySSHPrewarm(snapshot: library)
        } catch {
            transitionToFailed(error)
        }
    }

    // MARK: - A session's row: Disconnect, Remove, Delete

    /// What `row`'s session offers (`SessionRowActions`), from what this phone knows of it now: whether it is open
    /// here and how its connection is, and what its computer last listed.
    func sessionRowActions(_ row: SessionRow) -> SessionRowActions {
        let locator = row.session.locator
        let open = openSession(row.session)
        let discovery = sessionDiscovery(for: row.session.serverID)
        let canReachComputer = if let open {
            open.runtimeState.disconnectedReason == nil
        } else {
            discovery[locator.backend].phase != .failed && !discovery.notices.isServerUnchecked
        }
        return SessionRowActions(
            SessionRowActions.Session(
                backend: locator.backend,
                name: locator.name,
                isOpen: open != nil,
                isSaved: row.saved != nil || open != nil,
                isListed: discovery.session(locator) != nil,
                canReachComputer: !isOffline && canReachComputer,
                renamesSpace: open.map {
                    $0.runtimeState == .connected && herdrCoreSpaceRenameField(in: $0.id) != nil
                } ?? false
            ),
            in: row
        )
    }

    /// The session open on this phone that `session` is.
    func openSession(_ session: RemoteSessionIdentity) -> ActiveTerminalSession? {
        activeSessions.first { $0.target.server.id == session.serverID && $0.target.locator == session.locator }
    }

    /// Remove: the phone forgets the session, and nothing changes on its computer. One open here is let go first, as
    /// Disconnect lets it go, so the screen moves only if it showed this one.
    /// The record goes before the phone lets go, so Home's prewarm, which letting go of the last session starts, finds
    /// no record to attach to again.
    func removeSession(_ id: SavedWorkspace.ID) async {
        let name = library.workspace(id: id).map {
            shownName(of: RemoteSessionIdentity(serverID: $0.serverID, locator: $0.locator))
        }
        do {
            try await dependencies.profileRepository.deleteWorkspace(id: id)
            updateLibrary(try await dependencies.profileRepository.loadSnapshot())
        } catch {
            deleteFailure = SessionDeleteFailure(
                title: "Couldn’t Remove \(name.map { "“\($0)”" } ?? "Session")",
                message: error.localizedDescription
            )
            return
        }
        closePreparedTransport(for: id)
        if RemuxActiveSessionCollection.session(id, in: activeSessions) != nil {
            disconnectActiveSession(id)
        }
    }

    /// What Delete has to say now: its question, else why the last one didn't happen.
    var deletePrompt: SessionDeletePrompt? {
        deleteQuestion.map(SessionDeletePrompt.question) ?? deleteFailure.map(SessionDeletePrompt.failure)
    }

    /// For tmux and Herdr TUI the confirmation names the session and computer. Herdr core needs a close plan,
    /// so hold its link until the person answers.
    func askToDelete(_ session: RemoteSessionIdentity) async {
        guard deleteQuestion == nil, let server = library.server(id: session.serverID) else { return }
        let name = shownName(of: session)
        guard let core = session.locator.core else {
            deleteQuestion = SessionDeleteQuestion(
                session: session, name: name, serverName: server.displayName, ending: .named
            )
            return
        }
        let link = await herdrCoreLinks.useListed(server.id)
        let target: HerdrCoreCloseTarget = switch core.place {
        case .space(let id): .space(id)
        case .terminal(let address): .pane(address)
        }
        let planned = link.listed.map { $0.core == core.core ? link.closePlan(target) : .failure(.gone) }
            ?? .failure(.disconnected)
        guard case .success(let plan) = planned, deleteQuestion == nil else {
            herdrCoreLinks.release(server.id)
            if case .failure(let refusal) = planned, let message = Self.deleteRefusalMessage(refusal) {
                deleteFailure = SessionDeleteFailure(title: Self.deleteFailureTitle(name), message: message)
            }
            return
        }
        deleteQuestion = SessionDeleteQuestion(
            session: session, name: name, serverName: server.displayName, ending: .core(HerdrCoreCloseQuestion(plan: plan))
        )
    }

    /// The person answered what Delete asked, or read why it didn't happen.
    func answerDeletePrompt(agreed: Bool) {
        guard let question = deleteQuestion else {
            deleteFailure = nil
            return
        }
        deleteQuestion = nil
        if agreed {
            Task { await delete(question) }
        } else if case .core = question.ending {
            herdrCoreLinks.release(question.session.serverID)
        }
    }

    private func delete(_ question: SessionDeleteQuestion) async {
        switch question.ending {
        case .core(let close):
            await closeHerdrCoreSession(close, of: question)
        case .named:
            await endOnComputer(question)
        }
    }

    /// A Herdr core session's Delete: its close, as Close Space closes a space on the desktop. One open here closes
    /// through its screen, which stays until core takes the close and leaves with it (`leaveClosedSession`); any other
    /// through the computer's link, and its saved space goes once core has taken it, as an open one's does. The link's
    /// use taken for the question ends once core has answered.
    private func closeHerdrCoreSession(_ close: HerdrCoreCloseQuestion, of question: SessionDeleteQuestion) async {
        let session = question.session
        defer { herdrCoreLinks.release(session.serverID) }
        if let open = openSession(session), let model = herdrCoreModel(of: open.id) {
            model.close(close) { [weak self] outcome in self?.reportCoreDelete(outcome, of: question) }
            return
        }
        guard let core = session.locator.core, let link = herdrCoreLinks.link(session.serverID) else { return }
        let outcome = await link.close(close.plan, on: core.core)
        if case .closed(let carried, _) = outcome, case .space? = carried.place, carried.place == core.place {
            for workspace in library.workspaces(for: session.serverID) where workspace.locator == session.locator {
                forgetClosedSpace(workspace.id)
            }
        }
        reportCoreDelete(outcome, of: question)
    }

    /// What came of a Herdr core session's Delete, in Delete's words, as the screen says a close's: nothing, once core
    /// took it and ended everything, or when no answer came, which core's next listing shows.
    private func reportCoreDelete(_ outcome: HerdrCoreCloseOutcome, of question: SessionDeleteQuestion) {
        switch outcome {
        case .closed(_, let refused):
            guard let refusal = refused.values.first(where: { $0.kind != "not_found" }) else { return }
            deleteFailure = SessionDeleteFailure(
                title: "Some Programs in “\(question.name)” Didn’t End",
                message: "The session was deleted, but Herdr core didn’t end every program: \(refusal.message)"
            )
        case .grown:
            failedToDelete(question, "It changed since you were asked. Delete it again to see what will end.")
        case .refused(let refusal):
            if let message = Self.deleteRefusalMessage(refusal) { failedToDelete(question, message) }
        case .notWritten(let write):
            switch write {
            case .changedElsewhere: failedToDelete(question, "Its layout changed elsewhere.")
            case .refused(let refusal): failedToDelete(question, "Herdr core didn’t save the layout: \(refusal.message)")
            case .notFound, .unchanged, .written: failedToDelete(question, "Remux couldn’t change its layout.")
            case .unanswered, .ended: break
            }
        case .ended:
            break
        }
    }

    /// A tmux or Herdr session's Delete: tmux kills it; Herdr stops it and deletes it (`RemoteSessionEnd`), in one
    /// exec. One open here is let go first, as Disconnect lets it go, so its screen neither shows it ending nor starts it
    /// again, as a Herdr session's screen does after its server stops. Its records stay until the computer has ended it,
    /// and Home's prewarm, which letting go of the last session starts, waits until then, so nothing attaches to it
    /// meanwhile. If it didn't end, it stays let go and listed, and the person is told why. Either way the computer's
    /// listing is read again.
    private func endOnComputer(_ question: SessionDeleteQuestion) async {
        let session = question.session
        let locator = session.locator
        guard let server = library.server(id: session.serverID) else { return }
        let open = openSession(session)
        if let open {
            disconnectActiveSession(open.id)
            cancelLibrarySSHPrewarm()
        }
        do {
            let sshAuth = try await resolveSSHAuth(for: server)
            let workspace = open?.target.workspace
                ?? library.workspaces(for: server.id).first { $0.locator == locator }
                ?? SavedWorkspace(serverID: server.id, backend: locator.backend, sessionName: locator.name)
            try await dependencies.endSession(locator, for: target(server: server, workspace: workspace, sshAuth: sshAuth))
            GhosttyRuntimeTrace.flowEvent(HerdrCoreLinks.flow(server.id), event: "sessionDeleted", fields: [
                "backend": locator.backend.rawValue, "wasOpen": "\(open != nil)",
            ])
            await forget(locator, on: server.id)
        } catch {
            GhosttyRuntimeTrace.flowEvent(HerdrCoreLinks.flow(server.id), event: "sessionDeleteFailed", fields: [
                "backend": locator.backend.rawValue, "error": String(describing: error),
            ])
            failedToDelete(question, Self.deleteFailureReason(error, serverName: server.displayName))
        }
        refreshSessions(for: server.id)
        if open != nil, state == .library { scheduleLibrarySSHPrewarm(snapshot: library) }
    }

    /// Takes a session its computer has ended off the phone: its records, and its computer's listing of it.
    private func forget(_ locator: SessionLocator, on serverID: SavedServer.ID) async {
        var discovery = sessionDiscovery(for: serverID)
        discovery[locator.backend] = discovery[locator.backend].removingSession(locator, on: locator.backend)
        sessionDiscoveries[serverID] = discovery
        do {
            for record in library.workspaces(for: serverID) where record.locator == locator {
                closePreparedTransport(for: record.id)
                try await dependencies.profileRepository.deleteWorkspace(id: record.id)
            }
            updateLibrary(try await dependencies.profileRepository.loadSnapshot())
        } catch {
            // Kept, a record shows while its computer lists the session, which a refresh says.
            GhosttyRuntimeTrace.flowEvent("session.delete", event: "forgetFailed", fields: ["error": String(describing: error)])
        }
    }

    private func failedToDelete(_ question: SessionDeleteQuestion, _ reason: String) {
        deleteFailure = SessionDeleteFailure(title: Self.deleteFailureTitle(question.name), message: reason)
    }

    private static func deleteFailureTitle(_ name: String) -> String {
        "Couldn’t Delete “\(name)”"
    }

    /// A session as its rows name it: as its computer lists it now, else as it was opened or saved.
    private func shownName(of session: RemoteSessionIdentity) -> String {
        sessionDiscovery(for: session.serverID).session(session.locator)?.name
            ?? openSession(session)?.target.workspace.sessionName
            ?? library.workspaces(for: session.serverID).first { $0.locator == session.locator }?.sessionName
            ?? session.locator.name
    }

    /// Why a Herdr core session can't be asked about, in Delete's words; nil for one that is gone already, whose row
    /// goes with core's listing.
    private static func deleteRefusalMessage(_ refusal: HerdrCoreCloseRefusal) -> String? {
        switch refusal {
        case .disconnected: "Remux isn’t connected to Herdr core."
        case .needsNewerCore(let version):
            "Deleting from Remux needs Herdr core \(HerdrCoreHello.closingVersion) or newer. This computer has \(version)."
        case .layoutUnavailable: "Remux can’t delete anything while this computer’s Herdr layout can’t be read."
        case .notClosable: "Herdr doesn’t let this session be deleted."
        case .gone: nil
        }
    }

    /// Why a tmux or Herdr session's end didn't happen: the program's own words, else what kept Remux from the server.
    private static func deleteFailureReason(_ error: any Error, serverName: String) -> String {
        if let error = error as? RemoteSessionEndError { return error.localizedDescription }
        let reason = GhosttyTerminalDisconnectReasonClassifier.transportStartFailure(error)
        if let message = reason.causeMessage(serverName: serverName) { return message }
        return switch reason.kind {
        case .authentication: "Remux couldn’t sign in to \(serverName)."
        case .hostKey: "Remux couldn’t verify \(serverName)’s key."
        default: "Remux couldn’t reach \(serverName)."
        }
    }

    func updateTerminalSettings(_ mutation: (inout TerminalSettings) -> Void) async {
        var updated = terminalSettings
        mutation(&updated)

        do {
            try await dependencies.settingsRepository.saveSettings(updated)
        } catch {
            NSLog("Remux terminal settings save failed: %@", String(describing: error))
            terminalSettingsSaveFailed = true
            return
        }

        terminalSettingsSaveFailed = false
        terminalSettings = updated
        dependencies.applyHostKeyPolicy(allowInsecureRSA: updated.allowInsecureRSAHostKeys)
        applyTerminalSettingsToActiveSessions(updated)
    }

    func dismissTerminalSettingsSaveFailure() {
        terminalSettingsSaveFailed = false
    }

    func makeTransport(for target: SessionTarget) -> any TmuxControlTransport {
        preparedTransportCoordinator.claimOrCreateTransport(for: target)
    }

    private func applyTerminalSettingsToActiveSessions(_ settings: TerminalSettings) {
        RemuxActiveSessionCollection.refreshTerminalSettings(
            settings,
            in: &activeSessions
        )

        for session in activeSessions {
            let key = TerminalRuntimeAttemptKey(session: session)
            guard let runtime = terminalRuntimes[key] else { continue }
            do {
                try runtime.applyTerminalSettings(settings)
            } catch {
                NSLog("Remux terminal settings apply failed: %@", String(describing: error))
            }
        }
    }

    /// A runtime's target is fixed when it's made, so a disconnected one is replaced to take the
    /// server's new profile; a connected one keeps its attachment, and its next reconnect opens the
    /// server as saved. A Herdr model between its own retries counts as disconnected, and its
    /// replacement takes over the recovery.
    private func refreshDisconnectedTerminalRuntimes(serverID: SavedServer.ID) {
        for session in activeSessions where session.target.server.id == serverID {
            let key = TerminalRuntimeAttemptKey(session: session)
            guard terminalRuntimes[key]?.isDisconnected == true else { continue }
            replaceTerminalRuntime(for: session, continuingHerdrRecovery: true)
            applyCurrentAppLifecyclePhase(to: session)
        }
    }

    func terminalRuntime(for session: ActiveTerminalSession) -> TerminalRuntime {
        let key = TerminalRuntimeAttemptKey(session: session)
        guard let runtime = terminalRuntimes[key] else {
            preconditionFailure("Missing terminal runtime for active runtime attempt")
        }
        return runtime
    }

    func hasTerminalRuntime(for session: ActiveTerminalSession) -> Bool {
        terminalRuntimes[TerminalRuntimeAttemptKey(session: session)] != nil
    }

    private func closePreparedTransport(for workspaceID: SavedWorkspace.ID) {
        preparedTransportCoordinator.remove(workspaceID: workspaceID)
    }

    private func closePreparedTransports(forServerID serverID: SavedServer.ID) {
        closePreparedTransports(forServerID: serverID, excludingWorkspaceID: nil)
    }

    private func closePreparedTransports(
        forServerID serverID: SavedServer.ID,
        excludingWorkspaceID: SavedWorkspace.ID?
    ) {
        preparedTransportCoordinator.remove(
            serverID: serverID,
            excludingWorkspaceID: excludingWorkspaceID
        )
    }

    private func activate(
        server: SavedServer,
        workspace: SavedWorkspace,
        sshAuth: ResolvedSSHAuth,
        opening: SessionOpening = .attach,
        startViewport: (size: CGSize, scale: CGFloat)? = nil
    ) {
        let flow = sessionOpenFlowID(workspace.id)
        GhosttyRuntimeTrace.flowEvent(
            flow,
            event: "model.activate.begin",
            fields: [
                "server": server.displayName,
                "session": workspace.sessionName,
                "workspaceID": workspace.id.uuidString,
            ]
        )
        cancelLibrarySSHPrewarm()
        closePreparedTransports(forServerID: server.id, excludingWorkspaceID: workspace.id)
        var target = target(server: server, workspace: workspace, sshAuth: sshAuth)
        target.opening = opening
        let activeSession = ActiveTerminalSession(target: target)
        prepareTmuxTransport(for: target, reason: .activation)
        replaceTerminalRuntime(for: activeSession, startViewport: startViewport)
        RemuxActiveSessionCollection.upsertActivatedSession(
            activeSession,
            in: &activeSessions
        )

        state = .terminal(workspace.id)
        applyCurrentAppLifecyclePhase(to: activeSession)
        GhosttyRuntimeTrace.flowEvent(
            flow,
            event: "model.activate.end",
            fields: [
                "activeSessions": "\(activeSessions.count)",
                "workspaceID": workspace.id.uuidString,
            ]
        )
    }

    private func resolveSSHAuth(for server: SavedServer) async throws -> ResolvedSSHAuth {
        try await SSHAuthResolver(
            credentialStore: dependencies.credentialStore
        ).resolve(server: server, in: library)
    }

    private func resolvedSSHAuth(
        from draft: ValidatedTmuxServerDraft,
        identityCredential: SSHIdentityCredentialPair
    ) throws -> ResolvedSSHAuth {
        switch identityCredential.credential {
        case .some(.password(let password)):
            return .password(
                username: draft.username,
                password: password,
                identityID: identityCredential.identity.id,
                displayLabel: identityCredential.identity.name
            )
        case .some(.privateKey(let credential)):
            return try .privateKey(
                username: draft.username,
                credential: credential,
                identityID: identityCredential.identity.id,
                displayLabel: identityCredential.identity.name
            )
        case .none:
            return .none(
                username: draft.username,
                identityID: identityCredential.identity.id,
                displayLabel: identityCredential.identity.name
            )
        }
    }

    /// What a sheet says when a connection it made fails: Add Server's check of the new server, or the Herdr core link
    /// New Session's Start waited for. A failure whose cause Remux knows says what the session's panel says.
    private static func connectionFailureMessage(for error: any Error, server: SavedServer) -> String {
        let reason = GhosttyTerminalDisconnectReasonClassifier.transportStartFailure(error)
        if let causeMessage = reason.causeMessage(serverName: server.displayName) {
            return causeMessage
        }
        if let tailscaleCheckError = error as? TailscaleSSHCheckError {
            return tailscaleCheckError.localizedDescription
        }
        if let deviceKeyError = error as? SecureEnclaveSSHError {
            return deviceKeyError.localizedDescription
        }

        switch reason.kind {
        case .serverUnreachable:
            return "Remux couldn't reach the server. Check the address, port, network, or VPN."
        case .authentication:
            return "The server rejected these credentials. Check the user and authentication details."
        case .backendUnavailable:
            return reason.message
        case .hostKey:
            return "Remux couldn't verify the SSH host key."
        case .verificationExpired, .sessionEnded, .transportIO, .profile, .invalidSettings, .remoteExit, .runtime,
             .userClosed, .unknown:
            return error.localizedDescription
        }
    }

    private struct SSHIdentityCredentialPair {
        let identity: SSHIdentity
        let credential: SSHCredential?
    }

    private func makeIdentityCredentialPair(
        from draft: ValidatedTmuxServerDraft
    ) throws -> SSHIdentityCredentialPair {
        switch draft.credential {
        case .password(let password):
            let identity = SSHIdentity(
                name: draft.displayName,
                authenticationKind: .password
            )
            return SSHIdentityCredentialPair(
                identity: identity,
                credential: .password(password)
            )

        case .privateKey(let credential):
            let inspection = try credential.inspect()
            let identity = SSHIdentity(
                name: draft.displayName,
                authenticationKind: .privateKey,
                publicFingerprint: inspection.publicFingerprint
            )
            return SSHIdentityCredentialPair(
                identity: identity,
                credential: .privateKey(credential)
            )

        case .none:
            let identity = SSHIdentity(
                name: draft.displayName,
                authenticationKind: .none
            )
            return SSHIdentityCredentialPair(
                identity: identity,
                credential: nil
            )
        }
    }

    private func makeUpdatedIdentityCredentialPair(
        from draft: ValidatedTmuxServerDraft,
        existingIdentity: SSHIdentity
    ) throws -> SSHIdentityCredentialPair {
        switch draft.credential {
        case .password(let password):
            let identity = SSHIdentity(
                id: existingIdentity.id,
                name: draft.displayName,
                authenticationKind: .password
            )
            return SSHIdentityCredentialPair(
                identity: identity,
                credential: .password(password)
            )

        case .privateKey(let credential):
            let inspection = try credential.inspect()
            let identity = SSHIdentity(
                id: existingIdentity.id,
                name: draft.displayName,
                authenticationKind: .privateKey,
                publicFingerprint: inspection.publicFingerprint
            )
            return SSHIdentityCredentialPair(
                identity: identity,
                credential: .privateKey(credential)
            )

        case .none:
            let identity = SSHIdentity(
                id: existingIdentity.id,
                name: draft.displayName,
                authenticationKind: .none
            )
            return SSHIdentityCredentialPair(
                identity: identity,
                credential: nil
            )
        }
    }

    private func privateKeyValidation(from error: Error) -> TmuxConnectionDraftValidation {
        var validation = TmuxConnectionDraftValidation.empty
        if let error = error as? SSHPrivateKeyInspectionError {
            validation.privateKey = error.localizedDescription
        } else {
            validation.privateKey = "Private key couldn't be read."
        }
        return validation
    }

    private func loadDraftIdentityCredential(
        for server: SavedServer
    ) async throws -> (SSHIdentity, SSHCredential?) {
        guard let identity = library.identity(id: server.identityID) else {
            throw SSHAuthResolverError.missingIdentity(server.identityID)
        }
        if identity.authenticationKind == .none {
            return (identity, nil)
        }
        guard let credential = try await dependencies.credentialStore.loadCredential(
            identityID: identity.id
        ) else {
            // The saved key isn't on this device, as a key made on another one isn't: the form opens without
            // it, to add one.
            return (identity, nil)
        }
        guard identity.authenticationKind == credential.authenticationKind else {
            throw SSHAuthResolverError.credentialKindMismatch(
                identityID: identity.id,
                expected: identity.authenticationKind,
                actual: credential.authenticationKind
            )
        }
        return (identity, credential)
    }

    private func replaceCredential(
        _ credential: SSHCredential?,
        identityID: SSHIdentity.ID
    ) async throws {
        if let credential {
            try await dependencies.credentialStore.saveCredential(
                credential,
                identityID: identityID
            )
        } else {
            try await dependencies.credentialStore.deleteCredential(identityID: identityID)
        }
    }

    private func cleanupCreatedCredential(
        _ identity: SSHIdentity,
        savedCredential: Bool
    ) async {
        if savedCredential {
            do {
                try await dependencies.credentialStore.deleteCredential(identityID: identity.id)
            } catch {
                NSLog(
                    "Remux SSH credential cleanup failed: %@",
                    String(describing: error)
                )
            }
        }
    }

    private func restoreCredential(
        _ credential: SSHCredential?,
        identityID: SSHIdentity.ID
    ) async {
        do {
            if let credential {
                try await dependencies.credentialStore.saveCredential(
                    credential,
                    identityID: identityID
                )
            } else {
                try await dependencies.credentialStore.deleteCredential(identityID: identityID)
            }
        } catch {
            NSLog(
                "Remux SSH credential restore failed: %@",
                String(describing: error)
            )
        }
    }

    private func restoreIdentity(_ identity: SSHIdentity) async {
        do {
            try await dependencies.profileRepository.saveIdentity(identity)
        } catch {
            NSLog(
                "Remux SSH identity restore failed: %@",
                String(describing: error)
            )
        }
    }

    private func target(
        server: SavedServer,
        workspace: SavedWorkspace,
        sshAuth: ResolvedSSHAuth
    ) -> SessionTarget {
        SessionTarget(
            server: server,
            workspace: workspace,
            sshAuth: sshAuth,
            terminalSettings: terminalSettings
        )
    }

    /// Lists every backend's sessions over the server's SSH connection, each applied as it arrives, so a slow or
    /// missing backend doesn't hold back the others. Herdr core's come through its link, which a refresh uses until it
    /// lists or fails, and which shows them itself.
    private func performSessionRefresh(
        for server: SavedServer,
        refreshID: UUID
    ) async {
        defer { finishSessionRefresh(for: server.id, refreshID: refreshID) }
        let herdrCoreLinks = herdrCoreLinks
        async let herdrCoreListed: Void = herdrCoreLinks.list(server.id)
        await refreshListedOnce(for: server, refreshID: refreshID)
        await herdrCoreListed
    }

    /// tmux's and the Herdr TUI's sessions, listed once.
    private func refreshListedOnce(
        for server: SavedServer,
        refreshID: UUID
    ) async {
        let sshAuth: ResolvedSSHAuth
        do {
            sshAuth = try await resolveSSHAuth(for: server)
        } catch {
            guard isCurrentSessionRefresh(server, refreshID: refreshID) else { return }
            sessionDiscoveries[server.id] = sessionDiscovery(for: server.id).mappingRefreshed {
                Self.applying(.failure(error), to: $0, backend: nil, configuredPath: nil)
            }
            return
        }
        guard isCurrentSessionRefresh(server, refreshID: refreshID) else { return }
        let discoveryTarget = target(
            server: server,
            workspace: SavedWorkspace(serverID: server.id, sessionName: ""),
            sshAuth: sshAuth
        )
        let dependencies = dependencies
        // Each child awaits before building its tuple: optimized Swift 6.3 and 6.4 builds return the wrong first
        // element from a tuple expression that contains the `await`.
        await withTaskGroup(of: (SessionBackend, Result<SessionListing, Error>).self) { group in
            group.addTask {
                do {
                    let listing = try await dependencies.discoverTmuxSessions(for: discoveryTarget)
                    return (.tmux, .success(listing))
                } catch {
                    return (.tmux, .failure(error))
                }
            }
            group.addTask {
                do {
                    let listing = try await dependencies.discoverHerdrSessions(for: discoveryTarget)
                    return (.herdr, .success(listing))
                } catch {
                    return (.herdr, .failure(error))
                }
            }
            for await (backend, result) in group {
                guard isCurrentSessionRefresh(server, refreshID: refreshID) else { continue }
                var discovery = sessionDiscovery(for: server.id)
                discovery[backend] = Self.applying(
                    result,
                    to: discovery[backend],
                    backend: backend,
                    configuredPath: server.executablePath(for: backend)
                )
                sessionDiscoveries[server.id] = discovery
            }
        }
    }

    /// Discovery is auxiliary: a failure stays in the server's discovery state and never replaces the app
    /// route. `backend` is nil for a failure before either backend ran; `configuredPath` is the backend's
    /// path set in Edit Server, nil for Automatic.
    private static func applying(
        _ result: Result<SessionListing, Error>,
        to state: SessionDiscoveryState,
        backend: SessionBackend?,
        configuredPath: String?
    ) -> SessionDiscoveryState {
        switch result {
        case .success(let listing):
            return state.finishingRefresh(with: SessionListing(
                executablePath: listing.executablePath,
                sessions: normalizedSessions(listing.sessions)
            ))
        case .failure(let error) where error is CancellationError:
            return state.cancellingRefresh()
        case .failure(SecureEnclaveSSHError.unavailableWhileLocked):
            // The key waits for the device to be unlocked: the check didn't run, as one cancelled didn't.
            return state.cancellingRefresh()
        case .failure(TrustedHostStoreError.hostKeyTrustRequired(let challenge)):
            return state.failingRefresh(hostKeyChallenge: challenge)
        case .failure(let error):
            if backend != nil, let problem = BackendProblem(discoveryError: error, path: configuredPath) {
                return state.failingRefresh(problem: problem)
            }
            return state.failingRefresh(checkFailure: ServerCheckFailure(error))
        }
    }

    private static func normalizedSessions(_ sessions: [DiscoveredSession]) -> [DiscoveredSession] {
        var seen = Set<String>()
        return sessions.filter { !$0.name.isEmpty && seen.insert($0.name).inserted }
    }

    private func isCurrentSessionRefresh(
        _ server: SavedServer,
        refreshID: UUID
    ) -> Bool {
        sessionRefreshes[server.id]?.id == refreshID
            && library.server(id: server.id) == server
    }

    private func finishSessionRefresh(
        for serverID: SavedServer.ID,
        refreshID: UUID
    ) {
        guard sessionRefreshes[serverID]?.id == refreshID else { return }
        sessionRefreshes.removeValue(forKey: serverID)
    }

    private func invalidateSessionRefresh(for serverID: SavedServer.ID) {
        sessionRefreshes.removeValue(forKey: serverID)?.task.cancel()
        sessionDiscoveries.removeValue(forKey: serverID)
    }

    private func cancelSessionRefreshForInteractiveConnection(
        serverID: SavedServer.ID
    ) {
        guard let refresh = sessionRefreshes.removeValue(forKey: serverID) else { return }
        refresh.task.cancel()
        sessionDiscoveries[serverID] = sessionDiscovery(for: serverID)
            .mappingRefreshed { $0.cancellingRefresh() }
    }

    private func cancelAllSessionRefreshes() {
        cancelPendingSessionRetry()
        let refreshes = sessionRefreshes
        sessionRefreshes.removeAll()
        for (serverID, refresh) in refreshes {
            refresh.task.cancel()
            sessionDiscoveries[serverID] = sessionDiscovery(for: serverID)
                .mappingRefreshed { $0.cancellingRefresh() }
        }
    }

    /// Uses the server's Herdr core link while a screen shows its sessions: until the calling task is cancelled.
    func holdHerdrCore(on serverID: SavedServer.ID) async {
        guard library.server(id: serverID) != nil else { return }
        await herdrCoreLinks.hold(serverID)
    }

    /// `herdr-core connect` on the server, signed in as it's saved when the link opens.
    private func openHerdrCoreBridge(on serverID: SavedServer.ID) async throws -> any HerdrBridgeTransport {
        guard let server = library.server(id: serverID) else { throw CancellationError() }
        let sshAuth = try await resolveSSHAuth(for: server)
        let workspace = SavedWorkspace(serverID: server.id, backend: .herdrCore, sessionName: "")
        return try await dependencies.openHerdrCoreBridge(for: target(server: server, workspace: workspace, sshAuth: sshAuth))
    }

    /// The server's Herdr core link changed: its discovery and its agents show it, it hears what a person looks at,
    /// and its open sessions attach or say why they can't.
    private func herdrCoreLinkChanged(_ serverID: SavedServer.ID, _ link: HerdrCoreLink) {
        showHerdrCore(of: serverID, from: link)
        showHerdrCoreAgents(of: serverID, from: link)
        // A link made new for changed settings hears it here, on its first change.
        link.see(herdrCoreAgents.looking(on: serverID))
        followHerdrCoreNames(on: serverID)
        for case .herdrCore(let model) in terminalRuntimes.values where model.target.server.id == serverID {
            model.linkChanged()
        }
    }

    /// The server's core agents, while a screen or a session holds its link: as it lists them, the last listed while
    /// it comes back, and what changed while this phone was away alerts once it lists again. A refresh's use alone
    /// shows none, so a list doesn't flash up and go each time Home refreshes.
    private func showHerdrCoreAgents(of serverID: SavedServer.ID, from link: HerdrCoreLink) {
        guard herdrCoreLinks.isHeld(serverID), let server = library.server(id: serverID) else {
            herdrCoreAgents.drop(serverID)
            herdrNotifications.retire(.computer(serverID))
            return
        }
        let runtimeState: TerminalRuntimeState = switch link.state {
        case .connected: .connected
        case .failed(let error) where !herdrCoreLinks.isReconnecting(serverID):
            .disconnected(HerdrCoreScreenModel.reason(linkFailedWith: error, on: server))
        case .connecting, .failed, .idle:
            herdrCoreLinks.isReconnecting(serverID) ? .reconnecting(.transportLoss) : .connecting
        }
        let whileAway = herdrCoreAgents.follow(
            serverID,
            serverName: server.displayName,
            runtimeState: runtimeState,
            listed: link.listed.map { (HerdrCoreListing(core: $0.core, live: $0.live, home: link.home), $0.live, link.agents) }
        )
        if !whileAway.isEmpty { herdrCoreAlerted(serverID, whileAway) }
    }

    /// A core agent became blocked or finished a turn nobody looked at: its banner at once, as the desktop's toast,
    /// unless a person is looking at it (`HerdrNotificationPolicy`), and only while a core session of its computer is
    /// open, as its agents show (`HerdrCoreAgentStore.computer(_:openIn:)`). An alert while none is open is dropped,
    /// not kept for later: once one opens, the agent shows in the lists as it is.
    private func herdrCoreAlerted(_ serverID: SavedServer.ID, _ alerts: [HerdrCoreAgentAlert]) {
        guard let computer = herdrCoreAgents.computer(serverID, openIn: activeSessions) else { return }
        for alert in alerts {
            guard let agent = computer.agents[alert.terminal] else { continue }
            let kind: HerdrSemanticNotification.Kind = alert.status == .blocked ? .needsAttention : .finished
            herdrNotifications.receive(
                HerdrSemanticNotification(
                    agentAlert: kind,
                    title: "\(agent.name) \(kind == .needsAttention ? "needs you" : "finished")",
                    terminal: alert.terminal
                ),
                from: HerdrNotificationPolicy.Origin(
                    source: .computer(serverID),
                    sessionName: nil,
                    serverName: computer.serverName,
                    bootID: nil,
                    place: HerdrNotificationPlace(workspace: agent.spaceName, tab: agent.tabName)
                )
            )
        }
    }

    /// A core session's screen looks at another terminal, or at none: the computer's link shares what is looked at.
    private func herdrCoreLooks(_ screen: UUID, at terminal: String?, on serverID: SavedServer.ID) {
        let looking = herdrCoreAgents.look(screen, at: terminal, on: serverID)
        herdrCoreLinks.link(serverID)?.see(looking)
    }

    /// The server's Herdr core spaces take their names as its core lists them now, open and saved, so a space renamed
    /// here or on the desktop shows its new name on its row and its screen, and on Recent and Home once closed. A
    /// session that is one terminal keeps the name it was opened with: the list names it by the terminal's title, which
    /// changes as programs run.
    private func followHerdrCoreNames(on serverID: SavedServer.ID) {
        let discovery = sessionDiscovery(for: serverID)
        // A space this phone made keeps the name it was given while the layout write that names it is on its way.
        let naming = herdrCoreLinks.link(serverID)?.namesBeingWritten ?? [:]
        func listedName(_ workspace: SavedWorkspace) -> String? {
            guard case .space(let space)? = workspace.core?.place, naming[space] == nil,
                  let listed = discovery.session(workspace.locator), listed.name != workspace.sessionName
            else { return nil }
            return listed.name
        }
        for session in activeSessions where session.target.server.id == serverID {
            guard let name = listedName(session.target.workspace) else { continue }
            var workspace = session.target.workspace
            workspace.sessionName = name
            RemuxActiveSessionCollection.refreshWorkspace(workspace, in: &activeSessions)
        }
        let renamed = library.workspaces(for: serverID).compactMap { workspace in listedName(workspace).map { (workspace.id, $0) } }
        guard !renamed.isEmpty else { return }
        Task {
            // A name that isn't saved is saved again by the next listing that names it, or the next open.
            do {
                for (id, name) in renamed {
                    try await dependencies.profileRepository.saveSessionName(name, ofWorkspace: id)
                }
                updateLibrary(try await dependencies.profileRepository.loadSnapshot())
            } catch {
                GhosttyRuntimeTrace.flowEvent(HerdrCoreLinks.flow(serverID), event: "namesSaveFailed", fields: ["error": String(describing: error)])
            }
        }
    }

    /// Shows the server's Herdr core link in its discovery: loading while it connects, its spaces once it has
    /// listed them and whenever they change, and why it failed. A link that closes keeps what it listed, so a
    /// server whose core was listed once isn't listed again by every refresh that finds a backend unlisted.
    private func showHerdrCore(of serverID: SavedServer.ID, from link: HerdrCoreLink) {
        guard library.server(id: serverID) != nil else { return }
        var discovery = sessionDiscovery(for: serverID)
        let shown = discovery.herdrCore
        let flow = HerdrCoreLinks.flow(serverID)
        switch link.state {
        case .idle:
            guard shown.isLoading else { return }
            discovery.herdrCore = shown.cancellingRefresh()
            GhosttyRuntimeTrace.flowEvent(flow, event: "closed")
        case .connecting:
            guard !shown.isLoading else { return }
            discovery.herdrCore = shown.startingRefresh()
            GhosttyRuntimeTrace.flowBegin(flow, event: "connecting")
        case .connected:
            guard let listed = link.listed else { return }
            let listing = HerdrCoreListing(core: listed.core, live: listed.live, home: link.home)
            discovery.herdrCore = shown.finishingRefresh(with: SessionListing(
                executablePath: HerdrCoreLink.defaultProgram,
                sessions: listing.sessions
            ))
            guard discovery.herdrCore != shown else { return }
            GhosttyRuntimeTrace.flowEvent(flow, event: shown.isLoading ? "listed" : "changed", fields: Self.traceFields(listing, listed.live))
        case .failed(let error):
            discovery.herdrCore = switch error {
            case TrustedHostStoreError.hostKeyTrustRequired(let challenge):
                shown.failingRefresh(hostKeyChallenge: challenge)
            case is CancellationError, SecureEnclaveSSHError.unavailableWhileLocked:
                // Nothing ran, as a cancelled refresh's discovery didn't.
                shown.cancellingRefresh()
            case is HerdrCoreProgramFailure, is HerdrCoreConnectionError, is HerdrBridgeError:
                shown.failingRefresh(problem: BackendProblem(herdrCoreError: error))
            default:
                shown.failingRefresh(checkFailure: ServerCheckFailure(error))
            }
            GhosttyRuntimeTrace.flowEvent(flow, event: "failed", fields: ["error": String(describing: error)])
        }
        guard discovery.herdrCore != shown else { return }
        sessionDiscoveries[serverID] = discovery
    }

    /// The list as the trace shows it: each space by id with its tabs' terminals, then the terminals in none.
    private static func traceFields(_ listing: HerdrCoreListing, _ live: HerdrCoreLive.State) -> [String: String] {
        let all = live.terminals.all
        return [
            "core": listing.core,
            "terminals": "\(all.count)",
            "finished": "\(all.filter { !$0.isLive }.count)",
            "layout": live.document.map { "v\($0.version)" } ?? "none",
            "layoutFailure": live.documentFailure.map { String(describing: $0) } ?? "",
            "spaces": listing.spaces.map { space in
                "\(space.id)=\(space.name)[\(space.tabs.map { $0.terminals.joined(separator: "+") }.joined(separator: "|"))]"
            }.joined(separator: ","),
            "loose": listing.terminals.map { "\($0.address)=\($0.name)" }.joined(separator: ","),
        ]
    }

    private static func makeDefaultTerminalScreenModel(
        target: SessionTarget,
        sessionInstanceID: UUID,
        transportFactory: @escaping TmuxScreenModel.TransportFactory,
        onRuntimeStateChange: @escaping (TerminalRuntimeStateUpdate) -> Void,
        initialClientSize: TmuxSessionController.ClientSize?
    ) -> TmuxScreenModel {
        TmuxScreenModel(
            target: target,
            sessionInstanceID: sessionInstanceID,
            transportFactory: transportFactory,
            onRuntimeStateChange: onRuntimeStateChange,
            initialClientSize: initialClientSize
        )
    }

    /// With `continuingHerdrRecovery`, a Herdr replacement takes over the previous model's recovery, if it
    /// was reconnecting by itself. Otherwise it starts as a first connection, which reports a failure
    /// instead of retrying.
    private func replaceTerminalRuntime(
        for session: ActiveTerminalSession,
        continuingHerdrRecovery: Bool = false,
        startViewport: (size: CGSize, scale: CGFloat)? = nil
    ) {
        let previous = terminalRuntimes.first(where: {
            $0.key.workspaceID == session.id
        })?.value
        stopTerminalRuntimes(workspaceID: session.id, reason: .replacedByNewAttempt)
        let key = TerminalRuntimeAttemptKey(session: session)
        let onRuntimeStateChange: (TerminalRuntimeStateUpdate) -> Void = { [weak self] update in
            guard let self else { return }
            _ = self.handleTerminalRuntimeStateUpdate(update)
        }
        let runtime: TerminalRuntime
        switch session.target.workspace.backend {
        case .tmux:
            // Carry the previous attempt's viewport into the replacement so
            // it attaches already sized (captures land at this width).
            var carriedClientSize: TmuxSessionController.ClientSize?
            if case .tmux(let previousModel)? = previous {
                carriedClientSize = previousModel.carriedClientSize
            }
            let transportFactory: TmuxScreenModel.TransportFactory = { [preparedTransportCoordinator] target in
                preparedTransportCoordinator.claimOrCreateTransport(for: target)
            }
            runtime = .tmux(terminalScreenModelFactory(
                session.target,
                session.instanceID,
                transportFactory,
                onRuntimeStateChange,
                carriedClientSize
            ))
        case .herdr:
            let target = session.target
            let previousModel: HerdrScreenModel? = if case .herdr(let herdr)? = previous { herdr } else { nil }
            let model = HerdrScreenModel(
                target: target,
                sessionInstanceID: session.instanceID,
                openBridge: { [dependencies] kind in
                    try await dependencies.openHerdrBridge(for: target, kind: kind)
                },
                onRuntimeStateChange: onRuntimeStateChange,
                onNotification: { [weak self] event in
                    self?.handleHerdrNotification(event, from: key)
                },
                mayReconnectByItself: { [weak self] model in
                    self?.herdrRuntimeMayReconnectByItself(model, key) ?? false
                },
                continuing: continuingHerdrRecovery ? previousModel?.recoveryHandoff : nil,
                zoomKeepers: dependencies.herdrZoomKeepers
            )
            // The replacement starts at the previous model's viewport: its screen reports a size only
            // when the size changes, and not while a sheet covers it.
            if let viewport = previousModel?.lastViewport {
                model.prepareViewport(size: viewport.size, scale: viewport.scale)
            }
            runtime = .herdr(model)
        case .herdrCore:
            guard let core = session.target.workspace.core else {
                preconditionFailure("a Herdr core session has its ids")
            }
            let previousModel: HerdrCoreScreenModel? = if case .herdrCore(let model)? = previous { model } else { nil }
            let model = HerdrCoreScreenModel(
                target: session.target,
                sessionInstanceID: session.instanceID,
                session: core,
                links: herdrCoreLinks,
                remembered: herdrCoreShownTerminals[core],
                onShown: { [weak self] address in self?.herdrCoreShownTerminals[core] = address },
                onLooking: { [weak self, screen = UUID(), serverID = session.target.server.id] terminal in
                    self?.herdrCoreLooks(screen, at: terminal, on: serverID)
                },
                onClosed: { [weak self, id = session.id] in self?.leaveClosedSession(id) },
                onRuntimeStateChange: onRuntimeStateChange
            )
            // As a Herdr replacement does: its screen reports a size only when the size changes. A session New Session
            // made starts at the area it was started for, so it attaches before its view measures.
            if let viewport = previousModel?.lastViewport ?? startViewport {
                model.prepareViewport(size: viewport.size, scale: viewport.scale)
            }
            runtime = .herdrCore(model)
        }
        terminalRuntimes[key] = runtime
        runtime.setSelected(state == .terminal(session.id))
    }

    private func applyCurrentAppLifecyclePhase(to session: ActiveTerminalSession) {
        if let currentAppLifecyclePhase {
            terminalRuntimes[TerminalRuntimeAttemptKey(session: session)]?
                .handleAppLifecyclePhase(currentAppLifecyclePhase)
        }
    }

    /// The root shows the selected session, outside Home; another session and Home hide it, and the
    /// sheets over it don't.
    private func reconcileRuntimeSelection() {
        for session in activeSessions {
            terminalRuntimes[TerminalRuntimeAttemptKey(session: session)]?
                .setSelected(state == .terminal(session.id))
        }
    }

    private func stopTerminalRuntimes(
        workspaceID: SavedWorkspace.ID,
        reason: TerminalRuntimeStopReason = .sessionEnded
    ) {
        stopTerminalRuntimes(reason: reason) { key, _ in
            key.workspaceID == workspaceID
        }
    }

    private func stopTerminalRuntimes(serverID: SavedServer.ID) {
        stopTerminalRuntimes { key, _ in
            return activeSessions.contains {
                $0.id == key.workspaceID && $0.target.server.id == serverID
            }
        }
    }

    private func stopAllTerminalRuntimes() {
        stopTerminalRuntimes { _, _ in true }
    }

    private func stopTerminalRuntimes(
        reason: TerminalRuntimeStopReason = .sessionEnded,
        where shouldStop: (TerminalRuntimeAttemptKey, TerminalRuntime) -> Bool
    ) {
        let removed = terminalRuntimes.filter(shouldStop)
        for (key, runtime) in removed {
            terminalRuntimes[key] = nil
            // As Herdr's client drops a machine's notifications when it lets the machine go.
            if case .herdr = runtime { herdrNotifications.retire(.session(key.workspaceID)) }
        }
        for runtime in removed.values {
            // Teardown ordering (surface unregister/free before terminal
            // release, link before controller) is owned by the model; the
            // task retains it until shutdown completes.
            Task { await runtime.stop(reason) }
        }
    }

    private func transitionToFailed(_ error: any Error) {
        finishSetupSession(currentSetupID)
        stopAllTerminalRuntimes()
        activeSessions.removeAll()
        state = .failed(String(describing: error))
    }

    private func automaticReconnectSource(
        for update: TerminalRuntimeStateUpdate
    ) -> TerminalReconnectSource? {
        guard connectionSetup == nil,
              case .terminal(let selectedID) = state,
              selectedID == update.workspaceID else {
            return nil
        }
        // A Herdr session reconnects by itself, on Herdr's schedule; a Herdr core session with its server's link, which
        // comes back by itself (`HerdrCoreLinks`).
        let key = TerminalRuntimeAttemptKey(workspaceID: update.workspaceID, instanceID: update.instanceID)
        switch terminalRuntimes[key] {
        case .herdr?, .herdrCore?: return nil
        case .tmux?, nil: break
        }
        guard let reason = update.state.disconnectedReason,
              reason.allowsAutomaticReconnect else {
            return nil
        }

        switch update.source {
        case .foreground:
            return .foreground
        case .runtime:
            return .transportLoss
        case .readiness:
            return nil
        }
    }

    private func traceTerminalRuntimeStateUpdate(
        _ update: TerminalRuntimeStateUpdate,
        outcome: ActiveSessionRuntimeTransitionOutcome
    ) {
        switch outcome {
        case .missingSession:
            GhosttyRuntimeTrace.flowEventIfActive(
                sessionOpenFlowID(update.workspaceID),
                event: "model.runtimeState.missingSession",
                fields: ["instanceID": update.instanceID.uuidString]
            )
        case .staleInstance(let currentInstanceID, let staleInstanceID):
            GhosttyRuntimeTrace.flowEventIfActive(
                sessionOpenFlowID(update.workspaceID),
                event: "model.runtimeState.stale",
                fields: [
                    "currentInstanceID": currentInstanceID.uuidString,
                    "staleInstanceID": staleInstanceID.uuidString,
                ]
            )
        case .applied(let state),
             .automaticReconnectStarted(_, let state),
             .automaticReconnectSkipped(_, let state):
            var fields = [
                "instanceID": update.instanceID.uuidString,
                "source": update.source.traceLabel,
                "state": state.traceLabel,
                "workspaceID": update.workspaceID.uuidString,
            ]
            // Most kinds have the same words on the session's screen each time; this is what went wrong.
            if let reason = state.disconnectedReason {
                fields["reason"] = reason.message
            }
            GhosttyRuntimeTrace.flowEventIfActive(
                sessionOpenFlowID(update.workspaceID),
                event: "model.runtimeState.applied",
                fields: fields
            )
        }

        if case .automaticReconnectSkipped(let source, _) = outcome {
            GhosttyRuntimeTrace.flowEventIfActive(
                sessionReconnectFlowID(update.workspaceID),
                event: "model.reconnect.autoSkipped",
                fields: [
                    "reason": "already_attempted",
                    "source": source.traceLabel,
                    "workspaceID": update.workspaceID.uuidString,
                ]
            )
        }
    }

    /// Herdr's bridge claims its SSH connection when its model opens it.
    private func prepareTmuxTransport(
        for target: SessionTarget,
        reason: RemuxPreparedTransportPrepareReason
    ) {
        switch target.workspace.backend {
        case .tmux:
            preparedTransportCoordinator.prepareTransport(for: target, reason: reason)
        case .herdr, .herdrCore:
            break
        }
    }

    private func scheduleLibrarySSHPrewarm(snapshot: ConnectionLibrarySnapshot) {
        guard !isOffline else { return }
        let activeServerIDs = RemuxActiveSessionCollection.activeServerIDs(
            in: activeSessions
        )
        librarySSHPrewarmCoordinator.schedule(
            snapshot: snapshot,
            activeServerIDs: activeServerIDs,
            terminalSettings: terminalSettings,
            currentContext: { [weak self] in
                guard let self else { return nil }
                return RemuxLibrarySSHPrewarmCurrentContext(
                    snapshot: library,
                    isLibraryVisible: state == .library && connectionSetup == nil,
                    activeServerIDs: RemuxActiveSessionCollection.activeServerIDs(
                        in: activeSessions
                    ),
                    terminalSettings: terminalSettings
                )
            },
            onEligibleTarget: { [weak self] target in
                self?.prepareTmuxTransport(for: target, reason: .library)
            }
        )
    }

    private func cancelLibrarySSHPrewarm() {
        librarySSHPrewarmCoordinator.cancel()
    }

    private func sessionOpenFlowID(_ workspaceID: SavedWorkspace.ID) -> String {
        "session.open.\(workspaceID.uuidString)"
    }

    private func sessionShowFlowID(_ workspaceID: SavedWorkspace.ID) -> String {
        "session.show.\(workspaceID.uuidString)"
    }

    private func sessionReconnectFlowID(_ workspaceID: SavedWorkspace.ID) -> String {
        "session.reconnect.\(workspaceID.uuidString)"
    }
}
