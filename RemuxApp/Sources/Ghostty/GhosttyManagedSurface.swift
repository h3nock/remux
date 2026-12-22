import Foundation
import GhosttyKit
import UIKit

enum GhosttyRuntimeSelectionDirection {
    case previous
    case next

    func advancedIndex(from index: Int, count: Int) -> Int {
        precondition(count > 0)
        return switch self {
        case .previous: (index - 1 + count) % count
        case .next: (index + 1) % count
        }
    }
}

func ghosttyDiagnosticShortID(_ id: UUID?) -> String {
    guard let id else { return "nil" }
    return String(id.uuidString.prefix(8))
}

func ghosttyDiagnosticPointer(_ pointer: UnsafeMutableRawPointer?) -> String {
    guard let pointer else { return "nil" }
    return String(format: "0x%llx", UInt64(UInt(bitPattern: pointer)))
}

func ghosttyDiagnosticRect(_ rect: CGRect) -> String {
    String(
        format: "%.1fx%.1f@%.1f,%.1f",
        rect.width,
        rect.height,
        rect.minX,
        rect.minY
    )
}

func ghosttyDiagnosticSurfaceSize(_ size: ghostty_surface_size_s) -> String {
    "\(size.columns)x\(size.rows) cells \(size.width_px)x\(size.height_px)px cell=\(size.cell_width_px)x\(size.cell_height_px)"
}

/// A selection in a pane's history, in Ghostty's endpoint roles, with rows counted from the top of the
/// history: rows that stay with their lines while the viewport moves and output arrives.
struct GhosttyHistorySelection: Equatable {
    var start: GhosttyTerminalCell
    var end: GhosttyTerminalCell

    /// Where an endpoint shows in the viewport, and whether it is on screen.
    struct Shown: Equatable {
        let cell: GhosttyTerminalCell
        let isOnScreen: Bool
    }

    /// The endpoints in reading order.
    var ordered: (first: GhosttyTerminalCell, last: GhosttyTerminalCell) {
        start <= end ? (start, end) : (end, start)
    }

    /// Whether it could continue across a row edge. A wide character can leave the last column as
    /// padding when it wraps, so a match ending one column short also needs backend completion.
    func reachesRowEdge(columns: UInt16) -> Bool {
        guard columns > 0 else { return false }
        let (first, last) = ordered
        return first.column == 0 || Int(last.column) + 2 >= Int(columns)
    }

    /// Where the endpoints show in a viewport of `rows` × `columns` whose top row is history row `top`:
    /// an endpoint on screen at its cell; one above at the viewport's first cell and one below at its
    /// last, so the highlight covers the selection's part on screen. Nil when none of it is on screen.
    func shown(top: UInt64, rows: UInt64, columns: UInt16) -> (start: Shown, end: Shown)? {
        let (first, last) = ordered
        let (bottom, overflow) = top.addingReportingOverflow(rows)
        guard rows > 0, columns > 0, !overflow, first.row < bottom, last.row >= top else { return nil }
        func shown(_ cell: GhosttyTerminalCell) -> Shown {
            if cell.row < top { return Shown(cell: GhosttyTerminalCell(row: 0, column: 0), isOnScreen: false) }
            if cell.row >= bottom {
                return Shown(cell: GhosttyTerminalCell(row: rows - 1, column: columns - 1), isOnScreen: false)
            }
            return Shown(
                cell: GhosttyTerminalCell(row: cell.row - top, column: min(cell.column, columns - 1)),
                isOnScreen: true
            )
        }
        return (shown(start), shown(end))
    }
}

/// Pane input the composer awaits before sending what follows. The result
/// says whether the backend delivered the input.
@MainActor
protocol TerminalPaneInputSink: AnyObject {
    func sendPasteAwaitingCommandCompletion(_ text: String) async -> Bool
    func sendKeyEventAwaitingCommandCompletion(_ event: GhosttySurfaceKeyEvent) async -> Bool
}

/// Stable screen-facing projection of one pane renderer.
/// The renderer owns native lifetime and display updates; this type contains
/// only UIKit presentation state and direct terminal interaction forwarding.
@MainActor
final class GhosttyManagedSurface {
    let id: UUID
    let view: GhosttyKitSurfaceView
    private(set) var controlSurface: GhosttyKitControlSurface

    private weak var inputSink: (any TerminalPaneInputSink)?
    private(set) var isFocused = false
    private(set) var isVisible = false
    private(set) var rendererIsAvailable = true
    private(set) var rendererRecoverySnapshot: CGImage?
    private(set) var scrollState: GhosttySurfaceScrollState
    private(set) var scrollRoute: GhosttySurfaceScrollRoute
    private var remoteScroll: (state: GhosttySurfaceScrollState, route: GhosttySurfaceScrollRoute)?
    /// The selection of a pane whose server keeps its history. Its terminal holds only the rows on
    /// screen, repainted in place as the server's viewport moves, so the selection lives here in history
    /// rows, and the terminal's selection draws the part of it on screen.
    private(set) var historySelection: GhosttyHistorySelection?
    var onScrollStateChange: (() -> Void)?
    /// Set by the scroll container showing the surface, to end a scroll of it still in motion.
    var onStopScrolling: (() -> Void)?
    /// Set by the scroll container showing the surface, to take it to its live rows, animated or at once.
    var onScrollToLiveRows: ((_ animated: Bool) -> Void)?
    var onLocalSelectionGeometryChange: (() -> Void)?
    var onRendererRecoveryChange: (() -> Void)?
    /// Set by the scroll container showing the surface, to keep the rows on screen where they are as rows are added
    /// above the oldest (`rowsWereAddedAbove`).
    var onRowsAddedAbove: ((_ count: UInt64) -> Void)?
    /// Set by the scroll container showing the surface while a person's scroll holds it past its top edge: rows added
    /// above then would fight UIKit's stretch or spring, so the surface's owner keeps them until this clears
    /// (`onRowsAboveMayLand`).
    var holdsRowsAbove = false {
        didSet { if oldValue, !holdsRowsAbove { onRowsAboveMayLand?() } }
    }
    /// Set by the surface's owner: rows kept while `holdsRowsAbove` was set may be added now.
    var onRowsAboveMayLand: (() -> Void)?

    /// What the top of the terminal's history offers of older output, set by the surface's owner; nil where it offers
    /// none, as tmux and Herdr TUI panes, whose servers scroll their history.
    var earlierOutput: GhosttyEarlierOutput? {
        didSet {
            guard earlierOutput != oldValue else { return }
            onEarlierOutputChange?()
        }
    }
    /// Set by the surface's owner: a load of older output starts.
    var onLoadEarlierOutput: (() -> Void)?
    /// Set by the scroll container showing the surface, which tells the screen showing `earlierOutput` over it.
    var onEarlierOutputChange: (() -> Void)?

    init(
        id: UUID,
        view: GhosttyKitSurfaceView,
        controlSurface: GhosttyKitControlSurface,
        inputSink: any TerminalPaneInputSink,
        interactionState: GhosttySurfaceInteractionState
    ) {
        self.id = id
        self.view = view
        self.controlSurface = controlSurface
        self.inputSink = inputSink
        scrollState = interactionState.scrollState
        scrollRoute = interactionState.scrollRoute
    }

    func applyTerminalTheme(_ theme: TerminalTheme) {
        view.applyTerminalTheme(theme)
    }

    @discardableResult
    func sendInput(_ text: String) -> FocusedTerminalInputSubmissionResult {
        guard !text.isEmpty else { return .empty }
        guard rendererIsAvailable else { return .surfaceRejected }
        guard controlSurface.sendInput(text) else { return .surfaceRejected }
        didAcceptTyping()
        return .accepted
    }

    func sendPasteAwaitingCommandCompletion(_ text: String) async -> Bool {
        guard !text.isEmpty, rendererIsAvailable, let inputSink else { return false }
        return await inputSink.sendPasteAwaitingCommandCompletion(text)
    }

    @discardableResult
    func sendKeyEvent(_ event: GhosttySurfaceKeyEvent) -> FocusedTerminalInputSubmissionResult {
        guard rendererIsAvailable else { return .surfaceRejected }
        guard controlSurface.sendKeyEvent(event) else { return .surfaceRejected }
        didAcceptTyping()
        return .accepted
    }

    /// Typing returns the terminal's view to its live rows at once, before any output comes back: read that back
    /// now while the view shows history, so what follows the scroll position, as the keyboard slide, hears of it.
    private func didAcceptTyping() {
        if scrollState.isScrolledBack {
            refreshInteractionState()
        } else {
            onLocalSelectionGeometryChange?()
        }
    }

    func sendKeyEventAwaitingCommandCompletion(
        _ event: GhosttySurfaceKeyEvent
    ) async -> Bool {
        guard rendererIsAvailable, let inputSink else { return false }
        let delivered = await inputSink.sendKeyEventAwaitingCommandCompletion(event)
        if delivered {
            onLocalSelectionGeometryChange?()
        }
        return delivered
    }

    /// Draws an input method's unfinished text over the cursor, nil to clear it. Like typing,
    /// composing ends the selection.
    func setPreedit(_ text: String?) {
        if text != nil { endSelection() }
        controlSurface.setPreedit(text)
    }

    func setVisible(_ visible: Bool) {
        guard visible != isVisible else { return }
        isVisible = visible
        _ = controlSurface.setVisible(visible)
    }

    func setFocused(_ focused: Bool) {
        guard focused != isFocused else { return }
        isFocused = focused
        _ = controlSurface.setFocused(focused)
    }

    /// Ends a scroll of this surface still in motion, a fling's or a drag's, where it is.
    func stopScrolling() {
        onStopScrolling?()
    }

    /// A person's scroll came near the top of the history (`GhosttyPaneScrollContainerView`), or a person asked for older
    /// output.
    func loadEarlierOutput() {
        onLoadEarlierOutput?()
    }

    /// The terminal took `count` rows above its oldest, keeping the rows it showed on its rows: its renderer draws them,
    /// and the scroll container showing it moves with them, so they stay where they are on screen.
    func rowsWereAddedAbove(_ count: UInt64) {
        guard count > 0 else { return }
        if rendererIsAvailable { controlSurface.terminalChanged() }
        guard let onRowsAddedAbove else { return refreshInteractionState() }
        onRowsAddedAbove(count)
    }

    func prepareForPermanentRemoval() {
        onScrollStateChange = nil
        onStopScrolling = nil
        onScrollToLiveRows = nil
        onRowsAddedAbove = nil
        onEarlierOutputChange = nil
        setFocused(false)
        setVisible(false)
        view.isHidden = true
        view.removeFromSuperview()
        onLocalSelectionGeometryChange?()
        onLocalSelectionGeometryChange = nil
        onRendererRecoveryChange = nil
    }

    func replaceControlSurface(_ replacement: GhosttyKitControlSurface) {
        controlSurface = replacement
        // A new renderer starts without a selection.
        historySelection = nil
        refreshInteractionState()
        isFocused = false
        isVisible = false
    }

    func beginRendererRecovery(snapshot: CGImage?) {
        rendererIsAvailable = false
        if let snapshot {
            rendererRecoverySnapshot = snapshot
        }
        onRendererRecoveryChange?()
    }

    func finishRendererReplacement(isAvailable: Bool) {
        rendererIsAvailable = isAvailable
        if isAvailable {
            rendererRecoverySnapshot = nil
        }
        onRendererRecoveryChange?()
    }

    func refreshInteractionState() {
        let state = controlSurface.interactionState()
        let scroll = remoteScroll ?? (state.scrollState, state.scrollRoute)
        let changed = scroll.state != scrollState || scroll.route != scrollRoute
        scrollState = scroll.state
        scrollRoute = scroll.route
        if changed { onScrollStateChange?() }
        onLocalSelectionGeometryChange?()
    }

    /// For a pane its server scrolls, as Herdr's: the server's history position and where a scroll
    /// goes replace the local terminal's, which only shows what the server painted.
    func setRemoteScroll(_ state: GhosttySurfaceScrollState, route: GhosttySurfaceScrollRoute) {
        remoteScroll = (state, route)
        drawHistorySelection()
        refreshInteractionState()
    }

    // MARK: Selection

    func selectWord(at point: CGPoint) -> GhosttyLocalSelectionOutcome {
        let outcome = controlSurface.selectWord(at: point)
        recordHistorySelection(outcome)
        return shown(outcome)
    }

    /// A link that doesn't match leaves the selection as it was.
    func selectLink(at point: CGPoint) -> GhosttyLocalLinkSelectionOutcome {
        let outcome = controlSurface.selectLink(at: point)
        guard case .match(let snapshot, let explicitTarget) = outcome else { return outcome }
        recordHistorySelection(.snapshot(snapshot))
        return .match(snapshot: shown(snapshot), explicitTarget: explicitTarget)
    }

    /// With none of a history selection on screen, as when the server's viewport jumps past it under a held handle,
    /// the terminal has no selection to move: the endpoint takes the history cell at `point`, and the part of the
    /// selection then on screen is drawn.
    func setSelectionEndpoint(
        _ endpoint: ghostty_terminal_surface_selection_endpoint_e,
        at point: CGPoint
    ) -> GhosttyLocalSelectionOutcome {
        let size = controlSurface.viewportSize
        if var selection = historySelection, let remoteScroll, size.rows > 0, size.columns > 0,
           !Self.isActive(controlSurface.selectionSnapshot()),
           let shown = controlSurface.viewportCell(at: point) {
            // On the grid, as the terminal's own endpoint is: a point in the margin below its last row takes that row.
            let cell = GhosttyTerminalCell(
                row: remoteScroll.state.offset + min(shown.row, size.rows - 1),
                column: min(shown.column, size.columns - 1)
            )
            if endpoint == GHOSTTY_TERMINAL_SURFACE_SELECTION_ENDPOINT_START {
                selection.start = cell
            } else {
                selection.end = cell
            }
            return select(selection)
        }
        let outcome = controlSurface.setSelectionEndpoint(endpoint, at: point)
        recordHistorySelection(outcome, moved: endpoint)
        return shown(outcome)
    }

    /// Selects cells given in history rows, for a pane whose server keeps its history.
    func select(_ selection: GhosttyHistorySelection) -> GhosttyLocalSelectionOutcome {
        guard remoteScroll != nil else { return .unavailable }
        historySelection = selection
        drawHistorySelection()
        return selectionSnapshot()
    }

    func clearSelection() -> GhosttyLocalSelectionOutcome {
        historySelection = nil
        return controlSurface.clearSelection()
    }

    /// Ends the selection for something other than the screen's own gestures, as input to the pane; the
    /// screen then lets its handles go.
    func endSelection() {
        guard historySelection != nil || Self.isActive(controlSurface.selectionSnapshot()) else { return }
        _ = clearSelection()
        onLocalSelectionGeometryChange?()
    }

    func selectionSnapshot() -> GhosttyLocalSelectionOutcome {
        shown(controlSurface.selectionSnapshot())
    }

    /// The history cell at `point` in the pane, for a pane whose server keeps its history.
    func historyCell(at point: CGPoint) -> GhosttyTerminalCell? {
        guard let remoteScroll, let cell = controlSurface.viewportCell(at: point) else { return nil }
        return GhosttyTerminalCell(row: remoteScroll.state.offset + cell.row, column: cell.column)
    }

    /// Records where a selection change left the selection in history rows, for a pane whose server keeps
    /// its history: both endpoints for a new selection, only the `moved` one for a moved endpoint, since
    /// the other may be off screen, where the terminal holds it at the viewport's edge.
    private func recordHistorySelection(
        _ outcome: GhosttyLocalSelectionOutcome,
        moved: ghostty_terminal_surface_selection_endpoint_e? = nil
    ) {
        guard let remoteScroll else { return }
        guard case .snapshot(let snapshot) = outcome, snapshot.isActive else {
            historySelection = nil
            return
        }
        let top = remoteScroll.state.offset
        func inHistory(_ frame: CGRect?) -> GhosttyTerminalCell? {
            guard let frame, let cell = controlSurface.viewportCell(of: frame) else { return nil }
            return GhosttyTerminalCell(row: top + cell.row, column: cell.column)
        }
        if let moved, var selection = historySelection {
            if moved == GHOSTTY_TERMINAL_SURFACE_SELECTION_ENDPOINT_START {
                selection.start = inHistory(snapshot.start) ?? selection.start
            } else {
                selection.end = inHistory(snapshot.end) ?? selection.end
            }
            historySelection = selection
        } else if let start = inHistory(snapshot.start), let end = inHistory(snapshot.end) {
            historySelection = GhosttyHistorySelection(start: start, end: end)
        } else {
            historySelection = nil
        }
    }

    /// Draws the part of the selection on screen with the terminal's selection, as the server's viewport
    /// moves. With none of it on screen the terminal has no selection, and the selection waits here until
    /// it comes back.
    private func drawHistorySelection() {
        guard let selection = historySelection, let remoteScroll else { return }
        let size = controlSurface.viewportSize
        guard let shown = selection.shown(top: remoteScroll.state.offset, rows: size.rows, columns: size.columns) else {
            _ = controlSurface.clearSelection()
            return
        }
        guard Self.isActive(controlSurface.selectionSnapshot())
            || startTerminalSelection(from: shown.start.cell, to: shown.end.cell)
        else { return }
        _ = controlSurface.setSelectionEndpoint(GHOSTTY_TERMINAL_SURFACE_SELECTION_ENDPOINT_START, toViewportCell: shown.start.cell)
        _ = controlSurface.setSelectionEndpoint(GHOSTTY_TERMINAL_SURFACE_SELECTION_ENDPOINT_END, toViewportCell: shown.end.cell)
    }

    /// The terminal starts a selection only as the word at a cell with text, so a selection coming back on
    /// screen starts at the first cell of its part on screen that has text, and its endpoints then move to
    /// that part's ends. A part with no text has nothing to start from and isn't drawn.
    private func startTerminalSelection(from start: GhosttyTerminalCell, to end: GhosttyTerminalCell) -> Bool {
        let columns = controlSurface.viewportSize.columns
        var cell = min(start, end)
        while cell <= max(start, end) {
            if Self.isActive(controlSurface.selectWord(atViewportCell: cell)) { return true }
            cell = cell.column + 1 < columns
                ? GhosttyTerminalCell(row: cell.row, column: cell.column + 1)
                : GhosttyTerminalCell(row: cell.row + 1, column: 0)
        }
        return false
    }

    private func shown(_ outcome: GhosttyLocalSelectionOutcome) -> GhosttyLocalSelectionOutcome {
        guard case .snapshot(let snapshot) = outcome else { return outcome }
        return .snapshot(shown(snapshot))
    }

    /// The selection as the screen shows it: for a pane whose server keeps its history, an endpoint off
    /// screen has no handle, and a selection with no part drawn is still there.
    private func shown(_ snapshot: GhosttyLocalSelectionSnapshot) -> GhosttyLocalSelectionSnapshot {
        guard let remoteScroll, let selection = historySelection else { return snapshot }
        let size = controlSurface.viewportSize
        guard snapshot.isActive,
              let shown = selection.shown(top: remoteScroll.state.offset, rows: size.rows, columns: size.columns)
        else { return .offScreen }
        return snapshot.showing(start: shown.start.isOnScreen, end: shown.end.isOnScreen)
    }

    private static func isActive(_ outcome: GhosttyLocalSelectionOutcome) -> Bool {
        if case .snapshot(let snapshot) = outcome { snapshot.isActive } else { false }
    }

    @discardableResult
    func sendMouseButton(_ event: GhosttySurfaceMouseButtonEvent) -> Bool {
        guard rendererIsAvailable else { return false }
        return controlSurface.sendMouseButton(event)
    }

    func sendMousePosition(
        _ position: CGPoint,
        mods: GhosttySurfaceKeyEvent.Mods = []
    ) {
        guard rendererIsAvailable else { return }
        _ = controlSurface.sendMousePosition(position, mods: mods)
    }

    func sendMouseScroll(_ event: GhosttySurfaceMouseScrollEvent) {
        guard rendererIsAvailable else { return }
        _ = controlSurface.sendMouseScroll(event)
        refreshInteractionState()
    }

    @discardableResult
    func scrollToPosition(row: UInt64, cellOffset: Double) -> GhosttySurfaceScrollState {
        guard rendererIsAvailable else { return scrollState }
        let next = controlSurface.scrollToPosition(row: row, cellOffset: cellOffset)
        guard next != scrollState else { return scrollState }
        scrollState = next
        onScrollStateChange?()
        onLocalSelectionGeometryChange?()
        return scrollState
    }

    /// Takes a pane whose scrolling moves its own viewport to its live rows, as a person scrolls there: animated by the
    /// scroll container showing it, or at once without one.
    func scrollToLiveRows(animated: Bool) {
        guard let onScrollToLiveRows else { return scrollViewportToBottom() }
        onScrollToLiveRows(animated)
    }

    /// Returns a pane whose scrolling moves its own viewport to its newest row.
    func scrollViewportToBottom() {
        refreshInteractionState()
        guard scrollRoute == .viewport else { return }
        scrollToPosition(row: scrollState.maxRow, cellOffset: 0)
    }

    func notifyLocalSelectionGeometryChanged() {
        onLocalSelectionGeometryChange?()
    }

    func isMouseCaptured() -> Bool {
        rendererIsAvailable && controlSurface.isMouseCaptured()
    }

    func diagnosticSummary() -> String {
        "surface=\(ghosttyDiagnosticShortID(id)) handle=\(String(describing: controlSurface.handle)) visible=\(isVisible) focused=\(isFocused) view=\(ghosttyDiagnosticRect(view.frame)) bounds=\(ghosttyDiagnosticRect(view.bounds)) size=\(ghosttyDiagnosticSurfaceSize(controlSurface.currentSize())) scroll=total:\(scrollState.total) offset:\(scrollState.offset) len:\(scrollState.len) route:\(scrollRoute)"
    }
}
