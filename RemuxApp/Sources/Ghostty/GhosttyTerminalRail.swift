import SwiftUI
import UIKit

/// Where the terminal's controls go: in the toolbar under it, or in a rail on the side iOS keeps for vertical bars, as
/// on an iPhone Duo's outer display and its inner one in landscape.
struct GhosttyTerminalControlsPlacement: Equatable {
    var railEdge: HorizontalEdge?
    /// There is a choice of using the bottom inset, on an iPhone Duo; without one it stays empty.
    var offersBottomEdge = false
    /// The terminal reaches the very bottom of the screen beside a rail. Over a toolbar the toolbar does: the inner
    /// display is wide enough that it stays clear of the corners.
    var usesBottomEdge = false
    /// The phone has more than one display. Folding, unfolding or turning it changes the screen, its insets and the
    /// controls a step at a time, so a terminal waits for its size to settle (`GhosttyTerminalSizeSettler`).
    var settlesSize = false

    var usesRail: Bool { railEdge != nil }

    /// The narrowest side inset the rail's buttons can be touched in.
    private static let minimumRailInset: CGFloat = 44

    static func railEdge(barEdge: HorizontalEdge?, insets: EdgeInsets) -> HorizontalEdge? {
        guard let barEdge else { return nil }
        let width = barEdge == .leading ? insets.leading : insets.trailing
        return width >= minimumRailInset ? barEdge : nil
    }
}

/// Whether an iPhone Duo's terminal uses the bottom inset: one choice for both displays, whichever way they are held.
enum GhosttyTerminalBottomEdge {
    static let defaultsKey = "terminal.usesBottomEdge"

    /// The layouts only an iPhone Duo has: a rail, or the inner display's toolbar in portrait.
    static func isOffered(usesRail: Bool, isRegularWidth: Bool, isPortrait: Bool) -> Bool {
        usesRail || (isRegularWidth && isPortrait)
    }
}

/// The screen with the empty bar at its bottom: solid while the bar is kept, hatched while the terminal has its place.
/// Drawn at the size and weight of the toolbar's symbols.
private struct GhosttyTerminalBottomEdgeIcon: View {
    let isBarHidden: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: 3.5, style: .continuous)
            .strokeBorder(lineWidth: 1.8)
            .frame(width: 22, height: 17)
            .overlay(alignment: .bottom) {
                let bar = RoundedRectangle(cornerRadius: 0.8)
                Group {
                    if isBarHidden {
                        Hatching(spacing: 4).stroke(lineWidth: 1.5).clipShape(bar)
                    } else {
                        bar
                    }
                }
                .frame(width: 16, height: 6)
                .padding(.bottom, 3)
            }
    }

    private struct Hatching: Shape {
        let spacing: CGFloat

        func path(in rect: CGRect) -> Path {
            var path = Path()
            for x in stride(from: rect.minX - rect.height, to: rect.maxX, by: spacing) {
                path.move(to: CGPoint(x: x, y: rect.maxY))
                path.addLine(to: CGPoint(x: x + rect.height, y: rect.minY))
            }
            return path
        }
    }
}

/// Chooses whether the bottom inset holds the terminal or stays empty. Only an iPhone Duo's
/// layouts show it.
struct GhosttyTerminalBottomEdgeButton: View {
    @Environment(\.terminalControlsPlacement) private var placement
    @AppStorage(GhosttyTerminalBottomEdge.defaultsKey) private var usesBottomEdge = true
    let width: CGFloat
    let height: CGFloat
    var isEnabled = true
    var clicksOnTap = false

    var body: some View {
        if placement.offersBottomEdge {
            GhosttyKeyboardChromeDockButton(
                systemName: "rectangle",
                drawnIcon: AnyView(GhosttyTerminalBottomEdgeIcon(isBarHidden: usesBottomEdge)),
                badge: nil,
                width: width,
                height: height,
                accessibilityLabel: "Use bottom edge",
                accessibilityValue: usesBottomEdge ? "On" : "Off",
                accessibilityHint: usesBottomEdge
                    ? "Leaves the bottom of the screen empty."
                    : "Gives the terminal the bottom of the screen.",
                accessibilityIdentifier: "terminal.bottom-edge",
                isEnabled: isEnabled,
                clicksOnTap: clicksOnTap,
                action: { usesBottomEdge.toggle() }
            )
        }
    }
}

extension EnvironmentValues {
    @Entry var terminalControlsPlacement = GhosttyTerminalControlsPlacement()
}

extension View {
    /// Gives this view's terminals, and what measures their area, the placement for the display they are on.
    func readsTerminalControlsPlacement() -> some View {
        modifier(GhosttyTerminalControlsPlacementReader())
    }

    /// The area a terminal and its controls share, as if no keyboard were up.
    func fillsTerminalContainer(_ placement: GhosttyTerminalControlsPlacement) -> some View {
        // Both at once: with the keyboard up its inset takes in the container's, which alone then has nothing to give.
        ignoresSafeArea(placement.usesBottomEdge ? .all : .keyboard, edges: .bottom)
    }

    /// Fills the bottom inset, still above the keyboard.
    func usesBottomInset(_ isUsed: Bool) -> some View {
        ignoresSafeArea(.container, edges: isUsed ? .bottom : [])
    }
}

/// Works the placement out in the layout pass that shows it. Read into state a view at a time, it reached the final
/// layout of an unfolding phone in more steps than SwiftUI reports in one frame, and the terminal kept an earlier one.
private struct GhosttyTerminalControlsPlacementReader: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 27.1, *) {
            GhosttyVerticalBarEdgeReader(content: content)
        } else {
            GhosttyTerminalControlsPlacementContainer(barEdge: nil, content: content)
        }
    }
}

@available(iOS 27.1, *)
private struct GhosttyVerticalBarEdgeReader<Content: View>: View {
    @Environment(\.toolbarVerticalEdge) private var edge
    let content: Content

    var body: some View {
        GhosttyTerminalControlsPlacementContainer(barEdge: edge, content: content)
    }
}

private struct GhosttyTerminalControlsPlacementContainer<Content: View>: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    /// Kept once a layout only an iPhone Duo has was seen: the steps between two of them can look like another iPhone's.
    @State private var hasSeveralDisplays = false
    @AppStorage(GhosttyTerminalBottomEdge.defaultsKey) private var usesBottomEdge = true
    /// The side iOS keeps for vertical bars.
    let barEdge: HorizontalEdge?
    let content: Content

    var body: some View {
        GeometryReader { proxy in
            let placement = placement(size: proxy.size, insets: proxy.safeAreaInsets)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .environment(\.terminalControlsPlacement, placement)
                .onChange(of: placement.settlesSize, initial: true) { _, settles in
                    if settles { hasSeveralDisplays = true }
                }
        }
    }

    private func placement(size: CGSize, insets: EdgeInsets) -> GhosttyTerminalControlsPlacement {
        let railEdge = GhosttyTerminalControlsPlacement.railEdge(barEdge: barEdge, insets: insets)
        // The insets count the keyboard, which can leave a portrait screen wider than it is tall.
        let isPortrait = size.height + insets.top + insets.bottom >= size.width + insets.leading + insets.trailing
        let offersBottomEdge = UIDevice.current.userInterfaceIdiom == .phone
            && GhosttyTerminalBottomEdge.isOffered(
                usesRail: railEdge != nil,
                isRegularWidth: horizontalSizeClass == .regular,
                isPortrait: isPortrait
            )
        return GhosttyTerminalControlsPlacement(
            railEdge: railEdge,
            offersBottomEdge: offersBottomEdge,
            usesBottomEdge: offersBottomEdge && usesBottomEdge,
            settlesSize: hasSeveralDisplays || offersBottomEdge
        )
    }
}

/// Holds a terminal's size back while the display it is on changes, and gives only the last one. A program redraws for
/// every size it is sent: one that was briefly too short leaves blank rows under what it drew.
@MainActor
final class GhosttyTerminalSizeSettler {
    /// The steps of a display change come up to 140 ms apart.
    static let quietPeriod: Duration = .milliseconds(350)

    private enum Change: CaseIterable {
        case size
        case keyboard
    }

    private var pending: [Change: () -> Void] = [:]
    private var task: Task<Void, Never>?

    var isSettling: Bool { task != nil }

    func settleSize(_ apply: @escaping () -> Void) {
        pending[.size] = apply
        waitForQuiet()
    }

    /// The area over the keyboard, applied after the size it is part of.
    func settleKeyboardArea(_ apply: @escaping () -> Void) {
        pending[.keyboard] = apply
        waitForQuiet()
    }

    /// Called as the screen is drawn, with what it shows now, so what is applied is never an earlier step: SwiftUI
    /// reports only the first few changes of a value in a frame.
    func updatePending(size: @escaping () -> Void, keyboardArea: @escaping () -> Void) {
        if pending[.size] != nil { pending[.size] = size }
        if pending[.keyboard] != nil { pending[.keyboard] = keyboardArea }
    }

    private func waitForQuiet() {
        task?.cancel()
        task = Task { [weak self] in
            try? await Task.sleep(for: Self.quietPeriod)
            guard !Task.isCancelled, let self else { return }
            let changes = pending
            pending = [:]
            task = nil
            for change in Change.allCases { changes[change]?() }
        }
    }
}

/// The toolbar's controls in a column at the side of the terminal, in the inset iOS keeps there. It scrolls when they
/// don't fit, as above the keyboard.
@available(iOS 27.1, *)
struct GhosttyTerminalRail: View {
    private static let width: CGFloat = 76
    private static let buttonSize = CGSize(width: 34, height: 40)

    let edge: HorizontalEdge
    /// The width of the side inset the rail is centred in.
    let inset: CGFloat
    let status: GhosttyKeyboardChromeStatus
    let navigation: GhosttyKeyboardChromeNavigation
    let keyboardMode: GhosttyKeyboardChromeMode
    let keyboardOwner: GhosttyKeyboardOwner
    let isInputEnabled: Bool
    let areKeysEnabled: Bool
    let isInteractionLocked: Bool
    let toolbarKeys: TerminalToolbarKeys
    let armedModifiers: ShortcutModifiers
    let waitingAgentStatus: () -> TerminalAgentStatus?
    let onShowSessions: () -> Void
    let onShowWindows: () -> Void
    let onShowPanes: () -> Void
    let onShowLibrary: () -> Void
    let onOpenComposer: () -> Void
    let onToggleKeyboard: () -> Void
    let onShowShortcuts: () -> Void
    let onToggleModifier: (ShortcutModifiers) -> Void
    let sendKey: (GhosttySurfaceKeyEvent) -> Bool
    let sendText: (String, ShortcutModifiers) -> Bool

    @State private var window = GhosttyRailWindow()

    var body: some View {
        GeometryReader { proxy in
            let centerX = edge == .leading ? inset / 2 : proxy.size.width - inset / 2
            let viewport = viewport(in: proxy, centerX: centerX)
            ScrollView(.vertical) {
                VStack(spacing: 8) {
                    navigationGroup
                    keyGroup
                    inputGroup
                }
                .padding(.vertical, 4)
                // The controls start at the top while they fit, and at the bottom, by the keyboard's button, when they
                // don't.
                .frame(minHeight: viewport.height, alignment: .top)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.hidden)
            .defaultScrollAnchor(.bottom)
            .accessibilityIdentifier("terminal.rail")
            .frame(width: Self.width, height: viewport.height)
            .clipped()
            .position(x: centerX, y: viewport.midY)
        }
        // The side inset is part of the rail's own bounds: controls drawn outside them can't be touched.
        .ignoresSafeArea(.container, edges: .horizontal)
        .background {
            GhosttyRailWindowReader(window: window)
                .allowsHitTesting(false)
        }
        .onAppear { Haptic.prewarmChromeFeedback() }
    }

    private var navigationGroup: some View {
        group {
            button("Sessions", icon: "rectangle.stack", identifier: "terminal.sessions", action: onShowSessions)
            button(
                status.windowAccessibilityLabel, icon: "rectangle.on.rectangle", identifier: "terminal.windows",
                badge: status.windowBadge, hint: navigation.tabsHint, isEnabled: navigation.isTabsEnabled,
                action: onShowWindows
            )
            button(
                status.paneAccessibilityLabel, icon: "square.split.2x1", identifier: "terminal.panes",
                badge: status.paneBadge, hint: navigation.panesHint, isEnabled: navigation.isPanesEnabled,
                action: onShowPanes
            )
            GhosttyTerminalBottomEdgeButton(
                width: Self.buttonSize.width,
                height: Self.buttonSize.height,
                isEnabled: !isInteractionLocked,
                clicksOnTap: true
            )
        }
    }

    /// Every page's keys: the rail scrolls, so it has no pages to swipe. The first key of each page opens Shortcuts
    /// when held, as on the toolbar.
    private var keyGroup: some View {
        group {
            let firstKeys = Set(toolbarKeys.pages.indices.map { $0 * toolbarKeys.pages[0].values.count })
            ForEach(Array(toolbarKeys.values.enumerated()), id: \.offset) { index, key in
                let isArmed = key.modifier.map(armedModifiers.contains) ?? false
                GhosttyKeyboardKeyButton(
                    label: key.toolbarLabel,
                    accessibilityLabel: key.spokenName,
                    accessibilityHint: key.toolbarAccessibilityHint,
                    accessibilityIdentifier: "terminal.toolbar-key.\(index)",
                    accessibilityValue: isArmed ? "Armed" : nil,
                    width: Self.buttonSize.width,
                    height: Self.buttonSize.height,
                    isArmed: isArmed,
                    isEnabled: areKeysEnabled,
                    onLongPress: firstKeys.contains(index) ? onShowShortcuts : nil,
                    clicksOnTap: true
                ) {
                    key.activate(onToggleModifier: onToggleModifier, sendKey: sendKey, sendText: sendText)
                }
            }
        }
    }

    private var inputGroup: some View {
        group {
            let waiting = waitingAgentStatus()
            button(
                "Home", icon: "house", identifier: "terminal.home", dot: waiting,
                value: waiting.map { "An agent is \($0.word)" }, hint: "Open the Remux library.", action: onShowLibrary
            )
            button(
                "Open composer", icon: "square.and.pencil", identifier: "terminal.composer.toggle",
                hint: "Prepare an editable message before sending it to the terminal.", action: onOpenComposer
            )
            button(
                keyboardLabel,
                icon: keyboardMode == .hidden || keyboardOwner == .composer ? "keyboard" : "keyboard.chevron.compact.down",
                identifier: "terminal.keyboard", isEnabled: isInputEnabled, action: onToggleKeyboard
            )
        }
    }

    /// The rail stays beside an open composer, where the button hands its keyboard to the terminal.
    private var keyboardLabel: String {
        if keyboardMode == .hidden { return "Show keyboard controls" }
        return keyboardOwner == .composer ? "Switch keyboard to terminal" : "Hide keyboard controls"
    }

    private func group<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), spacing: 0), count: 2),
            spacing: 2,
            content: content
        )
        .padding(4)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22))
    }

    private func button(
        _ label: String,
        icon: String,
        identifier: String,
        badge: String? = nil,
        dot: TerminalAgentStatus? = nil,
        value: String? = nil,
        hint: String? = nil,
        isEnabled: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        GhosttyKeyboardChromeDockButton(
            systemName: icon,
            badge: badge,
            dot: dot,
            width: Self.buttonSize.width,
            height: Self.buttonSize.height,
            accessibilityLabel: label,
            accessibilityValue: value,
            accessibilityHint: hint,
            accessibilityIdentifier: identifier,
            isEnabled: isEnabled && !isInteractionLocked,
            clicksOnTap: true,
            action: action
        )
    }

    /// The tallest free stretch of the side inset, between the system's own controls there and the keyboard.
    private func viewport(in proxy: GeometryProxy, centerX: CGFloat) -> CGRect {
        let origin = proxy.frame(in: .global).origin
        var obstacles = proxy.reservedRegions(kind: .occlusion, layoutDirectionBehavior: .fixed).map { region in
            CGRect(
                x: region.frame.minX - region.margins.leading,
                y: region.frame.minY - region.margins.top,
                width: region.frame.width + region.margins.leading + region.margins.trailing,
                height: region.frame.height + region.margins.top + region.margins.bottom
            )
        }
        var top: CGFloat = 0
        var bottom = proxy.size.height
        if let geometry = window.geometry {
            obstacles.append(geometry.keyboard.offsetBy(dx: -origin.x, dy: -origin.y))
            // A status bar reported as the whole side strip is described by the reserved regions instead.
            if let statusBar = geometry.statusBar, statusBar.height < geometry.bounds.height / 2 {
                obstacles.append(statusBar.offsetBy(dx: -origin.x, dy: -origin.y))
            }
            // The proxy is already shortened for the keyboard while its bottom inset still counts it, so the safe area
            // is the window's.
            top = max(0, geometry.bounds.minY + geometry.safeArea.top - origin.y)
            bottom = min(bottom, geometry.bounds.maxY - geometry.safeArea.bottom - origin.y)
        }
        return GhosttyRailViewport.availableFrame(
            in: CGRect(x: centerX - Self.width / 2, y: top, width: Self.width, height: max(0, bottom - top)),
            avoiding: obstacles,
            spacing: 12
        )
    }
}

enum GhosttyRailViewport {
    /// The tallest stretch of `bounds` that keeps `spacing` from its ends and from every obstacle crossing it.
    static func availableFrame(in bounds: CGRect, avoiding obstacles: [CGRect], spacing: CGFloat) -> CGRect {
        var gaps = [bounds.minY...bounds.maxY]
        for obstacle in obstacles where obstacle.maxX > bounds.minX && obstacle.minX < bounds.maxX {
            let lower = obstacle.minY - spacing
            let upper = obstacle.maxY + spacing
            gaps = gaps.flatMap { gap -> [ClosedRange<CGFloat>] in
                guard upper > gap.lowerBound, lower < gap.upperBound else { return [gap] }
                var remaining: [ClosedRange<CGFloat>] = []
                if lower > gap.lowerBound { remaining.append(gap.lowerBound...min(lower, gap.upperBound)) }
                if upper < gap.upperBound { remaining.append(max(upper, gap.lowerBound)...gap.upperBound) }
                return remaining
            }
        }
        guard let gap = gaps.max(by: { $0.upperBound - $0.lowerBound < $1.upperBound - $1.lowerBound }) else {
            return CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: 0)
        }
        let top = max(gap.lowerBound, bounds.minY + spacing)
        let bottom = min(gap.upperBound, bounds.maxY - spacing)
        return CGRect(x: bounds.minX, y: top, width: bounds.width, height: max(0, bottom - top))
    }
}

/// What the rail needs of the window it is in, which SwiftUI doesn't report.
@MainActor @Observable
private final class GhosttyRailWindow {
    struct Geometry: Equatable {
        let bounds: CGRect
        let safeArea: UIEdgeInsets
        let keyboard: CGRect
        let statusBar: CGRect?
    }

    var geometry: Geometry?
}

private struct GhosttyRailWindowReader: UIViewRepresentable {
    let window: GhosttyRailWindow

    func makeUIView(context: Context) -> Probe { Probe(model: window) }
    func updateUIView(_ view: Probe, context: Context) {}

    final class Probe: UIView {
        private let model: GhosttyRailWindow

        init(model: GhosttyRailWindow) {
            self.model = model
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            setNeedsLayout()
        }

        // The rail's area shrinks with the keyboard, which lays this view out again.
        override func layoutSubviews() {
            super.layoutSubviews()
            guard let window else { return }
            let scene = window.windowScene
            let geometry = GhosttyRailWindow.Geometry(
                bounds: window.bounds,
                safeArea: window.safeAreaInsets,
                keyboard: window.keyboardLayoutGuide.layoutFrame,
                statusBar: scene?.statusBarManager.flatMap { manager in
                    scene.map { window.convert(manager.statusBarFrame, from: $0.coordinateSpace) }
                }
            )
            guard geometry != model.geometry else { return }
            // Changing SwiftUI's state inside a layout pass would start another one.
            Task { @MainActor [model] in model.geometry = geometry }
        }
    }
}
