import Foundation
import GhosttyKit

/// The renderer over one attach's terminal. It outlives the attach, so the last picture stays on screen after the
/// attach ends, until the next attach's terminal has a renderer.
@MainActor
final class HerdrCorePaneSurface: TerminalPaneInputSink {
    let address: String
    let terminal: HerdrRetainedTerminal
    let renderer: TerminalPaneRenderer
    /// Its first frame is in, for the trace.
    var hasShownFrame = false
    /// Logs each frame the renderer publishes, while latency is traced.
    private var frameTrace: NSKeyValueObservation?

    init(address: String, terminal: HerdrRetainedTerminal, renderer: TerminalPaneRenderer) {
        self.address = address
        self.terminal = terminal
        self.renderer = renderer
        if GhosttyRuntimeTrace.latencyEnabled, let layer = GhosttyIOSurfaceFrame.rendererLayer(in: renderer.view.layer) {
            frameTrace = layer.observe(\.contents, options: [.new]) { _, _ in
                GhosttyRuntimeTrace.latency("herdrCore.frame terminal=\(address)")
            }
        }
    }

    func screenSurface(id: UUID) -> GhosttyManagedSurface {
        renderer.screenSurface(id: id, inputSink: self)
    }

    /// Core takes typed bytes on the stream and answers nothing for them, so the composer's input is delivered once
    /// it is queued there, as all typing is.
    func sendPasteAwaitingCommandCompletion(_ text: String) async -> Bool {
        renderer.inputControlSurface?.sendPaste(text) ?? false
    }

    func sendKeyEventAwaitingCommandCompletion(_ event: GhosttySurfaceKeyEvent) async -> Bool {
        renderer.inputControlSurface?.sendKeyEvent(event) ?? false
    }
}

/// The screen model for one Herdr core session, as `HerdrScreenModel` is for a Herdr TUI one: one of the session's
/// terminals at a time, attached as a typing viewer on the computer's shared core link (`HerdrCoreLinks`), with a
/// renderer over the phone's terminal for it. It reports the domain `TerminalRuntimeState` the root reduces.
///
/// The terminal shown is the one last shown in this space, else the first of its first tab that has one, or the
/// session's own terminal when it is one in no space. One attach per connection: a new connection of the link
/// attaches again, and a session whose attach ended (its program exited, the connection dropped, core refused it)
/// keeps its last picture and says why until the person taps Reconnect.
@MainActor
final class HerdrCoreScreenModel {
    let target: SessionTarget
    let sessionInstanceID: UUID
    let terminalScreenAdapter = HerdrCoreTerminalScreenAdapter()

    /// One attach: its pane, and what came of it.
    private final class Attempt {
        let generation: UInt64
        let address: String
        let pane: HerdrCorePane
        /// The terminal it shows, once core's first chunk is in it.
        var terminal: HerdrRetainedTerminal?
        var ending: HerdrCorePane.Ending?

        init(generation: UInt64, address: String, pane: HerdrCorePane) {
            self.generation = generation
            self.address = address
            self.pane = pane
        }
    }

    private let session: HerdrCoreSessionID
    private let links: HerdrCoreLinks
    private let onRuntimeStateChange: (TerminalRuntimeStateUpdate) -> Void
    /// Hears the terminal each attach shows, for the next open of the space.
    private let onShown: (String) -> Void
    /// The terminal this space showed last.
    private var remembered: String?
    private var runtime: GhosttyKitRuntime?
    private var settings: TerminalSettings
    /// The theme's colours, which core answers the program's colour queries with.
    private var terminalColors: GhosttyTerminalColors?
    private var reportTracker = TerminalRuntimeStateReportTracker()
    private var stopped = false
    private(set) var isSelected = false
    private var appPhase = GhosttyAppLifecyclePhase.active
    private(set) var lastViewport: (size: CGSize, scale: CGFloat)?
    private(set) var measurement: GhosttyTerminalViewportMeasurement?
    /// The rows above the software keyboard while it is up.
    private var keyboardTargetRows: UInt16?
    /// The rows the keyboard gives a full-screen program, nil for the screen's own.
    private var keyboardRows: UInt16?
    private var attempt: Attempt?
    /// The renderer of the newest terminal shown; it stays after its attach ends.
    private(set) var surface: HerdrCorePaneSurface?
    /// The terminal whose renderer is being made.
    private var creating: ObjectIdentifier?
    /// Why the session isn't live, until Reconnect.
    private(set) var failure: TerminalDisconnectReason?

    /// Takes a use of the server's link now, so the link stays open from the tap on.
    init(
        target: SessionTarget,
        sessionInstanceID: UUID,
        session: HerdrCoreSessionID,
        links: HerdrCoreLinks,
        remembered: String?,
        onShown: @escaping (String) -> Void,
        onRuntimeStateChange: @escaping (TerminalRuntimeStateUpdate) -> Void
    ) {
        self.target = target
        self.sessionInstanceID = sessionInstanceID
        self.session = session
        self.links = links
        self.remembered = remembered
        self.onShown = onShown
        self.onRuntimeStateChange = onRuntimeStateChange
        settings = target.terminalSettings
        terminalScreenAdapter.attach(to: self)
        _ = links.use(target.server.id)
        do {
            runtime = try GhosttyKitRuntime(terminalSettings: target.terminalSettings)
        } catch {
            failure = TerminalDisconnectReason(kind: .runtime, message: "terminal runtime failed to initialize")
            didChange()
            return
        }
        terminalColors = try? runtime?.terminalColors()
        linkChanged()
    }

    private var link: HerdrCoreLink? {
        links.link(target.server.id)
    }

    /// True when no attach is live, so the root may replace this model.
    var isDisconnected: Bool {
        guard let attempt else { return true }
        return attempt.ending != nil
    }

    // MARK: - The link

    /// The server's link changed: a new connection that has listed attaches, and one that failed says why.
    func linkChanged() {
        guard !stopped else { return }
        switch link?.state {
        case .connected(let connected)?:
            attachIfDue(on: connected)
        case .failed(let error)?:
            if failure == nil { failure = Self.reason(linkFailedWith: error, on: target.server) }
        case .idle?, .connecting?, nil:
            break
        }
        reconcileActivity()
        didChange()
    }

    private func attachIfDue(on connected: HerdrCoreLink.Connected) {
        guard failure == nil, runtime != nil,
              attempt.map({ $0.generation != connected.generation }) ?? true,
              let listed = link?.listed
        else { return }
        let listing = HerdrCoreListing(core: listed.core, live: listed.live)
        guard listed.core == session.core, let address = listing.terminal(at: session.place, lastShown: remembered) else {
            failure = TerminalDisconnectReason(kind: .sessionEnded, message: "Herdr core lists no terminal of this session")
            return
        }
        // The screen's size comes with its first layout, which attaches then.
        guard let measurement else { return }
        start(address, on: connected, measurement: measurement)
    }

    private func start(_ address: String, on connected: HerdrCoreLink.Connected, measurement: GhosttyTerminalViewportMeasurement) {
        let pane = HerdrCorePane(
            connection: connected.connection,
            address: address,
            geometry: paneGeometry(measurement),
            display: display(measurement)
        )
        let attempt = Attempt(generation: connected.generation, address: address, pane: pane)
        self.attempt = attempt
        Task { [weak self] in
            async let run: Void = pane.run()
            for await event in pane.updates {
                self?.handle(event, of: attempt)
            }
            await run
        }
        updatePane()
    }

    private func handle(_ event: HerdrCorePane.Event, of attempt: Attempt) {
        guard !stopped, self.attempt === attempt else { return }
        switch event {
        case .terminal(let terminal, let columns, let rows):
            attempt.terminal = terminal
            remembered = attempt.address
            onShown(attempt.address)
            createRenderer(over: terminal, columns: columns, rows: rows, for: attempt)
        case .changed:
            // A program entering or leaving the alternate screen changes nothing else the screen shows.
            reconcileKeyboardRows()
            return
        case .ended(let ending):
            attempt.ending = ending
            switch ending {
            case .detached, .lost:
                // The link says what happened to the connection.
                break
            case .closed(let end):
                failure = Self.reason(programEnded: end)
            case .refused(let refusal):
                failure = Self.reason(attachRefused: refusal)
            case .unanswered:
                failure = TerminalDisconnectReason(
                    kind: .runtime,
                    message: "Herdr core didn't answer the attach in time.",
                    detail: HerdrCoreNoReply(method: "terminal.attach").errorDescription
                )
            case .undrawable:
                failure = TerminalDisconnectReason(kind: .runtime, message: "The terminal couldn't be drawn.")
            }
        }
        reconcileActivity()
        didChange()
    }

    // MARK: - What the root wants

    /// Whether the root shows this session; only a shown session draws and has the keys.
    func setSelected(_ selected: Bool) {
        guard !stopped, selected != isSelected else { return }
        isSelected = selected
        reconcileActivity()
        updatePane()
        didChange()
    }

    /// The links close in the background and open again on return (`HerdrCoreLinks.setActive`), and the session
    /// attaches again on the new connection.
    func handleAppLifecyclePhase(_ phase: GhosttyAppLifecyclePhase) {
        guard !stopped else { return }
        appPhase = phase
        reconcileActivity()
        updatePane()
        didChange()
    }

    /// Live settings: the renderer takes the new appearance in place, and core hears the new colours.
    func applyTerminalSettings(_ settings: TerminalSettings) throws {
        guard !stopped, settings != self.settings else { return }
        guard !settings.hasSameTerminalAppearance(as: self.settings) else {
            self.settings = settings
            return
        }
        try runtime?.applyTerminalSettings(settings)
        self.settings = settings
        terminalColors = try? runtime?.terminalColors()
        if let renderer = surface?.renderer, !renderer.isClosing, !renderer.applyTerminalConfiguration(theme: settings.theme) {
            renderer.failPresentation(message: Self.configurationFailureMessage)
        }
        if let lastViewport {
            measurement = nil
            prepareViewport(size: lastViewport.size, scale: lastViewport.scale)
        } else {
            updatePane()
        }
    }

    /// Measures the terminal area: the grid the terminal is asked for, and the renderer's size.
    func prepareViewport(size: CGSize, scale: CGFloat) {
        guard !stopped, let runtime else { return }
        lastViewport = (size, scale)
        guard let measured = try? runtime.measureTmuxViewportLayout(size: size, scale: scale), measured != measurement else {
            return
        }
        measurement = measured
        updatePane()
        if case .connected(let connected)? = link?.state { attachIfDue(on: connected) }
        didChange()
    }

    /// The area above the software keyboard, or nil when it is down. A full-screen program gets the rows above it,
    /// as a tmux or Herdr pane's does; anything else keeps its rows and slides.
    func updateKeyboardViewport(_ request: GhosttyKeyboardViewportRequest?) {
        guard !stopped else { return }
        if let request {
            guard let runtime, let viewport = try? runtime.measureTmuxViewport(size: request.size, scale: request.scale)
            else { return }
            keyboardTargetRows = viewport.rows
        } else {
            keyboardTargetRows = nil
        }
        reconcileKeyboardRows()
    }

    /// Gives the pane the keyboard's rows while its program is on the alternate screen, and the screen's own
    /// otherwise, judged when the keyboard moves, a renderer comes, and each chunk is in, as a tmux pane is
    /// (`TmuxTerminalSession.reconcileKeyboardSize`). Acts only on a difference.
    private func reconcileKeyboardRows() {
        guard keyboardTargetRows != nil || keyboardRows != nil else { return }
        let renderer = surface.flatMap { $0.terminal === attempt?.terminal ? $0.renderer : nil }
        let alternate = renderer?.interactionState?.alternateScreen
        // A terminal not read yet is judged once it can be, unless the keyboard is down.
        guard alternate != nil || keyboardTargetRows == nil else { return }
        let wanted = keyboardTargetRows.flatMap { rows in
            alternate == true && rows < (measurement?.controlViewport.rows ?? 0) ? rows : nil
        }
        guard wanted != keyboardRows else { return }
        keyboardRows = wanted
        updatePane()
        didChange()
    }

    /// Clears what ended the session and attaches again: now on a link that is connected, else once the link,
    /// opened again, connects.
    @discardableResult
    func reconnect() -> Bool {
        guard !stopped, runtime != nil else { return false }
        failure = nil
        if attempt?.ending != nil { attempt = nil }
        links.retry(target.server.id)
        linkChanged()
        return true
    }

    /// Leaves the terminal, lets the link go, and closes the renderer.
    func stop(_ reason: TerminalRuntimeStopReason = .sessionEnded) async {
        guard !stopped else { return }
        stopped = true
        let attempt = attempt
        self.attempt = nil
        if let surface {
            self.surface = nil
            close(surface.renderer)
        }
        terminalScreenAdapter.invalidate()
        await attempt?.pane.detach()
        links.release(target.server.id)
        runtime = nil
    }

    // MARK: - What the screen reads

    var runtimePhase: GhosttyTerminalRuntimePhase {
        if let failure { return .failed(message: failure.message, reason: failure) }
        guard isAttached, surface != nil else { return .starting }
        return .running
    }

    /// The attach is live, so typing reaches the program.
    var isAttached: Bool {
        guard let attempt, attempt.ending == nil, let terminal = attempt.terminal else { return false }
        return surface?.terminal === terminal
    }

    var isInputAvailable: Bool {
        isSelected && failure == nil && isAttached
    }

    var presentation: TerminalPanePresentation {
        surface?.renderer.presentation ?? .pending
    }

    /// The grid the terminal is shown at.
    var grid: (columns: UInt16, rows: UInt16)? {
        measurement.map { paneGeometry($0) }.map { ($0.columns, $0.rows) }
    }

    var stateTraceLabel: String {
        if stopped { return "released" }
        if failure != nil { return "ended" }
        guard let attempt else { return "waiting" }
        if attempt.ending != nil { return "lost" }
        return surface == nil ? "attaching" : "attached"
    }

    /// The record core keeps of the terminal on screen.
    var shownTerminal: HerdrCoreTerminal? {
        guard let address = surface?.address else { return nil }
        return link?.live?.terminals.all.first { $0.address == address }
    }

    /// Where the terminal's program is now, as core last said, for a preview's relative path.
    func paneCurrentDirectory(from surfaceID: UUID) -> @Sendable () async throws -> String {
        guard terminalScreenAdapter.surfaceID == surfaceID, let terminal = shownTerminal else {
            return { throw TerminalPreviewPathError.invalidCurrentDirectory }
        }
        let directory = terminal.foreground.flatMap { $0.cwd.isEmpty ? nil : $0.cwd } ?? terminal.cwd
        guard !directory.isEmpty else { return { throw TerminalPreviewPathError.invalidCurrentDirectory } }
        return { directory }
    }

    // MARK: - The pane

    private func paneGeometry(_ measurement: GhosttyTerminalViewportMeasurement) -> HerdrCorePane.Geometry {
        HerdrCorePane.Geometry(
            columns: measurement.controlViewport.columns,
            rows: keyboardRows ?? measurement.controlViewport.rows,
            cell: measurement.cellMetrics
        )
    }

    private func display(_ measurement: GhosttyTerminalViewportMeasurement) -> HerdrCoreDisplay {
        HerdrCoreDisplay(colors: terminalColors, cell: measurement.cellMetrics)
    }

    /// The pane hears the phone's grid, display, and whether it has the keys: the session shown, in front, and live.
    /// The renderer takes the grid at once; the pane's terminal does too.
    private func updatePane() {
        guard let measurement, let attempt, attempt.ending == nil else { return }
        let geometry = paneGeometry(measurement)
        attempt.pane.update(
            geometry: geometry,
            display: display(measurement),
            focused: isSelected && appPhase == .active && failure == nil
        )
        if let renderer = surface?.renderer, let terminal = attempt.terminal, surface?.terminal === terminal,
           let metrics = measurement.displayMetrics(columns: UInt32(geometry.columns), rows: UInt32(geometry.rows)),
           !renderer.updateDisplay(metrics: metrics) {
            renderer.failPresentation(message: Self.configurationFailureMessage)
        }
    }

    // MARK: - Input

    /// Typed bytes the renderer encoded go to the pane on screen while its attach is live.
    private func write(_ bytes: Data, to pane: HerdrCorePane) -> Bool {
        guard isInputAvailable, attempt?.pane === pane else { return false }
        return pane.send(bytes)
    }

    // MARK: - Renderers

    private func createRenderer(over terminal: HerdrRetainedTerminal, columns: UInt16, rows: UInt16, for attempt: Attempt) {
        guard let runtime, let measurement,
              let metrics = measurement.displayMetrics(columns: UInt32(columns), rows: UInt32(rows))
        else { return }
        let pane = attempt.pane
        creating = ObjectIdentifier(terminal)
        TerminalPaneRenderer.create(
            app: runtime.appHandle,
            terminal: terminal,
            fence: HerdrRendererFence(attachment: pane, terminal: terminal),
            writeInput: { [weak self] bytes in self?.write(bytes, to: pane) ?? false },
            // As the desktop encodes keys: from the terminal's own modes, which core's first paint sets.
            baseConfig: runtime.makeTmuxBaseSurfaceConfig(),
            metrics: metrics,
            theme: settings.theme,
            diagnosticName: "herdr core terminal=\(attempt.address)",
            onRendererFailure: { [weak self] in self?.rendererFailed(terminal) }
        ) { [weak self, runtime] result in
            guard let self, !self.stopped, self.creating == ObjectIdentifier(terminal), self.attempt === attempt else {
                if case .success(let renderer) = result {
                    renderer.close { withExtendedLifetime(runtime) {} }
                }
                return
            }
            self.creating = nil
            self.rendererCreated(result, terminal: terminal, for: attempt)
        }
    }

    private func rendererCreated(
        _ result: Result<TerminalPaneRenderer, TerminalPaneRenderer.CreateError>,
        terminal: HerdrRetainedTerminal,
        for attempt: Attempt
    ) {
        switch result {
        case .failure(let error):
            GhosttyRuntimeTrace.diagnostics("herdrCore.createFailed terminal=\(attempt.address) error=\(error)")
            failure = TerminalDisconnectReason(kind: .runtime, message: "Terminal renderer could not be created. Reconnect to try again.")
        case .success(let renderer):
            let previous = surface
            let surface = HerdrCorePaneSurface(address: attempt.address, terminal: terminal, renderer: renderer)
            self.surface = surface
            terminalScreenAdapter.makeScreenSurface(for: surface)
            renderer.onPresentationChange = { [weak self] in self?.rendererChanged() }
            if !renderer.applyTerminalConfiguration(theme: settings.theme) {
                renderer.failPresentation(message: Self.configurationFailureMessage)
            }
            // The grid may have changed while the renderer was made, and the program may be full screen already.
            updatePane()
            reconcileKeyboardRows()
            if let previous { close(previous.renderer) }
        }
        reconcileActivity()
        didChange()
    }

    private func rendererChanged() {
        if presentation == .ready, let surface, !surface.hasShownFrame {
            surface.hasShownFrame = true
            GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "firstFrame", fields: ["terminal": surface.address])
        }
        didChange()
    }

    private func rendererFailed(_ terminal: HerdrRetainedTerminal) {
        guard let surface, surface.terminal === terminal else { return }
        surface.renderer.failPresentation(message: Self.rendererFailureMessage)
        didChange()
    }

    /// Only a shown session's renderer is presented. A renderer whose attach ended shows its last picture without a
    /// cursor's focus, as a Herdr TUI pane does while its session isn't online.
    private func reconcileActivity() {
        guard let renderer = surface?.renderer else { return }
        renderer.setSceneActive(appPhase == .active)
        renderer.setPresented(isSelected)
        renderer.setFocused(isSelected && failure == nil && isAttached)
    }

    /// The Ghostty app must outlive every surface, so each close keeps it until the surface is freed.
    private func close(_ renderer: TerminalPaneRenderer) {
        let runtime = runtime
        renderer.close { withExtendedLifetime(runtime) {} }
    }

    // MARK: - Reporting

    private func didChange() {
        guard !stopped else { return }
        terminalScreenAdapter.objectWillChange.send()
        let readiness = terminalScreenAdapter.terminalScreenPresentationProjection.readiness
        let state = TerminalReadinessProjector.runtimeState(readiness)
        let source: TerminalRuntimeStateUpdateSource = readiness.phase == .running ? .readiness : .runtime
        guard reportTracker.shouldReport(state: state, source: source) else { return }
        onRuntimeStateChange(TerminalRuntimeStateUpdate(
            workspaceID: target.workspace.id,
            instanceID: sessionInstanceID,
            state: state,
            source: source
        ))
    }

    private static let rendererFailureMessage = "Terminal renderer is unavailable. Reconnect to try again."
    private static let configurationFailureMessage =
        "Terminal renderer could not apply its current configuration. Reconnect to try again."

    // MARK: - Reasons

    /// The program ended: the session's screen says so with core's reason, as the desktop marks the pane
    /// (`terminal.rs`, `[reason]`).
    static func reason(programEnded end: HerdrCoreStreamEnd?) -> TerminalDisconnectReason {
        TerminalDisconnectReason(kind: .sessionEnded, message: "The terminal's program ended", detail: end.map(exitDetail))
    }

    static func exitDetail(_ end: HerdrCoreStreamEnd) -> String {
        if let code = end.exitCode { return "\(end.reason), code \(code)" }
        if let signal = end.signal { return "\(end.reason), signal \(signal)" }
        return end.reason
    }

    /// As the desktop sorts an attach's refusals (`terminal.rs` `attached`): a terminal gone for good ended; one
    /// core is waiting on, or anything else, is a problem to reconnect from.
    static func reason(attachRefused refusal: HerdrCoreCallError) -> TerminalDisconnectReason {
        switch refusal.kind {
        case "finished", "not_found":
            TerminalDisconnectReason(kind: .sessionEnded, message: refusal.message, detail: refusal.message)
        default:
            TerminalDisconnectReason(kind: .runtime, message: refusal.message, detail: refusal.message)
        }
    }

    /// Why the server's link failed, as the session's screen tells it.
    static func reason(linkFailedWith error: any Error, on server: SavedServer) -> TerminalDisconnectReason {
        if error is HerdrCoreProgramFailure {
            return BackendProblem(herdrCoreError: error).disconnectReason(for: .herdrCore)
        }
        guard let error = error as? HerdrCoreConnectionError else {
            return GhosttyTerminalDisconnectReasonClassifier.transportStartFailure(error)
        }
        let message = error.errorDescription ?? "The connection to Herdr core failed."
        return switch error {
        case .bridge(let bridge): bridge.terminalDisconnectReason(on: server)
        case .closed, .transport, .unresponsive: TerminalDisconnectReason(kind: .transportIO, message: message)
        case .refused, .incompatible: TerminalDisconnectReason(kind: .backendUnavailable(.herdrCore), message: message)
        case .wire: TerminalDisconnectReason(kind: .runtime, message: message)
        }
    }
}
