import CoreGraphics
import Foundation
import GhosttyKit

/// Presents a `HerdrCoreScreenModel`'s session through the `GhosttyTerminalScreenModeling` boundary so
/// `GhosttySurfaceScreen` renders it: the session's tabs as top-levels and their terminals as leaves, in the Tabs sheet
/// and the pane map every session uses, with the terminal on screen filling the terminal area, as a zoomed Herdr TUI
/// tab draws one pane and maps the rest. The phone's terminal is a whole terminal as tmux's panes are, so typing,
/// pastes, the mouse, the selection and links go to it, and it encodes them for the program as Herdr's desktop does.
/// A pick in the sheet or the map, or a swipe, moves the screen there, a tab's row renames it, New Tab starts a
/// terminal in a new tab of the space, a split starts one in a new pane beside the one on screen, and a tab or a pane
/// closes, after the question every close asks (`HerdrCoreScreenModel.askToClose`); renaming a pane and zooming come
/// later, and the sheets leave them out until then.
@MainActor
final class HerdrCoreTerminalScreenAdapter: ObservableObject {
    private weak var model: HerdrCoreScreenModel?
    private lazy var notice = GhosttyTerminalNotice { [weak self] in
        self?.objectWillChange.send()
    }
    /// One id per terminal, so the screen keeps a terminal's surface as its renderer changes.
    private var surfaceIDs: [String: UUID] = [:]
    private var addressesBySurfaceID: [UUID: String] = [:]
    /// One id per tab, by the layout's id, or by its terminal for a tab made for one by its labels.
    private var topLevelIDs: [String: UUID] = [:]

    func attach(to model: HerdrCoreScreenModel) {
        self.model = model
    }

    func invalidate() {
        model = nil
        surfaceIDs.removeAll()
        addressesBySurfaceID.removeAll()
        topLevelIDs.removeAll()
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
        addressesBySurfaceID[id] = address
        return id
    }

    private func topLevelID(for tab: HerdrCoreSpaceView.Tab) -> UUID {
        let key = tab.id ?? "terminal " + (tab.terminals.first ?? "")
        if let id = topLevelIDs[key] { return id }
        let id = UUID()
        topLevelIDs[key] = id
        return id
    }

    /// The session's tab shown as the top-level `id`.
    private func tab(_ id: UUID) -> HerdrCoreSpaceView.Tab? {
        model?.view.tabs.first { topLevelID(for: $0) == id }
    }

    /// Shows what kept a command from core, as the screen shows a failed command.
    func presentFailure(_ message: String) {
        notice.presentFailure(message)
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

    /// The terminal the screen shows: the one with a renderer on screen, else the kept one it opened on while that one
    /// waits for its next program (`HerdrCoreScreenModel.awaitedTerminal`); nil until either.
    private var shownAddress: String? {
        model.flatMap { $0.surface?.address ?? $0.awaitedTerminal }
    }

    /// The tab of the terminal the screen shows, and the session's other tabs, in the layout's order; nothing until it
    /// shows one. The screen's tab and terminal follow a switch once its terminal has drawn, as a Herdr TUI session's
    /// follow its frame.
    private var topologySnapshot: GhosttyRuntimeSurfaceTopologySnapshot {
        guard let model, let shown = shownAddress else { return .empty }
        let view = model.view
        let topLevels = view.tabs.map { tab in
            GhosttyTopLevelSurface(
                id: topLevelID(for: tab),
                name: tab.name,
                leafIDs: tab.terminals.map(surfaceID(for:)),
                focusedLeafID: (tab.terminals.contains(shown) ? shown : view.focused(in: tab)).map(surfaceID(for:)),
                // As the desktop's dot for a tab: the agents in its panes by their own states (app `model.rs`
                // `space_json`).
                agentStatus: tab.panes.compactMap { model.agent($0)?.status }.max()
            )
        }
        // A terminal that went stays on screen until the one the screen moves to has drawn.
        let selected = view.index(of: shown) ?? view.shown.flatMap(view.index(of:))
        return GhosttyRuntimeSurfaceTopologySnapshot(topLevels: topLevels, selectedTopLevelID: selected.map { topLevels[$0].id })
    }

    /// The terminal on screen takes the terminal area at the grid core holds it at, the phone's unless another client
    /// took the size, shown as a tmux window another client sized is: at the phone's cell, centred when narrower, cut
    /// at the right when wider. The other terminals of its tab are placed for the pane map only, from the layout's
    /// tree (`mapFrames`). A map tile gives a terminal's folder and, as a Herdr TUI tile gives a pane's name, the name
    /// a person gave its pane on the desktop, else what runs in it.
    private var viewportProjection: GhosttyTerminalViewportPresentationProjection {
        guard let model, let shown = shownAddress, let grid = model.grid else { return .empty }
        let full = GhosttyTerminalGridRect(x: 0, y: 0, columns: UInt32(grid.columns), rows: UInt32(grid.rows))
        let view = model.view
        let tab = view.index(of: shown).map { view.tabs[$0] }
        let terminals = tab?.terminals ?? [shown]
        let root = tab.flatMap { model.layoutRoot(ofTab: $0.id) }
        let map = tab.map { Self.mapFrames(root: root, terminals: $0.terminals) } ?? [:]
        let panes = terminals.map { address in
            let tile = tileText(of: address)
            return GhosttyTerminalViewportPresentationProjection.Pane(
                id: surfaceID(for: address),
                normalFrame: map[address] ?? full,
                visibleFrame: address == shown ? full : nil,
                isFocused: address == shown,
                currentCommand: tile.command,
                currentPath: tile.path,
                agent: model.agent(address).map { TerminalAgentState($0.status) }
            )
        }
        return GhosttyTerminalViewportPresentationProjection(
            windowGrid: GhosttyTerminalGridSize(columns: UInt32(grid.columns), rows: UInt32(grid.rows)),
            cellMetrics: model.measurement?.cellMetrics,
            panes: panes,
            paneLines: [],
            focusedSurfaceID: surfaceID(for: shown),
            isServerZoomed: false,
            windowCount: view.tabs.count
        )
    }

    /// Where a terminal is now: what runs there, else where it started.
    private static func folder(_ terminal: HerdrCoreTerminal) -> String {
        terminal.foreground.flatMap { $0.cwd.isEmpty ? nil : $0.cwd } ?? terminal.cwd
    }

    /// The name a person gave a terminal's pane on the desktop, which the layout keeps; nil for none.
    private static func paneName(of address: String, in root: HerdrCoreLayoutDocument.Node?) -> String? {
        root?.title(of: address).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The side of the square grid the pane map's places are on: fine enough to keep apart any tree a person makes.
    static let mapGrid: UInt32 = 1 << 16

    /// Where each of a tab's terminals sits on the pane map, which draws a tab's panes in equal shares by how they
    /// are split (`PaneTopologyLayout`): the layout's tree, rows side by side and columns one above the other, a
    /// stack's children side by side; and below it, in a row, the terminals the tree doesn't place (its floating
    /// blocks', and those placed by their labels), so every terminal has a place apart from the others.
    static func mapFrames(root: HerdrCoreLayoutDocument.Node?, terminals: [String]) -> [String: GhosttyTerminalGridRect] {
        let live = Set(terminals)
        var placed: [(address: String, rect: GhosttyTerminalGridRect)] = []
        func place(_ node: HerdrCoreLayoutDocument.Node, in rect: GhosttyTerminalGridRect) {
            func split(_ children: [HerdrCoreLayoutDocument.Node], across: Bool) {
                let count = UInt32(children.count)
                for (index, child) in children.enumerated() {
                    let index = UInt32(index)
                    if across {
                        let start = rect.columns * index / count, end = rect.columns * (index + 1) / count
                        place(child, in: GhosttyTerminalGridRect(x: rect.x + start, y: rect.y, columns: end - start, rows: rect.rows))
                    } else {
                        let start = rect.rows * index / count, end = rect.rows * (index + 1) / count
                        place(child, in: GhosttyTerminalGridRect(x: rect.x, y: rect.y + start, columns: rect.columns, rows: end - start))
                    }
                }
            }
            switch node.kind {
            case .terminal(let address):
                if live.contains(address), !placed.contains(where: { $0.address == address }) { placed.append((address, rect)) }
            case .other: break
            case .row(let children), .stack(let children, _): split(children, across: true)
            case .column(let children): split(children, across: false)
            }
        }
        let side = mapGrid
        let inTree = live.intersection(root?.terminals ?? [])
        let unplaced = terminals.filter { !inTree.contains($0) }
        // The tree takes the top three quarters when terminals are left for the row below.
        let top = unplaced.isEmpty ? side : inTree.isEmpty ? 0 : side / 4 * 3
        if let root, top > 0 {
            place(root, in: GhosttyTerminalGridRect(x: 0, y: 0, columns: side, rows: top))
        }
        let count = UInt32(unplaced.count)
        let row = unplaced.enumerated().map { index, address in
            let start = side * UInt32(index) / count, end = side * UInt32(index + 1) / count
            return (address: address, rect: GhosttyTerminalGridRect(x: start, y: top, columns: end - start, rows: side - top))
        }
        return Dictionary((placed + row).map { ($0.address, $0.rect) }) { first, _ in first }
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

    func setTerminalCovered(_ covered: Bool) {
        model?.setCovered(covered)
    }

    /// The session reads as ready once a terminal has drawn on its connected link, so the root sees it connect; a
    /// switch keeps it ready with the picture before on screen, and says where it goes once it takes a while. A
    /// reconnect keeps the picture before on screen and isn't ready until a terminal is attached on the new connection.
    var terminalScreenPresentationProjection: GhosttyTerminalScreenPresentationProjection {
        let projection = GhosttyTerminalPresentationProjector.terminalScreenPresentationProjection(
            phase: runtimePhase,
            transportWritable: model?.isConnectionReady ?? false,
            commandFailureMessage: notice.failureMessage,
            noticeMessage: notice.informationMessage,
            debugStatus: stateTraceLabel,
            registryDebugSummary: "herdr core session",
            presentedSurfaceID: surfaceID,
            snapshot: topologySnapshot,
            viewportProjection: viewportProjection,
            selectedPanePresentation: model?.presentation ?? .pending,
            isShown: model?.isSelected ?? false,
            switchingTo: model?.switchingCue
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

    /// The session takes input, and with it the Tabs and Panes, once a terminal has drawn, as a Herdr TUI session's
    /// does: a switch, or a kept terminal's wait for its next program, keeps both, so a person can go elsewhere, and
    /// the keys typed meanwhile are dropped (`HerdrCoreScreenModel.isInputAvailable`). Opened on a kept terminal that
    /// waits for its next program, the session has the Tabs and Panes alone until that program draws.
    private var interaction: GhosttyTerminalInteractionProjection {
        var interaction = GhosttyTerminalPresentationProjector.terminalInteractionProjection(
            phase: runtimePhase,
            presentedSurfaceID: surfaceID,
            snapshot: topologySnapshot,
            selectedPanePresentation: model?.presentation ?? .pending
        )
        if model?.awaitedTerminal != nil { interaction.isNavigationAvailable = true }
        return interaction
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

    /// The terminal keeps its history on the phone (`HerdrCorePane.scrollbackBytes`), so reading it offers the way back.
    var offersLatestOutput: Bool { true }

    /// Another client, as the desktop with a pane taller than the phone's screen, can hold the terminal at a grid with
    /// more rows than the screen has; its prompt and newest rows stay on screen.
    var slidesTallerGrid: Bool { true }

    func scrollFocusedPaneToLiveRows(animated: Bool) {
        managedSurface?.scrollToLiveRows(animated: animated)
    }

    var loadFocusedPaneEarlierOutput: (() -> Void)? {
        guard let model, model.earlierOutput == .offered || model.earlierOutput == .failed else { return nil }
        return { [weak model] in model?.loadEarlierOutput() }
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

    /// A core session takes the size each time it comes on screen or to the front, by attaching or by telling core it
    /// has the keys, so these have nothing to add; opening the Tabs or the Panes touches no terminal.
    func reclaimActiveTmuxViewport() {}

    func claimActiveTmuxViewportIfNeeded() {}

    func refreshPaneMetadata(inTopLevel id: UUID) {}

    /// A tile of the pane map, or a tap on the terminal: its terminal.
    func focusPane(_ id: UUID) -> GhosttyTerminalActionOutcome {
        guard let model, let address = addressesBySurfaceID[id], model.view.index(of: address) != nil else {
            return .missingTarget(.pane(id))
        }
        model.show(address, by: .map)
        return .queued
    }

    /// A tab's row: the terminal it shows, its most recent one.
    func focusTopLevel(_ id: UUID) -> GhosttyTerminalActionOutcome {
        guard let model, let tab = tab(id), let address = model.view.focused(in: tab) else { return .missingTarget(.topLevel(id)) }
        model.show(address, by: .sheet)
        return .queued
    }

    /// The next tab over from the one the screen goes to, so quick swipes go on from where the last one went, as in
    /// a Herdr TUI session.
    func focusAdjacentTopLevel(_ direction: GhosttyRuntimeSelectionDirection) -> GhosttyTerminalActionOutcome {
        guard let model, let wanted = model.view.shown, let index = model.view.index(of: wanted) else {
            return .missingTarget(.adjacentTopLevel)
        }
        let tabs = model.view.tabs
        let target = direction.advancedIndex(from: index, count: tabs.count)
        guard target != index, let address = model.view.focused(in: tabs[target]) else { return .missingTarget(.adjacentTopLevel) }
        model.show(address, by: .swipe)
        return .queued
    }

    /// A space's session makes tabs and splits its panes; zoom comes later, and until then the sheets leave it out.
    /// Close is always offered, and says why when it can't close.
    var canCreateTopLevel: Bool { model?.makesTabs ?? false }
    var canSplitPane: Bool { model?.makesTabs ?? false }
    var canZoomPane: Bool { false }

    /// New Tab: a terminal in a new tab of the space (`HerdrCoreScreenModel.newTab`).
    func createTopLevel(inGroup group: UUID?) -> GhosttyTerminalActionOutcome {
        model?.newTab() == true ? .queued : .missingTarget(.host)
    }

    func createTopLevelGroup(from group: UUID?) -> GhosttyTerminalActionOutcome {
        .missingTarget(.host)
    }

    /// Split right or down: a terminal in a new pane beside the one on screen (`HerdrCoreScreenModel.split`).
    func splitFocusedPane(_ direction: ghostty_action_split_direction_e) -> GhosttyTerminalActionOutcome {
        let axis: HerdrCoreLayoutDocument.Edit.Axis
        switch direction {
        case GHOSTTY_SPLIT_DIRECTION_RIGHT: axis = .row
        case GHOSTTY_SPLIT_DIRECTION_DOWN: axis = .column
        default: return .missingTarget(.focusedPane)
        }
        return model?.split(axis) == true ? .queued : .missingTarget(.focusedPane)
    }

    func setFocusedPaneZoomed(_ zoomed: Bool) -> GhosttyTerminalActionOutcome {
        .missingTarget(.focusedPane)
    }

    /// A pane's Close asks first; its tile asks nothing itself, so the question is the model's, worked out as it is
    /// asked and again once agreed to.
    func closePane(_ id: UUID) -> GhosttyTerminalActionOutcome {
        guard let model, let address = addressesBySurfaceID[id], model.askToClose(.pane(address)) else {
            return .missingTarget(.pane(id))
        }
        return .queued
    }

    func closeTopLevel(_ id: UUID) -> GhosttyTerminalActionOutcome {
        guard let model, let tab = tab(id), let terminal = tab.terminals.first,
              model.askToClose(.tab(id: tab.id, holding: terminal))
        else { return .missingTarget(.topLevel(id)) }
        return .queued
    }

    func renameTopLevel(_ id: UUID, to name: String) -> Bool {
        guard let tabID = tab(id)?.id else { return false }
        return model?.renameTab(tabID, to: name) ?? false
    }

    func renamePane(_ id: UUID, to name: String) -> Bool {
        false
    }

    var askedCloseConfirmation: GhosttyCloseConfirmation? {
        model?.askedClose?.confirmation
    }

    /// What the pane map's tile names `address` by (`GhosttyPaneSelectionSheetRenderProjection.Pane.title`).
    func paneTitle(of address: String) -> String {
        let tile = tileText(of: address)
        return GhosttyPaneSelectionSheetRenderProjection.Pane.title(path: tile.path, command: tile.command)
    }

    /// A terminal's tile on the pane map: its folder, and, as a Herdr TUI tile gives a pane's name, the name a person
    /// gave its pane on the desktop, else what runs in it.
    private func tileText(of address: String) -> (command: String, path: String) {
        guard let model else { return ("", "") }
        let record = model.record(address)
        let root = model.view.index(of: address).flatMap { model.layoutRoot(ofTab: model.view.tabs[$0].id) }
        return (Self.paneName(of: address, in: root) ?? record?.foreground?.name ?? "", record.map(Self.folder) ?? "")
    }

    func answerAskedCloseConfirmation(agreed: Bool) {
        model?.answerAskedClose(agreed: agreed)
    }

    func createTopLevelInteractionEffect() -> GhosttyTopologyActionInteractionEffect {
        GhosttyTerminalPresentationProjector.createTopLevelInteractionEffect()
    }

    func splitFocusedPaneInteractionEffect() -> GhosttyTopologyActionInteractionEffect {
        GhosttyTerminalPresentationProjector.splitFocusedPaneInteractionEffect()
    }

    /// A Close only asks, so the sheet stays for the question, whichever tab or pane it is.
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

    /// The Tabs sheet closes too once the session has no tab left, as its space or terminal is gone, as the Panes sheet
    /// does once its tab goes.
    func paneSelectionSheetTopologyProjection(topLevelID: UUID?) -> GhosttyPaneSelectionSheetTopologyProjection {
        guard topLevelID != nil || !topologySnapshot.topLevels.isEmpty else {
            return GhosttyPaneSelectionSheetTopologyProjection(topLevelID: nil, shouldDismissSheet: true)
        }
        return GhosttyTerminalPresentationProjector.paneSelectionSheetTopologyProjection(
            topLevelID: topLevelID,
            snapshot: topologySnapshot
        )
    }

    /// The session's tabs as rows, as a Herdr TUI session's: each says what it holds, and offers Rename while the
    /// layout can be written and holds the tab.
    func windowSelectionSheetRenderProjection(group: UUID?) -> GhosttyWindowSelectionSheetRenderProjection {
        let projection = GhosttyTerminalPresentationProjector.windowSelectionSheetRenderProjection(snapshot: topologySnapshot)
        return GhosttyWindowSelectionSheetRenderProjection(
            windows: projection.windows.map { window in
                var window = window
                let tab = tab(window.id)
                window.contents = tab.map(contents(of:))
                window.renameField = model?.renameField(ofTab: tab?.id)
                return window
            },
            selectedWindowID: projection.selectedWindowID,
            previewLeafIDs: []
        )
    }

    /// A tab's row, as a Herdr TUI session's: its name; the mark of what its focused terminal runs in front of what up
    /// to two others run, an agent's own mark or a terminal's; and what its focused terminal is doing: an agent's title,
    /// else the name a person gave its pane, else its folder. A tab's focused terminal is the one it goes to.
    private func contents(of tab: HerdrCoreSpaceView.Tab) -> GhosttyWindowSelectionSheetRenderProjection.Contents {
        let focused = (tab.terminals.first { $0 == model?.surface?.address } ?? model?.view.focused(in: tab))
        let shown = [focused].compactMap { $0 } + tab.terminals.filter { $0 != focused }.prefix(2)
        let record = focused.flatMap { model?.record($0) }
        let name = focused.flatMap { Self.paneName(of: $0, in: model?.layoutRoot(ofTab: tab.id)) }
        let title = focused.flatMap { model?.agent($0) }.flatMap { _ in record.map { HerdrCoreListing.shownTitle($0.title) } }
        let activity = record.map { terminal in
            title.flatMap { $0.isEmpty ? nil : $0 } ?? name ?? HerdrCoreListing.folderName(Self.folder(terminal), home: model?.home)
        }
        return GhosttyWindowSelectionSheetRenderProjection.Contents(
            name: tab.name,
            programs: shown.map { address in
                model?.agent(address) == nil ? .terminal : model?.record(address)?.agentProgram ?? .terminal
            },
            activity: activity ?? ""
        )
    }

    func paneSelectionSheetRenderProjection(topLevelID: UUID) -> GhosttyPaneSelectionSheetRenderProjection {
        GhosttyTerminalPresentationProjector.paneSelectionSheetRenderProjection(
            topLevelID: topLevelID,
            snapshot: topologySnapshot,
            viewport: viewportProjection
        )
    }
}
