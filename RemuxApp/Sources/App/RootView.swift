import SafariServices
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct RootView: View {
    private let dependencies: Result<RemuxAppDependencies, Error>

    init(dependencies: Result<RemuxAppDependencies, Error> = RemuxAppDependencies.launch()) {
        self.dependencies = dependencies
    }

    var body: some View {
        liveBody
    }

    @ViewBuilder
    private var liveBody: some View {
        switch dependencies {
        case .success(let dependencies):
            RemuxRootContentView(dependencies: dependencies)
        case .failure(let error):
            FailureView(message: String(describing: error))
        }
    }
}

private struct RemuxRootContentView: View {
    @StateObject private var model: RemuxRootModel
    @State private var composer: GhosttyComposerModel
    @State private var shortcutStore: ShortcutStore
    @State private var tailscaleSSHCheckRequests: [TailscaleSSHCheckRequest]
    private let tailscaleSSHCheckEvents: AsyncStream<TailscaleSSHCheckEvent>

    init(dependencies: RemuxAppDependencies) {
        _model = StateObject(wrappedValue: RemuxRootModel(dependencies: dependencies))
        _composer = State(initialValue: GhosttyComposerModel())
        _shortcutStore = State(
            initialValue: ShortcutStore(repository: dependencies.shortcutRepository)
        )
        _tailscaleSSHCheckRequests = State(initialValue: [])
        tailscaleSSHCheckEvents = dependencies.tailscaleSSHCheckEvents
    }

    var body: some View {
        Group {
            switch model.state {
            case .loading:
                ProgressView("Loading Remux")
                    .task {
                        async let modelLoad: Void = model.load()
                        async let shortcutLoad: Void = shortcutStore.load()
                        _ = await (modelLoad, shortcutLoad)
                    }

            case .library, .terminal:
                RemuxWorkspaceShell(
                    model: model,
                    composer: composer,
                    shortcutStore: shortcutStore,
                    tailscaleSSHCheckRequest: currentTailscaleSSHCheckRequest
                )

            case .failed(let message):
                FailureView(message: message)
            }
        }
        .task {
            for await event in tailscaleSSHCheckEvents {
                handleTailscaleSSHCheckEvent(event)
            }
        }
    }

    private var currentTailscaleSSHCheckRequest: Binding<TailscaleSSHCheckRequest?> {
        Binding(
            get: { tailscaleSSHCheckRequests.first },
            set: { _ in }
        )
    }

    private func handleTailscaleSSHCheckEvent(_ event: TailscaleSSHCheckEvent) {
        switch event {
        case .presented(let request):
            if let index = tailscaleSSHCheckRequests.firstIndex(where: { $0.id == request.id }) {
                tailscaleSSHCheckRequests[index] = request
            } else {
                tailscaleSSHCheckRequests.append(request)
            }
        case .finished(let requestID):
            tailscaleSSHCheckRequests.removeAll { $0.id == requestID }
        }
    }
}

/// The setup the connection setup sheet keeps showing while it closes, after
/// the model has let go of it. A reference, so keeping it current on every
/// draft change doesn't redraw the shell.
private final class LastConnectionSetup {
    var setup: RemuxRootModel.ConnectionSetupState?
}

/// The setup sheet's discard question as SwiftUI last reported it, and whether an X waits for it to close. A
/// reference, so keeping it current doesn't redraw the shell.
private final class SetupDiscardQuestion {
    var wasShowing = false
    var asksAgainOnceClosed = false
}

private struct TerminalAreaReader: View {
    @Environment(\.displayScale) private var displayScale
    @Environment(\.terminalControlsPlacement) private var controlsPlacement
    let onChange: (CGSize, CGFloat) -> Void

    var body: some View {
        GeometryReader { container in
            let area = GhosttyPhoneChromeLayout(
                screenSize: container.size,
                usesRail: controlsPlacement.usesRail
            ).terminalSize
            Color.clear
                .onChange(of: area, initial: true) { _, area in onChange(area, displayScale) }
                .onChange(of: displayScale) { _, scale in onChange(area, scale) }
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
    }
}

private struct RemuxWorkspaceShell: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var model: RemuxRootModel
    let composer: GhosttyComposerModel
    let shortcutStore: ShortcutStore
    @Binding var tailscaleSSHCheckRequest: TailscaleSSHCheckRequest?
    @State private var retainedTerminalID: SavedWorkspace.ID?
    @State private var isSessionSwitcherPresented = false
    @State private var presentedServerID: SavedServer.ID?
    @State private var connectionSetupSheetShowsServerSummary = true
    @State private var isConnectionSetupSheetPresented = false
    @State private var isConfirmingSetupDiscard = false
    @State private var setupDiscardQuestion = SetupDiscardQuestion()
    @State private var lastConnectionSetup = LastConnectionSetup()
    /// Renaming a Herdr core session from Home or a computer's page; the Sessions sheet asks its own.
    @State private var sessionRenamePrompt: TerminalRenamePrompt?
    @State private var sessionRenameName = ""

    var body: some View {
        ZStack {
            activeTerminalLayer
            routeLayer
        }
        .background {
            HerdrNotificationBannerWindow(
                center: model.herdrNotifications,
                shownSources: model.herdrAgentSources(shownSession: selectedTerminalID),
                holdsUnsavedInput: model.connectionSetup != nil,
                onOpen: openHerdrNotification
            )
        }
        .preferredColorScheme(shownTerminalColorScheme)
        .onAppear {
            model.handleAppLifecyclePhase(
                RemuxAppLifecycleProjection(scenePhase: scenePhase).appLifecyclePhase
            )
            if scenePhase == .background {
                composer.stopDictationImmediately()
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            model.handleAppLifecyclePhase(
                RemuxAppLifecycleProjection(scenePhase: newPhase).appLifecyclePhase
            )
            if newPhase == .background {
                composer.stopDictationImmediately()
            }
        }
        .onChange(of: selectedTerminalID) { _, newValue in
            guard let newValue else { return }
            retainedTerminalID = newValue
        }
        .onChange(of: model.activeTerminalScreenEntries.map(\.id)) { _, ids in
            guard !ids.isEmpty else {
                retainedTerminalID = nil
                return
            }

            if let retainedTerminalID, ids.contains(retainedTerminalID) {
                return
            }

            retainedTerminalID = ids[0]
        }
        .onChange(of: model.state) { _, state in
            switch state {
            case .library:
                isSessionSwitcherPresented = false
            case .terminal:
                presentedServerID = nil
            case .loading, .failed:
                isSessionSwitcherPresented = false
                presentedServerID = nil
            }
        }
        .tailscaleSSHCheckAlert(
            request: $tailscaleSSHCheckRequest,
            isActive: !isSessionSwitcherPresented && model.connectionSetup == nil
        )
        .sessionDeleteAlert(
            model.deletePrompt,
            isActive: !isSessionSwitcherPresented && model.connectionSetup == nil,
            answer: model.answerDeletePrompt(agreed:)
        )
        .sheet(
            isPresented: $isSessionSwitcherPresented,
            onDismiss: cancelSessionSetupIfNeeded
        ) {
            SessionSwitcherView(
                projection: SessionSwitcherProjection(
                    snapshot: model.library,
                    activeSessions: model.activeSessions,
                    discoveries: model.sessionDiscoveries,
                    selectedSessionID: selectedTerminalID
                ),
                servers: model.library.servers,
                currentServerID: selectedActiveSession?.target.server.id,
                onSelectActiveSession: model.showActiveSession,
                onResumeSession: { workspaceID in
                    traceSessionOpenTap(workspaceID)
                    Task { await model.connect(to: workspaceID) }
                },
                onResumeAvailableSession: { serverID, locator in
                    Task {
                        await model.connectToDiscoveredSession(locator, on: serverID)
                    }
                },
                rowActions: model.sessionRowActions,
                onRowAction: performSessionRowAction,
                deletePrompt: model.deletePrompt,
                onAnswerDeletePrompt: model.answerDeletePrompt(agreed:),
                isCreatingSession: terminalNewSessionSetup != nil && model.isSetupActionInProgress,
                onCreateSession: model.beginNewWorkspace,
                onCancelCreateSession: model.cancelSetup,
                newSessionContent: {
                    Group {
                        if let setup = terminalNewSessionSetup {
                            connectionSetupView(
                                setup,
                                showsServerSummaryForNewSession: true,
                                isClosing: false,
                                onSave: saveSessionFromTerminal
                            )
                        }
                    }
                },
                onRefresh: model.refreshSessions,
                discoveries: model.sessionDiscoveries,
                herdrPlaces: model.herdrPlaces(of:),
                onSelectHerdrWorkspace: model.openHerdrWorkspace(_:bootID:in:),
                onCreateHerdrWorkspace: model.createHerdrWorkspace(in:),
                herdrWorkspaceRenameField: model.herdrWorkspaceRenameField(_:in:),
                onRenameHerdrWorkspace: model.renameHerdrWorkspace(_:to:bootID:in:),
                herdrWorkspaceCloseConfirmation: model.herdrWorkspaceCloseConfirmation(_:in:),
                onCloseHerdrWorkspace: model.closeHerdrWorkspace(confirmed:in:),
                herdrScreen: model.herdrScreen(of:),
                herdrCoreSpaceRenameField: model.herdrCoreSpaceRenameField(in:),
                onRenameHerdrCoreSpace: model.renameHerdrCoreSpace(to:in:),
                herdrCoreScreen: model.herdrCoreScreen(of:),
                herdrAgents: model.herdrAgents(of:),
                herdrCoreAgentDot: model.herdrCoreAgentDot(ofSession:),
                herdrCoreListedAgentDot: model.herdrCoreAgentDot(of:)
            )
            .remuxSheetPresentationBackground()
            .ghosttyTerminalChromePresentation(model.terminalSettings.theme.terminalChromeColorScheme)
            .tailscaleSSHCheckAlert(
                request: $tailscaleSSHCheckRequest,
                isActive: true
            )
        }
        .sheet(
            isPresented: $isConnectionSetupSheetPresented,
            onDismiss: {
                // Pulled down while the app still means to show it: cancel the setup, as the X does. When the session
                // switcher takes the setup over, the sheet isn't meant to show and the setup carries on there.
                if model.connectionSetup != nil, showsConnectionSetupSheet {
                    model.cancelSetup()
                }
                if model.connectionSetup == nil {
                    lastConnectionSetup.setup = nil
                }
                // A question belongs to the sheet it was asked in.
                setupDiscardQuestion = SetupDiscardQuestion()
            }
        ) {
            connectionSetupSheet
                .tailscaleSSHCheckAlert(
                    request: $tailscaleSSHCheckRequest,
                    isActive: true
                )
        }
        .onChange(of: model.connectionSetup, initial: true) { _, setup in
            if let setup {
                lastConnectionSetup.setup = setup
            }
        }
        .onChange(of: showsConnectionSetupSheet, initial: true) { _, shows in
            guard !shows else {
                isConnectionSetupSheetPresented = true
                return
            }
            // A closing sheet holding a password first redraws its secure fields
            // empty. SwiftUI drops content changes made in the update that
            // dismisses a sheet, so that one is dismissed on the next turn; a
            // sheet without one has nothing to redraw and goes at once.
            guard lastConnectionSetup.setup.map({ holdsSecretText($0.draft) }) ?? false else {
                isConnectionSetupSheetPresented = false
                return
            }
            DispatchQueue.main.async {
                isConnectionSetupSheetPresented = showsConnectionSetupSheet
            }
        }
        .alert(
            "Settings Couldn’t Be Saved",
            isPresented: terminalSettingsSaveFailureIsPresented
        ) {
            Button("OK", role: .cancel) {
                model.dismissTerminalSettingsSaveFailure()
            }
        } message: {
            Text("Your previous settings are still in use. Try again.")
        }
    }

    private var terminalSettingsSaveFailureIsPresented: Binding<Bool> {
        Binding(
            get: { model.terminalSettingsSaveFailed },
            set: { isPresented in
                guard !isPresented else { return }
                model.dismissTerminalSettingsSaveFailure()
            }
        )
    }

    private var showsConnectionSetupSheet: Bool {
        model.connectionSetup != nil && !isSessionSwitcherPresented
    }

    @ViewBuilder
    private var connectionSetupSheet: some View {
        if let setup = model.connectionSetup ?? lastConnectionSetup.setup {
            NavigationStack {
                connectionSetupView(
                    setup,
                    showsServerSummaryForNewSession: connectionSetupSheetShowsServerSummary,
                    isClosing: model.connectionSetup == nil,
                    onSave: saveConnectionSetupSheet
                )
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button {
                            closeConnectionSetup(setup)
                        } label: {
                            Image(systemName: "xmark")
                        }
                        .accessibilityLabel("Cancel")
                        .accessibilityIdentifier("connection.cancel")
                        .disabled(model.isSetupActionInProgress)
                        // On the X, so iOS presents the question from the button that closes the sheet, for a
                        // refused pull too.
                        .confirmationDialog(
                            "Discard Changes?",
                            isPresented: $isConfirmingSetupDiscard,
                            titleVisibility: .visible,
                            presenting: discardMessage(for: setup.mode)
                        ) { _ in
                            Button("Discard", role: .destructive) {
                                model.cancelSetup()
                            }
                            .accessibilityIdentifier("connection.discard")
                            Button("Keep Editing", role: .cancel) {}
                                .accessibilityIdentifier("connection.keep-editing")
                        } message: { message in
                            Text(message)
                        }
                    }
                }
            }
            .presentationDetents(presentationDetents(for: setup.mode))
            .presentationDragIndicator(.visible)
            // A pull closes the sheet as the X does, except while it's connecting, and asks first when something
            // has been entered in a server form. A sheet holding a password closes through the X's path even
            // untouched: that empties the password fields before the sheet goes, and closing with them filled makes
            // iOS offer to save them.
            .interactiveDismissDisabled(
                model.isSetupActionInProgress || asksBeforeDiscarding(setup) || holdsSecretText(setup.draft)
            )
            .onSheetDismissAttempt {
                guard !model.isSetupActionInProgress else { return }
                closeConnectionSetup(setup)
            }
            .onChange(of: isConfirmingSetupDiscard) { _, isAsking in
                setupDiscardQuestion.wasShowing = isAsking
                guard !isAsking, setupDiscardQuestion.asksAgainOnceClosed else { return }
                setupDiscardQuestion.asksAgainOnceClosed = false
                // SwiftUI finishes closing the last question later in this same update, and drops one asked before
                // then.
                DispatchQueue.main.async {
                    if let setup = model.connectionSetup, asksBeforeDiscarding(setup) {
                        isConfirmingSetupDiscard = true
                    }
                }
            }
            .remuxSheetPresentationBackground()
            .alert(
                setupSubmissionIssueTitle(setup.submissionIssue),
                isPresented: setupSubmissionIssueIsPresented(setup.submissionIssue),
                presenting: setup.submissionIssue
            ) { issue in
                setupSubmissionIssueActions(
                    issue,
                    setupSessionID: model.setupSessionID
                )
            } message: { issue in
                Text(setupSubmissionIssueMessage(issue))
            }
        }
    }

    /// What discarding loses, under the question's title, for the forms that ask first. A server form holds a host,
    /// a user and a key or password; a session form holds only a name, so it closes without asking.
    private func discardMessage(for mode: RemuxRootModel.SetupMode) -> String? {
        switch mode {
        case .newServer:
            "The new server won't be saved."
        case .editServer:
            "Your changes to this server won't be saved."
        case .newWorkspace, .editWorkspace:
            nil
        }
    }

    /// Whether closing the setup asks first: something has been entered in a form that asks.
    private func asksBeforeDiscarding(_ setup: RemuxRootModel.ConnectionSetupState) -> Bool {
        setup.hasChanges && discardMessage(for: setup.mode) != nil
    }

    private func holdsSecretText(_ draft: TmuxConnectionDraft) -> Bool {
        !draft.password.isEmpty || !draft.privateKeyPassphrase.isEmpty
    }

    /// The X, and a pull the sheet held: closes the setup, asking first when something has been entered in a server
    /// form. The keyboard goes with the sheet.
    private func closeConnectionSetup(_ setup: RemuxRootModel.ConnectionSetupState) {
        guard !asksBeforeDiscarding(setup) else {
            askToDiscard()
            return
        }
        model.cancelSetup()
    }

    /// Shows the discard question at once, as iOS's own apps do. iOS reports a question closed only once its close
    /// animation has ended, and SwiftUI finishes closing it in the update after that; one asked before then is shown
    /// once it has.
    private func askToDiscard() {
        if isConfirmingSetupDiscard || setupDiscardQuestion.wasShowing {
            setupDiscardQuestion.asksAgainOnceClosed = true
        } else {
            isConfirmingSetupDiscard = true
        }
    }

    private func setupSubmissionIssueIsPresented(
        _ issue: RemuxRootModel.ConnectionSetupState.SubmissionIssue?
    ) -> Binding<Bool> {
        Binding(
            get: {
                guard let issue else { return false }
                return model.connectionSetup?.submissionIssue == issue
            },
            set: { isPresented in
                guard !isPresented, let issue else { return }
                model.dismissSetupSubmissionIssue(issue)
            }
        )
    }

    private func setupSubmissionIssueTitle(
        _ issue: RemuxRootModel.ConnectionSetupState.SubmissionIssue?
    ) -> String {
        switch issue {
        case .hostKeyTrustRequired:
            "Trust This Server?"
        case .verificationFailed, nil:
            "Couldn’t Add Server"
        case .saveFailed:
            "Server Wasn’t Saved"
        }
    }

    @ViewBuilder
    private func setupSubmissionIssueActions(
        _ issue: RemuxRootModel.ConnectionSetupState.SubmissionIssue,
        setupSessionID: UUID?
    ) -> some View {
        switch issue {
        case .hostKeyTrustRequired(let challenge):
            Button("Cancel", role: .cancel) {
                model.dismissSetupSubmissionIssue(issue)
            }
            if challenge.receivedKeyFingerprint != nil {
                Button(challenge.kind == .changed ? "Update Trust" : "Trust Server") {
                    if model.trustNewServerHostKey(
                        challenge,
                        setupSessionID: setupSessionID
                    ) {
                        saveConnectionSetupSheet()
                    }
                }
            }
        case .verificationFailed, .saveFailed:
            Button("OK", role: .cancel) {
                model.dismissSetupSubmissionIssue(issue)
            }
        }
    }

    private func setupSubmissionIssueMessage(
        _ issue: RemuxRootModel.ConnectionSetupState.SubmissionIssue
    ) -> String {
        switch issue {
        case .hostKeyTrustRequired(let challenge):
            sshHostKeyTrustMessage(for: challenge)
        case .verificationFailed(let message):
            message
        case .saveFailed:
            "Your details are still here. Try again."
        }
    }

    private var terminalNewSessionSetup: RemuxRootModel.ConnectionSetupState? {
        guard isSessionSwitcherPresented,
              let setup = model.connectionSetup,
              case .newWorkspace = setup.mode else {
            return nil
        }
        return setup
    }

    private func presentationDetents(
        for mode: RemuxRootModel.SetupMode
    ) -> Set<PresentationDetent> {
        switch mode {
        case .newServer, .editServer:
            [.large]
        case .newWorkspace, .editWorkspace:
            [.medium, .large]
        }
    }

    private func connectionSetupView(
        _ setup: RemuxRootModel.ConnectionSetupState,
        showsServerSummaryForNewSession: Bool,
        isClosing: Bool,
        onSave: @escaping @MainActor () -> Void
    ) -> some View {
        let setupSessionID = model.setupSessionID
        let serverID = setup.mode.existingServerID
        // An edited path, address or account wasn't checked, so the server's last check doesn't describe it.
        let checkedBackends = serverID.flatMap { model.library.server(id: $0) }.map { server in
            Set([SessionBackend.tmux, .herdr].filter { setup.draft.checksSameExecutable(as: server, for: $0) })
        } ?? []
        let discovery = model.sessionDiscovery(for: serverID)
        // New Session on a computer that runs Herdr core uses its link while it shows, as the computer's page does, so
        // it is connected for Start from wherever the sheet opened.
        var coreServerID: SavedServer.ID?
        var kinds = SessionBackend.namedInRemux
        if case .newWorkspace(let id) = setup.mode {
            kinds = model.newSessionKinds(on: id)
            if kinds.contains(.herdrCore) { coreServerID = id }
        }
        return ConnectionSetupView(
            draft: setup.draft,
            validation: setup.validation,
            mode: setup.mode,
            setupSessionID: setupSessionID,
            isActionInProgress: model.isSetupActionInProgress,
            showsServerSummaryForNewSession: showsServerSummaryForNewSession,
            backendProblems: serverID.map { serverID in
                model.discoveryNotices(for: serverID).backendProblems.filter { checkedBackends.contains($0.key) }
            } ?? [:],
            foundExecutables: Dictionary(uniqueKeysWithValues: checkedBackends.compactMap { backend in
                discovery[backend].executablePath.map { (backend, $0) }
            }),
            opensAdvanced: setup.mode.existingServerID.map { serverID in
                model.discoveryNotices(for: serverID).showsBackendProblem(
                    savedBackends: Set(model.library.workspaces(for: serverID).map(\.backend))
                )
            } ?? false,
            isClosing: isClosing,
            onChange: model.updateDraft,
            onConnect: onSave,
            publicKeyInstallTarget: { draft in
                try model.publicKeyInstallTarget(for: draft)
            },
            preflightPublicKeyInstallation: { draft in
                try await model.preflightPublicKeyInstallation(
                    draft,
                    setupSessionID: setupSessionID
                )
            },
            appendPublicKey: { draft, password in
                try await model.appendPublicKey(
                    draft,
                    password: password,
                    setupSessionID: setupSessionID
                )
            },
            verifyPublicKeyInstallation: { draft in
                try await model.verifyPublicKeyInstallation(
                    draft,
                    setupSessionID: setupSessionID
                )
            },
            trustSetupHostKey: { challenge in
                try model.trustSetupHostKey(
                    challenge,
                    setupSessionID: setupSessionID
                )
            },
            newSessionKinds: kinds,
            herdrCoreStart: coreServerID.map(model.herdrCoreNewSessionStart(on:)),
            herdrCoreStartFailure: setup.startFailure
        )
        .task(id: coreServerID) {
            guard let coreServerID else { return }
            await model.holdHerdrCore(on: coreServerID)
        }
    }

    private func saveConnectionSetupSheet() {
        let saving = model.submitSetup()
        Task {
            if let serverID = await saving.value {
                presentedServerID = serverID
            }
        }
    }

    private func saveSessionFromTerminal() {
        let saving = model.submitSetup()
        Task {
            _ = await saving.value
            if model.connectionSetup == nil {
                isSessionSwitcherPresented = false
            }
        }
    }

    /// The banner's window has closed whatever was presented; the sheet this shell keeps state for
    /// follows. A server or session form being filled in never gets here: its typing is kept.
    private func openHerdrNotification(_ banner: HerdrNotificationPolicy.Banner) {
        isSessionSwitcherPresented = false
        model.openHerdrNotification(banner)
    }

    private func cancelSessionSetupIfNeeded() {
        guard let mode = model.connectionSetup?.mode,
              case .newWorkspace = mode else { return }
        model.cancelSetup()
    }

    private var selectedTerminalID: SavedWorkspace.ID? {
        guard case .terminal(let id) = model.state else {
            return nil
        }

        return id
    }

    /// Only the terminal on screen sets the window's appearance. Terminals stay
    /// alive behind Home, which follows the system appearance.
    private var shownTerminalColorScheme: ColorScheme? {
        guard let selectedTerminalID else { return nil }
        return model.activeTerminalScreenEntries
            .first { $0.id == selectedTerminalID }?
            .presentation.terminalTheme.terminalChromeColorScheme
    }

    private var visibleTerminalID: SavedWorkspace.ID? {
        selectedTerminalID ?? retainedTerminalID ?? model.activeTerminalScreenEntries.first?.id
    }

    private var selectedActiveSession: ActiveTerminalSession? {
        guard let selectedTerminalID else { return nil }
        return model.activeSessions.first { $0.id == selectedTerminalID }
    }

    private var activeTerminalLayer: some View {
        ZStack {
            ForEach(model.activeTerminalScreenEntries) { entry in
                let isSelected = selectedTerminalID == entry.id
                let isVisible = visibleTerminalID == entry.id
                ActiveTerminalSessionView(
                    entry: entry,
                    isSelected: isSelected,
                    reveal: model.terminalReveal.flatMap { $0.session == entry.id ? $0.count : nil },
                    isAppSheetPresented: (isSessionSwitcherPresented || model.connectionSetup != nil)
                        && isSelected,
                    composer: composer,
                    shortcutStore: shortcutStore,
                    onReconnect: {
                        model.reconnectActiveSession(entry.id, source: .manualButton)
                    },
                    onCloseSession: {
                        model.disconnectActiveSession(entry.id)
                    },
                    onRestartSession: entry.runtime.canRestart ? {
                        model.reconnectActiveSession(entry.id, source: .restart)
                    } : nil,
                    onUpdateCredentials: {
                        Task {
                            await model.beginCredentialRepair(for: entry.id)
                        }
                    },
                    onEditServer: {
                        Task {
                            await model.beginServerRepair(for: entry.id)
                        }
                    },
                    onTrustHostKey: {
                        model.trustHostKeyAndReconnect(entry.id)
                    },
                    onShowSessions: {
                        isSessionSwitcherPresented = true
                    },
                    onShowLibrary: {
                        // The terminal gives up the keyboard once Home replaces it, as the screen decides;
                        // a resign here as well would be taken back while the terminal is still on screen.
                        Task { await model.showLibrary() }
                    },
                    waitingAgentStatus: { model.waitingAgentStatus }
                )
                .id(entry.instanceID)
                .opacity(isVisible ? 1 : 0)
                .allowsHitTesting(isSelected)
                .accessibilityHidden(!isSelected)
                .zIndex(isVisible ? 1 : 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // A terminal's area, read from the container a terminal's screen reads its own from, whatever is on screen.
        .background {
            TerminalAreaReader { size, scale in
                model.updateTerminalArea(size: size, scale: scale)
            }
        }
        .readsTerminalControlsPlacement()
    }

    @ViewBuilder
    private var routeLayer: some View {
        switch model.state {
        case .library:
            libraryStack

        case .terminal(let id):
            if !model.activeSessions.contains(where: { $0.id == id }) {
                libraryStack
            }

        case .loading, .failed:
            EmptyView()
        }
    }

    private var libraryStack: some View {
        NavigationStack {
            ConnectionLibraryView(
                snapshot: model.library,
                isOffline: model.isOffline,
                onShowHome: model.retryUnavailableServers,
                onRefreshHome: model.refreshHome,
                onLeavePage: model.cancelPendingSessionRetry,
                sessionRetry: model.pendingSessionRetry,
                activeSessions: model.activeSessions,
                discoveries: model.sessionDiscoveries,
                terminalSettings: terminalSettingsBinding,
                shortcutStore: shortcutStore,
                presentedServerID: $presentedServerID,
                onAddServer: model.beginNewServer,
                onAddWorkspace: { serverID, showsServerSummary in
                    connectionSetupSheetShowsServerSummary = showsServerSummary
                    _ = model.beginNewWorkspace(for: serverID)
                },
                onEditServer: { serverID in
                    Task { await model.beginEditServer(serverID: serverID) }
                },
                onConnect: { workspaceID in
                    traceSessionOpenTap(workspaceID)
                    Task { await model.connect(to: workspaceID) }
                },
                onConnectAvailableSession: { serverID, locator in
                    Task {
                        await model.connectToDiscoveredSession(locator, on: serverID)
                    }
                },
                onRefreshServerSessions: { serverID in
                    await model.refreshSessionsAndWait(for: serverID)
                },
                onHoldHerdrCore: { serverID in
                    await model.holdHerdrCore(on: serverID)
                },
                onTrustDiscoveryHostKey: model.trustSessionDiscoveryHostKey,
                onShowActiveSession: { workspaceID in
                    GhosttyRuntimeTrace.flowBegin(
                        sessionShowFlowID(workspaceID),
                        event: "ui.tap.activeSession",
                        fields: ["workspaceID": workspaceID.uuidString]
                    )
                    model.showActiveSession(workspaceID)
                },
                rowActions: model.sessionRowActions,
                onRowAction: performSessionRowAction,
                herdrAgents: model.herdrAgents(of:),
                herdrCoreAgents: model.herdrCoreAgents,
                onOpenHerdrAgent: model.openHerdrAgent,
                onPinHerdrCoreAgent: { entry, pinned in
                    guard case .computer(let serverID) = entry.session.id else { return }
                    model.pinHerdrCoreAgent(entry.agent.paneID, on: serverID, pinned)
                },
                onMoveServers: model.moveServers,
                onDeleteServer: { serverID in
                    Task { await model.deleteServer(serverID) }
                }
            )
        }
        .onChange(of: model.pendingSessionRetry?.message) { _, message in
            if let message { AccessibilityNotification.Announcement(message).post() }
        }
        .terminalRenameAlert($sessionRenamePrompt, name: $sessionRenameName)
        .zIndex(2)
        .alert("Server Order Couldn’t Be Saved", isPresented: Binding(
            get: { model.serverOrderSaveFailed },
            set: { if !$0 { model.dismissServerOrderSaveFailure() } }
        )) {
            Button("Retry", action: model.retryServerOrderSave)
            Button("Cancel", role: .cancel, action: model.dismissServerOrderSaveFailure)
        } message: {
            Text("Your order is still shown, but may be lost when you close Remux. Try saving it again.")
        }
    }

    /// A session row's action, in any list (`SessionRowActions`). Disconnect takes the row out with no animation, as
    /// the list's own would play over the change of screen. Rename here is Home's and a computer's page's; the
    /// Sessions sheet asks for the name itself.
    private func performSessionRowAction(_ action: SessionRowAction, on row: SessionRow) {
        switch action {
        case .disconnect:
            guard let id = model.openSession(row.session)?.id else { return }
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                model.disconnectActiveSession(id)
            }
        case .edit:
            guard let id = row.saved else { return }
            Task { await model.beginEditWorkspace(serverID: row.session.serverID, workspaceID: id) }
        case .rename:
            guard let id = model.openSession(row.session)?.id,
                  let field = model.herdrCoreSpaceRenameField(in: id)
            else { return }
            sessionRenameName = field.name
            sessionRenamePrompt = TerminalRenamePrompt(
                title: "Rename Session", placeholder: field.placeholder, allowsEmpty: field.allowsEmpty
            ) { name in model.renameHerdrCoreSpace(to: name, in: id) }
        case .remove:
            guard let id = row.saved ?? model.openSession(row.session)?.id else { return }
            Task { await model.removeSession(id) }
        case .delete:
            Task { await model.askToDelete(row.session) }
        }
    }

    private var terminalSettingsBinding: Binding<TerminalSettings> {
        Binding(
            get: { model.terminalSettings },
            set: { settings in
                Task {
                    await model.updateTerminalSettings { current in
                        current = settings
                    }
                }
            }
        )
    }

    private func traceSessionOpenTap(_ workspaceID: SavedWorkspace.ID) {
        var fields = ["workspaceID": workspaceID.uuidString]
        if let workspace = model.library.workspace(id: workspaceID) {
            fields["session"] = workspace.sessionName
            if let server = model.library.server(id: workspace.serverID) {
                fields["server"] = server.displayName
                fields["host"] = server.host
            }
        }

        GhosttyRuntimeTrace.flowBegin(
            sessionOpenFlowID(workspaceID),
            event: "ui.tap.session",
            fields: fields
        )
    }

    private func sessionOpenFlowID(_ workspaceID: SavedWorkspace.ID) -> String {
        "session.open.\(workspaceID.uuidString)"
    }

    private func sessionShowFlowID(_ workspaceID: SavedWorkspace.ID) -> String {
        "session.show.\(workspaceID.uuidString)"
    }

}

private extension View {
    func tailscaleSSHCheckAlert(
        request: Binding<TailscaleSSHCheckRequest?>,
        isActive: Bool
    ) -> some View {
        modifier(
            TailscaleSSHCheckAlertModifier(
                request: request,
                isActive: isActive
            )
        )
    }
}

private struct TailscaleSSHCheckAlertModifier: ViewModifier {
    @Binding var request: TailscaleSSHCheckRequest?
    @State private var browserRequest: TailscaleSSHCheckRequest?
    let isActive: Bool

    func body(content: Content) -> some View {
        content.alert(
            "Verify Tailscale SSH",
            isPresented: isPresented,
            presenting: request
        ) { request in
            Button("Open Browser") {
                browserRequest = request
            }
            Button("Cancel Connection", role: .cancel) {
                request.cancel()
            }
        } message: { _ in
            Text(
                "Tailscale requires verification for this SSH connection. " +
                "Complete it in your browser, then return to Remux."
            )
        }
        .sheet(item: $browserRequest) { request in
            TailscaleSSHVerificationBrowser(
                verificationURL: request.challenge.verificationURL
            )
            .ignoresSafeArea()
            .accessibilityIdentifier("tailscale-check.browser")
        }
        .onChange(of: request) { _, currentRequest in
            guard let browserRequest, browserRequest != currentRequest else { return }
            self.browserRequest = nil
        }
    }

    private var isPresented: Binding<Bool> {
        Binding(
            get: { isActive && request != nil && browserRequest == nil },
            set: { _ in }
        )
    }
}

private struct TailscaleSSHVerificationBrowser: UIViewControllerRepresentable {
    let verificationURL: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: verificationURL)
        controller.dismissButtonStyle = .done
        return controller
    }

    func updateUIViewController(
        _ uiViewController: SFSafariViewController,
        context: Context
    ) {
    }
}

struct RemuxAppLifecycleProjection: Equatable {
    let scenePhase: ScenePhase
    let appLifecyclePhase: GhosttyAppLifecyclePhase

    init(scenePhase: ScenePhase) {
        self.scenePhase = scenePhase
        switch scenePhase {
        case .active:
            self.appLifecyclePhase = .active
        case .inactive:
            self.appLifecyclePhase = .inactive
        case .background:
            self.appLifecyclePhase = .background
        @unknown default:
            self.appLifecyclePhase = .inactive
        }
    }
}

private struct ActiveTerminalSessionView: View {
    let entry: ActiveTerminalScreenEntry
    let isSelected: Bool
    /// Changes each time a person is taken to an agent in this session (`RemuxRootModel.terminalReveal`); nil while
    /// the last one was elsewhere.
    let reveal: UInt64?
    let isAppSheetPresented: Bool
    let composer: GhosttyComposerModel
    let shortcutStore: ShortcutStore
    let onReconnect: () -> Void
    let onCloseSession: () -> Void
    /// Nil for a session Remux can't start again.
    let onRestartSession: (() -> Void)?
    let onUpdateCredentials: () -> Void
    let onEditServer: () -> Void
    let onTrustHostKey: () -> Void
    let onShowSessions: () -> Void
    let onShowLibrary: () -> Void
    let waitingAgentStatus: () -> TerminalAgentStatus?

    @StateObject private var previewSession: TerminalPreviewSession

    init(
        entry: ActiveTerminalScreenEntry,
        isSelected: Bool,
        reveal: UInt64?,
        isAppSheetPresented: Bool,
        composer: GhosttyComposerModel,
        shortcutStore: ShortcutStore,
        onReconnect: @escaping () -> Void,
        onCloseSession: @escaping () -> Void,
        onRestartSession: (() -> Void)?,
        onUpdateCredentials: @escaping () -> Void,
        onEditServer: @escaping () -> Void,
        onTrustHostKey: @escaping () -> Void,
        onShowSessions: @escaping () -> Void,
        onShowLibrary: @escaping () -> Void,
        waitingAgentStatus: @escaping () -> TerminalAgentStatus?
    ) {
        self.entry = entry
        self.isSelected = isSelected
        self.reveal = reveal
        self.isAppSheetPresented = isAppSheetPresented
        self.composer = composer
        self.shortcutStore = shortcutStore
        self.onReconnect = onReconnect
        self.onCloseSession = onCloseSession
        self.onRestartSession = onRestartSession
        self.onUpdateCredentials = onUpdateCredentials
        self.onEditServer = onEditServer
        self.onTrustHostKey = onTrustHostKey
        self.onShowSessions = onShowSessions
        self.onShowLibrary = onShowLibrary
        self.waitingAgentStatus = waitingAgentStatus
        _previewSession = StateObject(
            wrappedValue: TerminalPreviewSession(
                client: entry.terminalPreviewClientFactory(),
                serverDisplayName: entry.runtime.target.server.displayName
            )
        )
    }

    var body: some View {
        ZStack {
            switch entry.runtime {
            case .tmux(let model):
                screen(model.terminalScreenAdapter)
            case .herdr(let model):
                screen(model.terminalScreenAdapter)
            case .herdrCore(let model):
                screen(model.terminalScreenAdapter)
            }

            if previewSession.isPresented {
                TerminalPreviewView(
                    session: previewSession,
                    terminalTheme: entry.presentation.terminalTheme
                )
                .zIndex(1)
            }
        }
        .onChange(of: reveal) { _, reveal in
            if reveal != nil { previewSession.close() }
        }
    }

    private func screen<Model: GhosttyTerminalScreenModeling>(_ model: Model) -> some View {
        GhosttySurfaceScreen(
            model: model,
            presentation: entry.presentation,
            isSelected: isSelected,
            composer: composer,
            isTerminalCovered: isAppSheetPresented || previewSession.isPresented,
            shortcutStore: shortcutStore,
            attachmentTransferServiceFactory: entry.attachmentTransferServiceFactory,
            onPreviewSelection: previewSelectionHandler,
            onReconnect: onReconnect,
            onCloseSession: onCloseSession,
            onRestartSession: onRestartSession,
            onShowSessions: onShowSessions,
            onShowLibrary: onShowLibrary,
            waitingAgentStatus: waitingAgentStatus,
            onUpdateCredentials: onUpdateCredentials,
            onEditServer: onEditServer,
            onTrustHostKey: onTrustHostKey
        )
    }

    /// A preview resolves a relative path in the directory of the pane it was printed in.
    private var previewSelectionHandler: ((UUID, TerminalPreviewCandidate) -> Void)? {
        guard previewSession.canOpenPreview else { return nil }
        let runtime = entry.runtime
        return { [previewSession] surfaceID, candidate in
            previewSession.open(
                candidate,
                resolvingPathWith: runtime.terminalPreviewPathResolver(
                    for: candidate,
                    from: surfaceID
                )
            )
        }
    }
}

/// What deleting a server removes, worded for the confirmation that comes before it. Mirrors
/// `RemuxRootModel.deleteServer`: the server's saved sessions always go; its sign-in goes only when no
/// other server shares it. Remux only ever detaches from sessions, so they keep running on the server.
struct ServerDeletionConfirmation: Equatable {
    let title: String
    let message: String

    init(server: SavedServer, snapshot: ConnectionLibrarySnapshot) {
        title = "Delete \u{201C}\(server.displayName)\u{201D}?"

        var sentences: [String] = []
        let sessionCount = snapshot.workspaces.filter { $0.serverID == server.id }.count
        switch sessionCount {
        case 0:
            break
        case 1:
            sentences.append("Its saved session is removed from Remux.")
        default:
            sentences.append("Its \(sessionCount) saved sessions are removed from Remux.")
        }

        let sharesSignIn = snapshot.servers.contains {
            $0.id != server.id && $0.identityID == server.identityID
        }
        if !sharesSignIn {
            switch snapshot.identity(id: server.identityID)?.authenticationKind {
            case .privateKey:
                sentences.append(
                    "Its private key is deleted from this device. If Remux generated it, there is no other copy."
                )
            case .password:
                sentences.append("Its saved password is deleted.")
            case .some(.none), nil:
                break
            }
        }

        sentences.append("Sessions on the server keep running.")
        message = sentences.joined(separator: " ")
    }
}

private struct ConnectionLibraryView: View {
    @Environment(\.displayScale) private var displayScale
    private static let collapsedConnectedSessionCount = 3
    private static let collapsedRecentSessionCount = 5

    let snapshot: ConnectionLibrarySnapshot
    let isOffline: Bool
    let onShowHome: () -> Void
    let onRefreshHome: @MainActor () -> Void
    let onLeavePage: () -> Void
    let sessionRetry: RemuxRootModel.SessionRetry?
    let activeSessions: [ActiveTerminalSession]
    let discoveries: [SavedServer.ID: ServerSessionDiscovery]
    @Binding var terminalSettings: TerminalSettings
    let shortcutStore: ShortcutStore
    @Binding var presentedServerID: SavedServer.ID?
    let onAddServer: () -> Void
    let onAddWorkspace: (SavedServer.ID, Bool) -> Void
    let onEditServer: (SavedServer.ID) -> Void
    let onConnect: (SavedWorkspace.ID) -> Void
    let onConnectAvailableSession: (SavedServer.ID, SessionLocator) -> Void
    let onRefreshServerSessions: (SavedServer.ID) async -> Void
    /// Keeps the server's Herdr core sessions listed as they change, until the calling task is cancelled.
    let onHoldHerdrCore: (SavedServer.ID) async -> Void
    let onTrustDiscoveryHostKey: (SSHHostKeyTrustChallenge) -> Void
    let onShowActiveSession: (SavedWorkspace.ID) -> Void
    /// What a session's row offers (`SessionRowActions`), and what doing one does.
    let rowActions: (SessionRow) -> SessionRowActions
    let onRowAction: (SessionRowAction, SessionRow) -> Void
    /// An open Herdr session's agents, which Home follows as they change.
    let herdrAgents: (SavedWorkspace.ID) -> HerdrAgentPresentation?
    /// The agents of each computer whose Herdr core link something holds, which Home follows as they change: Home shows
    /// those of a computer with a core session open (`HerdrCoreAgentStore.computers(openIn:)`), a computer's page its
    /// own, for which it holds the link (`HerdrCoreAgentStore.dot(of:on:)`).
    let herdrCoreAgents: HerdrCoreAgentStore
    /// Opens an agent from a list: a Herdr session at its pane, a core agent at its terminal.
    let onOpenHerdrAgent: (SessionAgentsProjection.Session, HerdrAgentPresentation.Agent) -> Void
    /// Pins a core agent, or unpins it.
    let onPinHerdrCoreAgent: (SessionAgentsProjection.Entry, Bool) -> Void
    let onMoveServers: (IndexSet, Int) -> Void
    let onDeleteServer: (SavedServer.ID) -> Void

    @State private var showsAgents = false
    @State private var showsAllConnectedSessions = false
    @State private var showsAllRecentSessions = false
    @State private var serverEditMode: EditMode = .inactive
    @State private var serverPendingDeletion: SavedServer?

    var body: some View {
        let sessionProjection = SessionSwitcherProjection(
            snapshot: snapshot,
            activeSessions: activeSessions,
            discoveries: discoveries,
            selectedSessionID: nil
        )

        let coreComputers = herdrCoreAgents.computers(openIn: activeSessions)
        let agents = SessionAgentsProjection(
            activeSessions: sessionProjection.activeSessions,
            agents: herdrAgents,
            computers: coreComputers
        )

        Group {
            if snapshot.servers.isEmpty {
                LibraryEmptyState(onAddServer: onAddServer)
            } else {
                List {
                    agentsSection(agents)
                    activeSessionsSection(coreComputers)
                    recentSessionsSection(coreComputers)
                    serversSection(sessionProjection: sessionProjection)
                }
                .listStyle(.insetGrouped)
                .environment(\.editMode, $serverEditMode)
                .animation(.default, value: agents.homeEntries.map(\.id))
                .refreshable { onRefreshHome() }
                .accessibilityIdentifier("library.list")
            }
        }
        .alert(
            serverPendingDeletion.map { ServerDeletionConfirmation(server: $0, snapshot: snapshot).title } ?? "",
            isPresented: Binding(
                get: { serverPendingDeletion != nil },
                set: { if !$0 { serverPendingDeletion = nil } }
            ),
            presenting: serverPendingDeletion
        ) { server in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                onDeleteServer(server.id)
            }
        } message: { server in
            Text(ServerDeletionConfirmation(server: server, snapshot: snapshot).message)
        }
        .libraryHomeGroupedScrollBackground()
        .task(id: terminalRendererWarmupID) {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            GhosttyKitRuntime.prewarmTerminalRenderer(terminalSettings: terminalSettings, scale: displayScale)
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if isOffline { OfflineNotice() }
        }
        .navigationTitle("Home")
        .onAppear(perform: onShowHome)
        .onDisappear(perform: onLeavePage)
        .onChange(of: snapshot.servers.count) { _, count in
            if count < 2 { serverEditMode = .inactive }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                NavigationLink {
                    TerminalSettingsView(
                        settings: $terminalSettings,
                        shortcutStore: shortcutStore
                    )
                } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityIdentifier("library.settings")
            }

            ToolbarItemGroup(placement: .topBarTrailing) {
                Button(action: onAddServer) {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add Server")
                .accessibilityIdentifier("library.add-server")
            }
        }
        .navigationDestination(isPresented: $showsAgents) {
            SessionAgentsList(projection: agents, onOpen: openAgent, onPin: onPinHerdrCoreAgent)
        }
        .navigationDestination(isPresented: presentedServerIsActive) {
            if let presentedServerID,
               let server = snapshot.server(id: presentedServerID) {
                serverDetail(
                    for: server,
                    availableSessions: sessionProjection.availableSessions(on: server.id)
                )
            }
        }
    }

    private var presentedServerIsActive: Binding<Bool> {
        Binding(
            get: { presentedServerID != nil },
            set: { isActive in
                if !isActive {
                    presentedServerID = nil
                }
            }
        )
    }

    private var terminalRendererWarmupID: String {
        [
            terminalSettings.theme.rawValue,
            terminalSettings.fontSize.map(String.init(describing:)) ?? "default",
            String(describing: displayScale),
        ].joined(separator: ":")
    }

    /// The agents of the open Herdr sessions, above the sessions themselves: an agent that needs the user is
    /// what they came for. Without agents the section isn't there.
    @ViewBuilder
    private func agentsSection(_ agents: SessionAgentsProjection) -> some View {
        if !agents.entries.isEmpty {
            Section {
                SessionAgentsHomeRows(projection: agents, onOpen: openAgent, onPin: onPinHerdrCoreAgent) {
                    showsAgents = true
                }
            } header: {
                LibraryHomeSectionHeader("Agents")
            }
        }
    }

    private func openAgent(_ session: SessionAgentsProjection.Session, _ agent: HerdrAgentPresentation.Agent) {
        onOpenHerdrAgent(session, agent)
    }

    /// The rows' dots come from `coreComputers`, as the Agents section's agents do.
    @ViewBuilder
    private func activeSessionsSection(_ coreComputers: [SavedServer.ID: HerdrCoreAgentStore.Computer]) -> some View {
        if !sortedActiveSessions.isEmpty {
            Section {
                ForEach(visibleConnectedSessions) { session in
                    let row = SessionRow(
                        session: RemoteSessionIdentity(serverID: session.target.server.id, locator: session.target.locator),
                        saved: session.id,
                        editsForm: false
                    )
                    Button {
                        onShowActiveSession(session.id)
                    } label: {
                        ActiveSessionLibraryRow(
                            session: session,
                            isOffline: isOffline,
                            agentDot: coreComputers[session.target.server.id]?.dot(of: session.target.workspace.core)
                        )
                        .accessibilityIdentifier("library.active-session.show")
                    }
                    .buttonStyle(.plain)
                    .sessionRowActions(rowActions(row)) { onRowAction($0, row) }
                    .libraryHomeListRowSurface()
                }

                if sortedActiveSessions.count > Self.collapsedConnectedSessionCount {
                    Button {
                        withAnimation(.snappy) {
                            showsAllConnectedSessions.toggle()
                        }
                    } label: {
                        SessionListExpandLabel(isExpanded: showsAllConnectedSessions, nameInset: librarySessionNameInset)
                    }
                    .accessibilityIdentifier("library.connected-sessions.toggle")
                    .libraryHomeListRowSurface()
                }
            } header: {
                LibraryHomeSectionHeader("Active Sessions")
            }
        }
    }

    @ViewBuilder
    private func recentSessionsSection(_ coreComputers: [SavedServer.ID: HerdrCoreAgentStore.Computer]) -> some View {
        if !recentWorkspaces.isEmpty {
            Section {
                ForEach(visibleRecentWorkspaces) { workspace in
                    if let server = snapshot.server(id: workspace.serverID) {
                        let unavailableReason = discoveries[server.id]?.unavailableReason(of: workspace.locator)
                        Button {
                            onConnect(workspace.id)
                        } label: {
                            SessionLibraryRow(
                                server: server,
                                workspace: workspace,
                                runtimeState: nil,
                                subtitleMode: .serverAndLastOpened,
                                retry: sessionRetry?.matching(recentRow(workspace).session),
                                unavailableReason: unavailableReason,
                                agentDot: coreComputers[server.id]?.dot(of: workspace.core)
                            )
                            .accessibilityIdentifier("library.session.resume")
                        }
                        .buttonStyle(.plain)
                        .disabled(unavailableReason != nil)
                        .sessionRowActions(rowActions(recentRow(workspace))) { onRowAction($0, recentRow(workspace)) }
                        .libraryHomeListRowSurface()
                    }
                }

                if recentWorkspaces.count > Self.collapsedRecentSessionCount {
                    Button {
                        withAnimation(.snappy) {
                            showsAllRecentSessions.toggle()
                        }
                    } label: {
                        SessionListExpandLabel(isExpanded: showsAllRecentSessions, nameInset: librarySessionNameInset)
                    }
                    .accessibilityIdentifier("library.recent-sessions.toggle")
                    .libraryHomeListRowSurface()
                }
            } header: {
                LibraryHomeSectionHeader("Recent Sessions")
            }
        }
    }

    private func serversSection(
        sessionProjection: SessionSwitcherProjection
    ) -> some View {
        Section {
            ForEach(snapshot.servers) { server in
                let workspaces = visibleWorkspaces(for: server.id)
                let available = sessionProjection.availableSessions(on: server.id)
                let discovery = discoveries[server.id] ?? .idle
                let latest = workspaces.first
                let latestUnavailableReason = latest.flatMap {
                    discoveries[server.id]?.unavailableReason(of: $0.locator)
                }

                NavigationLink {
                    serverDetail(for: server, availableSessions: available)
                } label: {
                    ServerLibraryRow(
                        server: server,
                        summary: ServerSessionList.homeSummary(
                            saved: workspaces,
                            found: available,
                            connected: connectedSessionCount(for: server.id),
                            discovery: discovery,
                            isOffline: isOffline
                        ),
                        status: isOffline ? nil : discovery.notices.homeStatus,
                        checking: !isOffline && discovery.isLoading && workspaces.isEmpty && available.isEmpty
                    )
                    .padding(.vertical, 4)
                }
                .accessibilityIdentifier("library.server.row")
                .contextMenu {
                    Button {
                        beginNewWorkspace(
                            for: server.id,
                            showsServerSummary: true
                        )
                    } label: {
                        Label("New Session", systemImage: "plus")
                    }

                    if let latest {
                        Button {
                            onConnect(latest.id)
                        } label: {
                            Label("Resume Latest", systemImage: "play.fill")
                        }
                        .disabled(latestUnavailableReason != nil)
                    }

                    Button {
                        onEditServer(server.id)
                    } label: {
                        Label("Edit Server", systemImage: "pencil")
                    }

                    Button(role: .destructive) {
                        serverPendingDeletion = server
                    } label: {
                        Label("Delete Server", systemImage: "trash")
                    }
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button("Delete", role: .destructive) {
                        serverPendingDeletion = server
                    }
                    .tint(.red)

                    // A swipe action can't be disabled, so it isn't offered for a session that can't open.
                    if let latest, latestUnavailableReason == nil {
                        Button("Resume") {
                            onConnect(latest.id)
                        }
                        .tint(.accentColor)
                    }
                }
                .swipeActions(edge: .leading) {
                    Button("New Session") {
                        beginNewWorkspace(
                            for: server.id,
                            showsServerSummary: true
                        )
                    }
                    .tint(.accentColor)
                }
                .libraryHomeListRowSurface()
            }
            .onMove(perform: onMoveServers)
        } header: {
            HStack {
                LibraryHomeSectionHeader("Servers")
                Spacer()
                if snapshot.servers.count > 1 {
                    Button {
                        withAnimation {
                            serverEditMode = serverEditMode.isEditing ? .inactive : .active
                        }
                    } label: {
                        Text(serverEditMode.isEditing ? "Done" : "Reorder")
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .font(.subheadline)
                    .textCase(nil)
                    .accessibilityLabel(serverEditMode.isEditing ? "Done Reordering Servers" : "Reorder Servers")
                    .accessibilityIdentifier("library.servers.edit")
                }
            }
        }
    }

    private var sortedActiveSessions: [ActiveTerminalSession] {
        RemuxActiveSessionCollection.sortedForDisplay(activeSessions)
    }

    private func recentRow(_ workspace: SavedWorkspace) -> SessionRow {
        SessionRow(
            session: RemoteSessionIdentity(serverID: workspace.serverID, locator: workspace.locator),
            saved: workspace.id,
            isRecent: true
        )
    }

    private var visibleConnectedSessions: [ActiveTerminalSession] {
        guard !showsAllConnectedSessions else { return sortedActiveSessions }
        return Array(sortedActiveSessions.prefix(Self.collapsedConnectedSessionCount))
    }

    private var activeWorkspaceIDs: Set<SavedWorkspace.ID> {
        Set(activeSessions.map(\.id))
    }

    private var recentWorkspaces: [SavedWorkspace] {
        snapshot.recentWorkspaces(excluding: activeWorkspaceIDs).filter {
            SessionReconciliation.includesSavedWorkspace(
                $0,
                discoveries: discoveries
            )
        }
    }

    private var visibleRecentWorkspaces: [SavedWorkspace] {
        guard !showsAllRecentSessions else { return recentWorkspaces }
        return Array(recentWorkspaces.prefix(Self.collapsedRecentSessionCount))
    }

    private func connectedSessionCount(for serverID: SavedServer.ID) -> Int {
        activeSessions.filter {
            $0.target.server.id == serverID
                && TerminalRuntimeStateProjection.isRootVisibleConnected($0.runtimeState)
        }.count
    }

    private func visibleWorkspaces(for serverID: SavedServer.ID) -> [SavedWorkspace] {
        snapshot.workspaces(for: serverID).filter { workspace in
            activeWorkspaceIDs.contains(workspace.id)
                || SessionReconciliation.includesSavedWorkspace(
                    workspace,
                    discoveries: discoveries
                )
        }
    }

    private func serverDetail(
        for server: SavedServer,
        availableSessions: [AvailableSessionSwitcherItem]
    ) -> some View {
        ServerDetailView(
            server: server,
            isOffline: isOffline,
            sessionRetry: sessionRetry,
            workspaces: visibleWorkspaces(for: server.id),
            activeSessions: activeSessions.filter { $0.target.server.id == server.id },
            discovery: discoveries[server.id] ?? .idle,
            notices: (discoveries[server.id] ?? .idle).notices,
            availableSessions: availableSessions,
            onAddWorkspace: { serverID in
                beginNewWorkspace(
                    for: serverID,
                    showsServerSummary: false
                )
            },
            onEditServer: onEditServer,
            onConnect: onConnect,
            onShowActiveSession: onShowActiveSession,
            onConnectAvailableSession: onConnectAvailableSession,
            onRefreshSessions: onRefreshServerSessions,
            onHoldHerdrCore: onHoldHerdrCore,
            onTrustHostKey: onTrustDiscoveryHostKey,
            rowActions: rowActions,
            onRowAction: onRowAction,
            agentDot: { herdrCoreAgents.dot(of: $0.locator.core, on: $0.serverID) }
        )
        .onDisappear(perform: onLeavePage)
    }

    private func beginNewWorkspace(
        for serverID: SavedServer.ID,
        showsServerSummary: Bool
    ) {
        onAddWorkspace(serverID, showsServerSummary)
    }
}

private extension View {
    @ViewBuilder
    func connectionSetupListRowSurface(usesLibraryChrome: Bool) -> some View {
        if usesLibraryChrome {
            remuxAppListRowSurface()
        } else {
            listRowBackground(Color.clear)
                .listRowSeparatorTint(TerminalSelectionSheetPalette.stroke)
        }
    }

    @ViewBuilder
    func connectionSetupChrome(usesLibraryChrome: Bool) -> some View {
        if usesLibraryChrome {
            remuxAppGroupedScrollBackground()
        } else {
            scrollContentBackground(.hidden)
        }
    }
}

private struct LibraryHomeSectionHeader: View {
    private let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(LibraryHomePalette.sectionHeader)
            .textCase(nil)
    }
}

/// A computer's page: one list of every session on the computer (`ServerSessionList`), with a search field at the
/// bottom and, while the sessions are of more than one kind, a filter beside it that narrows the list to one kind.
private struct ServerDetailView: View {
    let server: SavedServer
    let isOffline: Bool
    let sessionRetry: RemuxRootModel.SessionRetry?
    /// The sessions this phone opened, newest first.
    let workspaces: [SavedWorkspace]
    let activeSessions: [ActiveTerminalSession]
    let discovery: ServerSessionDiscovery
    let notices: ServerDiscoveryNotices
    /// The rest of the computer's sessions, by name.
    let availableSessions: [AvailableSessionSwitcherItem]
    let onAddWorkspace: (SavedServer.ID) -> Void
    let onEditServer: (SavedServer.ID) -> Void
    let onConnect: (SavedWorkspace.ID) -> Void
    let onShowActiveSession: (SavedWorkspace.ID) -> Void
    let onConnectAvailableSession: (SavedServer.ID, SessionLocator) -> Void
    let onRefreshSessions: (SavedServer.ID) async -> Void
    let onHoldHerdrCore: (SavedServer.ID) async -> Void
    let onTrustHostKey: (SSHHostKeyTrustChallenge) -> Void
    let rowActions: (SessionRow) -> SessionRowActions
    let onRowAction: (SessionRowAction, SessionRow) -> Void
    /// A Herdr core space's dot: the server's screen holds its core, which knows every space's agents.
    let agentDot: (RemoteSessionIdentity) -> HerdrCoreAgentStore.Dot?

    @State private var isReviewingHostKey = false
    /// The kind the list is narrowed to, nil for All: the page's own, so leaving the page clears it.
    @State private var chosenKind: SessionBackend?
    @State private var query = ""
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let list = ServerSessionList(saved: workspaces, found: availableSessions, kind: chosenKind, query: query)
        let notice = isOffline ? nil : discovery.listNotice(
            serverName: server.displayName, saved: workspaces, hasRows: !workspaces.isEmpty || !availableSessions.isEmpty
        )
        List {
            if !isOffline, let challenge = notices.hostKey {
                Section {
                    hostKeyRow(challenge)
                }
                .libraryHomeListRowSurface()
            }

            if !isOffline, let failure = notices.failure, failure.requiresEdit {
                Section {
                    Button {
                        onEditServer(server.id)
                    } label: {
                        HStack {
                            Text(failure == .signIn ? "Sign-In Required" : "Check Server Settings")
                                .foregroundStyle(.primary)
                            Spacer()
                            Text("Edit Server").foregroundStyle(RemuxAccent.fill)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("library.server.fix-connection")
                }
                .libraryHomeListRowSurface()
            }

            Section {
                if !isOffline && notice == nil && !notices.isServerUnchecked && !discovery.isLoading && !discovery.isIdle
                    && workspaces.isEmpty && availableSessions.isEmpty && list.query.isEmpty {
                    Button {
                        onAddWorkspace(server.id)
                    } label: {
                        Label("New Session", systemImage: "plus")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .accessibilityIdentifier("library.server.new-session.empty")
                }

                ForEach(list.rows) { row in
                    switch row {
                    case .saved(let workspace): savedSessionRow(workspace)
                    case .found(let session): foundSessionRow(session)
                    }
                }

                listEnd(list)
            } header: {
                sessionsHeader(notice)
            }
            .libraryHomeListRowSurface()
        }
        .listStyle(.insetGrouped)
        .libraryHomeGroupedScrollBackground()
        .safeAreaInset(edge: .top, spacing: 0) {
            if isOffline { OfflineNotice() }
        }
        .refreshable {
            await onRefreshSessions(server.id)
        }
        .task(id: server.id) {
            guard discovery.shouldRetryOnReturn else { return }
            await onRefreshSessions(server.id)
        }
        .task(id: canHoldCore) {
            guard canHoldCore else { return }
            await onHoldHerdrCore(server.id)
        }
        // A kind that leaves the computer, or a computer left with one kind, takes the filter with it.
        .onChange(of: list.kinds) { _, kinds in
            if let chosenKind, !kinds.contains(chosenKind) {
                self.chosenKind = nil
            }
        }
        .searchable(text: $query, prompt: Text(searchPrompt(list.kind)))
        // Session names are names, not words: typed as they are.
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .navigationTitle(server.displayName, withSubtitle: server.displayAddress)
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("library.server.detail")
        .toolbar {
            serverToolbar(list)
        }
        .alert(
            "Trust This Server?",
            isPresented: $isReviewingHostKey,
            presenting: discovery.hostKeyChallenge
        ) { challenge in
            Button("Cancel", role: .cancel) {}
            if challenge.receivedKeyFingerprint != nil {
                Button(challenge.kind == .changed ? "Update Trust" : "Trust Server") {
                    onTrustHostKey(challenge)
                }
            }
        } message: { challenge in
            Text(sshHostKeyTrustMessage(for: challenge))
        }
    }

    private func savedSessionRow(_ workspace: SavedWorkspace) -> some View {
        let problem = isOffline ? nil : notices.backendProblems[workspace.backend]
        let unavailableReason = discovery.unavailableReason(of: workspace.locator)
        let active = activeSessions.first { $0.id == workspace.id }
        return Button {
            if active?.runtimeState == .connected {
                onShowActiveSession(workspace.id)
            } else if active == nil, problem?.isFixedByPath == true, workspace.backend != .herdrCore {
                onEditServer(server.id)
            } else {
                onConnect(workspace.id)
            }
        } label: {
            SessionLibraryRow(
                server: server,
                workspace: workspace,
                runtimeState: active?.libraryState(isOffline: isOffline),
                subtitleMode: .lastOpenedOnly,
                retry: sessionRetry?.matching(savedRow(workspace).session),
                unavailableReason: unavailableReason,
                agentDot: agentDot(RemoteSessionIdentity(serverID: server.id, locator: workspace.locator))
            )
            .accessibilityIdentifier("library.session.resume")
        }
        .buttonStyle(.plain)
        .disabled(unavailableReason != nil)
        .sessionRowActions(rowActions(savedRow(workspace))) { onRowAction($0, savedRow(workspace)) }
    }

    private func foundSessionRow(_ session: AvailableSessionSwitcherItem) -> some View {
        Button {
            onConnectAvailableSession(server.id, session.id.locator)
        } label: {
            AvailableServerSessionRow(
                session: session,
                retry: sessionRetry?.matching(session.id),
                agentDot: agentDot(session.id)
            )
        }
        .buttonStyle(.plain)
        .disabled(session.unavailableReason != nil)
        .accessibilityIdentifier("library.server.available.session")
        .sessionRowActions(rowActions(SessionRow(session: session.id))) {
            onRowAction($0, SessionRow(session: session.id))
        }
    }

    /// After the rows, when none holds what is typed: the system's word for it.
    @ViewBuilder
    private func listEnd(_ list: ServerSessionList) -> some View {
        if list.findsNothing {
            ContentUnavailableView.search(text: list.query)
                .listRowSeparator(.hidden)
        }
    }

    private var canHoldCore: Bool {
        !isOffline && notices.hostKey == nil && notices.failure?.requiresEdit != true
    }

    private func sessionsHeader(_ notice: SessionListNotice?) -> some View {
        let checking = !isOffline && (discovery.isLoading || discovery.isIdle)
        let checkingRow = sessionRetry?.session.serverID == server.id && sessionRetry?.isConnecting == true
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                LibraryHomeSectionHeader("Sessions")
                Spacer()
                if checking && !checkingRow {
                    ProgressView()
                        .controlSize(.small)
                        .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                        .accessibilityLabel("Checking for sessions")
                        .accessibilityIdentifier("library.server.available.loading")
                } else if let notice {
                    Button {
                        switch notice.action {
                        case .retry: Task { await onRefreshSessions(server.id) }
                        case .setPaths: onEditServer(server.id)
                        }
                    } label: {
                        Text(notice.action == .retry ? "Retry" : "Set Paths")
                            .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                            .contentShape(Rectangle())
                    }
                    .font(.subheadline)
                    .foregroundStyle(RemuxAccent.fill)
                    .disabled(checking)
                    .accessibilityIdentifier(notice.action == .retry ? "library.server.retry" : "library.server.set-paths")
                }
            }
            if let notice {
                Text(notice.message)
                    .font(.footnote)
                    .foregroundStyle(Color(uiColor: .label).opacity(0.68))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("library.server.check-failed")
            }
        }
        .textCase(nil)
        .animation(.default, value: notice)
    }

    /// Edit and New Session at the top; at the bottom, the search field, with the kind filter on its left while the
    /// computer's sessions are of more than one kind. The filter goes before the field, as the kind narrows what the
    /// search looks through, and away from the field's right end, where the system puts its own close button.
    @ToolbarContentBuilder
    private func serverToolbar(_ list: ServerSessionList) -> some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button {
                onEditServer(server.id)
            } label: {
                Text("Edit")
            }
            .accessibilityLabel("Edit Server")
            .accessibilityIdentifier("library.server.edit")
        }
        if #available(iOS 26.0, *) {
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button {
                onAddWorkspace(server.id)
            } label: {
                Image(systemName: "plus")
            }
            .accessibilityLabel("New Session")
            .accessibilityIdentifier("library.server.new-session.toolbar")
        }

        if !list.kinds.isEmpty {
            ToolbarItem(placement: .bottomBar) {
                kindFilter(list)
            }
            if #available(iOS 26.0, *) {
                // Two glass shapes, as Edit and New Session are; next to each other the system draws one.
                ToolbarSpacer(.fixed, placement: .bottomBar)
                DefaultToolbarItem(kind: .search, placement: .bottomBar)
            }
        }
    }

    /// A symbol alone, which shows a kind is chosen with a disc in the accent colour: on iOS 26 the image
    /// `kindFilterOnImage` draws, before it the symbol's filled circle, coloured by the tint. The look is the label's, in the
    /// button's one style: on iOS 26 a toolbar button restyled while its own menu closes keeps its old look until the
    /// bar next redraws, while a new label shows as the pick lands.
    private func kindFilter(_ list: ServerSessionList) -> some View {
        let isOn = list.kind != nil
        return Menu {
            Picker("Kind", selection: $chosenKind.animation()) {
                Text("All")
                    .tag(SessionBackend?.none)
                ForEach(list.kinds, id: \.self) { kind in
                    Text(kind.kindName)
                        .tag(Optional(kind))
                }
            }
        } label: {
            if !isOn {
                Label("Filter", systemImage: "line.3.horizontal.decrease")
            } else if #available(iOS 26.0, *) {
                Label {
                    Text("Filter")
                } icon: {
                    Image(uiImage: kindFilterOnImage(isDark: colorScheme == .dark, textSize: dynamicTypeSize))
                }
            } else {
                Label("Filter", systemImage: "line.3.horizontal.decrease.circle.fill")
            }
        }
        .tint(isOn ? RemuxAccent.fill : nil)
        .accessibilityValue(list.kind?.kindName ?? "All")
        .accessibilityIdentifier("library.server.filter")
    }

    /// The kind by its full name, as in the filter's menu: unlike a row, neither has the kind's icon beside it.
    private func searchPrompt(_ kind: SessionBackend?) -> String {
        kind.map { "Search \($0.kindName) sessions" } ?? "Search sessions"
    }

    private func savedRow(_ workspace: SavedWorkspace) -> SessionRow {
        SessionRow(session: RemoteSessionIdentity(serverID: server.id, locator: workspace.locator), saved: workspace.id)
    }

    /// At the top: nothing on the server can be checked until the key is reviewed. A key seen for the first
    /// time is routine; only a changed key, which can mean someone is in the middle, is red.
    private func hostKeyRow(_ challenge: SSHHostKeyTrustChallenge) -> some View {
        let isChanged = challenge.kind == .changed
        return Button {
            isReviewingHostKey = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: isChanged ? "exclamationmark.triangle.fill" : "checkmark.shield")
                    .font(.title3)
                    .foregroundStyle(isChanged ? Color.red : Color.secondary)
                    .frame(width: 30)

                VStack(alignment: .leading, spacing: 2) {
                    Text(isChanged ? "Host key changed" : "Verify this server")
                        .font(.headline)
                        .foregroundStyle(isChanged ? Color.red : Color.accentColor)
                    Text(isChanged ? "Remux won't connect until you review it." : "First connection. Check its host key.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("library.server.host-key")
    }
}

private func sshHostKeyTrustMessage(for challenge: SSHHostKeyTrustChallenge) -> String {
    guard let fingerprint = challenge.receivedKeyFingerprint else {
        return "Remux couldn’t verify the SSH host key for \(challenge.host), so trust is unavailable."
    }
    if challenge.kind == .changed {
        return "The SSH host key for \(challenge.host) changed. Update trust only if this fingerprint is correct:\n\n\(fingerprint)"
    }
    return "Trust only if this fingerprint matches \(challenge.host):\n\n\(fingerprint)"
}

private struct SessionRowAccessory: View {
    let retry: RemuxRootModel.SessionRetry?

    var body: some View {
        let connecting = retry?.isConnecting == true
        Image(systemName: "chevron.right")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.tertiary)
            .opacity(connecting ? 0 : 1)
            .overlay {
                if connecting {
                    ProgressView()
                        .controlSize(.small)
                        .fixedSize()
                        .tint(.secondary)
                        .accessibilityLabel("Connecting")
                }
            }
    }
}

private struct SessionRowSubtitle<Content: View>: View {
    let retry: RemuxRootModel.SessionRetry?
    @ViewBuilder let content: Content
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            if let message = retry?.message {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(colorScheme == .dark
                        ? Color(red: 1, green: 0.75, blue: 0.41)
                        : Color(red: 0.63, green: 0.28, blue: 0))
                    .rowLineLimit(1)
                    .truncationMode(.middle)
            } else {
                content
            }
        }
        .animation(.easeInOut(duration: 0.16), value: retry?.message)
    }
}

/// A session its computer lists that this phone never opened, as a computer's page shows it: its kind's word alone, or
/// after it whatever Herdr says of it, stopped or unavailable with Herdr's reason.
private struct AvailableServerSessionRow: View {
    let session: AvailableSessionSwitcherItem
    let retry: RemuxRootModel.SessionRetry?
    /// A Herdr core space's most urgent agent.
    var agentDot: HerdrCoreAgentStore.Dot?

    private var sessionName: String {
        session.name
    }

    private var detail: String? {
        if let reason = session.unavailableReason { return "Unavailable: \(reason)" }
        return session.isRunning ? nil : "Stopped"
    }

    var body: some View {
        let backend = session.id.locator.backend
        HStack(spacing: 12) {
            SessionBackendLogo(backend: backend)

            VStack(alignment: .leading, spacing: 4) {
                SessionRowName(name: sessionName, agentDot: agentDot)
                    .truncationMode(.middle)
                SessionRowSubtitle(retry: retry) {
                    Text(backend.rowLine(detail.map { [$0] } ?? []))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .rowLineLimit(2)
                }
            }

            Spacer(minLength: 8)

            if session.unavailableReason == nil {
                SessionRowAccessory(retry: retry)
            }
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            ([sessionName, backend.kindName] + [retry?.message ?? detail, agentDot.map { "agent \($0.status.word)" }].compactMap { $0 })
                .joined(separator: ", ")
        )
        .accessibilityHint(session.unavailableReason == nil ? "Add this session to Remux" : "")
        .accessibilityAddTraits(session.unavailableReason == nil ? .isButton : [])
    }
}

/// Where a session row's name starts on Home and a computer's page: past the kind's icon (30 pt) and the row's 12 pt
/// gap. A row that ends such a list starts its words there too.
private let librarySessionNameInset: CGFloat = 30 + 12

/// The kind filter's "on" on iOS 26: a disc in the accent colour with the filter's lines in white, as the bordered
/// prominent fill draws a chosen toolbar button. 38 pt across, the largest a toolbar draws a label's image (a larger one
/// is drawn smaller), laid out as 36 pt so the glass button keeps its size. The lines are the size the toolbar draws the
/// symbol when off, which grows with the text size up to Extra Extra Large, so they don't change size. Drawn in its own
/// colours: the toolbar draws a label's symbol, and a view drawn under it, in one colour of its own.
private func kindFilterOnImage(isDark: Bool, textSize: DynamicTypeSize) -> UIImage {
    let diameter: CGFloat = 38
    let size = CGSize(width: diameter, height: diameter)
    let fill = RemuxAccent.uiFill.resolvedColor(with: UITraitCollection(userInterfaceStyle: isDark ? .dark : .light))
    let lineSize = UIImage.SymbolConfiguration(textStyle: .body, scale: .large)
        .withTraitCollection(UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(min(textSize, .xxLarge))))
    let lines = UIImage(systemName: "line.3.horizontal.decrease", withConfiguration: lineSize)?
        .withTintColor(RemuxAccent.uiOnFill, renderingMode: .alwaysOriginal)
    return UIGraphicsImageRenderer(size: size).image { _ in
        fill.setFill()
        UIBezierPath(ovalIn: CGRect(origin: .zero, size: size)).fill()
        if let lines {
            lines.draw(at: CGPoint(x: (diameter - lines.size.width) / 2, y: (diameter - lines.size.height) / 2))
        }
    }
    .withRenderingMode(.alwaysOriginal)
    .withAlignmentRectInsets(UIEdgeInsets(top: 1, left: 1, bottom: 1, right: 1))
}

/// The row that ends a capped list of sessions: "Show All", and "Show Less" once all show. In the accent colour, at the
/// size of a row's second line, from where the rows' names start, as every such row reads.
struct SessionListExpandLabel: View {
    let isExpanded: Bool
    /// Where the list's session names start, from the row's content edge.
    let nameInset: CGFloat

    var body: some View {
        Text(isExpanded ? "Show Less" : "Show All")
            .font(.footnote)
            .foregroundStyle(RemuxAccent.fill)
            .padding(.leading, nameInset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
    }
}

/// What a key made on this device means, behind an info button beside it, as iOS puts details beside a
/// Wi-Fi network: the row itself still makes or shows the key.
private struct DeviceKeyInfoButton: View {
    @State private var isPresented = false

    var body: some View {
        Button {
            isPresented = true
        } label: {
            Image(systemName: "info.circle")
                .font(.body)
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("About Secure Enclave keys")
        .accessibilityIdentifier("connection.private-key.device-key-info")
        .popover(isPresented: $isPresented) {
            Text("The private key is generated and used inside this \(UIDevice.current.model)’s security hardware, the Secure Enclave. It can’t be exported or transferred to another device.")
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 280, alignment: .leading)
                .padding()
                .presentationCompactAdaptation(.popover)
        }
    }
}

private struct LibraryEmptyState: View {
    let onAddServer: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label {
                Text("No servers")
            } icon: {
                Image(systemName: "server.rack")
            }
        } description: {
            Text("Add a server to start a session.")
        } actions: {
            LibraryEmptyAddServerButton(action: onAddServer)
        }
        .padding(.horizontal, 40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .offset(y: -48)
    }
}

private struct LibraryEmptyAddServerButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Add Server", systemImage: "plus")
        }
        .fontWeight(.semibold)
        .controlSize(.large)
        .libraryEmptyPrimaryAction()
        .accessibilityIdentifier("library.empty.add-server")
    }
}

private extension View {
    @ViewBuilder
    func libraryEmptyPrimaryAction() -> some View {
        self
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
    }
}

private struct ActiveSessionLibraryRow: View {
    let session: ActiveTerminalSession
    let isOffline: Bool
    /// A Herdr core space's most urgent agent, as its row on Recent and the server's page show it.
    var agentDot: HerdrCoreAgentStore.Dot?

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let backend = session.target.workspace.backend
        let runtimeState = session.libraryState(isOffline: isOffline)
        // At accessibility sizes the state goes under the line, whole, rather than squeezing the name and breaking.
        let stateBelow = typeSize.isAccessibilitySize
        HStack(spacing: 12) {
            SessionBackendLogo(backend: backend)

            VStack(alignment: .leading, spacing: 4) {
                SessionRowName(name: session.target.workspace.sessionName, agentDot: agentDot)
                // The icon says the kind to VoiceOver.
                Text(backend.rowLine([session.target.server.displayName]))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .rowLineLimit(1)
                    .accessibilityLabel(session.target.server.displayName)

                if stateBelow, let runtimeState {
                    TerminalRuntimeStateIndicator(state: runtimeState)
                }
            }

            Spacer()

            if !stateBelow, let runtimeState {
                // Whole: the name gives way.
                TerminalRuntimeStateIndicator(state: runtimeState)
                    .fixedSize()
            }

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

private struct SessionLibraryRow: View {
    enum SubtitleMode: Equatable {
        case serverAndLastOpened
        case lastOpenedOnly
    }

    let server: SavedServer
    let workspace: SavedWorkspace
    let runtimeState: TerminalRuntimeState?
    let subtitleMode: SubtitleMode
    let retry: RemuxRootModel.SessionRetry?
    /// Why the session can't be opened, as the server's newest list says.
    var unavailableReason: String?
    /// A Herdr core space's most urgent agent, while its computer's agents are followed.
    var agentDot: HerdrCoreAgentStore.Dot?

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // At accessibility sizes the state goes under the line, whole, rather than squeezing the name and breaking.
        let stateBelow = typeSize.isAccessibilitySize
        HStack(spacing: 12) {
            SessionBackendLogo(backend: workspace.backend)

            VStack(alignment: .leading, spacing: 4) {
                SessionRowName(name: workspace.sessionName, agentDot: agentDot)

                SessionRowSubtitle(retry: retry) { subtitle }

                if stateBelow, let runtimeState {
                    TerminalRuntimeStateIndicator(state: runtimeState)
                }
            }

            Spacer()

            if !stateBelow, let runtimeState {
                // Whole: the name gives way.
                TerminalRuntimeStateIndicator(state: runtimeState)
                    .fixedSize()
            }

            if unavailableReason == nil {
                SessionRowAccessory(retry: retry)
            }
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    /// One run of text, as a found session's line is, led by the kind's word. VoiceOver hears the line without the word:
    /// the icon says the kind.
    @ViewBuilder
    private var subtitle: some View {
        if let unavailableReason {
            let line = "Unavailable: \(unavailableReason)"
            Text(workspace.backend.rowLine([line]))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .rowLineLimit(2)
                .accessibilityLabel(line)
        } else {
            let lastOpened = SessionLastOpenedText.value(for: workspace.lastOpenedAt)
            let parts = subtitleMode == .serverAndLastOpened ? [server.displayName, lastOpened] : [lastOpened]
            Text(workspace.backend.rowLine(parts))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .rowLineLimit(1)
                .accessibilityLabel(parts.joined(separator: ", "))
        }
    }
}

private struct OfflineNotice: View {
    var body: some View {
        Label("You’re Offline", systemImage: "wifi.slash")
            .font(.subheadline.weight(.medium))
            .foregroundStyle(Color(uiColor: .label).opacity(0.75))
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(LibraryHomePalette.background)
            .accessibilityIdentifier("library.offline")
    }
}

private struct ServerLibraryRow: View {
    let server: SavedServer
    let summary: String
    let status: String?
    let checking: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "server.rack")
                .font(.callout.weight(.semibold))
                .foregroundStyle(LibraryHomePalette.rowIconForeground)
                .frame(width: 30, height: 30)
                .background(LibraryHomePalette.rowIconSurface, in: RoundedRectangle(cornerRadius: 7))

            VStack(alignment: .leading, spacing: 4) {
                Text(server.displayName)
                    .font(.headline)
                    .lineLimit(1)

                if !summary.isEmpty {
                    Text(summary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .rowLineLimit(1)
                }
                if typeSize.isAccessibilitySize { indicator }
            }
            Spacer(minLength: 0)
            if !typeSize.isAccessibilitySize {
                indicator.fixedSize().frame(minHeight: summary.isEmpty ? 30 : 42)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var indicator: some View {
        if let status {
            Text(status).font(.subheadline).foregroundStyle(.secondary)
        } else if checking {
            ProgressView().controlSize(.small).accessibilityLabel("Checking for sessions")
        }
    }
}

private struct TerminalSettingsView: View {
    @Binding private var sourceSettings: TerminalSettings
    private let shortcutStore: ShortcutStore
    @State private var settings: TerminalSettings

    init(
        settings: Binding<TerminalSettings>,
        shortcutStore: ShortcutStore
    ) {
        _sourceSettings = settings
        self.shortcutStore = shortcutStore
        _settings = State(initialValue: settings.wrappedValue)
    }

    var body: some View {
        Form {
            Section("Font") {
                Toggle("Use default size", isOn: useDefaultFontBinding)
                    .tint(.accentColor)
                    .accessibilityIdentifier("settings.use-default-font")

                Stepper(
                    value: explicitFontSizeBinding,
                    in: Double(TerminalSettings.minimumFontSize)...Double(TerminalSettings.maximumFontSize),
                    step: 1
                ) {
                    LabeledContent("Font size") {
                        Text(Int(settings.fontSize ?? TerminalSettings.defaultExplicitFontSize), format: .number)
                            .font(.body.monospacedDigit())
                            .foregroundStyle(settings.fontSize == nil ? .secondary : .primary)
                    }
                    .accessibilityIdentifier("settings.font-size")
                }
                .disabled(settings.fontSize == nil)
                .accessibilityIdentifier("settings.font-size.stepper")
            }
            .libraryHomeListRowSurface()

            Section("Theme") {
                Picker("Terminal theme", selection: themeBinding) {
                    ForEach(TerminalTheme.allCases) { theme in
                        Text(theme.pickerTitle).tag(theme)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("settings.theme")

                TerminalThemePreviewPanel(settings: settings)
                    .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 16, trailing: 16))
            }
            .libraryHomeListRowSurface()

            Section {
                Toggle(
                    "Zoom multipane windows",
                    isOn: zoomMultipaneWindowsByDefaultBinding
                )
                .tint(.accentColor)
                .accessibilityIdentifier("settings.zoom-multipane-windows-by-default")
            } header: {
                Text("Windows & Panes")
            } footer: {
                Text(
                    "tmux windows and Herdr tabs with more than one pane show one pane at a time. "
                        + "To see all of a window's or tab's panes, turn Zoom off in Panes. Other devices see "
                        + "the zoom while you're in a Herdr session, and until you end a tmux session."
                )
            }
            .libraryHomeListRowSurface()

            Section("Keyboard") {
                NavigationLink {
                    TerminalToolbarKeysSettingsView(toolbarKeys: toolbarKeysBinding, shortcutStore: shortcutStore)
                } label: {
                    Label {
                        LabeledContent("Toolbar Keys") {
                            Text(settings.toolbarKeys.compactSummary)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "keyboard.badge.ellipsis")
                    }
                }
                .accessibilityIdentifier("settings.toolbar-keys")
                .accessibilityValue(settings.toolbarKeys.summary)

                NavigationLink {
                    ShortcutsSettingsView(store: shortcutStore)
                } label: {
                    Label("Shortcuts", systemImage: "keyboard")
                }
                .accessibilityIdentifier("settings.shortcuts")
            }
            .libraryHomeListRowSurface()

            // Only a phone vibrates.
            if UIDevice.current.userInterfaceIdiom == .phone {
                Section("Haptics") {
                    Toggle(isOn: vibratesForBellsAndAgentsBinding) {
                        Text("Bells and agents")
                        Text("Vibrate when a program rings the bell, or an agent needs you or finishes.")
                    }
                    .tint(.accentColor)
                    .accessibilityIdentifier("settings.haptics.bells-and-agents")

                    Toggle(isOn: vibratesForKeysAndButtonsBinding) {
                        Text("Keys and buttons")
                        Text("Vibrate when you press toolbar keys and buttons in Remux.")
                    }
                    .tint(.accentColor)
                    .accessibilityIdentifier("settings.haptics.keys-and-buttons")
                }
                .libraryHomeListRowSurface()
            }

            Section {
                Toggle("Allow programs to copy", isOn: allowProgramsToCopyBinding)
                    .tint(.accentColor)
                    .accessibilityIdentifier("settings.allow-programs-to-copy")
            } header: {
                Text("Clipboard")
            } footer: {
                Text(
                    "Text copied in a session goes to this device's clipboard. "
                        + "Programs can't read your clipboard."
                )
            }
            .libraryHomeListRowSurface()

            Section {
                Toggle("Allow older RSA host keys", isOn: allowInsecureRSAHostKeysBinding)
                    .tint(.accentColor)
                    .accessibilityIdentifier("settings.allow-insecure-rsa")
                    .accessibilityHint(
                        "Allows legacy RSA host-key signatures using SHA-1; "
                            + "host identity is still verified."
                    )
            } header: {
                Text("Security")
            } footer: {
                Text(
                    "For servers that only support ssh-rsa (SHA-1). Enabling takes effect "
                        + "immediately; disabling takes effect after restarting Remux."
                )
            }
            .libraryHomeListRowSurface()
        }
        .libraryHomeGroupedScrollBackground()
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("settings.form")
        .onAppear {
            settings = sourceSettings
        }
        .onChange(of: sourceSettings) { previousSettings, updatedSettings in
            guard settings == previousSettings else { return }
            settings = updatedSettings
        }
    }

    private var useDefaultFontBinding: Binding<Bool> {
        Binding(
            get: { settings.fontSize == nil },
            set: { useDefault in
                settings.fontSize = useDefault ? nil : TerminalSettings.defaultExplicitFontSize
                sourceSettings = settings
            }
        )
    }

    private var explicitFontSizeBinding: Binding<Double> {
        Binding(
            get: { Double(settings.fontSize ?? TerminalSettings.defaultExplicitFontSize) },
            set: { value in
                settings.fontSize = Float32(value)
                sourceSettings = settings
            }
        )
    }

    private var themeBinding: Binding<TerminalTheme> {
        Binding(
            get: { settings.theme },
            set: { value in
                settings.theme = value
                sourceSettings = settings
            }
        )
    }

    private var allowInsecureRSAHostKeysBinding: Binding<Bool> {
        Binding(
            get: { settings.allowInsecureRSAHostKeys },
            set: { value in
                settings.allowInsecureRSAHostKeys = value
                sourceSettings = settings
            }
        )
    }

    private var zoomMultipaneWindowsByDefaultBinding: Binding<Bool> {
        Binding(
            get: { settings.zoomMultipaneWindowsByDefault },
            set: { value in
                settings.zoomMultipaneWindowsByDefault = value
                sourceSettings = settings
            }
        )
    }

    private var vibratesForBellsAndAgentsBinding: Binding<Bool> {
        Binding(
            get: { settings.vibratesForBellsAndAgents },
            set: { value in
                settings.vibratesForBellsAndAgents = value
                sourceSettings = settings
            }
        )
    }

    private var vibratesForKeysAndButtonsBinding: Binding<Bool> {
        Binding(
            get: { settings.vibratesForKeysAndButtons },
            set: { value in
                settings.vibratesForKeysAndButtons = value
                sourceSettings = settings
            }
        )
    }

    private var allowProgramsToCopyBinding: Binding<Bool> {
        Binding(
            get: { settings.allowProgramsToCopy },
            set: { value in
                settings.allowProgramsToCopy = value
                sourceSettings = settings
            }
        )
    }

    private var toolbarKeysBinding: Binding<TerminalToolbarKeys> {
        Binding(
            get: { settings.toolbarKeys },
            set: { value in
                settings.toolbarKeys = value
                sourceSettings = settings
            }
        )
    }
}

private struct TerminalThemePreviewPanel: View {
    @StateObject private var renderer = TerminalThemePreviewRenderer()
    @Environment(\.displayScale) private var displayScale

    let settings: TerminalSettings

    private let previewHeight: CGFloat = 132

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Preview")
                    .font(.headline)

                Spacer()

                Text(settings.theme.displayName)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            GeometryReader { proxy in
                let pointSize = CGSize(
                    width: max(proxy.size.width, 1),
                    height: previewHeight
                )

                TerminalThemePreviewSurface(
                    state: renderer.state,
                    settings: settings
                )
                .task(id: renderTaskID(pointSize: pointSize)) {
                    renderer.render(
                        settings: settings,
                        pointSize: pointSize,
                        scale: displayScale
                    )
                }
            }
            .frame(height: previewHeight)
        }
        .accessibilityIdentifier("settings.theme.preview")
    }

    private func renderTaskID(pointSize: CGSize) -> String {
        [
            settings.theme.id,
            settings.fontSize.map { String($0) } ?? "default",
            String(Int(pointSize.width.rounded(.down))),
            String(Int(pointSize.height.rounded(.down))),
            String(Int(displayScale.rounded(.toNearestOrAwayFromZero))),
        ].joined(separator: ":")
    }
}

private struct TerminalThemePreviewSurface: View {
    let state: TerminalThemePreviewRenderer.State
    let settings: TerminalSettings

    var body: some View {
        ZStack {
            Color(uiColor: settings.theme.terminalBackgroundUIColor)

            switch state {
            case .idle:
                ProgressView()
                    .controlSize(.small)

            case .ready(let content):
                TerminalThemePreviewContentView(content: content)
                    .id(ObjectIdentifier(content))

            case .failed:
                Label("Preview unavailable", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.primary.opacity(0.12), lineWidth: 1)
        }
    }
}

private struct SSHPublicKeyInstallRequest: Identifiable {
    let id = UUID()
    let draft: TmuxConnectionDraft
    let target: SSHPublicKeyInstallTarget
    let setupSessionID: UUID
}

/// What a private key action row shows once its action has run.
private struct PrivateKeyActionOutcome {
    let message: String
    let systemImage: String
    let style: AnyShapeStyle
    let accessibilityIdentifier: String
}

struct ConnectionSetupView: View {
    let draft: TmuxConnectionDraft
    let validation: TmuxConnectionDraftValidation
    let mode: RemuxRootModel.SetupMode
    let setupSessionID: UUID?
    let isActionInProgress: Bool
    let showsServerSummaryForNewSession: Bool
    /// What the server's last check found wrong with each backend whose executable the draft still names as
    /// checked: each path says it, and New Session says it for the kind chosen.
    let backendProblems: [SessionBackend: BackendProblem]
    /// Where the server's last check found each backend's program, for the backends the draft still names as
    /// checked: a path left on Automatic says it.
    let foundExecutables: [SessionBackend: String]
    /// Advanced starts open, on the paths, when the server page shows a backend's problem. A backend missing
    /// from a server where none of its sessions is saved leaves it closed.
    let opensAdvanced: Bool
    /// The sheet is closing, so the secure fields show empty. iOS offers to
    /// save the password in a secure field that is still filled when its
    /// sheet closes, and Remux keeps server secrets in its own Keychain only.
    let isClosing: Bool
    let onChange: ((inout TmuxConnectionDraft) -> Void) -> Void
    let onConnect: () -> Void
    let publicKeyInstallTarget: (
        TmuxConnectionDraft
    ) throws -> SSHPublicKeyInstallTarget
    let preflightPublicKeyInstallation: @MainActor (
        TmuxConnectionDraft
    ) async throws -> SSHPublicKeyPreflightOutcome
    let appendPublicKey: @MainActor (TmuxConnectionDraft, String) async throws -> Void
    let verifyPublicKeyInstallation: @MainActor (TmuxConnectionDraft) async throws -> Void
    let trustSetupHostKey: @MainActor (SSHHostKeyTrustChallenge) throws -> Void
    /// The kinds New Session makes on its computer (`RemuxRootModel.newSessionKinds(on:)`).
    var newSessionKinds = SessionBackend.namedInRemux
    /// Where Herdr core is one of them: what the sheet says of its session before Start.
    var herdrCoreStart: HerdrCoreNewSessionStart?
    /// Why the last Start of a Herdr core session left none.
    var herdrCoreStartFailure: String?

    enum Field: Hashable {
        case displayName
        case host
        case port
        case username
        case tmuxExecutablePath
        case herdrExecutablePath
        case password
        case privateKeyPassphrase
        case sessionName
    }

    @State private var privateKeyImportError: String?
    @State private var publicKeyCopyMessage: String?
    @State private var publicKeyInstallRequest: SSHPublicKeyInstallRequest?
    @State private var publicKeyInstallConfirmation: SSHPublicKeyInstallConfirmation?
    @State private var isAdvancedExpanded = false
    @FocusState private var focusedField: Field?

    var body: some View {
        Form(content: {
            if showsEditableServerFields {
                Section {
                    textInputRow(
                        title: "Name",
                        placeholder: "Mac mini",
                        keyPath: \.displayName,
                        field: .displayName,
                        validationMessage: validation.displayName,
                        textInputAutocapitalization: .never,
                        autocorrectionDisabled: false,
                        accessibilityIdentifier: "connection.name"
                    )

                    textInputRow(
                        title: "IP or Hostname",
                        placeholder: "server.local or 100.64.0.10",
                        keyPath: \.host,
                        field: .host,
                        validationMessage: validation.host,
                        keyboardType: .URL,
                        accessibilityIdentifier: "connection.host"
                    )

                    textInputRow(
                        title: "Port",
                        placeholder: "22",
                        keyPath: \.port,
                        field: .port,
                        validationMessage: validation.port,
                        keyboardType: .numbersAndPunctuation,
                        accessibilityIdentifier: "connection.port"
                    )

                    textInputRow(
                        title: "User",
                        placeholder: "macbook",
                        keyPath: \.username,
                        field: .username,
                        validationMessage: validation.username,
                        submitLabel: nextField(after: .username) == nil ? .go : .next,
                        accessibilityIdentifier: "connection.username"
                    )

                } header: {
                    Text("Server")
                } footer: {
                    if let serverSectionFooter {
                        Text(serverSectionFooter)
                    }
                }
                .connectionSetupListRowSurface(usesLibraryChrome: showsEditableServerFields)
            }

            if showsServerSummary {
                Section("Server") {
                    ConnectionServerSummaryRow(draft: draft)
                }
                .connectionSetupListRowSurface(usesLibraryChrome: showsEditableServerFields)
            }

            if showsAuthenticationFields {
                Section {
                    Picker("Method", selection: authenticationKindBinding) {
                        Text("Password").tag(SSHAuthenticationKind.password)
                        Text("Private Key").tag(SSHAuthenticationKind.privateKey)
                        Text("Tailscale SSH").tag(SSHAuthenticationKind.none)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("connection.authentication.method")

                    switch draft.authenticationKind {
                    case .password:
                        passwordInputRow(validationMessage: validation.password)
                    case .privateKey:
                        privateKeyInputRows()
                    case .none:
                        tailscaleAuthenticationRow()
                    }
                } header: {
                    Text("Authentication")
                }
                .connectionSetupListRowSurface(usesLibraryChrome: showsEditableServerFields)
            }

            if showsEditableServerFields {
                Section {
                    advancedToggleRow
                    if isAdvancedShown {
                        tmuxExecutableInputRow()
                        herdrExecutableInputRow()
                    }
                } footer: {
                    if isAdvancedShown {
                        Text("Leave a path empty to find it automatically.")
                    }
                }
                .connectionSetupListRowSurface(usesLibraryChrome: showsEditableServerFields)
            } else if showsSessionFields {
                Section {
                    if case .newWorkspace = mode {
                        Picker("Kind", selection: backendBinding) {
                            ForEach(newSessionKinds, id: \.self) { backend in
                                Text(kindTitle(backend)).tag(backend)
                            }
                        }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("connection.session.kind")
                    }
                    if draft.backend == .herdrCore {
                        herdrCoreSessionNameInputRow()
                    } else {
                        sessionNameInputRow(title: "Name")
                    }
                } header: {
                    Text("Session")
                } footer: {
                    VStack(alignment: .leading, spacing: 8) {
                        if draft.backend == .herdrCore, let herdrCoreStartFailure {
                            Label(herdrCoreStartFailure, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                                .accessibilityIdentifier("connection.session.failure")
                        }
                        Text(sessionSectionFooter)
                    }
                }
                .connectionSetupListRowSurface(usesLibraryChrome: showsEditableServerFields)
            }
        })
        .disabled(isActionInProgress)
        .connectionSetupChrome(usesLibraryChrome: showsEditableServerFields)
        .onAppear {
            if opensAdvanced {
                isAdvancedExpanded = true
            }
        }
        .scrollDismissesKeyboard(.immediately)
        .navigationTitle(navigationTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    submitIfPossible()
                } label: {
                    if isActionInProgress {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text(primaryActionTitle)
                    }
                }
                .prominentConfirmationStyle()
                .disabled(!canSubmit || isActionInProgress)
                .accessibilityIdentifier("connection.save")
            }
        }
        .fileImporter(
            isPresented: $isPrivateKeyImporterPresented,
            allowedContentTypes: [.item],
            allowsMultipleSelection: false,
            onCompletion: handlePrivateKeyImport
        )
        .navigationDestination(isPresented: publicKeyInstallIsPresented) {
            if let request = publicKeyInstallRequest {
                SSHPublicKeyInstallSheet(
                    draft: request.draft,
                    target: request.target,
                    setupSessionID: request.setupSessionID,
                    onPreflight: preflightPublicKeyInstallation,
                    onAppend: appendPublicKey,
                    onVerify: verifyPublicKeyInstallation,
                    onTrustHostKey: trustSetupHostKey,
                    onSuccess: { completion in
                        acceptPublicKeyInstallCompletion(completion)
                        publicKeyInstallRequest = nil
                    }
                )
            }
        }
    }

    @State private var isPrivateKeyImporterPresented = false

    private var publicKeyInstallIsPresented: Binding<Bool> {
        Binding(
            get: { publicKeyInstallRequest != nil },
            set: { isPresented in
                if !isPresented {
                    publicKeyInstallRequest = nil
                }
            }
        )
    }

    private func advance(from field: Field) {
        if let next = nextField(after: field) {
            focusedField = next
        } else {
            focusedField = nil
            submitIfPossible()
        }
    }

    private func nextField(after field: Field) -> Field? {
        switch field {
        case .displayName:
            return .host
        case .host:
            return .port
        case .port:
            return .username
        case .username:
            if showsAuthenticationFields {
                switch draft.authenticationKind {
                case .password:
                    return .password
                case .privateKey where shouldShowPrivateKeyPassphrase:
                    return .privateKeyPassphrase
                case .privateKey, .none:
                    break
                }
            }
            return fieldAfterAuthentication
        case .password, .privateKeyPassphrase:
            return fieldAfterAuthentication
        case .tmuxExecutablePath:
            return .herdrExecutablePath
        case .herdrExecutablePath:
            return showsSessionFields ? .sessionName : nil
        case .sessionName:
            return nil
        }
    }

    /// The path field is hidden while Advanced is collapsed, so Next skips it.
    private var fieldAfterAuthentication: Field? {
        if showsEditableServerFields && isAdvancedShown { return .tmuxExecutablePath }
        return showsSessionFields ? .sessionName : nil
    }

    /// Save stays disabled while a path is invalid, so the paths are checked as
    /// they are typed and Advanced can't hide a problem.
    private var tmuxExecutablePathMessage: String? {
        validation.tmuxExecutablePath
            ?? TmuxConnectionDraftValidator.executablePathProblem(draft.tmuxExecutablePath)
    }

    private var herdrExecutablePathMessage: String? {
        validation.herdrExecutablePath
            ?? TmuxConnectionDraftValidator.executablePathProblem(draft.herdrExecutablePath)
    }

    /// Save stays disabled while the name is invalid, so a Herdr name is checked by Herdr's rule as it
    /// is typed.
    private var sessionNameMessage: String? {
        if let message = validation.sessionName { return message }
        let name = draft.sessionName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard draft.backend == .herdr, !name.isEmpty else { return nil }
        return TmuxConnectionDraftValidator.herdrSessionNameProblem(name)
    }

    private var hasExecutablePathProblem: Bool {
        tmuxExecutablePathMessage != nil || herdrExecutablePathMessage != nil
    }

    private var isAdvancedShown: Bool {
        isAdvancedExpanded || hasExecutablePathProblem
    }

    /// Opens and closes Advanced. Its fields follow as rows of the same section, lined up with the form's other
    /// fields; a disclosure group would indent them as if they were nested.
    private var advancedToggleRow: some View {
        Button {
            withAnimation {
                // A collapse is ignored while a path's problem holds Advanced open, so correcting the
                // path doesn't close it mid-edit.
                isAdvancedExpanded = !isAdvancedShown || hasExecutablePathProblem
            }
        } label: {
            HStack {
                Text("Advanced")
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.bold))
                    .rotationEffect(.degrees(isAdvancedShown ? 90 : 0))
            }
            .foregroundStyle(Color.primary)
            .contentShape(Rectangle())
        }
        .accessibilityValue(isAdvancedShown ? "Expanded" : "Collapsed")
    }

    /// Choosing Herdr fills in Herdr's default name when the field is empty, and choosing tmux takes it
    /// out again if it is still there.
    private var backendBinding: Binding<SessionBackend> {
        Binding(
            get: { draft.backend },
            set: { backend in
                onChange { draft in
                    let name = draft.sessionName.trimmingCharacters(in: .whitespacesAndNewlines)
                    if name.isEmpty || name == draft.backend.defaultSessionName {
                        draft.sessionName = backend.defaultSessionName
                    }
                    draft.backend = backend
                }
            }
        )
    }

    /// Beside Herdr core, the Herdr TUI is named as such; with two kinds, as before.
    private func kindTitle(_ backend: SessionBackend) -> String {
        newSessionKinds.contains(.herdrCore) ? backend.kindName : backend.displayName
    }

    /// A Herdr core session's name: empty, it is called by its folder, which the field shows.
    private func herdrCoreSessionNameInputRow() -> some View {
        textInputRow(
            title: "Name",
            placeholder: herdrCoreStart?.name ?? "~",
            keyPath: \.herdrCoreSessionName,
            field: .sessionName,
            validationMessage: nil,
            submitLabel: .go,
            accessibilityIdentifier: "connection.session"
        )
    }

    /// What Start sends goes before the keyboard does, which holds the main thread for a while.
    private func submitIfPossible() {
        guard canSubmit else {
            Haptic.error()
            return
        }
        Haptic.tap()
        onConnect()
        dismissKeyboard()
    }

    private var canSubmit: Bool {
        switch mode {
        case .newServer:
            if case .valid = TmuxConnectionDraftValidator.validateServer(
                draft,
                existingServerID: nil
            ) {
                return true
            }
            return false

        case .newWorkspace where draft.backend == .herdrCore:
            // Nothing is required: an unnamed one is called by its folder.
            return true

        case .newWorkspace(let serverID):
            if case .valid = TmuxConnectionDraftValidator.validateWorkspace(
                draft,
                serverID: serverID,
                existingWorkspaceID: nil
            ) {
                return true
            }
            return false

        case .editServer(let serverID, _):
            if case .valid = TmuxConnectionDraftValidator.validateServer(
                draft,
                existingServerID: serverID
            ) {
                return true
            }
            return false

        case .editWorkspace(let serverID, let workspaceID):
            if case .valid = TmuxConnectionDraftValidator.validateWorkspace(
                draft,
                serverID: serverID,
                existingWorkspaceID: workspaceID
            ) {
                return true
            }
            return false
        }
    }

    private var existingServerID: SavedServer.ID? {
        switch mode {
        case .newServer:
            return nil
        case .newWorkspace(let id):
            return id
        case .editServer(let id, _):
            return id
        case .editWorkspace(let id, _):
            return id
        }
    }

    private var existingWorkspaceID: SavedWorkspace.ID? {
        switch mode {
        case .newServer, .newWorkspace:
            return nil
        case .editServer(_, let reconnectWorkspaceID):
            return reconnectWorkspaceID
        case .editWorkspace(_, let id):
            return id
        }
    }

    private var navigationTitle: String {
        switch mode {
        case .newServer:
            "New Server"
        case .newWorkspace:
            "New Session"
        case .editServer:
            "Edit Server"
        case .editWorkspace:
            "Edit Session"
        }
    }

    private var showsEditableServerFields: Bool {
        switch mode {
        case .newServer, .editServer:
            true
        case .newWorkspace, .editWorkspace:
            false
        }
    }

    private var showsServerSummary: Bool {
        switch mode {
        case .newServer, .editServer:
            false
        case .newWorkspace:
            showsServerSummaryForNewSession
        case .editWorkspace:
            true
        }
    }

    private var showsAuthenticationFields: Bool {
        switch mode {
        case .newServer, .editServer:
            true
        case .newWorkspace, .editWorkspace:
            false
        }
    }

    private var showsSessionFields: Bool {
        switch mode {
        case .newWorkspace, .editWorkspace:
            true
        case .newServer, .editServer:
            false
        }
    }

    private var serverSectionFooter: String? {
        switch mode {
        case .newServer:
            nil
        case .editServer:
            "Changes apply the next time you connect."
        case .newWorkspace, .editWorkspace:
            nil
        }
    }

    private var sessionSectionFooter: String {
        switch mode {
        case .newWorkspace:
            let naming = switch draft.backend {
            case .tmux:
                "Names a tmux session on this server. Reuse a name to attach to an existing session."
            case .herdr:
                "Letters, numbers, dots, underscores and hyphens, up to 64 characters. Opens the Herdr session with this name, and starts it if it isn't running."
            case .herdrCore:
                if let folder = herdrCoreStart?.folder {
                    "Starts a terminal in \(folder), the folder you’re in."
                } else {
                    "Starts a terminal in your home folder."
                }
            }
            guard let problem = backendProblems[draft.backend] else { return naming }
            let note = [problem.message(for: draft.backend), problem.detail].compactMap { $0 }
            return note.joined(separator: "\n") + "\n\n" + naming
        case .editWorkspace:
            return "Renaming applies the next time you connect."
        case .newServer, .editServer:
            return ""
        }
    }

    private enum ConnectionFieldTextStyle {
        case standard
        case monospaced

        var font: Font {
            switch self {
            case .standard:
                .body
            case .monospaced:
                .body.monospaced()
            }
        }
    }

    private func textInputRow(
        title: String,
        placeholder: String,
        keyPath: WritableKeyPath<TmuxConnectionDraft, String>,
        field: Field,
        validationMessage: String?,
        textStyle: ConnectionFieldTextStyle = .standard,
        textInputAutocapitalization: TextInputAutocapitalization = .never,
        autocorrectionDisabled: Bool = true,
        keyboardType: UIKeyboardType = .default,
        submitLabel: SubmitLabel = .next,
        note: FieldNote? = nil,
        accessibilityIdentifier: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                TextField(placeholder, text: binding(for: keyPath))
                    .textInputAutocapitalization(textInputAutocapitalization)
                    .autocorrectionDisabled(autocorrectionDisabled)
                    .keyboardType(keyboardType)
                    .font(textStyle.font)
                    .multilineTextAlignment(.leading)
                    .focused($focusedField, equals: field)
                    .submitLabel(submitLabel)
                    .onSubmit { advance(from: field) }
                    .accessibilityIdentifier(accessibilityIdentifier)

                // The system text field's clear button, which SwiftUI's TextField doesn't offer.
                if focusedField == field && !draft[keyPath: keyPath].isEmpty {
                    Button {
                        binding(for: keyPath).wrappedValue = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear")
                    .accessibilityIdentifier("\(accessibilityIdentifier).clear")
                }
            }

            fieldValidationMessage(validationMessage)
            if validationMessage == nil, let note {
                VStack(alignment: .leading, spacing: 2) {
                    Text(note.text)
                        .accessibilityIdentifier("\(accessibilityIdentifier).note")
                    if let detail = note.detail {
                        Text(detail)
                            .monospaced()
                            .textSelection(.enabled)
                            .accessibilityIdentifier("\(accessibilityIdentifier).note.detail")
                    }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture {
            focusedField = field
        }
    }

    /// A line under a field, and the server's own words under it.
    private struct FieldNote {
        let text: String
        var detail: String?
    }

    /// Under a backend's path: what the server's last check found wrong there, or, on Automatic, where it
    /// found the program.
    private func executablePathNote(for backend: SessionBackend, path: String) -> FieldNote? {
        if let problem = backendProblems[backend] {
            return FieldNote(text: problem.pathNote(for: backend), detail: problem.detail)
        }
        guard path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let found = foundExecutables[backend]
        else {
            return nil
        }
        return FieldNote(text: "Using \(found)")
    }

    private func tmuxExecutableInputRow() -> some View {
        textInputRow(
            title: "tmux Executable Path",
            placeholder: "Automatic",
            keyPath: \.tmuxExecutablePath,
            field: .tmuxExecutablePath,
            validationMessage: tmuxExecutablePathMessage,
            keyboardType: .URL,
            note: executablePathNote(for: .tmux, path: draft.tmuxExecutablePath),
            accessibilityIdentifier: "connection.tmux-executable"
        )
    }

    private func herdrExecutableInputRow() -> some View {
        textInputRow(
            title: "Herdr Executable Path",
            placeholder: "Automatic",
            keyPath: \.herdrExecutablePath,
            field: .herdrExecutablePath,
            validationMessage: herdrExecutablePathMessage,
            keyboardType: .URL,
            submitLabel: .go,
            note: executablePathNote(for: .herdr, path: draft.herdrExecutablePath),
            accessibilityIdentifier: "connection.herdr-executable"
        )
    }

    private func sessionNameInputRow(title: String) -> some View {
        textInputRow(
            title: title,
            placeholder: draft.backend == .herdr ? SessionBackend.herdr.defaultSessionName : "e.g. main, work",
            keyPath: \.sessionName,
            field: .sessionName,
            validationMessage: sessionNameMessage,
            submitLabel: .go,
            note: sessionNameNote,
            accessibilityIdentifier: "connection.session"
        )
    }

    /// tmux keeps a name with '.' or ':' with '_' in their place, and that's the name Remux saves.
    private var sessionNameNote: FieldNote? {
        guard draft.backend == .tmux else { return nil }
        let name = draft.sessionName.trimmingCharacters(in: .whitespacesAndNewlines)
        let kept = TmuxSessionName.kept(name)
        return kept == name ? nil : FieldNote(text: "tmux will name it \(kept).")
    }

    private func passwordInputRow(validationMessage: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Password")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)

            SecureField(isClosing ? "" : "Required", text: secureBinding(for: \.password))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .multilineTextAlignment(.leading)
                .focused($focusedField, equals: .password)
                .submitLabel(nextField(after: .password) == nil ? .go : .next)
                .onSubmit { advance(from: .password) }
                .frame(minHeight: 28)
                .accessibilityIdentifier("connection.password")

            fieldValidationMessage(validationMessage)
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture {
            focusedField = .password
        }
    }

    private func tailscaleAuthenticationRow() -> some View {
        Text(
            "Signs in with your Tailscale identity, so you don’t need a password or key. " +
            "If Tailscale asks you to verify, Remux offers to open the verification page."
        )
        .font(.footnote)
        .foregroundStyle(.secondary)
        .padding(.vertical, 6)
        .accessibilityIdentifier("connection.authentication.tailscale-info")
    }

    @ViewBuilder
    private func privateKeyInputRows() -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let inspection = privateKeyInspection {
                privateKeySelectedRows(inspection)
            } else {
                privateKeyEmptyRows()
            }

            fieldValidationMessage(privateKeyImportError ?? validation.privateKey)
        }
        .padding(.vertical, 6)

        if shouldShowPrivateKeyPassphrase {
            privateKeyPassphraseRow()
        }
    }

    private func binding(for keyPath: WritableKeyPath<TmuxConnectionDraft, String>) -> Binding<String> {
        Binding(
            get: { draft[keyPath: keyPath] },
            set: { newValue in
                onChange { draft in
                    draft[keyPath: keyPath] = newValue
                }
            }
        )
    }

    private func secureBinding(
        for keyPath: WritableKeyPath<TmuxConnectionDraft, String>
    ) -> Binding<String> {
        isClosing ? .constant("") : binding(for: keyPath)
    }

    private var authenticationKindBinding: Binding<SSHAuthenticationKind> {
        Binding(
            get: { draft.authenticationKind },
            set: { newValue in
                privateKeyImportError = nil
                publicKeyCopyMessage = nil
                onChange { draft in
                    draft.authenticationKind = newValue
                }
            }
        )
    }

    private var importedPrivateKeyTitle: String {
        if draft.secureEnclaveKey != nil {
            return "Secure Enclave key"
        }
        if !draft.privateKeyFileName.isEmpty {
            return draft.privateKeyFileName
        }
        return privateKeyInspection?.keyType.displayName ?? "Private key"
    }

    private var importedPrivateKeySubtitle: String {
        if let inspection = privateKeyInspection {
            return "\(inspection.keyType.displayName) \(inspection.publicFingerprint)"
        }
        return "Private key"
    }

    private var privateKeyInspection: SSHPrivateKeyInspection? {
        try? draft.privateKeyCredential.inspect()
    }

    private var shouldShowPrivateKeyPassphrase: Bool {
        guard draft.authenticationKind == .privateKey else {
            return false
        }
        return privateKeyInspection?.isEncrypted == true || !draft.privateKeyPassphrase.isEmpty
    }

    private func privateKeyEmptyRows() -> some View {
        VStack(alignment: .leading, spacing: 0) {
            privateKeyActionButton(
                title: "Import private key",
                systemImage: "square.and.arrow.down",
                accessibilityIdentifier: "connection.private-key.import"
            ) {
                presentPrivateKeyImporter()
            }

            privateKeyActionDivider()

            privateKeyActionButton(
                title: "Paste private key",
                systemImage: "doc.on.clipboard",
                accessibilityIdentifier: "connection.private-key.paste"
            ) {
                pastePrivateKeyFromClipboard()
            }

            privateKeyActionDivider()

            if SecureEnclaveSSHKey.isSupported {
                privateKeyActionButton(
                    title: "Generate Secure Enclave key",
                    systemImage: "lock.shield",
                    accessibilityIdentifier: "connection.private-key.generate-secure-enclave",
                    showsDeviceKeyInfo: true
                ) {
                    generateSecureEnclaveKey()
                }

                privateKeyActionDivider()
            }

            privateKeyActionButton(
                title: "Generate ED25519 key",
                systemImage: "key.horizontal",
                accessibilityIdentifier: "connection.private-key.generate"
            ) {
                generatePrivateKey()
            }
        }
    }

    private func privateKeySelectedRows(_ inspection: SSHPrivateKeyInspection) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            privateKeySelectedSummary()

            privateKeySectionDivider()

            privateKeyCopyPublicKeyButton(inspection)

            privateKeySectionDivider()

            privateKeyInstallButton()

            privateKeySectionDivider()

            privateKeyChangeMenu()
        }
    }

    private func privateKeySelectedSummary() -> some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(importedPrivateKeyTitle)
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(importedPrivateKeySubtitle)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 12)

            if draft.secureEnclaveKey != nil {
                DeviceKeyInfoButton()
            }
        }
    }

    private func privateKeyCopyPublicKeyButton(_ inspection: SSHPrivateKeyInspection) -> some View {
        Button {
            copyPublicKey(inspection.publicKeyLine)
        } label: {
            privateKeyOutcomeLabel(
                title: "Copy public key",
                subtitle: "Add to ~/.ssh/authorized_keys on the server",
                systemImage: "doc.on.doc",
                outcome: publicKeyCopyMessage.map { message in
                    PrivateKeyActionOutcome(
                        message: message,
                        systemImage: "checkmark",
                        style: AnyShapeStyle(.secondary),
                        accessibilityIdentifier: "connection.private-key.copy-status"
                    )
                }
            )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("connection.private-key.copy-public")
    }

    private func privateKeyInstallButton() -> some View {
        let target: SSHPublicKeyInstallTarget?
        do {
            target = try publicKeyInstallTarget(draft)
        } catch {
            target = nil
        }
        let outcome: PrivateKeyActionOutcome? = if let confirmation = publicKeyInstallConfirmation,
                                                   let target,
                                                   confirmation.matches(target) {
            PrivateKeyActionOutcome(
                message: confirmation.success.message,
                systemImage: "checkmark.circle.fill",
                style: AnyShapeStyle(.green),
                accessibilityIdentifier: "connection.private-key.install-status"
            )
        } else {
            nil
        }

        return Button {
            dismissKeyboard()
            guard let target, let setupSessionID else { return }
            publicKeyInstallRequest = SSHPublicKeyInstallRequest(
                draft: draft,
                target: target,
                setupSessionID: setupSessionID
            )
        } label: {
            privateKeyOutcomeLabel(
                title: "Install on Server",
                subtitle: "Add this public key using a one-time password",
                systemImage: "square.and.arrow.down.on.square",
                outcome: outcome
            )
        }
        .buttonStyle(.plain)
        .disabled(isActionInProgress || target == nil || setupSessionID == nil)
        .accessibilityIdentifier("connection.private-key.install")
    }

    /// Once the row's action has run, its outcome takes the place of the
    /// icon and the explanatory subtitle.
    private func privateKeyOutcomeLabel(
        title: String,
        subtitle: String,
        systemImage: String,
        outcome: PrivateKeyActionOutcome?
    ) -> some View {
        let style = outcome?.style ?? AnyShapeStyle(.secondary)
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: outcome?.systemImage ?? systemImage)
                .font(.body.weight(.semibold))
                .foregroundStyle(style)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .foregroundStyle(.primary)

                Group {
                    if let outcome {
                        Text(outcome.message)
                            .accessibilityIdentifier(outcome.accessibilityIdentifier)
                    } else {
                        Text(subtitle)
                    }
                }
                .font(.footnote)
                .foregroundStyle(style)
            }

            Spacer(minLength: 12)
        }
        .contentShape(Rectangle())
    }

    private func acceptPublicKeyInstallCompletion(
        _ completion: SSHPublicKeyInstallCompletion
    ) {
        let activeTarget: SSHPublicKeyInstallTarget
        do {
            activeTarget = try publicKeyInstallTarget(draft)
        } catch {
            return
        }
        guard completion.matchesActiveSetup(
            target: activeTarget,
            setupSessionID: setupSessionID
        ) else {
            return
        }
        publicKeyInstallConfirmation = SSHPublicKeyInstallConfirmation(
            success: completion.success,
            target: completion.target
        )
    }

    private func privateKeyChangeMenu() -> some View {
        Menu {
            Button {
                presentPrivateKeyImporter()
            } label: {
                Label("Import Different Key", systemImage: "square.and.arrow.down")
            }

            Button {
                pastePrivateKeyFromClipboard()
            } label: {
                Label("Paste Different Key", systemImage: "doc.on.clipboard")
            }

            Button {
                generatePrivateKey()
            } label: {
                Label("Generate New ED25519 Key", systemImage: "key.horizontal")
            }

            if SecureEnclaveSSHKey.isSupported {
                Button {
                    generateSecureEnclaveKey()
                } label: {
                    Label("Generate Secure Enclave Key", systemImage: "lock.shield")
                }
            }

            Button(role: .destructive) {
                removePrivateKey()
            } label: {
                Label("Remove Private Key", systemImage: "trash")
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "ellipsis.circle")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 3) {
                    Text("Change Key")
                        .foregroundStyle(.primary)

                    Text("Import, paste, generate, remove")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 12)

                Image(systemName: "chevron.up.chevron.down")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("connection.private-key.change")
    }

    private func privateKeyPassphraseRow() -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Key Passphrase")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)

            SecureField(
                isClosing ? "" : "Required for encrypted keys",
                text: secureBinding(for: \.privateKeyPassphrase)
            )
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .multilineTextAlignment(.leading)
            .focused($focusedField, equals: .privateKeyPassphrase)
            .submitLabel(nextField(after: .privateKeyPassphrase) == nil ? .go : .next)
            .onSubmit { advance(from: .privateKeyPassphrase) }
            .frame(minHeight: 28)
            .accessibilityIdentifier("connection.private-key.passphrase")

            fieldValidationMessage(validation.privateKeyPassphrase)
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture {
            focusedField = .privateKeyPassphrase
        }
    }

    /// `showsDeviceKeyInfo` adds the info button about keys made on this device, apart from the row's own tap.
    private func privateKeyActionButton(
        title: String,
        systemImage: String,
        accessibilityIdentifier: String,
        isDestructive: Bool = false,
        showsDeviceKeyInfo: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 0) {
            Button(action: action) {
                HStack(spacing: 12) {
                    Image(systemName: systemImage)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(isDestructive ? Color.red : Color.secondary)
                        .frame(width: 22)

                    Text(title)
                        .foregroundStyle(isDestructive ? Color.red : Color.primary)
                        .lineLimit(1)

                    Spacer(minLength: 12)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(accessibilityIdentifier)

            if showsDeviceKeyInfo {
                DeviceKeyInfoButton()
            }
        }
    }

    private func privateKeyActionDivider() -> some View {
        Rectangle()
            .fill(LibraryHomePalette.separator)
            .frame(height: 1)
            .padding(.leading, 34)
    }

    private func privateKeySectionDivider() -> some View {
        Rectangle()
            .fill(LibraryHomePalette.separator)
            .frame(height: 1)
    }

    private func presentPrivateKeyImporter() {
        privateKeyImportError = nil
        dismissKeyboard()
        isPrivateKeyImporterPresented = true
    }

    private func handlePrivateKeyImport(_ result: Result<[URL], Error>) {
        do {
            guard let url = try result.get().first else { return }
            let hasScopedAccess = url.startAccessingSecurityScopedResource()
            defer {
                if hasScopedAccess {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            guard data.count <= SSHPrivateKeyInspector.maxByteCount else {
                throw SSHPrivateKeyInspectionError.tooLarge
            }
            guard let pem = String(data: data, encoding: .utf8) else {
                throw SSHPrivateKeyInspectionError.invalidOpenSSHPrivateKey
            }

            let inspection = try SSHPrivateKeyInspector.inspect(pem)
            privateKeyImportError = nil
            publicKeyCopyMessage = nil
            onChange { draft in
                draft.authenticationKind = .privateKey
                draft.secureEnclaveKey = nil
                draft.privateKeyPEM = inspection.normalizedPEM
                draft.privateKeyFileName = url.lastPathComponent
                draft.privateKeyPassphrase = ""
            }
        } catch {
            if let error = error as? SSHPrivateKeyInspectionError {
                privateKeyImportError = error.localizedDescription
            } else {
                privateKeyImportError = "Private key could not be imported."
            }
        }
    }

    private func removePrivateKey() {
        privateKeyImportError = nil
        publicKeyCopyMessage = nil
        Haptic.tap()
        onChange { draft in
            draft.secureEnclaveKey = nil
            draft.privateKeyPEM = ""
            draft.privateKeyFileName = ""
            draft.privateKeyPassphrase = ""
        }
    }

    private func pastePrivateKeyFromClipboard() {
        guard let pem = UIPasteboard.general.string else {
            privateKeyImportError = "Clipboard does not contain a private key."
            Haptic.error()
            return
        }

        do {
            let inspection = try SSHPrivateKeyInspector.inspect(pem)
            privateKeyImportError = nil
            publicKeyCopyMessage = nil
            Haptic.tap()
            onChange { draft in
                draft.authenticationKind = .privateKey
                draft.secureEnclaveKey = nil
                draft.privateKeyPEM = inspection.normalizedPEM
                draft.privateKeyFileName = "Pasted private key"
                draft.privateKeyPassphrase = ""
            }
        } catch {
            if let error = error as? SSHPrivateKeyInspectionError {
                privateKeyImportError = error.localizedDescription
            } else {
                privateKeyImportError = "Clipboard private key could not be read."
            }
            Haptic.error()
        }
    }

    private func generateSecureEnclaveKey() {
        do {
            let key = try SecureEnclaveSSHKey.generate()
            privateKeyImportError = nil
            publicKeyCopyMessage = nil
            onChange { draft in
                draft.authenticationKind = .privateKey
                draft.privateKeyPEM = ""
                draft.privateKeyPassphrase = ""
                draft.privateKeyFileName = ""
                draft.secureEnclaveKey = key
            }
            Haptic.tap()
        } catch {
            privateKeyImportError = error.localizedDescription
            Haptic.error()
        }
    }

    private func generatePrivateKey() {
        let generated = SSHPrivateKeyInspector.generateEd25519()
        privateKeyImportError = nil
        publicKeyCopyMessage = nil
        Haptic.tap()
        onChange { draft in
            draft.authenticationKind = .privateKey
            draft.secureEnclaveKey = nil
            draft.privateKeyPEM = generated.privateKeyPEM
            draft.privateKeyFileName = "Generated ED25519 key"
            draft.privateKeyPassphrase = ""
        }
    }

    private func copyPublicKey(_ publicKeyLine: String) {
        UIPasteboard.general.string = publicKeyLine
        publicKeyCopyMessage = "Copied"
        Haptic.tap()
    }

    @ViewBuilder
    private func fieldValidationMessage(_ message: String?) -> some View {
        if let message {
            Text(message)
                .font(.footnote)
                .foregroundStyle(.red)
        }
    }
}

private extension ConnectionSetupView {
    var primaryActionTitle: String {
        switch mode {
        case .newServer:
            "Add"
        case .newWorkspace:
            "Start"
        case .editServer(_, let reconnectWorkspaceID):
            reconnectWorkspaceID == nil ? "Save" : "Connect"
        case .editWorkspace:
            "Save"
        }
    }
}

private struct ConnectionServerSummaryRow: View {
    let draft: TmuxConnectionDraft

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "server.rack")
                .font(.callout.weight(.semibold))
                .foregroundStyle(LibraryHomePalette.rowIconForeground)
                .frame(width: 30, height: 30)
                .background(LibraryHomePalette.rowIconSurface, in: RoundedRectangle(cornerRadius: 7))

            VStack(alignment: .leading, spacing: 4) {
                Text(draft.displayName)
                    .font(.headline)
                    .lineLimit(1)

                Text("\(draft.username)@\(draft.host)\(draft.port == "22" ? "" : ":\(draft.port)")")
                    .font(.footnote.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

@MainActor
private func dismissKeyboard() {
    UIApplication.shared.sendAction(
        #selector(UIResponder.resignFirstResponder),
        to: nil,
        from: nil,
        for: nil
    )
}

private extension View {
    /// Runs `action` when someone pulls down this sheet while `interactiveDismissDisabled` holds it, so the sheet can
    /// ask what to do, as iOS's own forms do. SwiftUI only reports dismissals that happen.
    func onSheetDismissAttempt(_ action: @escaping () -> Void) -> some View {
        background(SheetDismissAttemptObserver(action: action))
    }
}

/// UIKit tells a sheet's presentation controller delegate about a refused pull. SwiftUI owns that delegate, so the
/// observer puts a proxy in front of it that reports the attempt and passes every other call on, which keeps SwiftUI's
/// own handling, such as running the sheet's `onDismiss`.
private struct SheetDismissAttemptObserver: UIViewControllerRepresentable {
    let action: () -> Void

    func makeUIViewController(context: Context) -> Observer {
        let observer = Observer()
        observer.proxy.onAttempt = action
        return observer
    }

    func updateUIViewController(_ observer: Observer, context: Context) {
        observer.proxy.onAttempt = action
    }

    final class Observer: UIViewController {
        /// Kept here: the presentation controller holds its delegate weakly.
        let proxy = DismissAttemptProxy()

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            // The sheet's presentation controller belongs to the outermost controller of its content.
            var root: UIViewController = self
            while let parent = root.parent {
                root = parent
            }
            guard let presentation = root.presentationController,
                  !(presentation.delegate is DismissAttemptProxy)
            else { return }
            // Set first, so the proxy already answers for SwiftUI's delegate when UIKit first asks it.
            proxy.forwardee = presentation.delegate
            presentation.delegate = proxy
        }
    }

    final class DismissAttemptProxy: NSObject, UIAdaptivePresentationControllerDelegate {
        weak var forwardee: (any UIAdaptivePresentationControllerDelegate)?
        var onAttempt: () -> Void = {}

        func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) {
            onAttempt()
            forwardee?.presentationControllerDidAttemptToDismiss?(presentationController)
        }

        override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || forwardee?.responds(to: selector) == true
        }

        override func forwardingTarget(for selector: Selector!) -> Any? {
            forwardee?.responds(to: selector) == true ? forwardee : super.forwardingTarget(for: selector)
        }
    }
}

private struct FailureView: View {
    let message: String

    var body: some View {
        VStack(spacing: 12) {
            Text("Remux failed")
                .font(.headline)
            Text(message)
                .font(.footnote)
                .multilineTextAlignment(.center)
        }
        .padding()
    }
}

private extension View {
    /// The form's key action uses the prominent style iOS 26 gives confirmation buttons.
    @ViewBuilder
    func prominentConfirmationStyle() -> some View {
        if #available(iOS 26.0, *) {
            buttonStyle(.glassProminent)
        } else {
            fontWeight(.semibold)
        }
    }
}
