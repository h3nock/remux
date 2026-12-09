import CoreGraphics
import QuartzCore
import SwiftUI
import UIKit

struct GhosttyPaneScrollPosition: Equatable {
    let row: UInt64
    let cellOffset: Double

    /// Whether this position is further back in history, toward the oldest rows.
    func isOlder(than other: GhosttyPaneScrollPosition) -> Bool {
        row < other.row || (row == other.row && cellOffset < other.cellOffset)
    }

    func approximatelyEquals(_ other: GhosttyPaneScrollPosition?) -> Bool {
        guard let other else { return false }
        return row == other.row && abs(cellOffset - other.cellOffset) < 0.000_001
    }
}

enum GhosttyPaneScrollGeometry {
    static func position(for state: GhosttySurfaceScrollState) -> GhosttyPaneScrollPosition {
        let row = min(state.offset, state.maxRow)
        let cellOffset = row == state.maxRow
            ? 0
            : min(max(state.cellOffset, 0), 0.999_999_999)
        return GhosttyPaneScrollPosition(row: row, cellOffset: cellOffset)
    }

    static func displayViewportSize(for bounds: CGRect) -> CGSize? {
        guard bounds.width.isFinite, bounds.height.isFinite else { return nil }
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        return CGSize(width: bounds.width, height: bounds.height)
    }

    static func documentHeight(
        viewportHeight: CGFloat,
        cellHeight: CGFloat,
        state: GhosttySurfaceScrollState
    ) -> CGFloat {
        guard viewportHeight.isFinite, viewportHeight > 0 else { return 1 }
        guard cellHeight.isFinite, cellHeight > 0 else { return viewportHeight }

        let gridHeight = CGFloat(state.total) * cellHeight
        let viewportGridHeight = CGFloat(state.len) * cellHeight
        let padding = max(0, viewportHeight - viewportGridHeight)
        return max(viewportHeight, gridHeight + padding)
    }

    static func contentOffsetY(
        for state: GhosttySurfaceScrollState,
        cellHeight: CGFloat,
        maxContentOffsetY: CGFloat
    ) -> CGFloat {
        guard cellHeight.isFinite, cellHeight > 0 else { return 0 }

        let row = min(state.offset, state.maxRow)
        if row == state.maxRow {
            return max(maxContentOffsetY, 0)
        }
        let cellOffset = row == state.maxRow
            ? 0
            : min(max(state.cellOffset, 0), 0.999_999_999)
        let rawOffset = (CGFloat(row) + CGFloat(cellOffset)) * cellHeight
        return min(max(rawOffset, 0), max(maxContentOffsetY, 0))
    }

    /// The terminal position for a scroll view offset. The scroll view rests on whole device pixels and a cell is a
    /// whole number of them, so the offset is worked out in pixels: the scroll view resting at its end is exactly the
    /// last row. Divided in points, an offset at rest one rounding step short of the end read as the row before it plus
    /// 0.999999999 of a row, which pinned the terminal there, short of the bottom, so it stopped following output.
    static func position(
        forContentOffsetY contentOffsetY: CGFloat,
        cellHeight: CGFloat,
        displayScale: CGFloat,
        state: GhosttySurfaceScrollState,
        maxContentOffsetY: CGFloat
    ) -> GhosttyPaneScrollPosition? {
        guard cellHeight.isFinite, cellHeight > 0, contentOffsetY.isFinite, maxContentOffsetY.isFinite else {
            return nil
        }

        let scale = max(displayScale.isFinite ? displayScale : 1, 1)
        let cellPixels = max((cellHeight * scale).rounded(), 1)
        let maxPixels = (max(maxContentOffsetY, 0) * scale).rounded()
        let offsetPixels = min(max((contentOffsetY * scale).rounded(), 0), maxPixels)
        let maxRow = state.maxRow
        let row = (offsetPixels / cellPixels).rounded(.down)
        guard offsetPixels < maxPixels, row < CGFloat(maxRow) else {
            return GhosttyPaneScrollPosition(row: maxRow, cellOffset: 0)
        }

        return GhosttyPaneScrollPosition(
            row: UInt64(row),
            cellOffset: Double((offsetPixels - row * cellPixels) / cellPixels)
        )
    }
}

@MainActor
final class GhosttyPaneScrollContainerView: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    /// Called after the pane's surface changes where it is scrolled to.
    var onSurfaceScrollStateChange: (() -> Void)?
    /// Called when the user scrolls the pane back, toward older content: the pane's history, or a program's own
    /// scrolling that takes the swipe as a mouse wheel or arrow keys.
    var onScrollBack: (() -> Void)?
    /// Called when the user scrolls the pane's own history toward its live rows.
    var onScrollTowardLiveRows: (() -> Void)?
    private let scrollView = UIScrollView()
    private let contentView = UIView()
    private let rendererRecoveryImageView = UIImageView()

    /// The viewport borrows the one retained pane surface it currently shows.
    /// `TmuxTerminalSession` owns that surface independently of UIKit attachment.
    private var surface: GhosttyManagedSurface?
    private var displayScale: CGFloat = max(UIScreen.main.scale, 1)
    private var displayLink: CADisplayLink?
    private var pendingContentOffset: CGPoint?
    private var isApplyingProgrammaticUpdate = false
    private var lastAppliedScrollRoute: GhosttySurfaceScrollRoute?
    /// A person's scroll of the pane's own history, from the finger's touch until the scroll stops.
    private var userViewportScroll: UserViewportScroll? {
        didSet { synchronizeRowsAboveHold() }
    }
    private enum UserViewportScroll {
        /// The finger moves the history; `retriedLoad`: its pull tried a failed load again (`loadEarlierOutputOnScroll`).
        case dragging(retriedLoad: Bool)
        /// The fling the finger left.
        case decelerating
    }
    /// The scroll view animates to the live rows (`scrollToLiveRows`).
    private var isReturningToLiveRows = false
    private var lastSentViewportScrollPosition: GhosttyPaneScrollPosition?
    private var submitRouteForwardedMouseScroll: ((UUID, GhosttySurfaceMouseScrollEvent) -> GhosttyMouseInputSubmissionOutcome)?
    private var submitRouteForwardedMousePosition: ((UUID, CGPoint, GhosttySurfaceKeyEvent.Mods) -> GhosttyMouseInputSubmissionOutcome)?

    /// UIKit-native scroll physics for the forwarded scroll routes:
    /// pan and deceleration of this hidden scroll view produce the
    /// offset deltas forwarded as precise scroll events, so flicks
    /// coast on Apple's deceleration curve exactly like a trackpad.
    /// On the mouse-report route the events become wheel reports; on
    /// the alt-screen-cursor route the engine converts them to cursor
    /// keys (the same wheel-with-inertia semantics desktop terminals
    /// give alternate-scroll apps). The route is revalidated on every
    /// delta, so leftover momentum never becomes input for whatever
    /// mode comes next.
    private let physicsScrollView = GhosttyScrollPhysicsView()
    private var physicsForwardingGesture = GhosttyRouteForwardingScrollGesture(
        preciseScale: max(UIScreen.main.scale, 1)
    )
    private var physicsDeltaBudget = GhosttyScrollDeltaBudget(unitsPerSecond: 0)
    private var physicsTailCutoff = GhosttyScrollTailCutoff()
    private var physicsVelocityGain = GhosttyScrollVelocityGain()
    private var physicsPeakMultiplier: Double = 1
    private var physicsReportedOffsetY: CGFloat?
    private var isPhysicsGestureActive = false
    private var isRecenteringPhysicsScroll = false

    /// Set when a touch catches a live deceleration. The tap from that touch is
    /// the catch, not a click, as in native scroll views; the composite
    /// viewport's tap handler consumes it before forwarding mouse actions.
    private var lastMomentumCatchAt: TimeInterval?
    private static let momentumCatchTapWindow: TimeInterval = 0.4

    /// Per-route caps on reports per second of one gesture. Each mouse-report tick makes the remote program
    /// repaint, so that cap stays low. An alt-screen-cursor tick is one cursor key moving one line, and a
    /// remote-history tick moves the server's history one line, which the server draws at its own frame rate
    /// however many ticks arrive, so fast flicks on those routes need a higher cap.
    private static let maxMouseReportTicksPerSecond: Double = 60
    private static let maxAltScreenTicksPerSecond: Double = 150
    private static let maxRemoteHistoryTicksPerSecond: Double = 180

    /// When this view last forwarded a scroll. A server's history position that
    /// changes soon after shows the scroll indicator; one that moves with new
    /// output while nobody scrolls doesn't.
    private var lastForwardedScrollAt: TimeInterval?
    private var lastRemoteLinesFromBottom: UInt64?
    private static let remoteScrollIndicatorWindow: TimeInterval = 1

    /// The strip above the oldest row, while a load of older output is on its way or one failed
    /// (`GhosttyEarlierOutputStrip`). It sits in the scroll view's top inset, so it scrolls with the text and comes into
    /// view past the oldest row; the surface's view stays at the top of the content meanwhile, its own rows not drawn
    /// there twice.
    private var earlierOutputStrip: UIHostingController<GhosttyEarlierOutputStrip>?
    /// The strip's height, which the scroll view's top inset makes room for.
    private var earlierOutputStripHeight: CGFloat = 0
    /// Rows that landed above the oldest row while the room above it showed, waiting for the renderer's picture of
    /// them (`holdPictureWhileRowsLand`).
    private var landing: Landing?

    /// A landing's rows: how many came above the history's oldest row `top` named, and where the picture on screen
    /// sits in the content now.
    private struct Landing {
        let top: UInt64
        let rows: UInt64
        var pictureY: CGFloat
        let observer: GhosttyFrameRowsObserver
    }
    /// While set, the strip's control gives way to what the screen shows over it, the strip keeping its room.
    var hidesEarlierOutput = false {
        didSet {
            guard hidesEarlierOutput != oldValue else { return }
            synchronizeEarlierOutput()
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        configure()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        MainActor.assumeIsolated {
            displayLink?.invalidate()
        }
    }

    @discardableResult
    func update(
        surface: GhosttyManagedSurface,
        displayScale: CGFloat,
        submitRouteForwardedMouseScroll: ((UUID, GhosttySurfaceMouseScrollEvent) -> GhosttyMouseInputSubmissionOutcome)?,
        submitRouteForwardedMousePosition: ((UUID, CGPoint, GhosttySurfaceKeyEvent.Mods) -> GhosttyMouseInputSubmissionOutcome)?
    ) -> Bool {
        let normalizedDisplayScale = max(displayScale, 1)
        let didChangeScale = self.displayScale != normalizedDisplayScale
        self.displayScale = normalizedDisplayScale
        self.submitRouteForwardedMouseScroll = submitRouteForwardedMouseScroll
        self.submitRouteForwardedMousePosition = submitRouteForwardedMousePosition
        // A gesture's travel is scaled by the display scale it began with.
        if didChangeScale, isPhysicsGestureActive {
            haltPhysicsScroll()
        }

        var needsLayout = didChangeScale
        if self.surface !== surface {
            GhosttyRuntimeTrace.diagnostics(
                "scroll.update attach old=\(ghosttyDiagnosticShortID(self.surface?.id)) new=\(ghosttyDiagnosticShortID(surface.id)) bounds=\(ghosttyDiagnosticRect(bounds)) surface={\(surface.diagnosticSummary())}"
            )
            haltPhysicsScroll()
            self.surface?.onScrollStateChange = nil
            self.surface?.onStopScrolling = nil
            self.surface?.onScrollToLiveRows = nil
            self.surface?.onRendererRecoveryChange = nil
            self.surface?.onRowsAddedAbove = nil
            self.surface?.onEarlierOutputChange = nil
            resetViewportScrollInteractionState()
            self.surface = surface

            if surface.view.superview !== contentView {
                surface.view.removeFromSuperview()
                contentView.addSubview(surface.view)
            }

            surface.onScrollStateChange = { [weak self, weak surface] in
                guard let self, self.surface === surface else { return }
                self.synchronizeFromSurface()
                self.onSurfaceScrollStateChange?()
            }
            surface.onStopScrolling = { [weak self, weak surface] in
                guard let self, self.surface === surface else { return }
                self.stopScrolling()
            }
            surface.onScrollToLiveRows = { [weak self, weak surface] animated in
                guard let self, self.surface === surface else { return }
                self.scrollToLiveRows(animated: animated)
            }
            surface.onRendererRecoveryChange = { [weak self, weak surface] in
                guard let self, self.surface === surface else { return }
                self.synchronizeRendererRecovery()
            }
            surface.onRowsAddedAbove = { [weak self, weak surface] count, top in
                guard let self, let surface, self.surface === surface else { return }
                self.rowsWereAddedAbove(count, belowTop: top, in: surface)
            }
            surface.onEarlierOutputChange = { [weak self, weak surface] in
                guard let self, self.surface === surface else { return }
                self.synchronizeEarlierOutput(animated: true)
            }
            synchronizeEarlierOutput()
            needsLayout = true
        }
        surface.view.isHidden = false
        surface.view.alpha = 1
        surface.view.layer.opacity = 1
        synchronizeRendererRecovery()

        needsLayout = synchronizeRoute() || needsLayout
        if needsLayout {
            setNeedsLayout()
        }
        return needsLayout
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // The pane's frames are cell geometry and never animate, even in a layout pass that
        // runs inside another animation.
        UIView.performWithoutAnimation {
            scrollView.frame = bounds
            physicsScrollView.frame = bounds
            rendererRecoveryImageView.frame = bounds
            physicsScrollView.synchronizeVirtualContent()
            recenterPhysicsScrollIfIdle()
            layoutEarlierOutputStrip()
            synchronizeFromSurface()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // The strip spans the part of the pane on screen, which the window decides.
        if earlierOutputStrip != nil { setNeedsLayout() }
    }

    func detachSurfaceIfNeeded(_ surface: GhosttyManagedSurface) {
        guard self.surface === surface else { return }
        haltPhysicsScroll()
        surface.onScrollStateChange = nil
        surface.onStopScrolling = nil
        surface.onScrollToLiveRows = nil
        surface.onRendererRecoveryChange = nil
        surface.onRowsAddedAbove = nil
        surface.onEarlierOutputChange = nil
        surface.holdsRowsAbove = false
        self.surface = nil
        synchronizeEarlierOutput()
        submitRouteForwardedMouseScroll = nil
        submitRouteForwardedMousePosition = nil
        lastAppliedScrollRoute = nil
        resetViewportScrollInteractionState()
        surface.view.isHidden = true
        surface.view.removeFromSuperview()
    }

    func detachCurrentSurfaceForRemoval() {
        guard let surface else { return }
        detachSurfaceIfNeeded(surface)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if scrollView === physicsScrollView {
            forwardPhysicsScrollDelta()
            return
        }

        defer { synchronizeRowsAboveHold() }
        pinSurfaceToVisibleBounds()
        loadEarlierOutputOnScroll()
        guard !isApplyingProgrammaticUpdate else { return }
        guard surface?.scrollRoute == .viewport else { return }

        pendingContentOffset = scrollView.contentOffset
        ensureDisplayLink()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        if scrollView === physicsScrollView {
            if physicsScrollView.isDecelerating {
                lastMomentumCatchAt = CACurrentMediaTime()
            }
            beginPhysicsGesture()
            return
        }

        guard surface?.scrollRoute == .viewport else { return }
        // A touch takes over a return to the live rows, as it stops any scroll in motion.
        isReturningToLiveRows = false
        userViewportScroll = .dragging(retriedLoad: false)
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        guard scrollView === self.scrollView, isReturningToLiveRows else { return }
        finishReturnToLiveRows()
    }

    private func finishReturnToLiveRows() {
        isReturningToLiveRows = false
        flushPendingViewportScrollOffset()
        // Output that came during the animation moved the live rows past where it ended.
        surface?.scrollViewportToBottom()
        synchronizeFromSurface()
    }

    /// Takes the pane to its live rows: with the scroll view's own animation, which a touch takes over as it does any
    /// scroll, or at once. The animation's end is where the live rows are then (`scrollViewDidEndScrollingAnimation`);
    /// a scroll view already at its bottom has no animation to end, so it goes at once. A scroll still in motion stops
    /// first, as input stops it (`stopScrolling`), or a fling coasting on would carry the pane back into history.
    private func scrollToLiveRows(animated: Bool) {
        guard let surface else { return }
        stopScrolling()
        surface.refreshInteractionState()
        let bottom = max(0, scrollView.contentSize.height - max(bounds.height, 1))
        guard animated, surface.scrollRoute == .viewport, surface.scrollState.isScrolledBack,
              !isActiveViewportScrollInteraction, abs(scrollView.contentOffset.y - bottom) >= 1
        else { return surface.scrollViewportToBottom() }
        isReturningToLiveRows = true
        scrollView.setContentOffset(CGPoint(x: 0, y: bottom), animated: true)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if scrollView === physicsScrollView {
            if !decelerate {
                endPhysicsGesture(phase: .ended)
            }
            return
        }

        guard surface?.scrollRoute == .viewport else { return }
        guard !decelerate else {
            if userViewportScroll != nil { userViewportScroll = .decelerating }
            return
        }
        finishUserViewportScroll()
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        if scrollView === physicsScrollView {
            // Deceleration ending while a touch is tracking means that
            // touch caught the fling (a natural end has no touch).
            if physicsScrollView.isTracking {
                lastMomentumCatchAt = CACurrentMediaTime()
            }
            endPhysicsGesture(phase: .ended)
            return
        }

        guard surface?.scrollRoute == .viewport else { return }
        finishUserViewportScroll()
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === physicsScrollView.panGestureRecognizer else { return true }
        guard surface?.scrollRoute != .viewport else { return false }

        let pan = physicsScrollView.panGestureRecognizer
        return GhosttySurfacePanGesture.routeForwardingScrollShouldBegin(
            forVelocity: pan.velocity(in: self),
            translation: pan.translation(in: self)
        )
    }


    private func configure() {
        clipsToBounds = true
        backgroundColor = .clear
        // The strip's control grows with the text size: measured again at a change while the terminal shows.
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: Self, _: UITraitCollection) in
            if view.earlierOutputStrip != nil { view.setNeedsLayout() }
        }

        scrollView.delegate = self
        scrollView.backgroundColor = .clear
        scrollView.clipsToBounds = true
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.isDirectionalLockEnabled = true
        scrollView.showsVerticalScrollIndicator = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.alwaysBounceVertical = false
        scrollView.alwaysBounceHorizontal = false
        scrollView.bounces = true
        scrollView.delaysContentTouches = false
        scrollView.canCancelContentTouches = true
        addSubview(scrollView)

        contentView.backgroundColor = .clear
        scrollView.addSubview(contentView)

        physicsScrollView.delegate = self
        physicsScrollView.backgroundColor = .clear
        physicsScrollView.contentInsetAdjustmentBehavior = .never
        physicsScrollView.isDirectionalLockEnabled = true
        physicsScrollView.showsVerticalScrollIndicator = false
        physicsScrollView.showsHorizontalScrollIndicator = false
        physicsScrollView.alwaysBounceVertical = false
        physicsScrollView.alwaysBounceHorizontal = false
        addSubview(physicsScrollView)
        // The physics view is hit-test transparent; its pan tracks
        // touches on the container while driving the scroll view's
        // native deceleration.
        addGestureRecognizer(physicsScrollView.panGestureRecognizer)

        rendererRecoveryImageView.backgroundColor = .clear
        rendererRecoveryImageView.contentMode = .scaleToFill
        rendererRecoveryImageView.isUserInteractionEnabled = false
        rendererRecoveryImageView.isHidden = true
        addSubview(rendererRecoveryImageView)
    }

    private func synchronizeRendererRecovery() {
        guard let surface else {
            rendererRecoveryImageView.image = nil
            rendererRecoveryImageView.isHidden = true
            isUserInteractionEnabled = true
            return
        }
        rendererRecoveryImageView.image = surface.rendererRecoverySnapshot.map {
            UIImage(cgImage: $0, scale: displayScale, orientation: .up)
        }
        rendererRecoveryImageView.backgroundColor = surface.rendererRecoverySnapshot == nil
            && !surface.rendererIsAvailable
            ? surface.view.backgroundColor
            : .clear
        rendererRecoveryImageView.isHidden = surface.rendererIsAvailable
        isUserInteractionEnabled = surface.rendererIsAvailable
    }

    @discardableResult
    private func synchronizeRoute() -> Bool {
        let route = surface?.scrollRoute ?? .viewport
        let didChangeRoute = route != lastAppliedScrollRoute
        lastAppliedScrollRoute = route
        let usesNativeViewportScroll = route == .viewport
        scrollView.isScrollEnabled = usesNativeViewportScroll
        scrollView.showsVerticalScrollIndicator = usesNativeViewportScroll || route == .remoteHistory
        physicsScrollView.panGestureRecognizer.isEnabled = !usesNativeViewportScroll
        // The strip shows only over history that scrolls on the phone.
        if didChangeRoute, earlierOutputStrip != nil { setNeedsLayout() }
        if usesNativeViewportScroll {
            haltPhysicsScroll()
        } else if didChangeRoute {
            // Route changed between forwarded modes (e.g. the app
            // toggled mouse reporting): momentum for the old mode must
            // not become input for the new one.
            haltPhysicsScroll()
            resetViewportScrollInteractionState()
        }
        return didChangeRoute
    }

    private func synchronizeFromSurface() {
        guard let surface else { return }
        synchronizeRoute()

        let viewportHeight = max(bounds.height, 1)
        let cellHeight = cellHeight(for: surface)
        let contentHeight = GhosttyPaneScrollGeometry.documentHeight(
            viewportHeight: viewportHeight,
            cellHeight: cellHeight,
            state: surface.scrollState
        )
        let contentSize = CGSize(width: max(bounds.width, 1), height: contentHeight)
        let maxOffsetY = max(0, contentHeight - viewportHeight)

        if isActiveViewportScrollInteraction {
            synchronizeContentSize(contentSize)
            pinSurfaceToVisibleBounds()
            return
        }

        withProgrammaticScrollSynchronization {
            synchronizeContentSize(contentSize)
            var offsetY = GhosttyPaneScrollGeometry.contentOffsetY(
                for: surface.scrollState,
                cellHeight: cellHeight,
                maxContentOffsetY: maxOffsetY
            )
            // At the oldest row, the screen stays where the person left it in the strip above it as output comes: the
            // surface's position can't say how much of the strip shows.
            let current = scrollView.contentOffset.y
            if offsetY == 0, current < 0, current >= -scrollView.contentInset.top, surface.scrollState.offset == 0,
               earlierOutputStrip != nil {
                offsetY = current
            }
            applyProgrammaticContentOffset(CGPoint(x: 0, y: offsetY))
            lastSentViewportScrollPosition = GhosttyPaneScrollGeometry.position(for: surface.scrollState)
            pinSurfaceToVisibleBounds()
        }
        showRemoteScrollIndicatorIfScrolled(surface.scrollState)
    }

    private func showRemoteScrollIndicatorIfScrolled(_ state: GhosttySurfaceScrollState) {
        guard surface?.scrollRoute == .remoteHistory else {
            lastRemoteLinesFromBottom = nil
            return
        }
        let linesFromBottom = state.maxRow - min(state.offset, state.maxRow)
        defer { lastRemoteLinesFromBottom = linesFromBottom }
        guard let lastRemoteLinesFromBottom, linesFromBottom != lastRemoteLinesFromBottom,
              let lastForwardedScrollAt,
              isPhysicsGestureActive
                || CACurrentMediaTime() - lastForwardedScrollAt < Self.remoteScrollIndicatorWindow
        else { return }
        scrollView.flashScrollIndicators()
    }

    private func pinSurfaceToVisibleBounds() {
        guard let surface else { return }
        guard let viewportSize = GhosttyPaneScrollGeometry.displayViewportSize(for: bounds) else { return }

        pinSurfaceToVisibleBounds(surface: surface, viewportSize: viewportSize)
    }

    private func pinSurfaceToVisibleBounds(
        surface: GhosttyManagedSurface,
        viewportSize: CGSize
    ) {
        var origin = CGPoint(x: scrollView.contentOffset.x, y: scrollView.contentOffset.y)
        // Above the oldest row the grid stays put and the strip scrolls into the room over it.
        if earlierOutputStrip != nil { origin.y = max(origin.y, 0) }
        // The picture of a landing's rows not yet drawn, the one on screen stays where its rows are.
        if let landing { origin.y = max(origin.y, landing.pictureY) }
        let frame = CGRect(origin: origin, size: viewportSize)
        guard surface.view.frame != frame else { return }
        surface.view.frame = frame
    }

    private func applyProgrammaticContentOffset(_ offset: CGPoint) {
        guard scrollView.contentOffset != offset else { return }
        scrollView.setContentOffset(offset, animated: false)
    }

    private func synchronizeContentSize(_ contentSize: CGSize) {
        guard scrollView.contentSize != contentSize else { return }
        scrollView.contentSize = contentSize
        contentView.frame = CGRect(origin: .zero, size: contentSize)
    }

    private func withProgrammaticScrollSynchronization(_ body: () -> Void) {
        pendingContentOffset = nil
        invalidateDisplayLink()
        isApplyingProgrammaticUpdate = true
        body()
        isApplyingProgrammaticUpdate = false
        pendingContentOffset = nil
        invalidateDisplayLink()
    }

    private func cellHeight(for surface: GhosttyManagedSurface) -> CGFloat {
        let size = surface.controlSurface.currentSize()
        let scale = max(displayScale, 1)
        if size.cell_height_px > 0 {
            return CGFloat(size.cell_height_px) / scale
        }
        if surface.scrollState.len > 0 {
            return max(bounds.height, 1) / CGFloat(surface.scrollState.len)
        }
        return 0
    }

    private func ensureDisplayLink() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(displayLinkTick))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func invalidateDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    private func resetViewportScrollInteractionState() {
        isReturningToLiveRows = false
        lastSentViewportScrollPosition = nil
        lastForwardedScrollAt = nil
        lastRemoteLinesFromBottom = nil
        pendingContentOffset = nil
        invalidateDisplayLink()
        endLanding(why: "reset")
        // Last: rows waiting on the scroll's hold land as it ends, with a landing of their own the reset doesn't end.
        userViewportScroll = nil
    }

    private var isActiveViewportScrollInteraction: Bool {
        guard surface?.scrollRoute == .viewport else { return false }
        return userViewportScroll != nil ||
            isReturningToLiveRows ||
            scrollView.isTracking ||
            scrollView.isDragging ||
            scrollView.isDecelerating
    }

    /// Ends a scroll in motion where it is, as a touch ends a fling. A forwarded scroll sends nothing more; the pane's
    /// own scroll stops on the position the surface shows, and a step not yet sent to the surface, never drawn, is
    /// dropped. While a scroll moves, the scroll view leads and a position the surface takes from elsewhere waits,
    /// so the surface's position is taken up once it stops.
    private func stopScrolling() {
        let isViewportMoving = isActiveViewportScrollInteraction
        let isPhysicsMoving = isPhysicsGestureActive || physicsScrollView.isTracking || physicsScrollView.isDecelerating
        guard isViewportMoving || isPhysicsMoving else { return }
        GhosttyRuntimeTrace.diagnostics(
            "scroll.stop surface=\(ghosttyDiagnosticShortID(surface?.id)) viewportMoving=\(isViewportMoving) viewportDecelerating=\(scrollView.isDecelerating) physicsMoving=\(isPhysicsMoving)"
        )
        haltPhysicsScroll()
        guard isViewportMoving else { return }
        withProgrammaticScrollSynchronization {
            scrollView.setContentOffset(scrollView.contentOffset, animated: false)
        }
        userViewportScroll = nil
        isReturningToLiveRows = false
        synchronizeFromSurface()
    }

    private func finishUserViewportScroll() {
        flushPendingViewportScrollOffset()
        userViewportScroll = nil
        synchronizeFromSurface()
    }

    // MARK: - Earlier output

    /// Shows the strip above the oldest row while a load of older output is on its way or one failed, over history
    /// that scrolls on the phone, and takes it away otherwise, the top inset with it. Taken away from the surface on
    /// screen while it shows, as when core held nothing older, it fades as the rows slide up into its place, rather than
    /// jump there.
    private func synchronizeEarlierOutput(animated: Bool = false) {
        guard let surface, let state = surface.earlierOutput, state != .offered else {
            guard let strip = earlierOutputStrip else { return }
            earlierOutputStrip = nil
            earlierOutputStripHeight = 0
            let collapse = {
                strip.view.alpha = 0
                self.scrollView.contentInset.top = 0
                self.synchronizeFromSurface()
            }
            guard animated, scrollView.contentOffset.y < 0, !isActiveViewportScrollInteraction else {
                strip.view.removeFromSuperview()
                collapse()
                return
            }
            UIView.animate(withDuration: 0.3, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState], animations: collapse) { _ in
                strip.view.removeFromSuperview()
            }
            return
        }
        let view = GhosttyEarlierOutputStrip(state: state, isShown: !hidesEarlierOutput) { [weak surface] in
            surface?.loadEarlierOutput()
        }
        if let strip = earlierOutputStrip {
            strip.rootView = view
        } else {
            let strip = UIHostingController(rootView: view)
            strip.view.backgroundColor = .clear
            strip.sizingOptions = []
            scrollView.addSubview(strip.view)
            earlierOutputStrip = strip
        }
        setNeedsLayout()
    }

    /// The strip sits just above the oldest row, and the top inset makes room for it while the history scrolls on the
    /// phone. It spans the part of the pane on screen: a grid another viewer gave can be wider than the screen, and the
    /// pane then runs past its edge.
    private func layoutEarlierOutputStrip() {
        guard let strip = earlierOutputStrip else { return }
        let shownPart = window.map { bounds.intersection(convert($0.bounds, from: $0)) } ?? bounds
        let across = shownPart.isEmpty ? bounds : shownPart
        let width = max(across.width, 1)
        earlierOutputStripHeight = ceil(strip.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        strip.view.frame = CGRect(x: across.minX, y: -earlierOutputStripHeight, width: width, height: earlierOutputStripHeight)
        let shown = surface?.scrollRoute == .viewport
        strip.view.isHidden = !shown
        let inset = shown ? earlierOutputStripHeight : 0
        if scrollView.contentInset.top != inset {
            // A strip wholly in view at rest stays so as its height changes with the text size, and shows again as its
            // room comes back at rest at the oldest row, as a full-screen program gives the screen back there: the rows
            // move instead.
            let staysInView = inset > 0 && !isActiveViewportScrollInteraction
                && scrollView.contentOffset.y <= 0.5 - scrollView.contentInset.top
            scrollView.contentInset.top = inset
            if staysInView {
                withProgrammaticScrollSynchronization { applyProgrammaticContentOffset(CGPoint(x: 0, y: -inset)) }
            }
        }
    }

    /// Whether `view` is part of the strip's control, whose taps are its own, not the terminal's.
    func ownsEarlierOutputControl(_ view: UIView) -> Bool {
        earlierOutputStrip.map { view.isDescendant(of: $0.view) } ?? false
    }

    /// A person's scroll that moves the screen nearer the top of the history than `GhosttyEarlierOutput.lead` starts a
    /// load of older output while the history offers one, so it is in before the reader gets there. After a load
    /// failed, only a pull that brings the whole strip into view tries again, as a tap on its circle does, once a pull:
    /// it waits for the finger to lift and touch again. Not the scroll view's own moves.
    private func loadEarlierOutputOnScroll() {
        guard let scroll = userViewportScroll, !isApplyingProgrammaticUpdate, let surface,
              surface.scrollRoute == .viewport
        else { return }
        switch surface.earlierOutput {
        case .offered:
            let cellHeight = cellHeight(for: surface)
            guard cellHeight > 0, scrollView.contentOffset.y < CGFloat(GhosttyEarlierOutput.lead) * cellHeight else { return }
        case .failed:
            guard case .dragging(retriedLoad: false) = scroll, earlierOutputStrip != nil, !hidesEarlierOutput,
                  earlierOutputStripHeight > 0, scrollView.contentOffset.y <= -earlierOutputStripHeight
            else { return }
            userViewportScroll = .dragging(retriedLoad: true)
        case .loading, nil:
            return
        }
        surface.loadEarlierOutput()
    }

    /// `count` rows were added above the surface's oldest row, whose rows keep their place in it
    /// (`GhosttyManagedSurface.rowsWereAddedAbove`): the content grows by them above, and the screen moves down by them
    /// so it shows the same rows at the same place. A drag or a fling goes on from there, as the plain offset setter
    /// keeps it, the surface following at the screen's next frame; a return to the live rows goes on to where they are
    /// now; at rest, the screen keeps the part of the strip that showed, now the added rows. Rows landing as a scroll
    /// ends, while UIKit still reports its touch, take the scroll's way, and the surface goes there at once: nothing of
    /// the scroll is left to take it there, and the next step that takes the screen's place from the surface would put
    /// the old oldest row at the top, the text jumping up by the part of the strip that showed.
    private func rowsWereAddedAbove(_ count: UInt64, belowTop top: UInt64, in surface: GhosttyManagedSurface) {
        let shift = CGFloat(count) * cellHeight(for: surface)
        let offset = scrollView.contentOffset.y
        if offset < 0 { holdPictureWhileRowsLand(count, belowTop: top, in: surface) }
        lastSentViewportScrollPosition = lastSentViewportScrollPosition.map {
            GhosttyPaneScrollPosition(row: $0.row + count, cellOffset: $0.cellOffset)
        }
        pendingContentOffset = pendingContentOffset.map { CGPoint(x: $0.x, y: $0.y + shift) }
        // While a scroll moves, this grows the content alone.
        surface.refreshInteractionState()
        if isReturningToLiveRows {
            withProgrammaticScrollSynchronization {
                scrollView.setContentOffset(CGPoint(x: 0, y: offset + shift), animated: false)
            }
            let bottom = max(0, scrollView.contentSize.height - max(bounds.height, 1))
            guard abs(scrollView.contentOffset.y - bottom) >= 1 else { return finishReturnToLiveRows() }
            // The animation stopped above ends only once the one to the live rows now does.
            isReturningToLiveRows = true
            scrollView.setContentOffset(CGPoint(x: 0, y: bottom), animated: true)
        } else if isActiveViewportScrollInteraction {
            scrollView.contentOffset.y = offset + shift
            if userViewportScroll == nil { flushPendingViewportScrollOffset() }
        } else if offset < 0, earlierOutputStrip != nil, let position = GhosttyPaneScrollGeometry.position(
            forContentOffsetY: offset + shift,
            cellHeight: cellHeight(for: surface),
            displayScale: displayScale,
            state: surface.scrollState,
            maxContentOffsetY: max(0, scrollView.contentSize.height - max(bounds.height, 1))
        ) {
            surface.scrollToPosition(row: position.row, cellOffset: position.cellOffset)
        }
    }

    /// Tells the surface whether a person's scroll holds the scroll view past its top edge, a finger stretching it or
    /// the spring taking it back (`GhosttyManagedSurface.holdsRowsAbove`): rows landing then would move the offset under
    /// UIKit's stretch or spring, which measure from that edge. The hold ends as the offset comes back inside the edge or
    /// the scroll ends; the spring's last step puts it on the edge, still held, so the rows land once it has stopped.
    private func synchronizeRowsAboveHold() {
        surface?.holdsRowsAbove = userViewportScroll != nil && scrollView.contentOffset.y <= -scrollView.contentInset.top
    }

    /// Rows landed above the oldest row with the room above it on screen, at rest or in a scroll inside its top edge
    /// (`synchronizeRowsAboveHold`): the screen goes on from the rows' new place in the content, where the surface's
    /// view comes to the screen's top, and its
    /// renderer draws the rows there a frame or more later. Until it does, the view stays where the rows of the picture
    /// it shows are, the room above them left bare. GhosttyKit publishes each picture's place in the history with it, in
    /// the step that shows it (`GhosttyIOSurfaceFrame.Place`): a picture drawn before the rows came counts its rows from
    /// the old oldest row, `top`; one drawn after from the new, the rows added among them. The first picture from
    /// after that shows other rows than the one on screen ends the hold, as does one of another screen.
    private func holdPictureWhileRowsLand(_ count: UInt64, belowTop top: UInt64, in surface: GhosttyManagedSurface) {
        endLanding(why: "anotherLanding")
        guard let layer = GhosttyIOSurfaceFrame.rendererLayer(in: surface.view.layer),
              let place = GhosttyIOSurfaceFrame.publishedRows(in: layer)?.place, place.top == top
        else { return }
        let observer = GhosttyFrameRowsObserver(layer: layer, following: .place) { [weak self] rows in
            self?.landingPictureChanged(rows?.place)
        }
        let cellHeight = cellHeight(for: surface)
        landing = Landing(
            top: top, rows: count, pictureY: (CGFloat(place.row + count) + place.rowOffset) * cellHeight,
            observer: observer
        )
        GhosttyRuntimeTrace.diagnostics(
            "scroll.landing hold surface=\(ghosttyDiagnosticShortID(surface.id)) rows=\(count) pictureRow=\(place.row + count)"
        )
    }

    private func landingPictureChanged(_ place: GhosttyIOSurfaceFrame.Place?) {
        guard var landing, let surface else { return }
        if let place, place.top == landing.top {
            landing.pictureY = (CGFloat(place.row + landing.rows) + place.rowOffset) * cellHeight(for: surface)
            self.landing = landing
        } else if let place, place.row == landing.rows, place.rowOffset == 0 {
            landing.pictureY = CGFloat(place.row) * cellHeight(for: surface)
            self.landing = landing
        } else {
            endLanding(why: place == nil ? "screen" : "drawn")
        }
        pinSurfaceToVisibleBounds()
    }

    private func endLanding(why: String) {
        guard landing != nil else { return }
        landing = nil
        GhosttyRuntimeTrace.diagnostics("scroll.landing end why=\(why)")
    }

    @objc
    private func displayLinkTick() {
        guard flushPendingViewportScrollOffset() else {
            invalidateDisplayLink()
            return
        }
    }

    @discardableResult
    private func flushPendingViewportScrollOffset() -> Bool {
        guard let offset = pendingContentOffset else { return false }
        pendingContentOffset = nil

        guard let surface, surface.scrollRoute == .viewport else { return false }
        let viewportHeight = max(bounds.height, 1)
        let maxOffsetY = max(0, scrollView.contentSize.height - viewportHeight)
        guard let position = GhosttyPaneScrollGeometry.position(
            forContentOffsetY: offset.y,
            cellHeight: cellHeight(for: surface),
            displayScale: displayScale,
            state: surface.scrollState,
            maxContentOffsetY: maxOffsetY
        ) else {
            return false
        }

        guard !position.approximatelyEquals(lastSentViewportScrollPosition) else { return false }
        lastSentViewportScrollPosition = position

        let isTowardHistory = position.isOlder(than: GhosttyPaneScrollGeometry.position(for: surface.scrollState))
        surface.scrollToPosition(
            row: position.row,
            cellOffset: position.cellOffset
        )
        if isTowardHistory {
            onScrollBack?()
        } else {
            onScrollTowardLiveRows?()
        }
        return true
    }

    // MARK: Route-forwarded scroll physics

    /// A new drag, including catching a live deceleration. Closing any
    /// previous stream first keeps the event phases well-formed.
    private func beginPhysicsGesture() {
        if isPhysicsGestureActive {
            endPhysicsGesture(phase: .cancelled)
        }

        guard let surface, surface.scrollRoute != .viewport,
              submitRouteForwardedMouseScroll != nil
        else {
            haltPhysicsScroll()
            return
        }

        // Remote wheel reports are encoded at the pointer position, and the
        // terminal surface rejects a remote scroll with no pointer. Touch input
        // never moves the pointer, so anchor it at the touch point.
        let location = physicsScrollView.panGestureRecognizer.location(in: surface.view)
        GhosttyRuntimeTrace.diagnostics(
            "scroll.physics begin surface=\(ghosttyDiagnosticShortID(surface.id)) location=\(location.x),\(location.y) offset=\(physicsScrollView.contentOffset.y)"
        )
        _ = submitRouteForwardedMousePosition?(surface.id, location, [])

        physicsForwardingGesture = GhosttyRouteForwardingScrollGesture(preciseScale: displayScale)
        // A row of travel sends one report, so the report cap is that many rows of travel a second.
        let cellHeightPoints = max(cellHeight(for: surface), 1)
        let ticksPerSecond = switch surface.scrollRoute {
        case .altScreenCursor: Self.maxAltScreenTicksPerSecond
        case .remoteHistory: Self.maxRemoteHistoryTicksPerSecond
        case .mouseReport, .viewport: Self.maxMouseReportTicksPerSecond
        }
        let budgetUnitsPerSecond = ticksPerSecond * cellHeightPoints
        GhosttyRuntimeTrace.diagnostics(
            "scroll.physics budget cellPts=\(cellHeightPoints) scale=\(displayScale) unitsPerSec=\(budgetUnitsPerSecond)"
        )
        physicsDeltaBudget.rearm(unitsPerSecond: budgetUnitsPerSecond)
        physicsTailCutoff.reset()
        physicsVelocityGain.reset()
        physicsPeakMultiplier = 1
        physicsReportedOffsetY = physicsScrollView.contentOffset.y
        isPhysicsGestureActive = true
    }

    /// Convert the offset delta since the last callback into the same
    /// precise scroll events the contact pan produces. The route is
    /// revalidated on every delta: the remote app can change terminal
    /// modes mid-deceleration, and leftover momentum must not turn
    /// into input for whatever mode comes next.
    private func forwardPhysicsScrollDelta() {
        guard !isRecenteringPhysicsScroll, isPhysicsGestureActive else { return }

        guard let surface, surface.scrollRoute != .viewport,
              let submitRouteForwardedMouseScroll
        else {
            haltPhysicsScroll()
            return
        }

        let offsetY = physicsScrollView.contentOffset.y
        let reported = physicsReportedOffsetY ?? offsetY
        physicsReportedOffsetY = offsetY

        // Finger moving down drags the virtual offset down; positive
        // translation means scroll up, matching the contact pan.
        let delta = Double(reported - offsetY)
        let now = CACurrentMediaTime()

        // While decelerating (finger up), stop once the coast falls
        // below the cell-quantization floor: the remaining tail would
        // emit isolated whole-cell ticks hundreds of milliseconds
        // apart — jitter, not motion. Never cuts off an active drag.
        if physicsScrollView.isDecelerating,
           physicsTailCutoff.shouldStop(
               delta: delta,
               at: now,
               cellHeightPoints: Double(max(cellHeight(for: surface), 1))
           ) {
            GhosttyRuntimeTrace.diagnostics(
                "scroll.physics tailCutoff surface=\(ghosttyDiagnosticShortID(surface.id))"
            )
            haltPhysicsScroll()
            return
        }
        if !physicsScrollView.isDecelerating {
            physicsTailCutoff.reset()
        }

        // Velocity acceleration before the budget, so the per-route
        // tick cap bounds the effective output.
        let multiplier = physicsVelocityGain.multiplier(delta: delta, at: now)
        physicsPeakMultiplier = max(physicsPeakMultiplier, multiplier)
        let accelerated = delta * multiplier
        let budgeted = physicsDeltaBudget.clamp(accelerated, at: now)
        guard budgeted != 0 else { return }

        let events = physicsForwardingGesture.events(
            forTranslation: CGPoint(x: 0, y: budgeted),
            phase: .changed
        )
        for event in events {
            _ = submitRouteForwardedMouseScroll(surface.id, event)
        }
        if !events.isEmpty { lastForwardedScrollAt = now }
        // A positive translation scrolls up, toward older content, whether the server scrolls the pane's history or
        // the program scrolls its own.
        if budgeted > 0, !events.isEmpty { onScrollBack?() }
    }

    private func endPhysicsGesture(phase: GhosttySurfacePanGesture.Phase) {
        guard isPhysicsGestureActive else { return }
        isPhysicsGestureActive = false
        physicsReportedOffsetY = nil

        if let surface, let submitRouteForwardedMouseScroll {
            let events = physicsForwardingGesture.events(
                forTranslation: .zero,
                phase: phase
            )
            for event in events {
                _ = submitRouteForwardedMouseScroll(surface.id, event)
            }
        } else {
            physicsForwardingGesture.reset()
        }

        GhosttyRuntimeTrace.diagnostics(
            "scroll.physics end surface=\(ghosttyDiagnosticShortID(surface?.id)) phase=\(phase) peakGain=\(String(format: "%.2f", physicsPeakMultiplier))"
        )
        // A drag that ends without momentum ends inside scrollViewDidEndDragging, where UIKit
        // still reports tracking; it clears by the next main-queue turn.
        DispatchQueue.main.async { [weak self] in
            self?.recenterPhysicsScrollIfIdle()
        }
    }

    /// Stop any tracking or deceleration immediately (route flips,
    /// surface detach, teardown) and close the local event stream.
    private func haltPhysicsScroll() {
        let wasMoving = physicsScrollView.isTracking ||
            physicsScrollView.isDragging ||
            physicsScrollView.isDecelerating
        if wasMoving {
            isRecenteringPhysicsScroll = true
            physicsScrollView.setContentOffset(physicsScrollView.contentOffset, animated: false)
            isRecenteringPhysicsScroll = false
        }
        if isPhysicsGestureActive {
            endPhysicsGesture(phase: .cancelled)
        } else if wasMoving {
            recenterPhysicsScrollIfIdle()
        }
    }

    /// True exactly once for the tap produced by a fling-catch touch;
    /// consuming keeps an immediate deliberate follow-up tap clickable.
    func consumeMomentumCatchTap(at now: TimeInterval = CACurrentMediaTime()) -> Bool {
        guard let caughtAt = lastMomentumCatchAt else { return false }
        lastMomentumCatchAt = nil
        return now - caughtAt < Self.momentumCatchTapWindow
    }

    private func recenterPhysicsScrollIfIdle() {
        guard !physicsScrollView.isTracking,
              !physicsScrollView.isDragging,
              !physicsScrollView.isDecelerating
        else { return }

        let centered = CGPoint(x: 0, y: physicsScrollView.centeredContentOffsetY)
        guard physicsScrollView.contentOffset != centered else { return }
        isRecenteringPhysicsScroll = true
        physicsScrollView.setContentOffset(centered, animated: false)
        isRecenteringPhysicsScroll = false
        physicsReportedOffsetY = nil
    }

}
