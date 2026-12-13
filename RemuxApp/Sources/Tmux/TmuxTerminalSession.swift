import Foundation
import GhosttyKit
import UIKit

/// MainActor owner of one control attachment and one retained renderer surface
/// for every live pane. Active-window visibility and focus are projections of
/// authoritative tmux topology, drawn only while the root shows the session.
@MainActor
final class TmuxTerminalSession: ObservableObject {
    @Published private(set) var state: TmuxSessionController.SessionState = .detached(nil)
    @Published private(set) var topology: TmuxSessionController.TopologySnapshot?
    @Published private(set) var livePaneIDs: Set<TmuxPaneID> = []
    @Published private(set) var lastFailedRequest: TmuxSessionController.Request?
    @Published private(set) var transportFailure: TerminalDisconnectReason?
    @Published private(set) var viewportMeasurement: GhosttyTerminalViewportMeasurement?

    private let app: ghostty_app_t
    private(set) var controller: TmuxSessionController!
    private let link: TmuxSessionLink
    private let baseSurfaceConfig: () -> ghostty_terminal_surface_config_s
    private let paneViewTheme: () -> TerminalTheme
    /// The tmux path set in Edit Server, nil for Automatic: what a tmux that can't run says depends on it.
    private let tmuxPath: String?
    private var hasBeenReady = false

    typealias PaneSurfaceCreator = @MainActor (
        ghostty_app_t,
        TmuxSessionController,
        TmuxSessionController.RetainedPaneTerminal,
        ghostty_terminal_surface_config_s,
        GhosttySurfaceDisplayMetrics,
        TerminalTheme,
        @escaping @MainActor (TmuxPaneID) -> Void,
        @escaping @MainActor (Result<TmuxPaneSurface, TerminalPaneRenderer.CreateError>) -> Void
    ) -> Void
    private let createPaneSurface: PaneSurfaceCreator

    @Published private(set) var surfacesByPaneID: [TmuxPaneID: TmuxPaneSurface] = [:]
    /// Previews are captured one at a time: the generation tells a capture it was ended, and the
    /// awaited pane is the one whose frame it waits for.
    private var pickerPreviewCapture: (generation: Int, awaitedPaneID: TmuxPaneID?) = (0, nil)
    private var pendingTerminalsByPaneID: [
        TmuxPaneID: TmuxSessionController.RetainedPaneTerminal
    ] = [:]
    private var creatingPaneIDs: Set<TmuxPaneID> = []
    private var presentationFailures: [TmuxPaneID: TerminalDisconnectReason] = [:]
    // Also invalidates the screen when an unselected pane changes presentation.
    @Published private(set) var presentationRevision: UInt64 = 0

    func presentation(for paneID: TmuxPaneID?) -> TerminalPanePresentation {
        guard let paneID else { return .pending }
        if let failure = presentationFailures[paneID] { return .failed(failure) }
        guard livePaneIDs.contains(paneID) else { return .pending }
        return surfacesByPaneID[paneID]?.renderer.presentation ?? .pending
    }

    private func presentationDidChange() {
        presentationRevision &+= 1
    }

    private func failPresentation(_ paneID: TmuxPaneID, message: String) {
        guard !isShutDown, topology?.panes.contains(where: { $0.id == paneID }) == true else { return }
        presentationFailures[paneID] = TerminalDisconnectReason(kind: .runtime, message: message)
        presentationDidChange()
    }
    private var isAppActive = true
    /// Whether the root shows this session. A session that isn't shown stays attached and keeps its
    /// terminals current; it only stops drawing.
    private(set) var isSelected = true
    private var didStartLink = false
    private var linkIsActive = false
    private var isShutDown = false
    private var shutdownDrainContinuation: CheckedContinuation<Void, Never>?
    /// Renderers whose surfaces aren't freed yet. Ghostty requires the app to outlive every surface,
    /// so a shutdown returns, and its owner frees the app, only once this is back to zero.
    private var closingRenderers = 0
    private var closesDrainedContinuation: CheckedContinuation<Void, Never>?

    private final class Relay: @unchecked Sendable {
        weak var target: TmuxTerminalSession?
    }

    init(
        app: ghostty_app_t,
        transport: any TmuxControlTransport,
        baseSurfaceConfig: @escaping () -> ghostty_terminal_surface_config_s,
        paneViewTheme: @escaping () -> TerminalTheme,
        tmuxPath: String? = nil,
        zoomOwner: TmuxZoomOwner? = nil,
        createPaneSurface: @escaping PaneSurfaceCreator = TmuxPaneSurface.create
    ) {
        self.app = app
        self.baseSurfaceConfig = baseSurfaceConfig
        self.paneViewTheme = paneViewTheme
        self.tmuxPath = tmuxPath
        self.createPaneSurface = createPaneSurface

        let relay = Relay()
        let controller = TmuxSessionController(callbacks: TmuxSessionController.Callbacks(
            onState: { state in
                MainActor.assumeIsolated { relay.target?.handleState(state) }
            },
            onTopology: { topology in
                MainActor.assumeIsolated { relay.target?.handleTopology(topology) }
            },
            onPaneRemoved: { paneID in
                MainActor.assumeIsolated { relay.target?.handlePaneRemoved(paneID) }
            },
            onPaneTerminal: { terminal in
                MainActor.assumeIsolated { relay.target?.handlePaneTerminal(terminal) }
            },
            onActivePaneChanged: { paneID, renderHold, generation in
                MainActor.assumeIsolated {
                    relay.target?.handleActivePaneChanged(paneID, renderHold: renderHold, generation: generation)
                }
            },
            onPaneSurfaceFailed: { paneID, failedSurface in
                MainActor.assumeIsolated {
                    relay.target?.handlePaneSurfaceFailure(paneID, failedSurface: failedSurface)
                }
            },
            onRequestFailed: { request in
                MainActor.assumeIsolated { relay.target?.handleRequestFailed(request) }
            }
        ), zoomOwner: zoomOwner)
        self.controller = controller
        self.link = TmuxSessionLink(controller: controller, transport: transport)
        relay.target = self
    }

    // MARK: Connection

    func connect(viewport: TmuxControlViewport?) {
        guard !isShutDown, !didStartLink, let viewport else { return }
        didStartLink = true
        linkIsActive = true
        transportFailure = nil
        let link = self.link
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try await link.start(viewport: viewport)
            } catch {
                await self?.connectFailed(link: link, error: error)
            }
        }
    }

    private func connectFailed(link failed: TmuxSessionLink, error: any Error) async {
        await failed.stop()
        guard !isShutDown, link === failed, linkIsActive else { return }
        linkIsActive = false
        transportFailure = GhosttyTerminalDisconnectReasonClassifier.tmuxStartFailure(error, tmuxPath: tmuxPath)
        state = .detached(nil)
    }

    func disconnect() async {
        guard linkIsActive else { return }
        linkIsActive = false
        await link.stop()
        controller.attachmentStopped()
    }

    func invalidateInactiveTransportOnForeground(
        willInvalidate: (TerminalDisconnectReason) -> Void
    ) async -> TerminalDisconnectReason? {
        guard linkIsActive else { return nil }
        guard let isActive = await link.controlChannelIsActive(), !isActive else { return nil }
        guard linkIsActive, !isShutDown else { return nil }
        let reason = GhosttyTerminalDisconnectReasonClassifier.foregroundMissingHost()
        willInvalidate(reason)
        await link.invalidateTransport()
        return reason
    }

    func shutdown() async {
        guard !isShutDown else { return }
        isShutDown = true
        endKeyboardHold()
        livePaneIDs.removeAll()
        pendingTerminalsByPaneID.removeAll()

        if !creatingPaneIDs.isEmpty {
            await withCheckedContinuation { shutdownDrainContinuation = $0 }
        }
        for surface in surfacesByPaneID.values {
            closeRetainedSurface(surface)
        }
        if closingRenderers > 0 {
            await withCheckedContinuation { closesDrainedContinuation = $0 }
        }
        linkIsActive = false
        await link.stop()
        await withCheckedContinuation { continuation in
            controller.shutdown { continuation.resume() }
        }
    }

    private func resumeShutdownDrainIfQuiescent() {
        guard creatingPaneIDs.isEmpty, let continuation = shutdownDrainContinuation else { return }
        shutdownDrainContinuation = nil
        continuation.resume()
    }

    // MARK: Native callbacks

    private func handleState(_ newState: TmuxSessionController.SessionState) {
        if case .detached(let reason) = newState, let reason {
            let category: String = switch reason {
            case .serverExited: "server_exited"
            case .channelAborted: "control_protocol_error"
            case .outOfMemory: "session_sync_failed"
            case .transportClosed: "transport_closed"
            case .sessionEnded: "session_ended"
            }
            NSLog("Remux tmux detached: %@", category)
        }
        if case .ready = newState {
            hasBeenReady = true
        }
        // tmux refuses an attach to a session it doesn't have before the session ever shows ("can't find
        // session", or "no sessions" with no server); the control client reads that refusal as a failure.
        if case .detached(.channelAborted) = newState, !hasBeenReady {
            applyState(.detached(.sessionEnded))
            return
        }
        applyState(newState)
    }

    private func applyState(_ newState: TmuxSessionController.SessionState) {
        state = newState
        switch newState {
        case .detached, .closed:
            reconcilePresentationActivity()
            linkIsActive = false
            Task { await link.stop() }
        case .ready:
            reconcilePresentationActivity()
        case .attaching, .syncing:
            break
        }
    }

    func handleTopology(_ snapshot: TmuxSessionController.TopologySnapshot) {
        reportedTopology = snapshot
        keyboardHoldTopologyChanged(snapshot)
        publishTopology()
        let paneIDs = Set(snapshot.panes.map(\.id))
        livePaneIDs = Set(snapshot.panes.lazy.filter { $0.phase == .live }.map(\.id))
        pendingTerminalsByPaneID = pendingTerminalsByPaneID.filter { paneIDs.contains($0.key) }
        presentationFailures = presentationFailures.filter { paneIDs.contains($0.key) }
        for paneID in pendingTerminalsByPaneID.keys.sorted() {
            createSurfaceIfPossible(paneID: paneID)
        }
        reconcilePresentationActivity()
        reconcileKeyboardSize()
    }

    private func handlePaneRemoved(_ paneID: TmuxPaneID) {
        livePaneIDs.remove(paneID)
        pendingTerminalsByPaneID.removeValue(forKey: paneID)
        presentationFailures.removeValue(forKey: paneID)
        presentationDidChange()
        guard let surface = surfacesByPaneID[paneID] else { return }
        closeRetainedSurface(surface)
    }

    private func handlePaneTerminal(
        _ terminal: TmuxSessionController.RetainedPaneTerminal
    ) {
        let paneID = terminal.paneID
        guard !isShutDown, presentationFailures[paneID] == nil,
              topology?.panes.contains(where: { $0.id == paneID }) == true
        else { return }

        // The retained terminal handoff is the native client's live boundary.
        // Hydration completion does not emit a second topology snapshot, so a
        // pane first reported as hydrating must become capture-eligible here.
        markPaneLiveAfterTerminalHandoff(paneID)

        guard
              surfacesByPaneID[paneID] == nil,
              pendingTerminalsByPaneID[paneID] == nil
        else { return }
        pendingTerminalsByPaneID[paneID] = terminal
        createSurfaceIfPossible(paneID: paneID)
    }

    private func markPaneLiveAfterTerminalHandoff(_ paneID: TmuxPaneID) {
        livePaneIDs.insert(paneID)
    }

    private func handleActivePaneChanged(_ paneID: TmuxPaneID, renderHold: Bool, generation: UInt64) {
        surfacesByPaneID[paneID]?.renderer.refreshInteractionState()
        keyboardHoldProgressed(paneID, renderHold: renderHold, generation: generation)
        // A program entering or leaving the alternate screen changes no topology.
        reconcileKeyboardSize()
    }

    private func handleRendererFailure(_ paneID: TmuxPaneID) {
        guard !isShutDown else { return }
        if case .failed = presentation(for: paneID) { return }
        guard let surface = surfacesByPaneID[paneID] else {
            failPresentation(paneID, message: "Terminal pane could not be initialized. Reconnect to try again.")
            return
        }
        guard let topology,
              let metrics = presentationMetrics(for: paneID, in: topology)
        else {
            surface.renderer.failPresentation(message: "Terminal renderer is unavailable. Reconnect to try again.")
            return
        }
        surface.replaceRenderer(
            baseConfig: baseSurfaceConfig(),
            metrics: metrics,
            theme: paneViewTheme()
        ) { [weak self, weak surface] result in
            guard let self else { return }
            switch result {
            case .replaced:
                if let surface,
                   surfacesByPaneID[paneID] === surface {
                    self.reconcilePresentationActivity()
                }
            case .busy:
                break
            case .failed:
                GhosttyRuntimeTrace.diagnostics(
                    "tmuxPane.rendererReplacement failed pane=\(paneID)"
                )
            }
        }
    }

    private func handlePaneSurfaceFailure(
        _ paneID: TmuxPaneID,
        failedSurface: TmuxSessionController.TerminalSurfaceHandle?
    ) {
        guard !isShutDown else { return }
        guard let failedSurface else {
            failPresentation(paneID, message: "Terminal pane could not be initialized. Reconnect to try again.")
            return
        }
        guard let surface = surfacesByPaneID[paneID],
              surface.renderer.rawSurface == failedSurface.value
        else { return }
        surface.renderer.reportRendererFailure()
    }

    private func handleRequestFailed(_ request: TmuxSessionController.Request) {
        lastFailedRequest = request
    }

    // MARK: Viewport and surface creation

    func updateViewportMeasurement(_ measurement: GhosttyTerminalViewportMeasurement) {
        guard measurement != viewportMeasurement else { return }
        viewportMeasurement = measurement
        reconcileSurfaceDisplayMetrics()
        for paneID in pendingTerminalsByPaneID.keys.sorted() {
            createSurfaceIfPossible(paneID: paneID)
        }
        reconcilePresentationActivity()
        reconcileKeyboardSize()
    }

    private func createSurfaceIfPossible(paneID: TmuxPaneID) {
        guard !isShutDown,
              let topology,
              let metrics = presentationMetrics(for: paneID, in: topology),
              presentationFailures[paneID] == nil,
              let terminal = pendingTerminalsByPaneID[paneID],
              surfacesByPaneID[paneID] == nil,
              creatingPaneIDs.insert(paneID).inserted
        else { return }

        createPaneSurface(
            app,
            controller,
            terminal,
            baseSurfaceConfig(),
            metrics,
            paneViewTheme(),
            { [weak self] paneID in self?.handleRendererFailure(paneID) }
        ) { [weak self] result in
            guard let self else {
                if case .success(let surface) = result { surface.renderer.close() }
                return
            }
            creatingPaneIDs.remove(paneID)
            // The terminal stays pending until its renderer's creation and
            // registration finish, whatever the result.
            pendingTerminalsByPaneID.removeValue(forKey: paneID)
            switch result {
            case .failure(let error):
                failPresentation(paneID, message: "Terminal renderer could not be created. Reconnect to try again.")
                GhosttyRuntimeTrace.diagnostics(
                    "tmuxPane.createFailed pane=\(paneID) error=\(String(describing: error))"
                )
            case .success(let surface):
                guard !isShutDown,
                      self.topology?.panes.contains(where: { $0.id == paneID }) == true
                else {
                    close(surface.renderer)
                    resumeShutdownDrainIfQuiescent()
                    return
                }
                surface.renderer.onPresentationChange = { [weak self] in self?.presentationDidChange() }
                surfacesByPaneID[paneID] = surface
                // Registration crosses the writer queue. Geometry and settings
                // may have changed while this renderer was being admitted.
                if let failure = presentationFailures.removeValue(forKey: paneID) {
                    surface.renderer.failPresentation(message: failure.message)
                } else {
                    applyCurrentPresentationConfiguration(to: surface)
                }
                surface.renderer.setSceneActive(isAppActive)
                reconcilePresentationActivity()
                // A window shown before its pane had a picture is judged now that the pane can be read.
                reconcileKeyboardSize()
            }
            resumeShutdownDrainIfQuiescent()
        }
    }

    private func applyCurrentPresentationConfiguration(to surface: TmuxPaneSurface) {
        guard let topology,
              let metrics = presentationMetrics(for: surface.paneID, in: topology),
              surface.renderer.applyTerminalConfiguration(theme: paneViewTheme()),
              surface.renderer.updateDisplay(metrics: metrics)
        else {
            surface.renderer.failPresentation(message: "Terminal renderer could not apply its current configuration. Reconnect to try again.")
            return
        }
    }

    private func reconcileSurfaceDisplayMetrics() {
        guard let topology else { return }
        for (paneID, surface) in surfacesByPaneID {
            guard let metrics = presentationMetrics(for: paneID, in: topology) else {
                continue
            }
            _ = surface.renderer.updateDisplay(metrics: metrics)
        }
    }

    private func presentationMetrics(
        for paneID: TmuxPaneID,
        in topology: TmuxSessionController.TopologySnapshot
    ) -> GhosttySurfaceDisplayMetrics? {
        guard let viewportMeasurement,
              let pane = topology.panes.first(where: { $0.id == paneID })
        else { return nil }
        return viewportMeasurement.displayMetrics(columns: pane.columns, rows: pane.rows)
    }

    // MARK: Keyboard resize (slide-then-swap)

    /// A window size the software keyboard calls for: the rows above it.
    struct KeyboardWindowSize: Equatable {
        let windowID: TmuxWindowID
        let cols: UInt16
        let rows: UInt16
    }

    /// The pane the keyboard can resize: the only pane of the window on screen, whose program is on the alternate
    /// screen. Everything else only slides.
    enum KeyboardCandidate: Equatable {
        case none
        /// A one-pane window on screen whose pane can't be read yet (no picture of it yet).
        case unknown
        case pane(window: TmuxSessionController.WindowInfo, paneID: TmuxPaneID)

        var pane: (window: TmuxSessionController.WindowInfo, paneID: TmuxPaneID)? {
            if case .pane(let window, let paneID) = self { (window, paneID) } else { nil }
        }
    }

    /// `alternateScreen` is nil for a pane that can't be read yet.
    static func keyboardCandidate(
        in topology: TmuxSessionController.TopologySnapshot?,
        alternateScreen: (TmuxPaneID) -> Bool?
    ) -> KeyboardCandidate {
        guard let topology,
              let window = topology.windows.first(where: { $0.id == topology.activeWindowID }),
              let paneID = window.activePaneID,
              topology.panes.lazy.filter({ $0.windowID == window.id }).count == 1
        else { return .none }
        switch alternateScreen(paneID) {
        case nil: return .unknown
        case true?: return .pane(window: window, paneID: paneID)
        case false?: return .none
        }
    }

    /// The size the keyboard calls for: the screen's columns and the `rows` above the keyboard (nil while it is
    /// down) for `shown`, the candidate on screen, when they are fewer than the screen's own.
    static func keyboardWindowSize(
        rows: UInt16?,
        shown: (window: TmuxSessionController.WindowInfo, paneID: TmuxPaneID)?,
        screen: TmuxControlViewport?
    ) -> KeyboardWindowSize? {
        guard let rows, let shown, let screen, rows < screen.rows else { return nil }
        return KeyboardWindowSize(windowID: shown.window.id, cols: screen.columns, rows: rows)
    }

    /// The picture of the keyboard's pane, held at the size on screen while its program redraws at new rows. The
    /// topology is published as tmux reports it except for this window's and pane's size, so the pane's view keeps
    /// its grid and the renderer its last frame (`backend_sized_grid`) until the wait says the redraw is in.
    private struct KeyboardHold {
        let window: TmuxSessionController.WindowInfo
        let pane: TmuxSessionController.PaneInfo
        var wait: TerminalRedrawWait
    }

    /// The rows above the software keyboard, nil while it is down.
    private var keyboardTarget: UInt16?
    /// The window size last handed to the controller for the keyboard: what the keyboard's call is compared
    /// against, so a size is handed on once per change.
    private var keyboardRequest: KeyboardWindowSize?
    /// tmux is older than 3.3, which can't size one window: the keyboard only slides the picture.
    private var keyboardResizeUnsupported = false
    private var keyboardHold: KeyboardHold?
    private var keyboardHoldTimer: Task<Void, Never>?
    /// The newest topology tmux reported; `topology` is it with the held pane at the size on screen.
    private var reportedTopology: TmuxSessionController.TopologySnapshot?

    /// The rows above the software keyboard, or nil when it is down.
    func setKeyboardTarget(_ rows: UInt16?) {
        keyboardTarget = rows
        reconcileKeyboardSize()
    }

    private func alternateScreen(of paneID: TmuxPaneID) -> Bool? {
        surfacesByPaneID[paneID]?.renderer.interactionState?.alternateScreen
    }

    /// Makes the window size handed to the controller match what the keyboard calls for, judged from the newest
    /// topology and the panes' screens, acting only on a difference. A pane that can't be read yet is judged once
    /// it can, unless the keyboard is down. Whenever the size changes, the candidate's picture is held until its
    /// program has redrawn at the rows it now gets, the keyboard's or the screen's own; a change that leaves no
    /// candidate (a split, the program leaving the alternate screen) shows as it comes.
    private func reconcileKeyboardSize() {
        guard !isShutDown, !keyboardResizeUnsupported,
              keyboardTarget != nil || keyboardRequest != nil || keyboardHold != nil
        else { return }
        let candidate = Self.keyboardCandidate(in: reportedTopology, alternateScreen: alternateScreen(of:))
        if let hold = keyboardHold, !holds(hold, for: candidate) { releaseKeyboardHold() }
        guard candidate != .unknown || keyboardTarget == nil else { return }
        let shown = candidate.pane
        let screen = viewportMeasurement?.controlViewport
        let wanted = Self.keyboardWindowSize(rows: keyboardTarget, shown: shown, screen: screen)
        guard wanted != keyboardRequest else { return }
        keyboardRequest = wanted
        if let shown, let rows = wanted?.rows ?? screen?.rows,
           let pane = reportedTopology?.panes.first(where: { $0.id == shown.paneID }) {
            holdKeyboardPane(window: shown.window, pane: pane, rows: rows)
        }
        controller.setKeyboardWindowSize(wanted.map { ($0.windowID, $0.cols, $0.rows) }) { [weak self] in
            MainActor.assumeIsolated {
                self?.keyboardResizeUnsupported = true
                self?.keyboardRequest = nil
                self?.releaseKeyboardHold()
            }
        }
    }

    private func holdKeyboardPane(
        window: TmuxSessionController.WindowInfo,
        pane: TmuxSessionController.PaneInfo,
        rows: UInt16
    ) {
        if var hold = keyboardHold {
            hold.wait.retarget(rows)
            keyboardHold = hold
        } else {
            let wait = TerminalRedrawWait(shownRows: UInt16(clamping: window.height), targetRows: rows, askedAt: .now)
            keyboardHold = KeyboardHold(window: window, pane: pane, wait: wait)
        }
        GhosttyRuntimeTrace.perf("kbdhold.ask window=\(window.id) rows=\(rows)")
        holdFrameIfReturning()
        armKeyboardHoldTimer()
    }

    /// Asked for the rows on screen (the keyboard went back before the swap; the window was sized away and back),
    /// the pane's terminal can return to the grid its view holds before its program has redrawn for it, and the
    /// renderer, woken on the controller's queue, would draw that at once. Its frame is held from before the ask
    /// until the wait says show. If tmux never gets a size that leaves the rows on screen, the frame is held until
    /// the wait's limit.
    private func holdFrameIfReturning() {
        guard let hold = keyboardHold, hold.wait.targetRows == hold.wait.shownRows else { return }
        surfacesByPaneID[hold.pane.id]?.renderer.setHoldsFrame(true)
    }

    /// A hold belongs to the candidate on screen at the width it was asked at.
    private func holds(_ hold: KeyboardHold, for candidate: KeyboardCandidate) -> Bool {
        guard let shown = candidate.pane else { return false }
        return shown.window.id == hold.window.id && shown.paneID == hold.pane.id
            && shown.window.width == hold.window.width
    }

    /// The newest topology: the held pane's rows, and whether it is still the candidate at its width.
    private func keyboardHoldTopologyChanged(_ snapshot: TmuxSessionController.TopologySnapshot) {
        guard var hold = keyboardHold else { return }
        let candidate = Self.keyboardCandidate(in: snapshot, alternateScreen: alternateScreen(of:))
        guard holds(hold, for: candidate), let window = candidate.pane?.window else {
            endKeyboardHold()
            return
        }
        let verdict = hold.wait.rowsChanged(to: UInt16(clamping: window.height), at: .now)
        keyboardHold = hold
        if verdict == .show { endKeyboardHold() } else { armKeyboardHoldTimer() }
    }

    /// The active pane drew: `generation` counts its synchronized-output blocks and `renderHold` says one is open.
    private func keyboardHoldProgressed(_ paneID: TmuxPaneID, renderHold: Bool, generation: UInt64) {
        guard var hold = keyboardHold, hold.pane.id == paneID else { return }
        let verdict = hold.wait.progressed(revision: generation, busy: renderHold, at: .now)
        keyboardHold = hold
        if verdict == .show { releaseKeyboardHold() } else { armKeyboardHoldTimer() }
    }

    private func armKeyboardHoldTimer() {
        keyboardHoldTimer?.cancel()
        guard let due = keyboardHold?.wait.due else { return }
        keyboardHoldTimer = Task { [weak self] in
            try? await Task.sleep(until: due, clock: .continuous)
            guard !Task.isCancelled, let self, let hold = keyboardHold else { return }
            if hold.wait.verdict(at: .now) == .show { releaseKeyboardHold() } else { armKeyboardHoldTimer() }
        }
    }

    /// Ends the hold and shows the newest topology at its own sizes.
    private func releaseKeyboardHold() {
        guard keyboardHold != nil else { return }
        endKeyboardHold()
        publishTopology()
    }

    /// Ends the hold; the caller publishes the topology.
    private func endKeyboardHold() {
        keyboardHoldTimer?.cancel()
        keyboardHoldTimer = nil
        guard let hold = keyboardHold else { return }
        keyboardHold = nil
        GhosttyRuntimeTrace.perf("kbdhold.end window=\(hold.window.id)")
        surfacesByPaneID[hold.pane.id]?.renderer.setHoldsFrame(false)
    }

    /// Publishes the newest topology, with the held pane's window and pane at the size on screen.
    private func publishTopology() {
        guard var published = reportedTopology else { return }
        if let hold = keyboardHold {
            for index in published.windows.indices where published.windows[index].id == hold.window.id {
                published.windows[index].width = hold.window.width
                published.windows[index].height = hold.window.height
            }
            for index in published.panes.indices where published.panes[index].id == hold.pane.id {
                published.panes[index].width = hold.pane.width
                published.panes[index].height = hold.pane.height
                published.panes[index].terminalX = hold.pane.terminalX
                published.panes[index].terminalY = hold.pane.terminalY
                published.panes[index].columns = hold.pane.columns
                published.panes[index].rows = hold.pane.rows
            }
        }
        topology = published
        reconcileSurfaceDisplayMetrics()
    }

    // MARK: Composite presentation

    /// Before a pane's window is shown: a picker frame still pending must not complete into the
    /// window's presentation, and the pane prepares its picture while tmux confirms the switch, so it
    /// is ready when its view is attached instead of a UI update later. A pane that was shown before
    /// already has its picture; one never shown draws it off screen. tmux still decides the switch.
    func prepareForPaneSelection(paneID: TmuxPaneID) {
        guard !isShutDown else { return }
        cancelPickerPreview()
        surfacesByPaneID[paneID]?.renderer.prepare()
    }

    /// The preview of the window `paneID` is the active pane of: the window's rows around that pane's
    /// cursor, with every pane that has a part in them. The other panes are best-effort; without the
    /// active one there is no preview. A capture ends the one before it.
    func capturePickerPreview(
        paneID: TmuxPaneID,
        budget: GhosttyPanePreviewSession.PixelBudget
    ) async -> GhosttyPanePreviewSession.Preview? {
        cancelPickerPreview()
        let generation = pickerPreviewCapture.generation
        // A window whose panes change while they are captured is captured once more, as it then is.
        for _ in 0..<2 {
            guard let window = pickerPreviewWindow(activePaneID: paneID) else { return nil }
            let preview = await capturePickerPreview(
                of: window, activePaneID: paneID, budget: budget, generation: generation
            )
            guard generation == pickerPreviewCapture.generation else { return nil }
            if pickerPreviewWindow(activePaneID: paneID) == window { return preview }
        }
        return nil
    }

    /// Ends the running preview capture, whichever pane's frame it waits for.
    func cancelPickerPreview() {
        pickerPreviewCapture.generation += 1
        guard let paneID = pickerPreviewCapture.awaitedPaneID else { return }
        pickerPreviewCapture.awaitedPaneID = nil
        surfacesByPaneID[paneID]?.renderer.cancelPickerCaptureForPresentation()
    }

    private struct PickerPreviewWindow: Equatable {
        let grid: GhosttyTerminalGridSize
        let panes: [PanePreviewLayout.WindowPane<TmuxPaneID>]
    }

    /// The window `paneID` is the active pane of, as its preview shows it.
    private func pickerPreviewWindow(activePaneID paneID: TmuxPaneID) -> PickerPreviewWindow? {
        guard !isShutDown,
              state == .ready,
              livePaneIDs.contains(paneID),
              let topology,
              let active = topology.panes.first(where: { $0.id == paneID }),
              let window = topology.windows.first(where: { $0.id == active.windowID })
        else { return nil }
        // A zoomed window shows its active pane alone, at the window's size.
        let panes: [PanePreviewLayout.WindowPane<TmuxPaneID>] = window.zoomed && window.activePaneID == paneID
            ? [.init(id: paneID, frame: .init(x: 0, y: 0, columns: window.width, rows: window.height))]
            : topology.panes.filter { $0.windowID == window.id }.map {
                .init(id: $0.id, frame: .init(x: $0.x, y: $0.y, columns: $0.width, rows: $0.height))
            }
        return PickerPreviewWindow(grid: .init(columns: window.width, rows: window.height), panes: panes)
    }

    private func capturePickerPreview(
        of window: PickerPreviewWindow,
        activePaneID paneID: TmuxPaneID,
        budget: GhosttyPanePreviewSession.PixelBudget,
        generation: Int
    ) async -> GhosttyPanePreviewSession.Preview? {
        guard let geometry = surfacesByPaneID[paneID]?.renderer.pickerPreviewGeometry else { return nil }
        let zoom = PanePreviewLayout.previewZoom(
            windowWidth: Int(window.grid.columns) * geometry.cellWidth,
            budget: budget
        )
        guard let plan = PanePreviewLayout.windowPreviewPlan(
            grid: window.grid,
            panes: window.panes,
            focusedPaneID: paneID,
            cellWidth: geometry.cellWidth,
            cellHeight: geometry.cellHeight,
            cursorRowTop: geometry.cursorRowTop,
            budget: budget,
            zoom: zoom
        ) else { return nil }

        var frames: [(frame: GhosttyIOSurfaceFrame, origin: CGPoint)] = []
        for part in plan.parts {
            guard !isShutDown, state == .ready else { return nil }
            var frame: GhosttyIOSurfaceFrame?
            if let pane = window.panes.first(where: { $0.id == part.id }),
               let surface = surfacesByPaneID[part.id],
               !surface.renderer.isClosing {
                pickerPreviewCapture.awaitedPaneID = part.id
                frame = await surface.renderer.capturePickerFrame(
                    columns: pane.frame.columns,
                    rows: pane.frame.rows,
                    sourceRect: part.sourceRect
                )
                guard generation == pickerPreviewCapture.generation else { return nil }
                pickerPreviewCapture.awaitedPaneID = nil
            }
            if let frame {
                frames.append((frame, part.origin))
            } else if part.id == paneID {
                return nil
            }
        }

        // The pixels are drawn `zoom` times their size.
        let imageScale = geometry.contentScale / zoom
        func points(_ point: CGPoint) -> CGPoint {
            CGPoint(x: point.x / imageScale, y: point.y / imageScale)
        }
        let size = CGSize(width: plan.size.width / imageScale, height: plan.size.height / imageScale)
        let separators = plan.separators.map {
            GhosttyPanePreviewSession.Preview.Line(start: points($0.start), end: points($0.end))
        }
        let placed = frames.map { (frame: $0.frame, origin: points($0.origin)) }
        return await Task.detached(priority: .userInitiated) {
            do {
                return GhosttyPanePreviewSession.Preview(
                    size: size,
                    panes: try placed.map {
                        .init(
                            image: UIImage(cgImage: try $0.frame.image(), scale: imageScale, orientation: .up),
                            origin: $0.origin
                        )
                    },
                    separators: separators
                )
            } catch {
                GhosttyRuntimeTrace.diagnostics(
                    "tmux.windowPreview failed pane=\(paneID) error=\(String(describing: error))"
                )
                return nil
            }
        }.value
    }

    private func reconcilePresentationActivity() {
        let activeWindow: TmuxSessionController.WindowInfo? = {
            guard !isShutDown,
                  isAppActive,
                  isSelected,
                  state == .ready,
                  let topology,
                  let activeWindowID = topology.activeWindowID
            else { return nil }
            return topology.windows.first(where: { $0.id == activeWindowID })
        }()

        for (paneID, surface) in surfacesByPaneID {
            let pane = topology?.panes.first(where: { $0.id == paneID })
            let isInActiveWindow = pane?.windowID == activeWindow?.id
            let isFocused = isInActiveWindow && activeWindow?.activePaneID == paneID
            let isVisible = isInActiveWindow
                && livePaneIDs.contains(paneID)
                && (activeWindow?.zoomed != true || isFocused)
            surface.renderer.setSceneActive(isAppActive)
            surface.renderer.setFocused(isFocused && isVisible)
            surface.renderer.setPresented(isVisible)
        }
        presentationDidChange()
    }

    private func closeRetainedSurface(_ surface: TmuxPaneSurface) {
        close(surface.renderer) { [weak self, weak surface] in
            guard let self, let surface else { return }
            if surfacesByPaneID[surface.paneID] === surface {
                surfacesByPaneID.removeValue(forKey: surface.paneID)
            }
        }
    }

    /// Every renderer is closed here, so a shutdown can wait for all of them; `completion` runs once
    /// the renderer's surface is freed.
    private func close(
        _ renderer: TerminalPaneRenderer,
        completion: @escaping @MainActor @Sendable () -> Void = {}
    ) {
        closingRenderers += 1
        renderer.close { [weak self] in
            completion()
            self?.rendererClosed()
        }
    }

    private func rendererClosed() {
        closingRenderers -= 1
        guard closingRenderers == 0, let continuation = closesDrainedContinuation else { return }
        closesDrainedContinuation = nil
        continuation.resume()
    }

    func setAppActive(_ active: Bool) {
        isAppActive = active
        reconcilePresentationActivity()
    }

    func setSelected(_ selected: Bool) {
        guard selected != isSelected else { return }
        isSelected = selected
        reconcilePresentationActivity()
    }

    func applyTerminalConfiguration(theme: TerminalTheme) {
        guard !isShutDown else { return }
        for surface in surfacesByPaneID.values where !surface.renderer.isClosing {
            if !surface.renderer.applyTerminalConfiguration(theme: theme) {
                surface.renderer.failPresentation(message: "Terminal renderer could not apply its current configuration. Reconnect to try again.")
            }
        }
    }

    #if DEBUG
    var creatingPaneIDsForTesting: Set<TmuxPaneID> { creatingPaneIDs }
    func handleStateForTesting(_ state: TmuxSessionController.SessionState) { handleState(state) }
    func handleRendererFailureForTesting(_ paneID: TmuxPaneID) { handleRendererFailure(paneID) }
    func handleRequestFailedForTesting(_ request: TmuxSessionController.Request) {
        handleRequestFailed(request)
    }
    func handlePaneRemovedForTesting(_ paneID: TmuxPaneID) { handlePaneRemoved(paneID) }
    func handlePaneTerminalForTesting(_ paneID: TmuxPaneID) {
        guard !isShutDown,
              topology?.panes.contains(where: { $0.id == paneID }) == true
        else { return }
        markPaneLiveAfterTerminalHandoff(paneID)
    }
    #endif
}
