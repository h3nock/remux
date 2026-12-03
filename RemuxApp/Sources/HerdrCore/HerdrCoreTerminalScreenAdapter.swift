import CoreGraphics
import Foundation
import GhosttyKit

/// Presents a `HerdrCoreScreenModel`'s terminal through the `GhosttyTerminalScreenModeling` boundary so
/// `GhosttySurfaceScreen` renders it: one top-level with one leaf, the terminal on screen, filling the terminal area.
/// The phone's terminal is a whole terminal as tmux's panes are, so typing, pastes, the mouse, the selection and
/// links go to it, and it encodes them for the program as Herdr's desktop does. The session's tabs, panes and their
/// actions come later; until then every action has nothing to act on.
@MainActor
final class HerdrCoreTerminalScreenAdapter: ObservableObject {
    private weak var model: HerdrCoreScreenModel?
    private lazy var notice = GhosttyTerminalNotice { [weak self] in
        self?.objectWillChange.send()
    }
    /// One id per terminal shown, so the screen keeps a terminal's surface as its renderer changes.
    private var surfaceIDs: [String: UUID] = [:]
    private let topLevelID = UUID()

    func attach(to model: HerdrCoreScreenModel) {
        self.model = model
    }

    func invalidate() {
        model = nil
        surfaceIDs.removeAll()
        objectWillChange.send()
    }

    /// The model makes the screen surface when it admits a renderer, so a lookup only reads.
    func makeScreenSurface(for surface: HerdrCorePaneSurface) {
        _ = surface.screenSurface(id: surfaceID(for: surface.address))
    }

    private func surfaceID(for address: String) -> UUID {
        if let id = surfaceIDs[address] { return id }
        let id = UUID()
        surfaceIDs[address] = id
        return id
    }

    /// The surface of the terminal on screen.
    var surfaceID: UUID? {
        model?.surface.map { surfaceID(for: $0.address) }
    }

    private var managedSurface: GhosttyManagedSurface? {
        model?.surface?.renderer.managedSurface
    }

    private func managedSurface(for id: UUID) -> GhosttyManagedSurface? {
        guard id == surfaceID else { return nil }
        return managedSurface
    }

    private var runtimePhase: GhosttyTerminalRuntimePhase {
        model?.runtimePhase ?? .failed(message: "terminal session unavailable", reason: nil)
    }

    private var topologySnapshot: GhosttyRuntimeSurfaceTopologySnapshot {
        guard let surfaceID else { return .empty }
        let name = model?.shownTerminal.map { $0.name ?? HerdrCoreListing.shownTitle($0.title) } ?? ""
        return GhosttyRuntimeSurfaceTopologySnapshot(
            topLevels: [GhosttyTopLevelSurface(id: topLevelID, name: name, leafIDs: [surfaceID], focusedLeafID: surfaceID)],
            selectedTopLevelID: topLevelID
        )
    }

    private var viewportProjection: GhosttyTerminalViewportPresentationProjection {
        guard let model, let surfaceID, let grid = model.grid else { return .empty }
        let frame = GhosttyTerminalGridRect(x: 0, y: 0, columns: UInt32(grid.columns), rows: UInt32(grid.rows))
        let terminal = model.shownTerminal
        return GhosttyTerminalViewportPresentationProjection(
            windowGrid: GhosttyTerminalGridSize(columns: UInt32(grid.columns), rows: UInt32(grid.rows)),
            cellMetrics: model.measurement?.cellMetrics,
            panes: [GhosttyTerminalViewportPresentationProjection.Pane(
                id: surfaceID,
                normalFrame: frame,
                visibleFrame: frame,
                isFocused: true,
                currentCommand: terminal?.foreground?.name ?? "",
                currentPath: terminal.map { $0.foreground.flatMap { $0.cwd.isEmpty ? nil : $0.cwd } ?? $0.cwd } ?? ""
            )],
            paneLines: [],
            focusedSurfaceID: surfaceID,
            isServerZoomed: false,
            windowCount: 1
        )
    }

    /// The terminal while it takes input.
    private var inputSurface: GhosttyManagedSurface? {
        guard model?.isInputAvailable == true, model?.presentation == .ready else { return nil }
        return managedSurface
    }
}

// MARK: - GhosttyTerminalScreenModeling

extension HerdrCoreTerminalScreenAdapter: GhosttyTerminalScreenModeling {
    func prepareInitialViewport(size: CGSize, scale: CGFloat, claimActiveViewport: Bool) {
        model?.prepareViewport(size: size, scale: scale)
    }

    func updateKeyboardViewport(_ request: GhosttyKeyboardViewportRequest?) {
        model?.updateKeyboardViewport(request)
    }

    /// The session reads as ready once its attach is live and its terminal has drawn, so the root sees it connect.
    var terminalScreenPresentationProjection: GhosttyTerminalScreenPresentationProjection {
        let projection = GhosttyTerminalPresentationProjector.terminalScreenPresentationProjection(
            phase: runtimePhase,
            transportWritable: model?.isAttached ?? false,
            commandFailureMessage: notice.failureMessage,
            noticeMessage: notice.informationMessage,
            debugStatus: stateTraceLabel,
            registryDebugSummary: "herdr core session",
            presentedSurfaceID: surfaceID,
            snapshot: topologySnapshot,
            viewportProjection: viewportProjection,
            selectedPanePresentation: model?.presentation ?? .pending,
            isShown: model?.isSelected ?? false
        )
        return GhosttyTerminalScreenPresentationProjection(
            readiness: projection.readiness,
            interaction: interaction,
            viewport: projection.viewport,
            statusOverlay: projection.statusOverlay
        )
    }

    var terminalInteractionProjection: GhosttyTerminalInteractionProjection {
        interaction
    }

    private var interaction: GhosttyTerminalInteractionProjection {
        let projection = GhosttyTerminalPresentationProjector.terminalInteractionProjection(
            phase: runtimePhase,
            presentedSurfaceID: surfaceID,
            snapshot: topologySnapshot,
            selectedPanePresentation: model?.presentation ?? .pending
        )
        return GhosttyTerminalInteractionProjection(
            isInputAvailable: projection.isInputAvailable && model?.isInputAvailable == true,
            hasFocusedSurface: projection.hasFocusedSurface,
            selectedActiveLeafID: projection.selectedActiveLeafID,
            selectedWindowIndex: projection.selectedWindowIndex,
            windowCount: projection.windowCount,
            paneCount: projection.paneCount,
            isWaitingForPanes: projection.isWaitingForPanes
        )
    }

    var terminalManagedSurfaceLookup: GhosttyManagedSurfaceLookup {
        GhosttyManagedSurfaceLookup { [weak self] id in
            self?.managedSurface(for: id)
        }
    }

    var commandFailureEvent: GhosttyTerminalCommandFailureEvent? {
        notice.event
    }

    var stateTraceLabel: String {
        model?.stateTraceLabel ?? "released"
    }

    // MARK: Input

    var focusedInputSurfaceID: UUID? {
        inputSurface == nil ? nil : surfaceID
    }

    func sendInputToFocusedSurface(_ text: String) -> FocusedTerminalInputSubmissionResult {
        guard let surface = inputSurface else { return .transportUnavailable }
        return surface.sendInput(text)
    }

    func returnFocusedPaneToLiveRows() {
        managedSurface?.scrollViewportToBottom()
    }

    func sendPasteToFocusedSurface(_ text: String) -> FocusedTerminalInputSubmissionResult {
        guard let surface = inputSurface else { return .transportUnavailable }
        return paste(text, into: surface)
    }

    func sendPaste(_ text: String, to surfaceID: UUID) -> FocusedTerminalInputSubmissionResult {
        guard let surface = inputSurface, surfaceID == self.surfaceID else { return .noFocusedSurface }
        return paste(text, into: surface)
    }

    /// The phone's terminal pastes as a terminal does, bracketed when the program asked for it, and like typing a
    /// paste returns the view to the live rows.
    private func paste(_ text: String, into surface: GhosttyManagedSurface) -> FocusedTerminalInputSubmissionResult {
        guard !text.isEmpty else { return .empty }
        guard surface.rendererIsAvailable, surface.controlSurface.sendPaste(text) else { return .surfaceRejected }
        surface.scrollViewportToBottom()
        return .accepted
    }

    func sendPasteAwaitingCommandCompletion(_ text: String, to surfaceID: UUID) async -> Bool {
        guard model?.isInputAvailable == true, let surface = managedSurface(for: surfaceID) else { return false }
        return await surface.sendPasteAwaitingCommandCompletion(text)
    }

    func sendKeyEvent(_ event: GhosttySurfaceKeyEvent, to surfaceID: UUID) -> FocusedTerminalInputSubmissionResult {
        guard model?.isInputAvailable == true else { return .transportUnavailable }
        guard let surface = managedSurface(for: surfaceID) else { return .noFocusedSurface }
        return surface.sendKeyEvent(event)
    }

    func sendKeyEventAwaitingCommandCompletion(_ event: GhosttySurfaceKeyEvent, to surfaceID: UUID) async -> Bool {
        guard model?.isInputAvailable == true, let surface = managedSurface(for: surfaceID) else { return false }
        return await surface.sendKeyEventAwaitingCommandCompletion(event)
    }

    func sendKeyEventToFocusedSurface(_ event: GhosttySurfaceKeyEvent) -> FocusedTerminalInputSubmissionResult {
        guard let surface = inputSurface else { return .transportUnavailable }
        return surface.sendKeyEvent(event)
    }

    func isMouseCaptured(for surfaceID: UUID) -> Bool {
        managedSurface(for: surfaceID)?.controlSurface.isMouseCaptured() ?? false
    }

    func sendMouseButton(to surfaceID: UUID, _ event: GhosttySurfaceMouseButtonEvent) -> GhosttyMouseInputSubmissionOutcome {
        guard let surface = managedSurface(for: surfaceID) else { return .missingTarget(surfaceID) }
        return surface.sendMouseButton(event) ? .sent : .surfaceRejected
    }

    func sendMousePosition(
        to surfaceID: UUID,
        _ position: CGPoint,
        mods: GhosttySurfaceKeyEvent.Mods
    ) -> GhosttyMouseInputSubmissionOutcome {
        guard let surface = managedSurface(for: surfaceID) else { return .missingTarget(surfaceID) }
        surface.sendMousePosition(position, mods: mods)
        return .sent
    }

    func sendMouseScroll(to surfaceID: UUID, _ event: GhosttySurfaceMouseScrollEvent) -> GhosttyMouseInputSubmissionOutcome {
        guard let surface = managedSurface(for: surfaceID) else { return .missingTarget(surfaceID) }
        surface.sendMouseScroll(event)
        return .sent
    }

    /// The phone's terminal has the terminal's rows and knows where its lines wrap, so it reads the selection itself.
    func selectedText(in surfaceID: UUID, reportResult: Bool) async -> String? {
        managedSurface(for: surfaceID)?.controlSurface.readSelection()
    }

    func completeLinkSelection(in surfaceID: UUID, at point: CGPoint, selected: GhosttyLongPressSelection) async -> Bool {
        true
    }

    // MARK: Topology actions

    func reclaimActiveTmuxViewport() {}

    func claimActiveTmuxViewportIfNeeded() {}

    func refreshPaneMetadata(inTopLevel id: UUID) {}

    func focusPane(_ id: UUID) -> GhosttyTerminalActionOutcome {
        id == surfaceID ? .queued : .missingTarget(.pane(id))
    }

    func focusTopLevel(_ id: UUID) -> GhosttyTerminalActionOutcome {
        id == topLevelID ? .queued : .missingTarget(.topLevel(id))
    }

    func focusAdjacentTopLevel(_ direction: GhosttyRuntimeSelectionDirection) -> GhosttyTerminalActionOutcome {
        .missingTarget(.adjacentTopLevel)
    }

    func createTopLevel(inGroup group: UUID?) -> GhosttyTerminalActionOutcome {
        .missingTarget(.host)
    }

    func createTopLevelGroup(from group: UUID?) -> GhosttyTerminalActionOutcome {
        .missingTarget(.host)
    }

    func splitFocusedPane(_ direction: ghostty_action_split_direction_e) -> GhosttyTerminalActionOutcome {
        .missingTarget(.focusedPane)
    }

    func setFocusedPaneZoomed(_ zoomed: Bool) -> GhosttyTerminalActionOutcome {
        .missingTarget(.focusedPane)
    }

    func closePane(_ id: UUID) -> GhosttyTerminalActionOutcome {
        .missingTarget(.pane(id))
    }

    func closeTopLevel(_ id: UUID) -> GhosttyTerminalActionOutcome {
        .missingTarget(.topLevel(id))
    }

    func renameTopLevel(_ id: UUID, to name: String) -> Bool {
        false
    }

    func renamePane(_ id: UUID, to name: String) -> Bool {
        false
    }

    var askedCloseConfirmation: GhosttyCloseConfirmation? {
        nil
    }

    func answerAskedCloseConfirmation(agreed: Bool) {}

    func createTopLevelInteractionEffect() -> GhosttyTopologyActionInteractionEffect {
        .none
    }

    func splitFocusedPaneInteractionEffect() -> GhosttyTopologyActionInteractionEffect {
        .none
    }

    func closeTopLevelInteractionEffect(_ id: UUID) -> GhosttyTopologyActionInteractionEffect {
        .none
    }

    func closePaneInteractionEffect(_ id: UUID, inTopLevel topLevelID: UUID) -> GhosttyTopologyActionInteractionEffect {
        .none
    }

    // MARK: Selection sheets

    var topLevelNoun: GhosttyTopLevelNoun { .tab }

    func makePanePreviewSession(leafIDs: [UUID]) -> GhosttyPanePreviewSession? {
        nil
    }

    func windowSheetPresentationProjection() -> GhosttyWindowSheetPresentationProjection? {
        GhosttyTerminalPresentationProjector.windowSheetPresentationProjection(snapshot: topologySnapshot)
    }

    func selectedPaneSheetPresentationProjection() -> GhosttyPaneSheetPresentationProjection? {
        GhosttyTerminalPresentationProjector.selectedPaneSheetPresentationProjection(snapshot: topologySnapshot)
    }

    func paneCount(topLevelID: UUID) -> Int {
        GhosttyTerminalPresentationProjector.paneCount(topLevelID: topLevelID, snapshot: topologySnapshot)
    }

    func paneSelectionSheetTopologyProjection(topLevelID: UUID?) -> GhosttyPaneSelectionSheetTopologyProjection {
        GhosttyTerminalPresentationProjector.paneSelectionSheetTopologyProjection(
            topLevelID: topLevelID,
            snapshot: topologySnapshot
        )
    }

    func windowSelectionSheetRenderProjection(group: UUID?) -> GhosttyWindowSelectionSheetRenderProjection {
        GhosttyTerminalPresentationProjector.windowSelectionSheetRenderProjection(snapshot: topologySnapshot)
    }

    func paneSelectionSheetRenderProjection(topLevelID: UUID) -> GhosttyPaneSelectionSheetRenderProjection {
        GhosttyTerminalPresentationProjector.paneSelectionSheetRenderProjection(
            topLevelID: topLevelID,
            snapshot: topologySnapshot,
            viewport: viewportProjection
        )
    }
}
