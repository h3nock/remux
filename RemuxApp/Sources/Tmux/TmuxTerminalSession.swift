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
            onActivePaneChanged: { paneID in
                MainActor.assumeIsolated { relay.target?.handleActivePaneChanged(paneID) }
            },
            onPaneSurfaceFailed: { paneID, failedSurface in
                MainActor.assumeIsolated {
                    relay.target?.handlePaneSurfaceFailure(paneID, failedSurface: failedSurface)
                }
            },
            onRequestFailed: { request in
                MainActor.assumeIsolated { relay.target?.handleRequestFailed(request) }
            },
            onWatchedPaneChanged: { paneID, renderHold, generation in
                MainActor.assumeIsolated {
                    relay.target?.handleWatchedPaneChanged(paneID, renderHold: renderHold, generation: generation)
                }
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
        keyboardSwapDeadline?.cancel()
        keyboardQuiet?.cancel()
        keyboardSwap = nil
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
        if keyboardSwap != nil, holdKeyboardSwap(through: snapshot) { return }
        releaseKeyboardWindowIfIneligible(in: snapshot)
        topology = snapshot
        let paneIDs = Set(snapshot.panes.map(\.id))
        livePaneIDs = Set(snapshot.panes.lazy.filter { $0.phase == .live }.map(\.id))
        pendingTerminalsByPaneID = pendingTerminalsByPaneID.filter { paneIDs.contains($0.key) }
        presentationFailures = presentationFailures.filter { paneIDs.contains($0.key) }
        reconcileSurfaceDisplayMetrics()
        for paneID in pendingTerminalsByPaneID.keys.sorted() {
            createSurfaceIfPossible(paneID: paneID)
        }
        reconcilePresentationActivity()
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

    private func handleActivePaneChanged(_ paneID: TmuxPaneID) {
        surfacesByPaneID[paneID]?.renderer.refreshInteractionState()
        releaseKeyboardWindowIfLeftAlternateScreen(paneID)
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
              let pane = topology.panes.first(where: { $0.id == paneID }),
              let window = topology.windows.first(where: { $0.id == pane.windowID })
        else { return nil }
        let isVisibleZoomPane = window.zoomed && window.activePaneID == paneID
        return viewportMeasurement.displayMetrics(
            columns: isVisibleZoomPane ? window.width : pane.width,
            rows: isVisibleZoomPane ? window.height : pane.height
        )
    }

    // MARK: Keyboard resize (slide-then-swap)

    /// A window sized for the software keyboard, waiting for its program's redraw. Until then the
    /// screen keeps the last published topology, so the pane keeps its old size and the renderer
    /// keeps its old picture (`backend_sized_grid`) while the keyboard slides it. The swap
    /// publishes the newest topology once, when the program has redrawn at the new size.
    private struct KeyboardSwap {
        let windowID: TmuxWindowID
        let paneID: TmuxPaneID
        /// The window size the swap waits for.
        let cols: UInt16
        let rows: UInt16
        var staged: TmuxSessionController.TopologySnapshot?
        /// The pane's synchronized-output generation when the window took the size.
        var appliedGeneration: UInt64?
    }

    private var keyboardSwap: KeyboardSwap?
    private var keyboardSwapDeadline: Task<Void, Never>?
    /// Counts the program's redraw as done once its pane goes quiet, for programs that mark no redraw.
    private var keyboardQuiet: Task<Void, Never>?
    /// The watched pane's synchronized-output generation, from the request's baseline on.
    private var lastWatchedGeneration: UInt64 = 0
    /// The watched pane's program is inside a synchronized-output block.
    private var lastWatchedHold = false
    /// The latest size asked for the keyboard, nil while it is down: one asked during a swap applies when it ends.
    private var keyboardTarget: (cols: UInt16, rows: UInt16)?
    /// The window and size set on tmux for the keyboard, owed a clear.
    private var keyboardSizedWindow: (id: TmuxWindowID, cols: UInt16, rows: UInt16)?
    /// tmux is older than 3.3, which can't size one window: the keyboard only slides the picture.
    private var keyboardResizeUnsupported = false
    private static let keyboardSwapTimeout: Duration = .seconds(1)
    /// A program that marks no redraw has redrawn once its pane is this quiet after the new size: on a
    /// mobile link vim's redraw reaches the app within 20 ms of tmux applying the size.
    private static let keyboardQuietInterval: Duration = .milliseconds(60)

    /// The window size for the rows above the software keyboard, or nil when it is down. Only a
    /// window with one pane, on the alternate screen, is resized; everything else only slides.
    func setKeyboardTarget(_ size: (cols: UInt16, rows: UInt16)?) {
        keyboardTarget = size
        reconcileKeyboardTarget()
    }

    private func reconcileKeyboardTarget() {
        guard !isShutDown, !keyboardResizeUnsupported else { return }
        if let size = keyboardTarget {
            // A first open, or a new keyboard height after a swap.
            if keyboardSwap == nil, keyboardSizedWindow.map({ $0.cols != size.cols || $0.rows != size.rows }) ?? true {
                beginKeyboardOpen(cols: size.cols, rows: size.rows)
            }
        } else if keyboardSizedWindow != nil {
            beginKeyboardClose()
        }
    }

    private func keyboardEligiblePane(
        in topology: TmuxSessionController.TopologySnapshot
    ) -> (window: TmuxSessionController.WindowInfo, paneID: TmuxPaneID)? {
        guard let window = topology.windows.first(where: { $0.id == topology.activeWindowID }),
              let paneID = window.activePaneID,
              topology.panes.filter({ $0.windowID == window.id }).count == 1,
              surfacesByPaneID[paneID]?.renderer.managedSurface?.controlSurface.interactionState().alternateScreen == true
        else { return nil }
        return (window, paneID)
    }

    private func beginKeyboardOpen(cols: UInt16, rows: UInt16) {
        guard let topology, let (window, paneID) = keyboardEligiblePane(in: topology),
              window.height != UInt32(rows) || window.width != UInt32(cols)
        else { return }
        keyboardSwap = KeyboardSwap(windowID: window.id, paneID: paneID, cols: cols, rows: rows)
        keyboardSizedWindow = (window.id, cols, rows)
        lastWatchedHold = false
        GhosttyRuntimeTrace.perf("kbdswap.open window=\(window.id) from=\(window.width)x\(window.height) to=\(cols)x\(rows)")
        startKeyboardSwapDeadline()
        controller.setKeyboardWindowSize(windowID: window.id, cols: cols, rows: rows, watching: paneID) { [weak self] outcome, baseline in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.lastWatchedGeneration = baseline
                guard outcome != .sent else { return }
                self.keyboardSizedWindow = nil
                if outcome == .unsupported { self.keyboardResizeUnsupported = true }
                self.endKeyboardSwap(reason: "refused")
            }
        }
    }

    private func beginKeyboardClose() {
        guard let sized = keyboardSizedWindow else { return }
        let paneID = keyboardSwap?.paneID ?? topology.flatMap { keyboardEligiblePane(in: $0)?.paneID }
        keyboardSizedWindow = nil
        keyboardQuiet?.cancel()
        guard let paneID, let full = viewportMeasurement?.controlViewport else {
            controller.clearKeyboardWindowSize(watching: nil) { _ in }
            endKeyboardSwap(reason: "close")
            return
        }
        // A close during an open's hold keeps watching the same pane, whose block state still holds.
        if keyboardSwap == nil { lastWatchedHold = false }
        controller.clearKeyboardWindowSize(watching: paneID) { [weak self] baseline in
            MainActor.assumeIsolated { self?.lastWatchedGeneration = baseline }
        }
        keyboardSwap = KeyboardSwap(
            windowID: sized.id, paneID: paneID, cols: full.columns, rows: full.rows, staged: keyboardSwap?.staged
        )
        startKeyboardSwapDeadline()
    }

    /// Keeps the published topology while a swap waits. Returns false when the snapshot ends the
    /// swap instead: another window shown, a split, or the program leaving the alternate screen gives
    /// the size back; a new pane shows at once, because tmux hands a pane its terminal once and only
    /// a published topology takes it.
    private func holdKeyboardSwap(through snapshot: TmuxSessionController.TopologySnapshot) -> Bool {
        guard var swap = keyboardSwap else { return false }
        guard let (window, paneID) = keyboardEligiblePane(in: snapshot),
              window.id == swap.windowID, paneID == swap.paneID
        else {
            if keyboardSizedWindow != nil {
                keyboardSizedWindow = nil
                controller.clearKeyboardWindowSize(watching: nil) { _ in }
            }
            endKeyboardSwap(reason: "ineligible")
            return false
        }
        let publishedPaneIDs = Set(topology?.panes.map(\.id) ?? [])
        guard snapshot.panes.allSatisfy({ publishedPaneIDs.contains($0.id) }) else {
            endKeyboardSwap(reason: "new pane")
            return false
        }
        swap.staged = snapshot
        if swap.appliedGeneration == nil, window.width == UInt32(swap.cols), window.height == UInt32(swap.rows) {
            swap.appliedGeneration = lastWatchedGeneration
            GhosttyRuntimeTrace.perf("kbdswap.applied \(window.width)x\(window.height) generation=\(lastWatchedGeneration)")
            // A block already open ends with a pane change, which starts the quiet.
            if !lastWatchedHold { restartKeyboardQuiet() }
        }
        keyboardSwap = swap
        return true
    }

    fileprivate func handleWatchedPaneChanged(_ paneID: TmuxPaneID, renderHold: Bool, generation: UInt64) {
        lastWatchedGeneration = generation
        lastWatchedHold = renderHold
        guard let swap = keyboardSwap, swap.paneID == paneID, let applied = swap.appliedGeneration else { return }
        // A synchronized-output block is open: its end says the redraw is done.
        guard !renderHold else {
            keyboardQuiet?.cancel()
            return
        }
        // A synchronized-output block that began after the window took its size, and has ended.
        guard generation > applied else {
            restartKeyboardQuiet()
            return
        }
        finishKeyboardSwap(reason: "redrawn")
    }

    private func restartKeyboardQuiet() {
        keyboardQuiet?.cancel()
        keyboardQuiet = Task { [weak self] in
            try? await Task.sleep(for: Self.keyboardQuietInterval)
            guard !Task.isCancelled else { return }
            self?.finishKeyboardSwap(reason: "quiet")
        }
    }

    /// After a swap the window stays sized while the keyboard is up. Another window shown, a split, or the
    /// program having left the alternate screen gives the size back, at the next topology tmux reports.
    private func releaseKeyboardWindowIfIneligible(in snapshot: TmuxSessionController.TopologySnapshot) {
        guard let sized = keyboardSizedWindow, keyboardEligiblePane(in: snapshot)?.window.id != sized.id else { return }
        keyboardSizedWindow = nil
        controller.clearKeyboardWindowSize(watching: nil) { _ in }
    }

    /// After a swap, a program leaving the alternate screen changes no topology: its pane's output gives the
    /// size back.
    private func releaseKeyboardWindowIfLeftAlternateScreen(_ paneID: TmuxPaneID) {
        guard keyboardSwap == nil, let sized = keyboardSizedWindow, let topology, topology.activeWindowID == sized.id,
              topology.windows.first(where: { $0.id == sized.id })?.activePaneID == paneID,
              surfacesByPaneID[paneID]?.renderer.managedSurface?.controlSurface.interactionState().alternateScreen == false
        else { return }
        keyboardSizedWindow = nil
        controller.clearKeyboardWindowSize(watching: nil) { _ in }
    }

    /// No redraw in time: the hold ends and the newest topology shows. A size tmux has applied shows as
    /// it is, and the program's redraw lands in it. One tmux hasn't applied yet leaves the slide live,
    /// and its size shows when tmux applies it: the size isn't given back while the keyboard is up,
    /// because the program's screen lost the rows the shrink cut and growing it back can't restore them.
    private func startKeyboardSwapDeadline() {
        keyboardSwapDeadline?.cancel()
        keyboardSwapDeadline = Task { [weak self] in
            try? await Task.sleep(for: Self.keyboardSwapTimeout)
            guard !Task.isCancelled else { return }
            self?.finishKeyboardSwap(reason: "limit")
        }
    }

    /// Ends a swap that ran its course, then applies a keyboard size asked for while it waited (a quick reopen,
    /// or the keyboard's height changing as it opens).
    private func finishKeyboardSwap(reason: String) {
        endKeyboardSwap(reason: reason)
        reconcileKeyboardTarget()
    }

    /// Ends the hold: the newest topology, if one was held, is published as usual.
    private func endKeyboardSwap(reason: String) {
        keyboardSwapDeadline?.cancel()
        keyboardSwapDeadline = nil
        keyboardQuiet?.cancel()
        keyboardQuiet = nil
        let staged = keyboardSwap?.staged, paneID = keyboardSwap?.paneID
        GhosttyRuntimeTrace.perf("kbdswap.end \(reason) publish=\(staged != nil)")
        keyboardSwap = nil
        controller.stopWatchingPane()
        if let staged { handleTopology(staged) }
        // A program that left the alternate screen during the hold may print nothing more.
        if let paneID { releaseKeyboardWindowIfLeftAlternateScreen(paneID) }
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
