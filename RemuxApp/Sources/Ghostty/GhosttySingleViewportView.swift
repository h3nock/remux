import GhosttyKit
import SwiftUI
import UIKit

/// What a pane's selection takes from the backend that keeps the pane's history, beyond what the pane's
/// terminal holds.
struct GhosttyTerminalSelectionSource {
    /// Reads the selection; optional menu inspection suppresses result notices.
    let readText: (_ surfaceID: UUID, _ reportResult: Bool) async -> String?
    /// Expands an automatic selection; true authorizes destination inspection. False can still leave
    /// a valid visible expansion for Copy. Refresh selection geometry regardless of the result.
    let completeLink: (UUID, CGPoint, GhosttyLongPressSelection) async -> Bool
}

/// Hosts every visible pane in the active tmux window at its authoritative
/// grid rectangle using one shared, unscaled cell metric.
struct GhosttyCompositeViewportView: View {
    let surfaceLookup: GhosttyManagedSurfaceLookup
    let projection: GhosttyTerminalViewportPresentationProjection
    /// The terminal's size, which the area this view is given may be shorter than, as while the keyboard or the
    /// composer covers the bottom of the screen; nil to fill the area.
    var canvasSize: CGSize? = nil
    /// Whether a grid taller than the canvas makes the canvas as tall, so the keyboard's slide shows the rows about its
    /// cursor (`GhosttyTerminalRenderingModeling.slidesTallerGrid`); otherwise the canvas shows its top rows.
    var slidesTallerGrid = false
    /// Called when the user scrolls a pane or the popup back, toward older content.
    var onScrollBack: (() -> Void)? = nil
    /// Called when the way to the input surface's live rows is offered or withdrawn.
    var onLiveRowsOffer: ((Bool) -> Void)? = nil
    /// Called when what shows over the top of the input surface's history changes, nil for nothing.
    var onEarlierOutputChange: ((GhosttyEarlierOutput?) -> Void)? = nil
    /// While set, the control over the top of a pane's history gives way to what the screen shows there.
    var hidesEarlierOutput = false
    /// Pastes the clipboard's text into a pane or the popup, for Paste in the menu a hold shows; without it the menu
    /// has no Paste.
    var pasteIntoSurface: ((String, UUID) -> Void)? = nil
    let terminalTheme: TerminalTheme
    let trackpadDriver: GhosttyKeyboardCursorTrackpadDriver
    let onSurfaceTap: ((UUID, Bool) -> Void)?
    let onPreviewSelection: ((UUID, TerminalPreviewCandidate) -> Void)?
    let onWindowSwipe: ((GhosttyRuntimeSelectionDirection) -> Void)?
    let sendKeyEventToSurface: (GhosttySurfaceKeyEvent, UUID) -> Bool
    let isMouseCaptured: (UUID) -> Bool
    let submitMouseButton: ((UUID, GhosttySurfaceMouseButtonEvent) -> GhosttyMouseInputSubmissionOutcome)?
    let submitMousePosition: ((UUID, CGPoint, GhosttySurfaceKeyEvent.Mods) -> GhosttyMouseInputSubmissionOutcome)?
    let submitMouseScroll: ((UUID, GhosttySurfaceMouseScrollEvent) -> GhosttyMouseInputSubmissionOutcome)?
    let selectionSource: GhosttyTerminalSelectionSource?

    var body: some View {
        GhosttyCompositeViewportRepresentable(
            surfaceLookup: surfaceLookup,
            projection: projection,
            canvasSize: canvasSize,
            slidesTallerGrid: slidesTallerGrid,
            onScrollBack: onScrollBack,
            onLiveRowsOffer: onLiveRowsOffer,
            onEarlierOutputChange: onEarlierOutputChange,
            hidesEarlierOutput: hidesEarlierOutput,
            pasteIntoSurface: pasteIntoSurface,
            terminalTheme: terminalTheme,
            trackpadDriver: trackpadDriver,
            onSurfaceTap: onSurfaceTap,
            onPreviewSelection: onPreviewSelection,
            onWindowSwipe: onWindowSwipe,
            sendKeyEventToSurface: sendKeyEventToSurface,
            isMouseCaptured: isMouseCaptured,
            submitMouseButton: submitMouseButton,
            submitMousePosition: submitMousePosition,
            submitMouseScroll: submitMouseScroll,
            selectionSource: selectionSource
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct GhosttyCompositeViewportRepresentable: UIViewRepresentable {
    let surfaceLookup: GhosttyManagedSurfaceLookup
    let projection: GhosttyTerminalViewportPresentationProjection
    let canvasSize: CGSize?
    let slidesTallerGrid: Bool
    let onScrollBack: (() -> Void)?
    let onLiveRowsOffer: ((Bool) -> Void)?
    let onEarlierOutputChange: ((GhosttyEarlierOutput?) -> Void)?
    let hidesEarlierOutput: Bool
    let pasteIntoSurface: ((String, UUID) -> Void)?
    let terminalTheme: TerminalTheme
    let trackpadDriver: GhosttyKeyboardCursorTrackpadDriver
    let onSurfaceTap: ((UUID, Bool) -> Void)?
    let onPreviewSelection: ((UUID, TerminalPreviewCandidate) -> Void)?
    let onWindowSwipe: ((GhosttyRuntimeSelectionDirection) -> Void)?
    let sendKeyEventToSurface: (GhosttySurfaceKeyEvent, UUID) -> Bool
    let isMouseCaptured: (UUID) -> Bool
    let submitMouseButton: ((UUID, GhosttySurfaceMouseButtonEvent) -> GhosttyMouseInputSubmissionOutcome)?
    let submitMousePosition: ((UUID, CGPoint, GhosttySurfaceKeyEvent.Mods) -> GhosttyMouseInputSubmissionOutcome)?
    let submitMouseScroll: ((UUID, GhosttySurfaceMouseScrollEvent) -> GhosttyMouseInputSubmissionOutcome)?
    let selectionSource: GhosttyTerminalSelectionSource?

    func makeUIView(context: Context) -> GhosttyCompositeViewportHostView {
        let host = GhosttyCompositeViewportHostView()
        host.backgroundColor = terminalTheme.terminalBackgroundUIColor
        host.viewport.backgroundColor = terminalTheme.terminalBackgroundUIColor
        host.viewport.updateSeparatorColor(terminalTheme.terminalCompositeSeparatorUIColor)
        return host
    }

    func updateUIView(_ host: GhosttyCompositeViewportHostView, context: Context) {
        host.backgroundColor = terminalTheme.terminalBackgroundUIColor
        host.canvasSize = canvasSize
        host.gridHeight = slidesTallerGrid ? Self.gridHeight(of: projection) : nil
        let view = host.viewport
        view.onScrollBack = onScrollBack
        view.onLiveRowsOffer = onLiveRowsOffer
        view.onEarlierOutputChange = onEarlierOutputChange
        view.hidesEarlierOutput = hidesEarlierOutput
        view.pasteIntoSurface = pasteIntoSurface
        view.backgroundColor = terminalTheme.terminalBackgroundUIColor
        view.updateSeparatorColor(terminalTheme.terminalCompositeSeparatorUIColor)
        view.update(
            projection: projection,
            surfaceLookup: surfaceLookup,
            trackpadDriver: trackpadDriver,
            onSurfaceTap: onSurfaceTap,
            onPreviewSelection: onPreviewSelection,
            onWindowSwipe: onWindowSwipe,
            sendKeyEventToSurface: sendKeyEventToSurface,
            isMouseCaptured: isMouseCaptured,
            submitMouseButton: submitMouseButton,
            submitMousePosition: submitMousePosition,
            submitMouseScroll: submitMouseScroll,
            selectionSource: selectionSource
        )
    }

    /// The height the projection's grid takes at its cell; nil without either.
    private static func gridHeight(of projection: GhosttyTerminalViewportPresentationProjection) -> CGFloat? {
        guard let grid = projection.windowGrid, let cell = projection.cellMetrics else { return nil }
        return GhosttyCompositeViewportLayout(bounds: .zero, grid: grid, cellMetrics: cell)?.canvasSize.height
    }

    static func dismantleUIView(
        _ host: GhosttyCompositeViewportHostView,
        coordinator: ()
    ) {
        host.viewport.dismantle()
    }
}

/// How far the terminal's canvas moves up inside an area shorter than it, as while the keyboard or the composer covers
/// the bottom of the screen. Worked out afresh when the area, the canvas or the surface taking the input changes: just
/// far enough that `keptLine`, the bottom of the input surface's cursor row or of what is drawn below it, is above the
/// area's bottom edge, but never so far that the cursor's row leaves the top. As output arrives the canvas follows what
/// is drawn lower, and holds while up to `heldRows` rows leave the bottom, such as an agent's hints or status line
/// under its input, so rows that come and go there don't move the whole picture each time; a bigger change works it
/// out afresh. While the input surface shows its history there is no line to keep and the canvas rests: the area hides
/// only its bottom, which scrolling toward the live rows brings up. On whole pixels, so the picture isn't resampled.
struct GhosttyKeyboardSlide: Equatable {
    /// What a slide is worked out from, in the canvas's points.
    struct Inputs: Equatable {
        /// The surface taking the input, by its renderer's layer; nil without one.
        var surface: ObjectIdentifier?
        var areaHeight: CGFloat
        var canvasHeight: CGFloat
        /// The line kept above the area's bottom edge; nil keeps the canvas's bottom.
        var keptLine: CGFloat?
        /// How far the cursor's row is below the grid's top, which a move up doesn't exceed; nil without a cursor.
        var cursorRoom: CGFloat?
        /// A row's height, the unit of `heldRows`.
        var rowHeight: CGFloat
        /// Whether the input surface shows its history, above its live rows.
        var isScrolledBack: Bool
        var scale: CGFloat
    }

    /// How many rows may leave the bottom without bringing the canvas back down. Replayed on recordings of real agents
    /// and of a shell, 2 gave the fewest moves among holds that never leave a row drawn below the input covered.
    static let heldRows: CGFloat = 2

    /// How far the canvas moves up.
    let pan: CGFloat
    /// What it was worked out from.
    let inputs: Inputs

    /// The slide for `inputs`, following on from `previous`, the slide shown.
    static func next(after previous: Self?, inputs: Inputs) -> Self {
        let covered = inputs.canvasHeight - inputs.areaHeight
        guard covered > 0, !inputs.isScrolledBack else { return Self(pan: 0, inputs: inputs) }
        let scale = max(inputs.scale, 1)
        let limit = (min(covered, inputs.cursorRoom ?? covered) * scale).rounded(.down) / scale
        let fresh = min(
            (max((inputs.keptLine ?? inputs.canvasHeight) - inputs.areaHeight, 0) * scale).rounded() / scale,
            limit
        )
        guard let previous,
              previous.inputs.surface == inputs.surface,
              previous.inputs.areaHeight == inputs.areaHeight,
              previous.inputs.canvasHeight == inputs.canvasHeight
        else { return Self(pan: fresh, inputs: inputs) }
        let held = min(previous.pan, limit)
        let isWithinHeldRows = held - fresh <= heldRows * inputs.rowHeight + 0.5 / scale
        return Self(pan: isWithinHeldRows ? max(fresh, held) : fresh, inputs: inputs)
    }
}

/// Shows the composite viewport in the terminal area, which clips it. The viewport keeps the canvas size, the
/// terminal's, and moves up as `GhosttyKeyboardSlide` describes while the area is shorter, as while the keyboard or
/// the composer covers the bottom of the screen.
///
/// A change of the area's size moves it in this view's layout, run as soon as the size is set, so inside the
/// keyboard's animation that sets it: the viewport moves with the keyboard and the toolbar on it. A move for new rows,
/// for the input surface returning to its live rows, for a pane moving, or for another surface taking the input, is
/// immediate, as a terminal scrolls.
private final class GhosttyCompositeViewportHostView: UIView {
    let viewport = GhosttyCompositeViewportContainerView()
    var canvasSize: CGSize? {
        didSet {
            guard canvasSize != oldValue else { return }
            setNeedsLayout()
        }
    }
    /// The height of a grid the canvas grows to when it is taller (`GhosttyCompositeViewportView.slidesTallerGrid`).
    var gridHeight: CGFloat? {
        didSet {
            guard gridHeight != oldValue else { return }
            setNeedsLayout()
        }
    }
    /// The slide shown.
    private var slide: GhosttyKeyboardSlide?

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        addSubview(viewport)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // The area's size is set inside the keyboard's animation, but on a phone the layout pass it asks for runs later,
    // outside it, where the canvas's move would be a jump. So the canvas is laid out at once, inside the animation the
    // size change runs in, as UIKit resizes autoresizing subviews.
    override var frame: CGRect {
        didSet { layOutForSizeChange(from: oldValue.size, to: frame.size) }
    }

    override var bounds: CGRect {
        didSet { layOutForSizeChange(from: oldValue.size, to: bounds.size) }
    }

    private func layOutForSizeChange(from oldSize: CGSize, to newSize: CGSize) {
        guard oldSize != newSize else { return }
        setNeedsLayout()
        layoutIfNeeded()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        var size = canvasSize ?? bounds.size
        if let gridHeight, gridHeight > size.height { size.height = gridHeight }
        let pan = updateSlide(canvasHeight: size.height, reason: "layout")
        viewport.frame = CGRect(origin: CGPoint(x: 0, y: -pan), size: size)
        viewport.layoutSelectionHandles()
        // The input surface only moves the canvas while the area covers part of it.
        let isCovered = bounds.height < size.height
        if isCovered != (viewport.onSlideInputChange != nil) {
            viewport.onSlideInputChange = isCovered ? { [weak self] in self?.followSlideInputs() } : nil
        }
    }

    private func followSlideInputs() {
        let previousPan = slide?.pan
        let wasScrolledBack = slide?.inputs.isScrolledBack ?? false
        let pan = updateSlide(canvasHeight: viewport.bounds.height, reason: "input")
        guard pan != previousPan else { return }
        // Scrolling into history lowers the keyboard, which starts moving a few frames later: the canvas comes down to
        // rest over the keyboard's own time instead of jumping ahead of it. Every other move is immediate, as a
        // terminal scrolls.
        if slide?.inputs.isScrolledBack == true, !wasScrolledBack {
            UIView.animate(
                withDuration: Self.restDuration,
                delay: 0,
                options: [.beginFromCurrentState, .curveEaseInOut]
            ) {
                self.viewport.frame.origin.y = -pan
            }
        } else {
            UIView.performWithoutAnimation {
                viewport.frame.origin.y = -pan
            }
        }
        viewport.layoutSelectionHandles()
    }

    /// The system keyboard's own show and hide time.
    private static let restDuration: TimeInterval = 0.25

    private func updateSlide(canvasHeight: CGFloat, reason: String) -> CGFloat {
        let scale = max(traitCollection.displayScale, 1)
        let inputs = viewport.keyboardSlideInputs(areaHeight: bounds.height, canvasHeight: canvasHeight, scale: scale)
        let previousPan = slide?.pan
        let next = GhosttyKeyboardSlide.next(after: slide, inputs: inputs)
        slide = next
        if GhosttyRuntimeTrace.tmuxViewportEnabled {
            GhosttyRuntimeTrace.tmuxViewport(
                "viewport.slide reason=\(reason) area=\(inputs.areaHeight) canvas=\(inputs.canvasHeight) "
                    + "surface=\(inputs.surface.map { String(UInt(bitPattern: $0.hashValue), radix: 16) } ?? "none") "
                    + "held=\(inputs.isScrolledBack) line=\(inputs.keptLine.map { "\($0)" } ?? "nil") "
                    + "room=\(inputs.cursorRoom.map { "\($0)" } ?? "nil") row=\(inputs.rowHeight) "
                    + "pan=\(next.pan) previous=\(previousPan.map { "\($0)" } ?? "nil")"
            )
        }
        return next.pan
    }
}

private final class GhosttyCompositeViewportContainerView: UIView,
    UIGestureRecognizerDelegate,
    @preconcurrency UIEditMenuInteractionDelegate
{
    private var surfaceLookup = GhosttyManagedSurfaceLookup.empty
    private var projection = GhosttyTerminalViewportPresentationProjection.empty
    private var containersBySurfaceID: [UUID: GhosttyPaneScrollContainerView] = [:]
    /// The panes' lines, behind the panes.
    private let linesView = GhosttyPaneLinesUIView()
    /// The backend's popup, in front of the panes while it shows, and behind the selection's handles.
    private let popupView = GhosttyTerminalPopupFrameView()
    private var separatorColor = UIColor.clear
    private var trackpadDriver: GhosttyKeyboardCursorTrackpadDriver?

    private var onSurfaceTap: ((UUID, Bool) -> Void)?
    private var onPreviewSelection: ((UUID, TerminalPreviewCandidate) -> Void)?
    private var onWindowSwipe: ((GhosttyRuntimeSelectionDirection) -> Void)?
    private var sendKeyEventToSurface: ((GhosttySurfaceKeyEvent, UUID) -> Bool)?
    private var isMouseCaptured: (UUID) -> Bool = { _ in false }
    private var submitMouseButton: ((UUID, GhosttySurfaceMouseButtonEvent) -> GhosttyMouseInputSubmissionOutcome)?
    private var submitMousePosition: ((UUID, CGPoint, GhosttySurfaceKeyEvent.Mods) -> GhosttyMouseInputSubmissionOutcome)?
    private var submitMouseScroll: ((UUID, GhosttySurfaceMouseScrollEvent) -> GhosttyMouseInputSubmissionOutcome)?
    private var selectionSource: GhosttyTerminalSelectionSource?
    /// Pastes the clipboard's text into a pane or the popup, for Paste in the menu a hold shows.
    var pasteIntoSurface: ((String, UUID) -> Void)?
    /// The surface of a hold that selected nothing, whose menu offers Paste alone.
    private var heldEmptySurfaceID: UUID?

    /// Called on the main thread when what the keyboard slide works from changes: the input surface's renderer
    /// publishes different rows, the surface starts or stops showing its history, a pane moves, or another surface
    /// takes the input. Observed while set.
    var onSlideInputChange: (() -> Void)? {
        didSet { observeSlideInputs(notifying: false) }
    }
    private var inputRowsObserver: GhosttyFrameRowsObserver?
    private var isInputScrolledBack = false
    /// Called when the user scrolls a pane or the popup back, toward older content.
    var onScrollBack: (() -> Void)?
    /// Called when the way to the input surface's live rows is offered or withdrawn: offered as the reader scrolls its
    /// own history toward them, withdrawn as they scroll back again, reach them, or another surface takes the input.
    var onLiveRowsOffer: ((Bool) -> Void)?
    private var offersLiveRows = false
    private weak var liveRowsOfferSurface: GhosttyManagedSurface?
    /// Called when what shows over the top of the input surface's history changes (`earlierOutputShown`).
    var onEarlierOutputChange: ((GhosttyEarlierOutput?) -> Void)?
    private var shownEarlierOutput: GhosttyEarlierOutput?
    /// While set, the control over the top of every pane's history gives way to what the screen shows there.
    var hidesEarlierOutput = false {
        didSet {
            guard hidesEarlierOutput != oldValue else { return }
            for container in containersBySurfaceID.values {
                container.hidesEarlierOutput = hidesEarlierOutput
            }
        }
    }

    private var activePanAxis: GhosttySurfacePanGesture.Axis?
    private var didNavigateForActivePan = false
    private weak var localSelectionSurface: GhosttyManagedSurface?
    private weak var localSelectionControlSurface: GhosttyKitControlSurface?
    private var longPressOriginalPoint: CGPoint?
    /// The pane a terminal drag sends arrows to, through its re-grip window.
    private weak var arrowSurface: GhosttyManagedSurface?
    private var selectionSnapshot = GhosttyLocalSelectionSnapshot.inactive
    private var previewSelectionContext = TerminalPreviewSelectionContext()
    private var selectionMenuPreparation: Task<Void, Never>?
    private var selectionGeneration: UInt64 = 0
    private var preparedSelection: (context: SelectionMenuContext, text: String)?
    private var selectionDrag: SelectionDrag?
    private struct SelectionDrag {
        /// The end the finger moves: past the other end, the finger moves that one instead.
        var endpoint: ghostty_terminal_surface_selection_endpoint_e
        /// Window points stay put while the keyboard slides this view under a still finger.
        let start: CGPoint
        var finger: CGPoint
        /// From the finger to the boundary between characters that the dragged bar marks.
        let grabOffset: CGVector
        /// How far past that boundary, into the cell on the selection's side, the end is set.
        let inset: CGFloat
        let loupe: UITextLoupeSession?
    }
    /// While a handle is held at its pane's top or bottom, the pane's history scrolls under it.
    private var selectionEdgeScroll: SelectionEdgeScroll?
    private struct SelectionEdgeScroll {
        let link: CADisplayLink
        weak var container: GhosttyPaneScrollContainerView?
        var lastTime: CFTimeInterval?
        /// Rows owed by the rate that don't make a whole row yet.
        var carry: Double = 0
        /// The pane's scroll the dragged end was last set for.
        var shownState: GhosttySurfaceScrollState
    }

    /// History endpoints identify a server selection; the visible text also protects local selections
    /// and the explicit hyperlink context from being reused after output or an edit.
    private struct SelectionMenuContext {
        let generation: UInt64
        let surface: GhosttyManagedSurface
        let control: GhosttyKitControlSurface
        let history: GhosttyHistorySelection?
        let visibleText: String
        let preview: TerminalPreviewSelectionContext

        var explicitTarget: String? { preview.explicitTarget(for: visibleText) }
    }

    private lazy var startSelectionHandle = makeSelectionHandle(
        endpoint: GHOSTTY_TERMINAL_SURFACE_SELECTION_ENDPOINT_START
    )
    private lazy var endSelectionHandle = makeSelectionHandle(
        endpoint: GHOSTTY_TERMINAL_SURFACE_SELECTION_ENDPOINT_END
    )

    private lazy var panRecognizer: UIPanGestureRecognizer = {
        let recognizer = UIPanGestureRecognizer(
            target: self,
            action: #selector(handleSurfacePan(_:))
        )
        recognizer.maximumNumberOfTouches = 1
        recognizer.cancelsTouchesInView = false
        return recognizer
    }()

    private lazy var surfaceTapRecognizer: UITapGestureRecognizer = {
        let recognizer = UITapGestureRecognizer(
            target: self,
            action: #selector(handleSurfaceTap(_:))
        )
        recognizer.cancelsTouchesInView = false
        recognizer.delegate = self
        return recognizer
    }()

    private lazy var selectionLongPressRecognizer: UILongPressGestureRecognizer = {
        let recognizer = UILongPressGestureRecognizer(
            target: self,
            action: #selector(handleSelectionLongPress(_:))
        )
        recognizer.minimumPressDuration = 0.45
        recognizer.cancelsTouchesInView = false
        recognizer.delegate = self
        return recognizer
    }()

    /// Inside the re-grip window after a drag that sent arrows, a touch carries on at once, without the hold, so it
    /// begins on touch-down and keeps scrolling and the tap out of it.
    private lazy var arrowRegripRecognizer: UILongPressGestureRecognizer = {
        let recognizer = UILongPressGestureRecognizer(
            target: self,
            action: #selector(handleArrowRegrip(_:))
        )
        recognizer.minimumPressDuration = 0
        recognizer.cancelsTouchesInView = false
        recognizer.delegate = self
        return recognizer
    }()

    private lazy var selectionEditMenuInteraction = UIEditMenuInteraction(delegate: self)

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        addSubview(linesView)
        panRecognizer.delegate = self
        surfaceTapRecognizer.require(toFail: selectionLongPressRecognizer)
        surfaceTapRecognizer.require(toFail: arrowRegripRecognizer)
        addGestureRecognizer(panRecognizer)
        addGestureRecognizer(selectionLongPressRecognizer)
        addGestureRecognizer(arrowRegripRecognizer)
        addGestureRecognizer(surfaceTapRecognizer)
        addInteraction(selectionEditMenuInteraction)
        addSubview(startSelectionHandle)
        addSubview(endSelectionHandle)
        registerForTraitChanges([UITraitDisplayScale.self]) { (view: GhosttyCompositeViewportContainerView, _: UITraitCollection) in
            view.layoutVisibleSurfaces()
            view.layoutSelectionHandles()
        }
        popupView.terminal.onScrollBack = { [weak self] in self?.onScrollBack?() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        // A handle's frame is its touch area.
        guard !startSelectionHandle.isHidden,
              !endSelectionHandle.isHidden,
              startSelectionHandle.frame.contains(point),
              endSelectionHandle.frame.contains(point)
        else { return super.hitTest(point, with: event) }

        let startDistance = point.squaredDistance(to: startSelectionHandle.knobCenter)
        let endDistance = point.squaredDistance(to: endSelectionHandle.knobCenter)
        let handle = startDistance <= endDistance
            ? startSelectionHandle
            : endSelectionHandle
        return handle.hitTest(convert(point, to: handle), with: event)
    }

    func updateSeparatorColor(_ separatorColor: UIColor) {
        guard !self.separatorColor.isEqual(separatorColor) else { return }
        self.separatorColor = separatorColor
        flushLayoutIfPossible()
    }

    func update(
        projection: GhosttyTerminalViewportPresentationProjection,
        surfaceLookup: GhosttyManagedSurfaceLookup,
        trackpadDriver: GhosttyKeyboardCursorTrackpadDriver,
        onSurfaceTap: ((UUID, Bool) -> Void)?,
        onPreviewSelection: ((UUID, TerminalPreviewCandidate) -> Void)?,
        onWindowSwipe: ((GhosttyRuntimeSelectionDirection) -> Void)?,
        sendKeyEventToSurface: @escaping (GhosttySurfaceKeyEvent, UUID) -> Bool,
        isMouseCaptured: @escaping (UUID) -> Bool,
        submitMouseButton: ((UUID, GhosttySurfaceMouseButtonEvent) -> GhosttyMouseInputSubmissionOutcome)?,
        submitMousePosition: ((UUID, CGPoint, GhosttySurfaceKeyEvent.Mods) -> GhosttyMouseInputSubmissionOutcome)?,
        submitMouseScroll: ((UUID, GhosttySurfaceMouseScrollEvent) -> GhosttyMouseInputSubmissionOutcome)?,
        selectionSource: GhosttyTerminalSelectionSource?
    ) {
        self.projection = projection
        self.surfaceLookup = surfaceLookup
        self.trackpadDriver = trackpadDriver
        self.onSurfaceTap = onSurfaceTap
        self.onPreviewSelection = onPreviewSelection
        self.onWindowSwipe = onWindowSwipe
        self.sendKeyEventToSurface = sendKeyEventToSurface
        self.isMouseCaptured = isMouseCaptured
        self.submitMouseButton = submitMouseButton
        self.submitMousePosition = submitMousePosition
        self.submitMouseScroll = submitMouseScroll
        self.selectionSource = selectionSource

        if activePanAxis == .horizontal, !projection.canNavigateWindows {
            resetActivePanState()
        }
        syncVisibleSurfaces()
        if let arrowSurface, !isShown(arrowSurface) {
            cancelArrowGesture()
        }
        if localSelectionSurface != nil {
            if exactLocalSelectionSurface() == nil {
                cancelLocalSelectionInteraction()
            } else {
                layoutSelectionHandles()
            }
        }
        if localSelectionSurface == nil {
            restoreLocalSelectionIfPresent()
        }
        flushLayoutIfPossible()
        // After the panes and the popup are placed, so a surface taking the input is measured where it shows.
        observeSlideInputs(notifying: true)
        withdrawStaleLiveRowsOffer()
        noteEarlierOutputChange()
    }

    func dismantle() {
        disableInteractions()
        resetActivePanState()
        onSlideInputChange = nil
        for container in containersBySurfaceID.values {
            retire(container: container)
        }
        containersBySurfaceID.removeAll()
        retirePopup()
        surfaceLookup = .empty
        projection = .empty
    }

    private func disableInteractions() {
        cancelArrowGesture()
        cancelLocalSelectionInteraction()
        pasteIntoSurface = nil
        onSurfaceTap = nil
        onPreviewSelection = nil
        onWindowSwipe = nil
        sendKeyEventToSurface = nil
        isMouseCaptured = { _ in false }
        submitMouseButton = nil
        submitMousePosition = nil
        submitMouseScroll = nil
        selectionSource = nil
        trackpadDriver = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutVisibleSurfaces()
        layoutSelectionHandles()
    }

    private func syncVisibleSurfaces() {
        let startedAt = GhosttyRuntimeTrace.perfEnabled
            ? GhosttyRuntimeTrace.nowNanos()
            : nil
        defer {
            if let startedAt {
                GhosttyRuntimeTrace.perf(
                    "viewport.sync panes=\(projection.panes.count) attached=\(containersBySurfaceID.count) elapsed_ms=\(GhosttyRuntimeTrace.elapsedMilliseconds(from: startedAt))"
                )
            }
        }

        let desiredIDs = Set(projection.panes.compactMap { pane in
            pane.visibleFrame == nil ? nil : pane.id
        })
        let retiredSurfaceIDs = containersBySurfaceID.keys.filter {
            !desiredIDs.contains($0)
        }
        for surfaceID in retiredSurfaceIDs {
            guard let container = containersBySurfaceID.removeValue(forKey: surfaceID)
            else { continue }
            retire(container: container)
        }

        for pane in projection.panes where pane.visibleFrame != nil {
            guard let surface = surfaceLookup.managedSurface(for: pane.id) else {
                if let container = containersBySurfaceID.removeValue(forKey: pane.id) {
                    retire(container: container)
                }
                continue
            }
            let container = containersBySurfaceID[pane.id] ?? makePaneContainer()
            containersBySurfaceID[pane.id] = container
            container.backgroundColor = .clear
            _ = container.update(
                surface: surface,
                displayScale: paneDisplayScale,
                submitRouteForwardedMouseScroll: submitMouseScroll,
                submitRouteForwardedMousePosition: submitMousePosition
            )
            if container.superview !== self {
                container.removeFromSuperview()
                addSubview(container)
            }
        }
        syncPopup()
        bringSubviewToFront(startSelectionHandle)
        bringSubviewToFront(endSelectionHandle)
    }

    /// The surface that takes the terminal's input and shows its cursor: the popup's while one shows, otherwise the
    /// focused pane's.
    private var inputSurface: GhosttyManagedSurface? {
        guard let id = projection.popup?.id ?? projection.focusedSurfaceID else { return nil }
        guard let surface = surfaceLookup.managedSurface(for: id), isShown(surface) else { return nil }
        return surface
    }

    private func observeSlideInputs(notifying: Bool) {
        let layer = onSlideInputChange == nil
            ? nil
            : inputSurface.flatMap { GhosttyIOSurfaceFrame.rendererLayer(in: $0.view.layer) }
        guard inputRowsObserver?.layer !== layer else { return }
        inputRowsObserver = layer.map {
            GhosttyFrameRowsObserver(layer: $0) { [weak self] in self?.onSlideInputChange?() }
        }
        isInputScrolledBack = inputSurface?.scrollState.isScrolledBack ?? false
        if notifying { onSlideInputChange?() }
    }

    private func makePaneContainer() -> GhosttyPaneScrollContainerView {
        let container = GhosttyPaneScrollContainerView()
        container.hidesEarlierOutput = hidesEarlierOutput
        container.onSurfaceScrollStateChange = { [weak self] in self?.noteInputScrollStateChange() }
        container.onEarlierOutputChange = { [weak self] in self?.noteEarlierOutputChange() }
        container.onScrollBack = { [weak self] in
            self?.offerLiveRows(false)
            self?.onScrollBack?()
        }
        container.onScrollTowardLiveRows = { [weak self] in
            guard let self else { return }
            offerLiveRows(inputSurface?.scrollState.isScrolledBack == true)
        }
        return container
    }

    /// Offers the way to the input surface's live rows, or withdraws it, telling `onLiveRowsOffer` of a change.
    private func offerLiveRows(_ offered: Bool) {
        let surface = offered ? inputSurface : nil
        guard offered != offersLiveRows || surface !== liveRowsOfferSurface else { return }
        offersLiveRows = offered
        liveRowsOfferSurface = surface
        onLiveRowsOffer?(offered)
    }

    /// An offer outlasts neither the surface it was made for taking the input nor that surface's history: withdrawn
    /// after the update that moved either, since the screen's state can't change inside the update.
    private func withdrawStaleLiveRowsOffer() {
        guard offersLiveRows else { return }
        let input = inputSurface
        guard input !== liveRowsOfferSurface || input?.scrollState.isScrolledBack != true else { return }
        offersLiveRows = false
        liveRowsOfferSurface = nil
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.offersLiveRows else { return }
            self.onLiveRowsOffer?(false)
        }
    }

    /// What shows over the top of the input surface's history: a load of older output on its way, or one that failed,
    /// while its oldest row is on screen; nothing otherwise, as while a scroll further down starts a load.
    private var earlierOutputShown: GhosttyEarlierOutput? {
        guard let surface = inputSurface, surface.scrollRoute == .viewport, surface.scrollState.offset == 0,
              let state = surface.earlierOutput, state != .offered
        else { return nil }
        return state
    }

    /// Tells `onEarlierOutputChange` of a change of `earlierOutputShown` at the main queue's next turn: the change can
    /// come inside an update of the screen, whose state can't change there.
    private func noteEarlierOutputChange() {
        let shown = earlierOutputShown
        guard shown != shownEarlierOutput else { return }
        shownEarlierOutput = shown
        DispatchQueue.main.async { [weak self] in
            guard let self, self.shownEarlierOutput == shown else { return }
            self.onEarlierOutputChange?(shown)
        }
    }

    /// Returning to the live rows, or leaving them, can leave the published rows as they were, as for a program that
    /// hides its cursor with output down to the last row: the slide hears of it here.
    private func noteInputScrollStateChange() {
        if offersLiveRows, inputSurface?.scrollState.isScrolledBack != true { offerLiveRows(false) }
        noteEarlierOutputChange()
        guard onSlideInputChange != nil else { return }
        let isScrolledBack = inputSurface?.scrollState.isScrolledBack ?? false
        guard isScrolledBack != isInputScrolledBack else { return }
        isInputScrolledBack = isScrolledBack
        onSlideInputChange?()
    }

    /// What the keyboard slide works from, in this view's coordinates for a canvas `canvasHeight` high, from the rows
    /// GhosttyKit published with the input surface's frame on screen. The kept line is the bottom of the cursor's row
    /// or of the lowest row with anything drawn on it, whichever is lower, lowered by the margin between the grid's
    /// last row and the canvas's bottom, so a last row in use keeps the whole canvas in view. Without a frame showing
    /// anything, there is no line to keep.
    func keyboardSlideInputs(
        areaHeight: CGFloat,
        canvasHeight: CGFloat,
        scale: CGFloat
    ) -> GhosttyKeyboardSlide.Inputs {
        var inputs = GhosttyKeyboardSlide.Inputs(
            surface: nil,
            areaHeight: areaHeight,
            canvasHeight: canvasHeight,
            keptLine: nil,
            cursorRoom: nil,
            rowHeight: 0,
            isScrolledBack: false,
            scale: scale
        )
        guard areaHeight < canvasHeight,
              let surface = inputSurface,
              let layer = GhosttyIOSurfaceFrame.rendererLayer(in: surface.view.layer)
        else { return inputs }
        inputs.surface = ObjectIdentifier(layer)
        inputs.isScrolledBack = surface.scrollState.isScrolledBack
        guard !inputs.isScrolledBack,
              let grid = projection.windowGrid,
              let cell = projection.cellMetrics,
              let layout = GhosttyCompositeViewportLayout(
                  bounds: CGRect(x: 0, y: 0, width: bounds.width, height: canvasHeight),
                  grid: grid,
                  cellMetrics: cell
              ),
              let rows = GhosttyIOSurfaceFrame.publishedRows(in: layer)
        else { return inputs }
        inputs.rowHeight = layout.cellSize.height
        let cursor = rows.cursor.map {
            layer.convert(CGRect(x: 0, y: $0.lowerBound, width: 1, height: $0.upperBound - $0.lowerBound), to: self.layer)
        }
        let contentBottom = rows.contentBottom.map {
            layer.convert(CGRect(x: 0, y: $0 - 1, width: 1, height: 1), to: self.layer)
        }
        guard let lowest = [cursor, contentBottom].compactMap({ $0?.maxY }).max() else { return inputs }
        // The grid's padding below its last row, under a row: a grid shorter than the canvas by more, as while a
        // resize waits for the server, leaves empty canvas below it that isn't kept in view.
        let belowGrid = max(canvasHeight - layout.origin.y - layout.canvasSize.height, 0)
        let bottomMargin = belowGrid < layout.cellSize.height ? belowGrid : 0
        inputs.keptLine = lowest + bottomMargin
        inputs.cursorRoom = cursor.map { max($0.minY - layout.origin.y, 0) }
        return inputs
    }

    private func retire(container: GhosttyPaneScrollContainerView) {
        container.detachCurrentSurfaceForRemoval()
        container.removeFromSuperview()
    }

    /// The backend's popup covers the panes and takes every touch on the terminal area, as Herdr's client
    /// gives a popup every click. Its terminal is a surface as a pane's is, so a touch and a selection on it
    /// work as on a pane.
    private func syncPopup() {
        guard let popup = projection.popup else {
            retirePopup()
            return
        }
        popupView.show(
            popup,
            surface: surfaceLookup.managedSurface(for: popup.id),
            displayScale: paneDisplayScale,
            submitScroll: submitMouseScroll,
            submitPointer: submitMousePosition
        )
        if popupView.superview !== self { addSubview(popupView) }
        bringSubviewToFront(popupView)
    }

    private func retirePopup() {
        guard popupView.superview != nil else { return }
        popupView.dismantle()
        popupView.removeFromSuperview()
    }

    private func layoutVisibleSurfaces() {
        let startedAt = GhosttyRuntimeTrace.perfEnabled
            ? GhosttyRuntimeTrace.nowNanos()
            : nil
        let inks = GhosttyPaneLinesUIView.Inks(separator: separatorColor, focus: RemuxAccent.uiFill)
        guard let grid = projection.windowGrid,
              let cell = projection.cellMetrics,
              let layout = GhosttyCompositeViewportLayout(
                  bounds: bounds,
                  grid: grid,
                  cellMetrics: cell
              )
        else {
            linesView.update(lines: [], layout: nil, inks: inks)
            UIView.performWithoutAnimation { placePopup() }
            return
        }
        var changed = false
        // Pane frames are exact cell geometry. A layout pass can run inside another animation,
        // such as the system keyboard's; animating a pane there leaves a position animation
        // running that adds its offset to the next authoritative layout. Each moved pane also
        // lays itself out here, so its own frames stay out of that animation too.
        UIView.performWithoutAnimation {
            // Behind the panes, their lines take the grid's canvas the same way (`GhosttyPaneLinesUIView`).
            linesView.frame = CGRect(origin: layout.origin, size: layout.canvasSize)
            linesView.update(lines: projection.paneLines, layout: layout, inks: inks)
            for pane in projection.panes {
                guard let visibleFrame = pane.visibleFrame,
                      let container = containersBySurfaceID[pane.id]
                else { continue }
                let targetFrame = layout.frame(for: visibleFrame)
                guard container.frame != targetFrame else { continue }
                container.frame = targetFrame
                container.layoutIfNeeded()
                changed = true
            }
            placePopup()
        }
        // A pane's rows are measured from its own top, so a pane that moves keeps them: the slide hears of it here.
        if changed { onSlideInputChange?() }
        if let startedAt {
            GhosttyRuntimeTrace.perf(
                "viewport.layout bounds=\(ghosttyDiagnosticRect(bounds)) panes=\(containersBySurfaceID.count) changed=\(changed) elapsed_ms=\(GhosttyRuntimeTrace.elapsedMilliseconds(from: startedAt))"
            )
        }
    }

    private func placePopup() {
        guard popupView.superview === self else { return }
        popupView.frame = bounds
        // A popup's frame draws the focus ink as the separator.
        popupView.place(
            cellMetrics: projection.cellMetrics,
            inks: GhosttyPaneLinesUIView.Inks(separator: separatorColor, focus: separatorColor),
            background: backgroundColor ?? .clear
        )
    }

    private func flushLayoutIfPossible() {
        guard bounds.width > 1, bounds.height > 1 else {
            setNeedsLayout()
            return
        }
        layoutVisibleSurfaces()
    }

    @objc
    private func handleSelectionLongPress(_ recognizer: UILongPressGestureRecognizer) {
        switch recognizer.state {
        case .began:
            beginTerminalLongPress(recognizer)
        case .changed:
            updateTerminalLongPress(recognizer)
        case .ended:
            endTerminalLongPress()
        case .cancelled, .failed:
            cancelArrowGesture()
            reconcileLocalSelectionAfterLongPress()
        case .possible:
            break
        @unknown default:
            cancelArrowGesture()
            cancelLocalSelectionInteraction()
        }
    }

    private func beginTerminalLongPress(_ recognizer: UILongPressGestureRecognizer) {
        guard let driver = trackpadDriver,
              let (surfaceID, surface, _) = visibleSurface(
                  at: recognizer.location(in: self)
              )
        else { return }
        // A hold makes its pane the one in use, as a tap does, so the arrows a drag sends and the typing after
        // it go to the pane under the thumb. A popup takes input already.
        if surfaceID != projection.focusedSurfaceID, surfaceID != projection.popup?.id {
            onSurfaceTap?(surfaceID, false)
        }

        cancelLocalSelectionInteraction()
        localSelectionSurface = surface
        localSelectionControlSurface = surface.controlSurface
        longPressOriginalPoint = recognizer.location(in: surface.view)
        surface.onLocalSelectionGeometryChange = { [weak self] in
            self?.refreshLocalSelectionGeometry()
        }
        arrowSurface = surface
        // The window turns with the screen, unlike nil, and stays put while this canvas slides with the keyboard.
        driver.begin(
            owner: self,
            at: recognizer.location(in: window),
            edges: window.map(GhosttyKeyboardCursorTrackpadDriver.edges(of:)),
            source: .terminal,
            sendKeyEvent: { [weak self, weak surface] event in
                guard let self, let surface, self.isShown(surface) else { return false }
                return self.sendKeyEventToSurface?(event, surface.id) == true
            }
        )
    }

    private func updateTerminalLongPress(_ recognizer: UILongPressGestureRecognizer) {
        guard let driver = trackpadDriver, exactLocalSelectionSurface() != nil else {
            cancelArrowGesture()
            cancelLocalSelectionInteraction()
            return
        }
        driver.update(owner: self, at: recognizer.location(in: window))
    }

    private func endTerminalLongPress() {
        guard let driver = trackpadDriver else {
            cancelLocalSelectionInteraction()
            return
        }
        guard driver.end(owner: self) != .steered else {
            reconcileLocalSelectionAfterLongPress()
            return
        }

        guard let point = longPressOriginalPoint,
              let (surface, control) = exactLocalSelectionSurface()
        else {
            cancelLocalSelectionInteraction()
            return
        }

        switch surface.selectLink(at: point) {
        case .match(let snapshot, let explicitTarget):
            longPressOriginalPoint = nil
            previewSelectionContext.setAutomaticSelection(
                visibleText: control.readSelection(),
                explicitTarget: explicitTarget
            )
            applySelectionOutcome(.snapshot(snapshot), presentMenu: false)
            presentSelectionCopyMenu(completing: (point, explicitTarget == nil ? .link : .explicitLink))
        case .noMatch:
            longPressOriginalPoint = nil
            previewSelectionContext.selectionDidChange()
            applySelectionOutcome(surface.selectWord(at: point), presentMenu: false)
            // Blank cells are an empty spot, like a place with no cells: nothing there to copy.
            if selectionSnapshot.isActive, control.readSelection()?.contains(where: { !$0.isWhitespace }) == true {
                presentSelectionCopyMenu(completing: (point, .word))
            } else {
                _ = surface.clearSelection()
                cancelLocalSelectionInteraction()
                presentPasteMenu(for: surface.id, at: convert(point, from: surface.view))
            }
        case .unavailable:
            reconcileLocalSelectionAfterLongPress()
        }
    }

    private func invalidateSelectionMenu() {
        selectionMenuPreparation?.cancel()
        selectionMenuPreparation = nil
        preparedSelection = nil
        selectionGeneration &+= 1
    }

    private func selectionMenuContext() -> SelectionMenuContext? {
        guard selectionSnapshot.isActive, let (surface, control) = exactLocalSelectionSurface(),
              let text = control.readSelection(), !text.isEmpty
        else { return nil }
        return SelectionMenuContext(
            generation: selectionGeneration, surface: surface, control: control,
            history: surface.historySelection, visibleText: text, preview: previewSelectionContext
        )
    }

    private func isCurrent(_ context: SelectionMenuContext) -> Bool {
        guard context.generation == selectionGeneration, selectionSnapshot.isActive,
              let (surface, control) = exactLocalSelectionSurface()
        else { return false }
        return surface === context.surface && control === context.control
            && surface.historySelection == context.history
            && control.readSelection() == context.visibleText
            && previewSelectionContext == context.preview
    }

    private func menuSelectionText(for context: SelectionMenuContext) async -> String? {
        guard !Task.isCancelled, isCurrent(context) else { return nil }
        guard let source = selectionSource,
              let text = await source.readText(context.surface.id, false), !text.isEmpty,
              !Task.isCancelled, isCurrent(context)
        else { return nil }
        return text
    }

    /// Embedded destinations need no backend inspection. Plain-text targets use completed backend
    /// text and refresh the existing menu once; dismissed or obsolete selections stay dismissed.
    private func prepareSelectionMenu(completing link: (CGPoint, GhosttyLongPressSelection)?) {
        invalidateSelectionMenu()
        if selectionMenuContext()?.explicitTarget != nil { return }
        guard let (surface, control) = exactLocalSelectionSurface(), let source = selectionSource else { return }
        let generation = selectionGeneration
        selectionMenuPreparation = Task { @MainActor [weak self] in
            defer {
                if let self, self.selectionGeneration == generation { self.selectionMenuPreparation = nil }
            }
            let isComplete: Bool
            if let link, !Task.isCancelled {
                isComplete = await source.completeLink(surface.id, link.0, link.1)
            } else {
                isComplete = true
            }
            guard !Task.isCancelled, let self, self.selectionGeneration == generation,
                  let (currentSurface, currentControl) = self.exactLocalSelectionSurface(),
                  currentSurface === surface, currentControl === control
            else { return }
            self.applySelectionOutcome(surface.selectionSnapshot(), presentMenu: false)
            self.selectionEditMenuInteraction.updateVisibleMenuPosition(animated: true)
            guard isComplete else { return }
            guard let context = self.selectionMenuContext() else { return }
            guard let text = await self.menuSelectionText(for: context),
                  !Task.isCancelled, self.isCurrent(context)
            else { return }
            self.preparedSelection = (context, text)
            self.selectionEditMenuInteraction.reloadVisibleMenu()
            self.selectionEditMenuInteraction.updateVisibleMenuPosition(animated: true)
        }
    }

    private func presentSelectionCopyMenu(completing link: (CGPoint, GhosttyLongPressSelection)? = nil) {
        guard selectionSnapshot.isActive,
              exactLocalSelectionSurface() != nil,
              let anchor = selectionMenuAnchorHandle
        else { return }
        prepareSelectionMenu(completing: link)
        selectionEditMenuInteraction.presentEditMenu(
            with: UIEditMenuConfiguration(
                identifier: nil,
                sourcePoint: anchor.center
            )
        )
    }

    /// Paste alone, where a hold selected nothing.
    private func presentPasteMenu(for surfaceID: UUID, at point: CGPoint) {
        guard canPasteFromClipboard else { return }
        heldEmptySurfaceID = surfaceID
        selectionEditMenuInteraction.presentEditMenu(
            with: UIEditMenuConfiguration(identifier: nil, sourcePoint: point)
        )
    }

    private var canPasteFromClipboard: Bool {
        pasteIntoSurface != nil && UIPasteboard.general.hasStrings
    }

    /// Where the menu's Paste goes: the selection's surface, or the one a hold that selected nothing was on.
    private var pasteSurfaceID: UUID? {
        if selectionSnapshot.isActive, let (surface, _) = exactLocalSelectionSurface() { return surface.id }
        return heldEmptySurfaceID
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        guard action == #selector(UIResponderStandardEditActions.paste(_:)) else {
            return super.canPerformAction(action, withSender: sender)
        }
        return pasteSurfaceID != nil && canPasteFromClipboard
    }

    /// The menu's Paste is the system's own, which reads the clipboard for the person without iOS asking them.
    override func paste(_ sender: Any?) {
        // `string` reads the first item alone; the text can be in a later one.
        let clipboard = UIPasteboard.general
        guard let surfaceID = pasteSurfaceID,
              let text = clipboard.string ?? clipboard.strings?.first, !text.isEmpty
        else { return }
        if let (surface, _) = exactLocalSelectionSurface() { _ = surface.clearSelection() }
        cancelLocalSelectionInteraction()
        pasteIntoSurface?(text, surfaceID)
    }

    private static func pasteCommand(in elements: [UIMenuElement]) -> UIMenuElement? {
        for element in elements {
            if let command = element as? UICommand,
               command.action == #selector(UIResponderStandardEditActions.paste(_:)) {
                return command
            }
            if let menu = element as? UIMenu, let found = pasteCommand(in: menu.children) { return found }
        }
        return nil
    }

    private var selectionMenuAnchorHandle: GhosttySelectionHandleView? {
        if !endSelectionHandle.isHidden { return endSelectionHandle }
        if !startSelectionHandle.isHidden { return startSelectionHandle }
        return nil
    }

    @objc
    private func handleSurfaceTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        let point = recognizer.location(in: self)
        guard let (surfaceID, surface, container) = visibleSurface(at: point) else {
            // The popup takes the input from a tap on its cells before its terminal draws there.
            if let popup = projection.popup, popupView.terminalContains(convert(point, to: popupView)) {
                onSurfaceTap?(popup.id, true)
            }
            return
        }

        if selectionSnapshot.isActive,
           let (selectionSurface, _) = exactLocalSelectionSurface() {
            _ = selectionSurface.clearSelection()
            cancelLocalSelectionInteraction()
            return
        }

        let visiblePaneCount = projection.panes.lazy.filter {
            $0.visibleFrame != nil
        }.count
        let shouldShowKeyboard = surfaceID == projection.popup?.id
            || visiblePaneCount == 1
            || projection.focusedSurfaceID == surfaceID
        let mouseCaptured = isMouseCaptured(surfaceID)
        if shouldShowKeyboard, container.consumeMomentumCatchTap() == true {
            return
        }
        for action in GhosttySurfaceTapGesture.actions(
            forLocalPoint: recognizer.location(in: surface.view),
            mouseCaptured: mouseCaptured,
            showsKeyboard: shouldShowKeyboard
        ) {
            switch action {
            case .activateInput:
                onSurfaceTap?(surfaceID, true)
            case .focusPane:
                onSurfaceTap?(surfaceID, false)
            case .mousePosition(let position):
                _ = submitMousePosition?(surfaceID, position, [])
            case .mouseButton(let event):
                _ = submitMouseButton?(surfaceID, event)
            }
        }
    }

    @objc
    private func handleSurfacePan(_ recognizer: UIPanGestureRecognizer) {
        guard let phase = GhosttySurfacePanGesture.Phase(recognizer.state) else { return }

        if phase == .began {
            resetActivePanState()
        }
        defer { resetActivePanStateIfEnded(phase) }

        guard visibleSurface(at: recognizer.location(in: self)) != nil
        else { return }

        if longPressOriginalPoint != nil {
            return
        }

        let translation = recognizer.translation(in: self)
        activePanAxis = GhosttySurfacePanGesture.axis(
            forTranslation: translation,
            currentAxis: activePanAxis
        )
        if activePanAxis == .horizontal {
            routeHorizontalNavigation(
                translation: translation,
                velocity: recognizer.velocity(in: self)
            )
        }
    }

    private func routeHorizontalNavigation(translation: CGPoint, velocity: CGPoint) {
        guard projection.canNavigateWindows,
              let direction = GhosttySurfacePanGesture.windowNavigationDirection(
                forTranslation: translation,
                velocity: velocity,
                axis: .horizontal,
                didNavigate: didNavigateForActivePan
              )
        else { return }

        didNavigateForActivePan = true
        onWindowSwipe?(direction.runtimeSelectionDirection)
    }

    private func resetActivePanStateIfEnded(_ phase: GhosttySurfacePanGesture.Phase) {
        if phase == .ended || phase == .cancelled {
            resetActivePanState()
        }
    }

    private func resetActivePanState() {
        activePanAxis = nil
        didNavigateForActivePan = false
    }

    private func exactLocalSelectionSurface()
        -> (GhosttyManagedSurface, GhosttyKitControlSurface)? {
        guard let recordedSurface = projectedLocalSelectionSurface(),
              let recordedControl = localSelectionControlSurface,
              recordedSurface.controlSurface === recordedControl
        else { return nil }
        return (recordedSurface, recordedControl)
    }

    private func projectedLocalSelectionSurface() -> GhosttyManagedSurface? {
        guard let recordedSurface = localSelectionSurface, isShown(recordedSurface) else { return nil }
        return recordedSurface
    }

    /// The surface is still the one this viewport shows for its pane.
    private func isShown(_ surface: GhosttyManagedSurface) -> Bool {
        shownContainer(for: surface.id) != nil
            && surfaceLookup.managedSurface(for: surface.id) === surface
            && surface.view.isDescendant(of: self)
    }

    private func cancelArrowGesture() {
        _ = trackpadDriver?.cancel(owner: self)
        arrowSurface = nil
    }

    @objc
    private func handleArrowRegrip(_ recognizer: UILongPressGestureRecognizer) {
        guard let driver = trackpadDriver else { return }
        let point = recognizer.location(in: window)
        switch recognizer.state {
        case .began:
            driver.regrip(owner: self, at: point)
        case .changed:
            driver.update(owner: self, at: point)
        case .ended:
            driver.end(owner: self)
        case .cancelled, .failed:
            cancelArrowGesture()
        case .possible:
            break
        @unknown default:
            cancelArrowGesture()
        }
    }

    private func refreshLocalSelectionGeometry() {
        guard let surface = projectedLocalSelectionSurface() else {
            cancelLocalSelectionInteraction()
            return
        }
        localSelectionControlSurface = surface.controlSurface
        // Output during neutral/steering must not resurrect an older selection.
        guard longPressOriginalPoint == nil, selectionSnapshot.isActive else { return }
        applySelectionOutcome(surface.selectionSnapshot(), presentMenu: false)
    }

    private func reconcileLocalSelectionAfterLongPress() {
        longPressOriginalPoint = nil
        guard let surface = projectedLocalSelectionSurface() else {
            cancelLocalSelectionInteraction()
            return
        }
        localSelectionControlSurface = surface.controlSurface
        applySelectionOutcome(
            surface.selectionSnapshot(),
            presentMenu: false
        )
    }

    private func restoreLocalSelectionIfPresent() {
        guard localSelectionSurface == nil,
              let surfaceID = projection.popup?.id ?? projection.focusedSurfaceID,
              shownContainer(for: surfaceID) != nil,
              let surface = surfaceLookup.managedSurface(for: surfaceID),
              surface.view.isDescendant(of: self),
              case .snapshot(let snapshot) = surface.selectionSnapshot(),
              snapshot.isActive
        else { return }

        localSelectionSurface = surface
        localSelectionControlSurface = surface.controlSurface
        previewSelectionContext.selectionDidChange()
        surface.onLocalSelectionGeometryChange = { [weak self] in
            self?.refreshLocalSelectionGeometry()
        }
        selectionSnapshot = snapshot
        layoutSelectionHandles()
    }

    private func applySelectionOutcome(
        _ outcome: GhosttyLocalSelectionOutcome,
        presentMenu: Bool
    ) {
        guard case .snapshot(let snapshot) = outcome else {
            cancelLocalSelectionInteraction()
            return
        }
        selectionSnapshot = snapshot
        guard selectionSnapshot.isActive else {
            cancelLocalSelectionInteraction()
            return
        }
        layoutSelectionHandles()
        if presentMenu { presentSelectionCopyMenu() }
    }

    private func cancelLocalSelectionInteraction() {
        endSelectionDrag()
        invalidateSelectionMenu()
        localSelectionSurface?.onLocalSelectionGeometryChange = nil
        selectionEditMenuInteraction.dismissMenu()
        localSelectionSurface = nil
        localSelectionControlSurface = nil
        longPressOriginalPoint = nil
        heldEmptySurfaceID = nil
        selectionSnapshot = .inactive
        previewSelectionContext.selectionDidChange()
        startSelectionHandle.isHidden = true
        endSelectionHandle.isHidden = true
    }

    private func makeSelectionHandle(
        endpoint: ghostty_terminal_surface_selection_endpoint_e
    ) -> GhosttySelectionHandleView {
        let handle = GhosttySelectionHandleView(endpoint: endpoint)
        handle.isHidden = true
        handle.addGestureRecognizer(UIPanGestureRecognizer(
            target: self,
            action: #selector(handleSelectionEndpointPan(_:))
        ))
        return handle
    }

    @objc
    private func handleSelectionEndpointPan(_ recognizer: UIPanGestureRecognizer) {
        guard let handle = recognizer.view as? GhosttySelectionHandleView,
              let (surface, _) = exactLocalSelectionSurface()
        else {
            cancelLocalSelectionInteraction()
            return
        }
        if recognizer.state == .began {
            invalidateSelectionMenu()
            previewSelectionContext.selectionDidChange()
            selectionEditMenuInteraction.dismissMenu()
            // From where the finger came down: the pan begins only after it has moved a little.
            let point = recognizer.location(in: self)
            let touchDown = handle.touchDown ?? point
            var grabOffset = CGVector.zero
            var inset: CGFloat = 0
            if let cell = handle.cell(in: selectionSnapshot) {
                let rect = surface.view.convert(cell, to: self)
                inset = min(1, rect.width / 4)
                let x = handle.isStart ? rect.minX : rect.maxX
                grabOffset = CGVector(dx: x - touchDown.x, dy: rect.midY - touchDown.y)
            }
            selectionDrag = SelectionDrag(
                endpoint: handle.endpoint,
                start: convert(touchDown, to: nil),
                finger: recognizer.location(in: nil),
                grabOffset: grabOffset,
                inset: inset,
                loupe: UITextLoupeSession.begin(at: point, fromSelectionWidgetView: nil, in: self)
            )
            // The finger has already moved by the time the drag begins.
            dragSelectionEndpoint(in: surface)
            followSelectionEdge(in: surface)
        } else if recognizer.state == .changed {
            selectionDrag?.finger = recognizer.location(in: nil)
            dragSelectionEndpoint(in: surface)
            followSelectionEdge(in: surface)
        } else if recognizer.state == .ended || recognizer.state == .cancelled {
            endSelectionDrag()
            presentSelectionCopyMenu()
        }
    }

    private func endSelectionDrag() {
        stopSelectionEdgeScroll()
        selectionDrag?.loupe?.invalidate()
        selectionDrag = nil
    }

    /// Moves the dragged end to the boundary between characters the finger holds, by the offset where the drag took
    /// hold, kept on the pane's rows. Past the other end's boundary, the finger moves the other end instead, as iOS's
    /// handles do: the crossed character drops out and the start stays first.
    private func dragSelectionEndpoint(in surface: GhosttyManagedSurface) {
        guard var drag = selectionDrag else { return }
        let finger = convert(drag.finger, from: nil)
        let pane = shownContainer(for: surface.id).flatMap(shownSelectionPaneFrame)
        /// The point `inset` after the boundary the finger holds, kept on the pane's rows, in the surface's points.
        func point(_ inset: CGFloat) -> CGPoint {
            var edge = CGPoint(x: finger.x + drag.grabOffset.dx + inset, y: finger.y + drag.grabOffset.dy)
            if let pane {
                edge.x = min(max(edge.x, pane.minX), pane.maxX - 0.5)
                edge.y = min(max(edge.y, pane.minY + 0.5), pane.maxY - 0.5)
            }
            return convert(edge, to: surface.view)
        }
        /// The middle of a cell's part on the surface, whose rows can sit part of a row past its top or bottom.
        func middle(_ cell: CGRect) -> CGPoint {
            let shown = cell.intersection(surface.view.bounds)
            return shown.isNull ? CGPoint(x: cell.midX, y: cell.midY) : CGPoint(x: shown.midX, y: shown.midY)
        }
        /// Where a point sits against a cell: rows from the cell's row, then across.
        func place(_ point: CGPoint, against cell: CGRect) -> (CGFloat, CGFloat) {
            (((point.y - cell.minY) / cell.height).rounded(.down), point.x)
        }
        var isStart = drag.endpoint == GHOSTTY_TERMINAL_SURFACE_SELECTION_ENDPOINT_START
        // The other end stays put. It marks the boundary after its cell for the end and before it for the start.
        guard case .snapshot(let current) = surface.selectionSnapshot() else { return }
        var other = isStart ? current.end : current.start
        if let cell = other {
            let boundary = place(point(0), against: cell)
            if isStart ? boundary > (0, cell.maxX) : boundary < (0, cell.minX) {
                // Past it, this end takes the cell beside it on the finger's side, over a row's end, and the finger
                // moves the other end on from there. A cell the surface can't take leaves the ends as they are.
                let rowEnd = CGFloat(surface.controlSurface.viewportSize.columns) * cell.width
                var beside = cell.offsetBy(dx: isStart ? cell.width : -cell.width, dy: 0)
                if beside.midX > rowEnd { beside = cell.offsetBy(dx: -cell.minX, dy: cell.height) }
                if beside.midX < 0 { beside = cell.offsetBy(dx: rowEnd - cell.maxX, dy: -cell.height) }
                if case .snapshot(let moved) = surface.setSelectionEndpoint(drag.endpoint, at: middle(beside)),
                   let movedCell = isStart ? moved.start : moved.end,
                   movedCell.intersects(beside.insetBy(dx: 1, dy: 1)) {
                    drag.endpoint = isStart
                        ? GHOSTTY_TERMINAL_SURFACE_SELECTION_ENDPOINT_END
                        : GHOSTTY_TERMINAL_SURFACE_SELECTION_ENDPOINT_START
                    selectionDrag = drag
                    isStart.toggle()
                    other = movedCell
                }
            }
        }
        var target = point(isStart ? drag.inset : -drag.inset)
        // Never past the other end's cell: the selection keeps at least that character.
        if let cell = other,
           isStart ? place(target, against: cell) >= (0, cell.maxX) : place(target, against: cell) < (0, cell.minX) {
            target = middle(cell)
        }
        applySelectionOutcome(surface.setSelectionEndpoint(drag.endpoint, at: target), presentMenu: false)
        moveSelectionLoupe(to: finger, in: surface)
    }

    /// The part of this view the terminal area shows, which clips it: less than all of it while the keyboard or the
    /// composer covers the area's bottom.
    private var shownBounds: CGRect {
        guard let superview else { return bounds }
        return bounds.intersection(convert(superview.bounds, from: superview))
    }

    /// The part of a pane the terminal area shows, in this view's points; nil for a pane wholly under the keyboard.
    private func shownSelectionPaneFrame(_ container: GhosttyPaneScrollContainerView) -> CGRect? {
        let pane = container.convert(container.bounds, to: self).intersection(shownBounds)
        return pane.isEmpty ? nil : pane
    }

    /// Scroll 3 to 30 rows per second, negative toward older rows. Require travel toward the
    /// edge so moving a handle sideways on the first or last row doesn't scroll.
    private func selectionEdgeScrollRate(beside container: GhosttyPaneScrollContainerView) -> Double {
        guard let drag = selectionDrag, let pane = shownSelectionPaneFrame(container) else { return 0 }
        let y = convert(drag.finger, from: nil).y
        let travel = y - convert(drag.start, from: nil).y
        guard abs(travel) >= 12 else { return 0 }
        let band = min(28, pane.height / 4)
        let depth = travel < 0 ? pane.minY + band - y : y - (pane.maxY - band)
        guard depth > 0 else { return 0 }
        let rate = 3 + 27 * min(Double(depth / (2 * band)), 1)
        return travel < 0 ? -rate : rate
    }

    /// Starts the history scrolling while the finger is at the pane's top or bottom, and stops it once it leaves.
    private func followSelectionEdge(in surface: GhosttyManagedSurface) {
        guard let container = shownContainer(for: surface.id),
              selectionEdgeScrollRate(beside: container) != 0
        else { return stopSelectionEdgeScroll() }
        guard selectionEdgeScroll == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(selectionEdgeScrollTick(_:)))
        selectionEdgeScroll = SelectionEdgeScroll(link: link, container: container, shownState: surface.scrollState)
        link.add(to: .main, forMode: .common)
    }

    @objc
    private func selectionEdgeScrollTick(_ link: CADisplayLink) {
        guard var scroll = selectionEdgeScroll,
              let container = scroll.container,
              let (surface, _) = exactLocalSelectionSurface(),
              shownContainer(for: surface.id) === container
        else { return stopSelectionEdgeScroll() }
        let rate = selectionEdgeScrollRate(beside: container)
        guard rate != 0 else { return stopSelectionEdgeScroll() }
        scroll.carry += rate * (scroll.lastTime.map { min(link.timestamp - $0, 0.1) } ?? 0)
        scroll.lastTime = link.timestamp
        let rows = Int(scroll.carry)
        scroll.carry -= Double(rows)
        let before = surface.scrollState
        // Kept before the scroll and the selection move, which can end the selection and this scroll with it.
        selectionEdgeScroll = scroll
        if rows != 0 {
            if container.scrollHistoryForSelection(byRows: rows) {
                // "Latest Output" goes, as for a person's scroll toward older rows, and isn't offered toward the live
                // rows: it would show over the dragged end at the pane's bottom. The keyboard stays up, as it does
                // while the system's own handles scroll.
                offerLiveRows(false)
            } else {
                selectionEdgeScroll?.carry = 0
            }
        }
        // The dragged end takes the rows the scroll brought once they are on screen: at once for the pane's own
        // history, when the server's scroll comes back for history the server keeps.
        guard before != scroll.shownState || surface.scrollState != before, selectionEdgeScroll != nil else { return }
        selectionEdgeScroll?.shownState = surface.scrollState
        dragSelectionEndpoint(in: surface)
    }

    private func stopSelectionEdgeScroll() {
        guard let scroll = selectionEdgeScroll else { return }
        selectionEdgeScroll = nil
        scroll.link.invalidate()
        scroll.container?.endSelectionScroll()
    }

    /// The magnifier follows the dragged end's edge of its cell, or the finger while that end is off screen.
    private func moveSelectionLoupe(to point: CGPoint, in surface: GhosttyManagedSurface) {
        guard let drag = selectionDrag, let loupe = drag.loupe else { return }
        let isStart = drag.endpoint == GHOSTTY_TERMINAL_SURFACE_SELECTION_ENDPOINT_START
        guard let cell = isStart ? selectionSnapshot.start : selectionSnapshot.end else {
            loupe.move(to: point, withCaretRect: .null, trackingCaret: false)
            return
        }
        let edge = isStart ? cell.minX : cell.maxX
        let caret = CGRect(x: edge - 1, y: cell.minY, width: 2, height: cell.height)
        loupe.move(to: point, withCaretRect: surface.view.convert(caret, to: self), trackingCaret: true)
    }

    func layoutSelectionHandles() {
        guard selectionSnapshot.isActive,
              let (surface, _) = exactLocalSelectionSurface()
        else {
            startSelectionHandle.isHidden = true
            endSelectionHandle.isHidden = true
            return
        }
        // Handles sit on the pane's cells, so they move with the pane, never animated.
        UIView.performWithoutAnimation {
            position(startSelectionHandle, surface: surface)
            position(endSelectionHandle, surface: surface)
        }
    }

    private func position(
        _ handle: GhosttySelectionHandleView,
        surface: GhosttyManagedSurface
    ) {
        guard let cell = handle.cell(in: selectionSnapshot) else {
            handle.isHidden = true
            return
        }
        let rect = surface.view.convert(cell, to: self)
        // The bar stays on screen at the first and last columns, and the knob on the first and last rows shown. An end
        // in rows the keyboard covers keeps its knob there, under it.
        let edgeX = min(max(handle.isStart ? rect.minX : rect.maxX, bounds.minX + 1), bounds.maxX - 1)
        let shown = shownBounds
        handle.place(edgeX: edgeX, top: rect.minY, bottom: rect.maxY, within: rect.intersects(shown) ? shown : bounds)
        handle.isHidden = false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer === panRecognizer || otherGestureRecognizer === panRecognizer else {
            return false
        }
        return gestureRecognizer is UIPanGestureRecognizer &&
            otherGestureRecognizer is UIPanGestureRecognizer
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldReceive touch: UITouch
    ) -> Bool {
        _ = gestureRecognizer
        guard let touchedView = touch.view else { return true }
        return !touchedView.isDescendant(of: startSelectionHandle)
            && !touchedView.isDescendant(of: endSelectionHandle)
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === arrowRegripRecognizer {
            return trackpadDriver?.canRegrip(owner: self) == true
        }
        guard gestureRecognizer === panRecognizer else { return true }
        return projection.canNavigateWindows && GhosttySurfacePanGesture.surfaceContainerPanShouldBegin(
            topLevelCount: projection.windowCount,
            velocity: panRecognizer.velocity(in: self)
        )
    }

    /// The container showing `surfaceID`'s terminal: while the backend shows a popup, only the popup's, which
    /// covers the panes.
    private func shownContainer(for surfaceID: UUID) -> GhosttyPaneScrollContainerView? {
        if let popup = projection.popup {
            guard popup.id == surfaceID, popupView.surface?.id == surfaceID else { return nil }
            return popupView.terminal
        }
        guard projection.panes.contains(where: { $0.id == surfaceID && $0.visibleFrame != nil }) else { return nil }
        return containersBySurfaceID[surfaceID]
    }

    /// The surface a touch at `point` reaches: while the backend shows a popup, only the popup's, on its cells.
    private func visibleSurface(
        at point: CGPoint
    ) -> (UUID, GhosttyManagedSurface, GhosttyPaneScrollContainerView)? {
        if let popup = projection.popup {
            guard popupView.terminalContains(convert(point, to: popupView)),
                  let container = shownContainer(for: popup.id),
                  let surface = surfaceLookup.managedSurface(for: popup.id),
                  surface.rendererIsAvailable
            else { return nil }
            return (popup.id, surface, container)
        }
        for pane in projection.panes.reversed() where pane.visibleFrame != nil {
            guard let container = containersBySurfaceID[pane.id],
                  container.frame.contains(point),
                  let surface = surfaceLookup.managedSurface(for: pane.id),
                  surface.rendererIsAvailable
            else { continue }
            return (pane.id, surface, container)
        }
        return nil
    }

    func editMenuInteraction(
        _ interaction: UIEditMenuInteraction,
        menuFor configuration: UIEditMenuConfiguration,
        suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        _ = interaction
        _ = configuration
        let paste = Self.pasteCommand(in: suggestedActions)
        guard selectionSnapshot.isActive,
              exactLocalSelectionSurface() != nil,
              selectionMenuAnchorHandle != nil
        else {
            guard heldEmptySurfaceID != nil, let paste else { return nil }
            return UIMenu(children: [paste])
        }

        // Link and Preview actions use a known embedded destination immediately. Plain-text targets
        // require completed backend text; ordinary Copy always keeps the backend's selected-text semantics.
        let linkSelection = preparedSelection.flatMap { isCurrent($0.context) ? $0 : nil }
            ?? selectionMenuContext().flatMap { context -> (context: SelectionMenuContext, text: String)? in
                guard context.explicitTarget != nil else { return nil }
                return (context, context.visibleText)
            }
        var actions: [UIMenuElement] = []
        if onPreviewSelection != nil, let prepared = linkSelection,
           let candidate = prepared.context.preview.candidate(for: prepared.text) {
            let context = prepared.context
            // Preview what this action names: the selection must still read the same when tapped.
            actions.append(UIAction(title: "Preview", image: UIImage(systemName: "eye")) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isCurrent(context) else { return }
                    let currentText = context.explicitTarget != nil
                        ? context.visibleText : await self.menuSelectionText(for: context)
                    guard let text = currentText, self.isCurrent(context),
                          context.preview.candidate(for: text) == candidate
                    else { return }
                    self.onPreviewSelection?(context.surface.id, candidate)
                }
            })
        } else if let prepared = linkSelection,
                  let url = TerminalExternalLink.url(selection: prepared.text, explicitTarget: prepared.context.explicitTarget) {
            let context = prepared.context
            // Keep the destination advertised by this action, including its path, query and fragment.
            actions.append(UIAction(title: "Open Link", image: UIImage(systemName: "safari")) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isCurrent(context) else { return }
                    let currentText = context.explicitTarget != nil
                        ? context.visibleText : await self.menuSelectionText(for: context)
                    guard let text = currentText, self.isCurrent(context),
                          TerminalExternalLink.url(selection: text, explicitTarget: context.explicitTarget) == url
                    else { return }
                    _ = await UIApplication.shared.open(url)
                }
            })
        }
        if let prepared = linkSelection, let target = prepared.context.explicitTarget {
            let context = prepared.context
            actions.append(UIAction(title: "Copy Link", image: UIImage(systemName: "link")) { [weak self] _ in
                guard let self, self.isCurrent(context) else { return }
                UIPasteboard.general.string = target
            })
        }
        actions.append(
            UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
                guard let (surface, _) = self?.exactLocalSelectionSurface(),
                      let source = self?.selectionSource
                else { return }
                // The backend reads the text where it keeps the pane's history, which can take a reply
                // from its server.
                Task { @MainActor in
                    guard let text = await source.readText(surface.id, true), !text.isEmpty else { return }
                    UIPasteboard.general.string = text
                }
            }
        )
        if let paste { actions.append(paste) }
        return UIMenu(children: actions)
    }

    func editMenuInteraction(
        _ interaction: UIEditMenuInteraction,
        willDismissMenuFor configuration: UIEditMenuConfiguration,
        animator: any UIEditMenuInteractionAnimating
    ) {
        // Menu dismissal must not cancel the separate validation of an Open tap.
        selectionMenuPreparation?.cancel()
    }

    func editMenuInteraction(
        _ interaction: UIEditMenuInteraction,
        targetRectFor configuration: UIEditMenuConfiguration
    ) -> CGRect {
        _ = interaction
        if !selectionSnapshot.isActive, heldEmptySurfaceID != nil {
            return CGRect(origin: configuration.sourcePoint, size: CGSize(width: 1, height: 1))
        }
        return selectionMenuAnchorHandle?.frame ?? .zero
    }
}

/// A selection handle as iOS draws one, measured from the system's own in a text field on the same simulator: a 2 pt
/// bar the height of the edge cell, with a 16 pt knob over the end of the bar, above the start's and below the end's,
/// so the letters at the edge stay in sight. Its colour is the flat blue the system's handles were drawn in there, in
/// dark mode, darker than the app's accent. Its touch area is the half of the bar on the knob's side and around the
/// knob, so the two handles of a narrow selection don't take each other's touches.
private final class GhosttySelectionHandleView: UIView {
    private static let barWidth: CGFloat = 2
    private static let knobDiameter: CGFloat = 16
    /// How far the knob reaches over the end of its bar.
    private static let knobOverlap: CGFloat = 2
    private static let color = UIColor(red: 20 / 255, green: 111 / 255, blue: 225 / 255, alpha: 1).cgColor
    /// The touch area's width, and its reach past the knob.
    private static let touchWidth: CGFloat = 44
    private static let touchReach: CGFloat = 14

    let endpoint: ghostty_terminal_surface_selection_endpoint_e
    /// Where the last touch on the handle came down, in the superview's points.
    private(set) var touchDown: CGPoint?
    private let bar = CALayer()
    private let knob = CALayer()
    var isStart: Bool { endpoint == GHOSTTY_TERMINAL_SURFACE_SELECTION_ENDPOINT_START }

    func cell(in selection: GhosttyLocalSelectionSnapshot) -> CGRect? {
        isStart ? selection.start : selection.end
    }

    init(endpoint: ghostty_terminal_surface_selection_endpoint_e) {
        self.endpoint = endpoint
        super.init(frame: .zero)
        layer.addSublayer(bar)
        layer.addSublayer(knob)
        bar.cornerRadius = Self.barWidth / 2
        knob.cornerRadius = Self.knobDiameter / 2
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// The knob's centre, in the superview's points: where two handles' touch areas overlap, a touch goes to the
    /// nearer knob.
    var knobCenter: CGPoint {
        CGPoint(x: frame.midX, y: frame.minY + knob.frame.midY)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        touchDown = touches.first?.location(in: superview)
        super.touchesBegan(touches, with: event)
    }

    /// Places the handle on the edge at `edgeX` of a cell from `top` to `bottom`, in the superview's points. The knob
    /// stays inside `area`, the terminal's, which clips what lies outside it and takes no touch there: on its first
    /// or last row the knob overlaps the cell.
    func place(edgeX: CGFloat, top: CGFloat, bottom: CGFloat, within area: CGRect) {
        let knobY = isStart
            ? max(top - Self.knobDiameter + Self.knobOverlap, area.minY)
            : min(bottom - Self.knobOverlap, area.maxY - Self.knobDiameter)
        // From past the knob to the cell's middle, and over the knob where it overlaps the cell.
        let touchTop = isStart ? knobY - Self.touchReach : min((top + bottom) / 2, knobY)
        let touchBottom = isStart
            ? max((top + bottom) / 2, knobY + Self.knobDiameter)
            : knobY + Self.knobDiameter + Self.touchReach
        frame = CGRect(
            x: edgeX - Self.touchWidth / 2,
            y: touchTop,
            width: Self.touchWidth,
            height: touchBottom - touchTop
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bar.backgroundColor = Self.color
        knob.backgroundColor = Self.color
        bar.frame = CGRect(
            x: Self.touchWidth / 2 - Self.barWidth / 2,
            y: top - touchTop,
            width: Self.barWidth,
            height: bottom - top
        )
        knob.frame = CGRect(
            x: Self.touchWidth / 2 - Self.knobDiameter / 2,
            y: knobY - touchTop,
            width: Self.knobDiameter,
            height: Self.knobDiameter
        )
        CATransaction.commit()
    }
}

private extension CGPoint {
    func squaredDistance(to other: CGPoint) -> CGFloat {
        let dx = x - other.x
        let dy = y - other.y
        return dx * dx + dy * dy
    }
}

private extension GhosttySurfacePanGesture.WindowNavigationDirection {
    var runtimeSelectionDirection: GhosttyRuntimeSelectionDirection {
        switch self {
        case .previous: .previous
        case .next: .next
        }
    }
}

/// Lines on a grid's canvas (`GhosttyPaneLine.draw`), in a view of their own that its host places at the canvas
/// of `GhosttyCompositeViewportLayout`, which the grid alone sizes. The terminal area's size animates as the
/// keyboard comes up or goes down, and Core Animation scales a layer's drawing to its bounds through such an
/// animation, so lines drawn into the area's own layer would stretch over the panes, which are laid out without
/// animation. The canvas keeps its place through the animation, and this view's geometry never animates.
final class GhosttyPaneLinesUIView: UIView {
    /// The colours of the inks the backend leaves to the app: the theme's separator and the app's accent.
    struct Inks: Equatable {
        var separator: UIColor
        var focus: UIColor

        func color(of ink: GhosttyPaneLine.Ink) -> UIColor {
            switch ink {
            case .separator:
                separator
            case .focus:
                focus
            case .color(let red, let green, let blue):
                UIColor(red: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1)
            }
        }
    }

    private var lines: [GhosttyPaneLine] = []
    private var layout: GhosttyCompositeViewportLayout?
    private var inks = Inks(separator: .clear, focus: .clear)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = false
        contentMode = .redraw
        registerForTraitChanges([UITraitDisplayScale.self]) { (view: GhosttyPaneLinesUIView, _: UITraitCollection) in
            view.contentScaleFactor = view.paneDisplayScale
            view.setNeedsDisplay()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(lines: [GhosttyPaneLine], layout: GhosttyCompositeViewportLayout?, inks: Inks) {
        guard lines != self.lines || layout != self.layout || inks != self.inks else { return }
        self.lines = lines
        self.layout = layout
        self.inks = inks
        setNeedsDisplay()
    }

    override func action(for layer: CALayer, forKey event: String) -> (any CAAction)? {
        switch event {
        case "bounds", "position":
            NSNull()
        default:
            super.action(for: layer, forKey: event)
        }
    }

    override func draw(_ rect: CGRect) {
        guard let layout, let context = UIGraphicsGetCurrentContext() else { return }
        // The lines are laid out from the area's origin; the view sits at the canvas's.
        context.translateBy(x: -layout.origin.x, y: -layout.origin.y)
        GhosttyPaneLine.draw(lines, in: context, layout: layout, scale: paneDisplayScale) { ink in
            inks.color(of: ink).cgColor
        }
    }
}

private extension UIView {
    /// The scale the panes' cells and lines are laid out on, so the two meet on the same pixels: the display's the
    /// view is on.
    var paneDisplayScale: CGFloat {
        max(traitCollection.displayScale, 1)
    }
}

extension GhosttyPaneLine {
    /// Draws `lines` on `layout`'s grid, inside its canvas, each on whole pixels of `scale` and at least one
    /// pixel wide, so lines of one width are all equally crisp: in order, so a later line draws over an
    /// earlier one, and a run of lines in one ink as one fill.
    static func draw(
        _ lines: [GhosttyPaneLine],
        in context: CGContext,
        layout: GhosttyCompositeViewportLayout,
        scale: CGFloat,
        color: (Ink) -> CGColor
    ) {
        let canvas = CGRect(origin: layout.origin, size: layout.canvasSize)
        context.setAllowsAntialiasing(false)
        context.setShouldAntialias(false)
        var start = lines.startIndex
        while start < lines.endIndex {
            let ink = lines[start].ink
            let end = lines[start...].firstIndex { $0.ink != ink } ?? lines.endIndex
            let path = CGMutablePath()
            for line in lines[start..<end] {
                if let frame = line.pixelFrame(origin: layout.origin, cellSize: layout.cellSize, canvas: canvas, scale: scale) {
                    path.addRect(frame)
                }
            }
            context.setFillColor(color(ink))
            context.addPath(path)
            context.fillPath()
            start = end
        }
    }

    /// The line's frame on whole pixels, inside `canvas`, or nil when none of it is.
    func pixelFrame(origin: CGPoint, cellSize: CGSize, canvas: CGRect, scale: CGFloat) -> CGRect? {
        let clipped = frame(origin: origin, cellSize: cellSize).intersection(canvas)
        guard !clipped.isNull, !clipped.isEmpty else { return nil }
        let pixelAligned = CGRect(
            x: (clipped.minX * scale).rounded() / scale,
            y: (clipped.minY * scale).rounded() / scale,
            width: max((clipped.width * scale).rounded() / scale, 1 / scale),
            height: max((clipped.height * scale).rounded() / scale, 1 / scale)
        ).intersection(canvas)
        guard !pixelAligned.isNull, !pixelAligned.isEmpty else { return nil }
        return pixelAligned
    }
}
