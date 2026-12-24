import SwiftUI

enum GhosttyKeyboardChromeMode: Equatable {
    case hidden
    case system

    var enablesSystemKeyboard: Bool {
        self == .system
    }

    func toggledKeyboard() -> Self {
        switch self {
        case .hidden:
            .system
        case .system:
            .hidden
        }
    }

    func applyingSystemKeyboardVisibility(_ isVisible: Bool) -> Self {
        if isVisible, self == .hidden {
            return .system
        }

        if !isVisible, self == .system {
            return .hidden
        }

        return self
    }
}

enum GhosttyKeyboardChromeSizing {
    static let dockButtonHeight: CGFloat = 38
    static let dockButtonWidth: CGFloat = 38
    static let compactDockButtonWidth: CGFloat = 35
    /// Toolbar key labels, sized so every label fits a compact key without shrinking. They are bold: at 12 pt that
    /// draws the same stroke as the bar's symbols, so a page of names weighs as much as a page of symbols.
    static let keyLabelFontSize: CGFloat = 12
    /// Every SF Symbol on the bar, the buttons' and the keys drawn as a symbol (an arrow, Return, Delete), at one size
    /// and weight, so a page of symbol keys reads as the same family as Sessions, Home and the rest beside it.
    static let toolbarSymbolPointSize: CGFloat = 16.5
    /// The disc behind an armed key, smaller than the key at either width: it stays clear of the page dots under the
    /// keys, of a neighbouring armed key, and of the group's rounded ends.
    static let keyDiscDiameter: CGFloat = 32

    /// SF Symbols centre their whole drawing in the frame, so a symbol with a mark beside its main shape (the stack
    /// above Sessions, the pencil of Compose, the chevron under the keyboard) sets that shape off the bar's row, and a
    /// symbol whose shape is lopsided (Return, Delete) sits off its key's middle. Each entry moves the main shape back
    /// onto the row and the key's middle. Measured on the shape's outline at `toolbarSymbolPointSize` semibold, for
    /// every symbol the bar can show; only shapes two device pixels or more off are listed.
    static func opticalOffset(forSymbol name: String) -> CGSize {
        switch name {
        case "rectangle.stack", "square.and.pencil":
            CGSize(width: 0, height: -5.0 / 3)
        case "house":
            CGSize(width: 0, height: -1)
        case "keyboard.chevron.compact.down":
            CGSize(width: 0, height: 7.0 / 3)
        case "return":
            CGSize(width: -1, height: 0)
        case "delete.left":
            CGSize(width: -2.0 / 3, height: 0)
        default:
            .zero
        }
    }

    /// SwiftUI centres a name by its whole line, room for descenders included, so a lowercase name reads below the
    /// row. This lift puts the names' visual centre on the row: measured on the filled letter shapes of every name
    /// the bar can show, at `keyLabelFontSize` bold, it leaves all of them within half a point but pgup, whose
    /// descenders keep it 0.9 pt low.
    static let nameOpticalLift: CGFloat = 2.0 / 3

    /// A modifier inside a key that holds it, as the ⇧ of ⇧tab, drawn a size down from the key's name.
    static let comboModifierScale: CGFloat = 0.875
    /// A key's symbol beside a modifier, a size down and bold, so its stroke matches a single symbol key's and the
    /// pair fits inside a compact key.
    static let comboSymbolPointSize: CGFloat = 14
    /// The gap between a modifier and a key's symbol: their frames carry side bearings, so they sit a point closer.
    static let comboSymbolSpacing: CGFloat = -1

    /// Lifts a modifier beside a key's symbol so the two main shapes share the row, as measured on the filled shapes
    /// of every modifier-and-symbol pair the bar can show.
    static func comboModifierLift(forSymbol name: String) -> CGFloat {
        switch name {
        case "shift": 5.0 / 3
        case "option": 4.0 / 3
        default: 0
        }
    }
    static let pageDotSize: CGFloat = 5
    static let pageDotSpacing: CGFloat = 6
    /// Lifts the dots so they sit one dot above the group's edge and further below the labels, a descender's
    /// worth further for one like "pgup": nearer the edge for every label, so they read as the group's.
    static let pageDotsOffset: CGFloat = -4.0 / 3
    static let controlGroupVerticalPadding: CGFloat = 4

    /// Fallback reservation before the bottom chrome reports its intrinsic
    /// height. Settled chrome subsequently owns its full measured footprint.
    static let baselineHeight = dockButtonHeight + (controlGroupVerticalPadding * 2)

    static func keyboardReplacementHeight(
        keyboardOverlapHeight: CGFloat,
        bottomSafeAreaHeight: CGFloat
    ) -> CGFloat {
        guard keyboardOverlapHeight.isFinite, keyboardOverlapHeight > 0 else {
            return 0
        }
        let safeAreaHeight = bottomSafeAreaHeight.isFinite ? max(0, bottomSafeAreaHeight) : 0
        return ceil(max(0, keyboardOverlapHeight - safeAreaHeight))
    }
}

struct GhosttyBottomChromeReservation: Equatable {
    private(set) var settledHeight: CGFloat = 0

    func layoutHeight(fallback: CGFloat) -> CGFloat {
        settledHeight > 0 ? settledHeight : fallback
    }

    @discardableResult
    mutating func observe(renderedHeight: CGFloat, isTransient: Bool) -> Bool {
        guard !isTransient,
              renderedHeight.isFinite,
              renderedHeight > 0 else { return false }

        let normalizedHeight = ceil(renderedHeight)
        guard settledHeight != normalizedHeight else { return false }
        settledHeight = normalizedHeight
        return true
    }
}

enum GhosttyKeyboardChromeAnimation {
    static let composerTransition = Animation.spring(
        response: 0.34,
        dampingFraction: 0.88,
        blendDuration: 0
    )
}

struct GhosttyKeyboardChrome<ComposerContent: View>: View {
    let keyboardMode: GhosttyKeyboardChromeMode
    let isEnabled: Bool
    /// Whether the Tabs and Panes work, which they can while the terminal keys don't.
    let isNavigationEnabled: Bool
    let isInteractionLocked: Bool
    let isCompact: Bool
    let armedModifiers: ShortcutModifiers
    let toolbarKeys: TerminalToolbarKeys
    /// The key page on show; the key group swipes between pages when there is more than one.
    @Binding var toolbarKeyPage: Int
    /// Whether the terminal is in front: Home only fades a terminal out, so the toolbar stays in place behind it.
    let isOnScreen: Bool
    let topLevelNoun: GhosttyTopLevelNoun
    let selectedWindowIndex: Int?
    let windowCount: Int
    let paneCount: Int
    /// A popup holds the tab on screen: its tabs and panes are inert until it closes, as Herdr's client
    /// keeps its tab bar visible but inert under a popup.
    let isNavigationHeldByPopup: Bool
    let isComposerPresented: Bool
    let onShowSessions: () -> Void
    let onShowLibrary: () -> Void
    /// The state of the agents waiting out of sight, which the Home button's dot shows. Read as the toolbar
    /// is drawn, so the dot follows both the agents and the tab on screen.
    var waitingAgentStatus: () -> TerminalAgentStatus? = { nil }
    let onShowWindows: () -> Void
    let onShowPanes: () -> Void
    let onOpenComposer: () -> Void
    let onToggleKeyboard: () -> Void
    let onToggleModifier: (ShortcutModifiers) -> Void
    let onShowShortcuts: () -> Void
    let sendKey: (GhosttySurfaceKeyEvent) -> Bool
    /// Types a toolbar key's text with the modifiers the key holds.
    let sendText: (String, ShortcutModifiers) -> Bool
    let composerContent: () -> ComposerContent
    var allowsTerminalKeys = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Set once the first-time glide has played, or once a swipe has found the other pages without it.
    @AppStorage("terminal.toolbar.pagesGlideShown") private var pagesGlideShown = false
    /// The first-time glide's sideways shift, 0 at rest.
    @State private var glideOffset: CGFloat = 0

    /// UI tests run without the glide, which would move keys under their taps, unless a test asks for it.
    private static var playsFirstTimeGlide: Bool {
        let environment = ProcessInfo.processInfo.environment
        return environment["REMUX_UI_TESTING"] != "1" || environment["REMUX_UI_TEST_TOOLBAR_GLIDE"] == "1"
    }

    var body: some View {
        selectorRow
            .fixedSize(horizontal: false, vertical: true)
            .onAppear { Haptic.prewarmChromeFeedback() }
    }

    @ViewBuilder
    private var selectorRow: some View {
        if isComposerPresented {
            composerSelectorRow
        } else {
            standardSelectorRowContainer
        }
    }

    @ViewBuilder
    private var standardSelectorRowContainer: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: isCompact ? 6 : 10) {
                standardSelectorRow
            }
        } else {
            standardSelectorRow
        }
    }

    private var standardSelectorRow: some View {
        HStack(spacing: isCompact ? 6 : 10) {
            terminalKeyControls
            navigationControls
            inputControls
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private var composerSelectorRow: some View {
        composerContent()
            .frame(maxWidth: .infinity)
            .transition(.opacity)
    }

    private var navigationControls: some View {
        controlGroup {
            HStack(spacing: isCompact ? 1 : 2) {
                GhosttyKeyboardChromeDockButton(
                    systemName: "rectangle.stack",
                    badge: nil,
                    width: dockButtonWidth,
                    height: GhosttyKeyboardChromeSizing.dockButtonHeight,
                    accessibilityLabel: "Sessions",
                    accessibilityHint: "Switch active sessions, resume recent or available sessions, or create a new session.",
                    accessibilityIdentifier: "terminal.sessions",
                    isEnabled: !isInteractionLocked,
                    action: onShowSessions
                )

                GhosttyKeyboardChromeDockButton(
                    systemName: "rectangle.on.rectangle",
                    badge: status.windowBadge,
                    width: dockButtonWidth,
                    height: GhosttyKeyboardChromeSizing.dockButtonHeight,
                    accessibilityLabel: status.windowAccessibilityLabel,
                    accessibilityHint: navigation.tabsHint,
                    accessibilityIdentifier: "terminal.windows",
                    isEnabled: navigation.isTabsEnabled,
                    action: onShowWindows
                )

                GhosttyKeyboardChromeDockButton(
                    systemName: "square.split.2x1",
                    badge: status.paneBadge,
                    width: dockButtonWidth,
                    height: GhosttyKeyboardChromeSizing.dockButtonHeight,
                    accessibilityLabel: status.paneAccessibilityLabel,
                    accessibilityHint: navigation.panesHint,
                    accessibilityIdentifier: "terminal.panes",
                    isEnabled: navigation.isPanesEnabled,
                    action: onShowPanes
                )

                GhosttyTerminalBottomEdgeButton(
                    width: dockButtonWidth,
                    height: GhosttyKeyboardChromeSizing.dockButtonHeight,
                    isEnabled: !isInteractionLocked
                )
            }
        }
    }

    @ViewBuilder
    private var terminalKeyControls: some View {
        let pages = toolbarKeys.pages
        if pages.count == 1 {
            controlGroup {
                keyPage(pages[0], index: 0)
            }
        } else {
            // The dots are part of the group's content, under the keys in its bottom padding: drawn outside the
            // glass, the glass container leaves them out.
            controlGroup {
                pagedKeys(pages)
                    // While a key on the page on show is armed the dots step aside, so its disc has the room.
                    .overlay(alignment: .bottom) {
                        keyPageDots(pages)
                            .offset(y: GhosttyKeyboardChromeSizing.pageDotsOffset)
                            .opacity(shownPageHoldsArmedKey(pages) ? 0 : 1)
                            .animation(.easeOut(duration: 0.15), value: armedModifiers)
                    }
            }
            .task(id: isReadyForGlide) {
                guard Self.playsFirstTimeGlide, isReadyForGlide, !pagesGlideShown else { return }
                // A moment after the terminal settles in front, so the glide is seen rather than lost in the change.
                try? await Task.sleep(for: .milliseconds(850))
                guard !Task.isCancelled else { return }
                glideTowardNextPage()
            }
        }
    }

    /// The glide waits for keys that answer: while a session opens they are dimmed, and the spinner has the attention.
    private var isReadyForGlide: Bool {
        isOnScreen && areTerminalKeysUsable
    }

    private var areTerminalKeysUsable: Bool {
        isEnabled && allowsTerminalKeys && !isInteractionLocked
    }

    /// The first time the keys have another page, they glide toward it and back, once, to show there's more. With
    /// Reduce Motion they stay still and the dots show the pages alone. Nothing vibrates: nobody is touching the
    /// phone when it plays.
    private func glideTowardNextPage() {
        guard !pagesGlideShown, toolbarKeyPage == 0 else { return }
        pagesGlideShown = true
        guard !reduceMotion else { return }
        Task { @MainActor in
            withAnimation(.easeOut(duration: 0.32)) { glideOffset = -22 }
            try? await Task.sleep(for: .milliseconds(560))
            withAnimation(.spring(response: 0.42, dampingFraction: 0.72)) { glideOffset = 0 }
        }
    }

    private func shownPageIndex(_ pages: [TerminalToolbarKeyPage]) -> Int {
        min(max(toolbarKeyPage, 0), pages.count - 1)
    }

    private func shownPageHoldsArmedKey(_ pages: [TerminalToolbarKeyPage]) -> Bool {
        pages[shownPageIndex(pages)].values.contains { key in key.modifier.map(armedModifiers.contains) ?? false }
    }

    /// One page's keys. The first key of every page opens Shortcuts when held, so that stays one place
    /// whichever page is on show.
    private func keyPage(_ page: TerminalToolbarKeyPage, index pageIndex: Int) -> some View {
        HStack(spacing: keySpacing) {
            ForEach(Array(page.values.enumerated()), id: \.offset) { slot, key in
                let isArmed = key.modifier.map(armedModifiers.contains) ?? false
                accessoryKey(
                    label: key.toolbarLabel,
                    accessibilityLabel: key.spokenName,
                    accessibilityHint: key.toolbarAccessibilityHint,
                    accessibilityIdentifier: "terminal.toolbar-key.\(pageIndex * page.values.count + slot)",
                    accessibilityValue: isArmed ? "Armed" : nil,
                    isArmed: isArmed,
                    onLongPress: slot == 0 ? onShowShortcuts : nil
                ) {
                    key.activate(onToggleModifier: onToggleModifier, sendKey: sendKey, sendText: sendText)
                }
            }
        }
    }

    /// The pages side by side, one on show; a swipe moves a whole page and stops on it.
    private func pagedKeys(_ pages: [TerminalToolbarKeyPage]) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    ForEach(pages.indices, id: \.self) { index in
                        keyPage(pages[index], index: index)
                            .frame(width: keyPageWidth)
                            .id(index)
                    }
                }
                .offset(x: glideOffset)
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollIndicators(.hidden)
            .scrollPosition(id: shownKeyPage(count: pages.count))
            .frame(width: keyPageWidth)
            .accessibilityIdentifier("terminal.toolbar-keys")
            // Turning the phone can change the keys' width, and a page's with it. The scroll view keeps its offset in
            // points, which would leave the page on show part-way across, so it goes back to that page's edge.
            .onChange(of: keyPageWidth) {
                proxy.scrollTo(shownPageIndex(pages), anchor: .leading)
            }
        }
    }

    private func shownKeyPage(count: Int) -> Binding<Int?> {
        Binding(
            get: { min(max(toolbarKeyPage, 0), count - 1) },
            set: { page in
                guard let page, page != toolbarKeyPage else { return }
                toolbarKeyPage = page
                pagesGlideShown = true
                Haptic.selection()
            }
        )
    }

    /// A dot per page under the keys, in the proportions of iOS's page dots, the page on show brighter, both
    /// quieter than the labels.
    private func keyPageDots(_ pages: [TerminalToolbarKeyPage]) -> some View {
        let shown = shownPageIndex(pages)
        let size = GhosttyKeyboardChromeSizing.pageDotSize
        return HStack(spacing: GhosttyKeyboardChromeSizing.pageDotSpacing) {
            ForEach(pages.indices, id: \.self) { index in
                Circle()
                    .fill(GhosttyPhoneChromePalette.chromeForeground.opacity(index == shown ? 0.75 : 0.75 * 0.45))
                    .frame(width: size, height: size)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var keySpacing: CGFloat {
        isCompact ? 1 : 2
    }

    private var keyPageWidth: CGFloat {
        dockButtonWidth * 3 + keySpacing * 2
    }

    private var inputControls: some View {
        controlGroup {
            HStack(spacing: isCompact ? 1 : 2) {
                let waiting = waitingAgentStatus()
                GhosttyKeyboardChromeDockButton(
                    systemName: "house",
                    badge: nil,
                    dot: waiting,
                    width: dockButtonWidth,
                    height: GhosttyKeyboardChromeSizing.dockButtonHeight,
                    accessibilityLabel: "Home",
                    accessibilityValue: waiting.map { "An agent is \($0.word)" },
                    accessibilityHint: "Open the Remux library.",
                    accessibilityIdentifier: "terminal.home",
                    isEnabled: !isInteractionLocked,
                    action: onShowLibrary
                )

                composerButton
                keyboardToggleButton
            }
        }
    }

    private var composerButton: some View {
        GhosttyKeyboardChromeDockButton(
            systemName: "square.and.pencil",
            badge: nil,
            width: dockButtonWidth,
            height: GhosttyKeyboardChromeSizing.dockButtonHeight,
            accessibilityLabel: "Open composer",
            accessibilityHint: "Prepare an editable message before sending it to the terminal.",
            accessibilityIdentifier: "terminal.composer.toggle",
            isEnabled: !isInteractionLocked,
            action: onOpenComposer
        )
    }

    /// The icon shows what a tap does, using iOS's own hide-keyboard symbol while the keyboard is up. The active fill
    /// stays with armed keys such as Control, so an open keyboard doesn't light the toolbar.
    private var keyboardToggleButton: some View {
        GhosttyKeyboardChromeDockButton(
            systemName: keyboardMode == .hidden ? "keyboard" : "keyboard.chevron.compact.down",
            badge: nil,
            width: dockButtonWidth,
            height: GhosttyKeyboardChromeSizing.dockButtonHeight,
            accessibilityLabel: keyboardMode == .hidden ? "Show keyboard controls" : "Hide keyboard controls",
            accessibilityHint: nil,
            accessibilityIdentifier: "terminal.keyboard",
            isEnabled: isEnabled,
            action: onToggleKeyboard
        )
    }

    private func controlGroup<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(.horizontal, isCompact ? 3 : 5)
            .padding(.vertical, GhosttyKeyboardChromeSizing.controlGroupVerticalPadding)
            .ghosttyToolbarGroupSurface()
    }

    private func accessoryKey(
        label: TerminalToolbarKeyLabel,
        accessibilityLabel: String,
        accessibilityHint: String? = nil,
        accessibilityIdentifier: String,
        accessibilityValue: String? = nil,
        isArmed: Bool = false,
        onLongPress: (() -> Void)? = nil,
        action: @escaping () -> Bool
    ) -> some View {
        GhosttyKeyboardKeyButton(
            label: label,
            accessibilityLabel: accessibilityLabel,
            accessibilityHint: accessibilityHint,
            accessibilityIdentifier: accessibilityIdentifier,
            accessibilityValue: accessibilityValue,
            width: dockButtonWidth,
            height: GhosttyKeyboardChromeSizing.dockButtonHeight,
            isArmed: isArmed,
            isEnabled: areTerminalKeysUsable,
            onLongPress: onLongPress,
            action: action
        )
    }

    private var dockButtonWidth: CGFloat {
        isCompact
            ? GhosttyKeyboardChromeSizing.compactDockButtonWidth
            : GhosttyKeyboardChromeSizing.dockButtonWidth
    }

    private var navigation: GhosttyKeyboardChromeNavigation {
        GhosttyKeyboardChromeNavigation(
            isEnabled: isNavigationEnabled && !isInteractionLocked,
            isHeldByPopup: isNavigationHeldByPopup,
            windowCount: windowCount,
            paneCount: paneCount
        )
    }

    private var status: GhosttyKeyboardChromeStatus {
        GhosttyKeyboardChromeStatus(
            topLevelNoun: topLevelNoun,
            selectedWindowIndex: selectedWindowIndex,
            windowCount: windowCount,
            paneCount: paneCount
        )
    }
}

extension TerminalToolbarKey {
    var toolbarAccessibilityHint: String {
        modifier != nil
            ? "Arms \(spokenName) for the next terminal input."
            : "Sends \(spokenName) to the terminal."
    }

    @MainActor
    func activate(
        onToggleModifier: (ShortcutModifiers) -> Void,
        sendKey: (GhosttySurfaceKeyEvent) -> Bool,
        sendText: (String, ShortcutModifiers) -> Bool
    ) -> Bool {
        switch action {
        case .arm(let modifier):
            onToggleModifier(modifier)
            return true
        case .key(let shortcutKey, let modifiers):
            return sendKey(.init(keyCode: shortcutKey.ghosttyKeyCode, mods: modifiers.ghosttyModifiers))
        case .text(let text, let modifiers):
            return sendText(text, modifiers)
        }
    }
}

/// What the Tabs and Panes buttons show of the session, on the toolbar and the rail.
struct GhosttyKeyboardChromeStatus: Equatable {
    let topLevelNoun: GhosttyTopLevelNoun
    let selectedWindowIndex: Int?
    let windowCount: Int
    let paneCount: Int

    var windowAccessibilityLabel: String {
        guard windowCount > 0 else { return topLevelNoun.plural }
        return "\(topLevelNoun.singular) \(windowNumber) of \(windowCount)"
    }

    var windowBadge: String? {
        windowCount > 1 ? "\(windowNumber)" : nil
    }

    var paneBadge: String? {
        guard paneCount > 1 else { return nil }
        return paneCount < 100 ? "\(paneCount)" : "99+"
    }

    var paneAccessibilityLabel: String {
        guard paneCount > 0 else { return "Panes" }
        return "Panes, \(paneCount) \(paneCount == 1 ? "pane" : "panes")"
    }

    private var windowNumber: Int {
        min(max((selectedWindowIndex ?? 0) + 1, 1), max(windowCount, 1))
    }
}

/// Whether the toolbar's Tabs and Panes buttons work, and what each says it does.
struct GhosttyKeyboardChromeNavigation: Equatable {
    let isTabsEnabled: Bool
    let isPanesEnabled: Bool
    let tabsHint: String
    let panesHint: String

    static let heldByPopupHint = "Unavailable while a popup is open."

    /// `isEnabled`: the session's tabs and panes can be gone to and nothing holds the chrome. A popup over the tab
    /// holds both buttons, which stay visible, dimmed and say why.
    init(isEnabled: Bool, isHeldByPopup: Bool, windowCount: Int, paneCount: Int) {
        isTabsEnabled = isEnabled && !isHeldByPopup && windowCount > 0
        isPanesEnabled = isEnabled && !isHeldByPopup && paneCount > 0
        tabsHint = isHeldByPopup ? Self.heldByPopupHint : windowCount > 1 ? "switch or create" : "create"
        panesHint = isHeldByPopup ? Self.heldByPopupHint : paneCount > 1 ? "switch or split" : "split or stack"
    }
}

struct GhosttyKeyboardChromeDockButton: View {
    /// The dot is the size of the agent dot on a tab's tile, in the place of a button's count.
    private static let dotDiameter: CGFloat = 7
    private static let dotBox: CGFloat = 12.5
    /// What is cut from the symbol around the dot, so the two don't touch.
    private static let dotClearance: CGFloat = 1.5

    let systemName: String
    /// Drawn instead of the symbol, for one SF Symbols doesn't have.
    var drawnIcon: AnyView?
    let badge: String?
    /// An agent's state, shown as its dot where a count would be.
    var dot: TerminalAgentStatus?
    let width: CGFloat
    let height: CGFloat
    let accessibilityLabel: String
    var accessibilityValue: String?
    let accessibilityHint: String?
    let accessibilityIdentifier: String
    let isEnabled: Bool
    /// Clicks as a tap lands rather than at touch-down, for a button in a scroll view, where a touch can be a scroll.
    var clicksOnTap = false
    let action: () -> Void

    var body: some View {
        Button {
            if clicksOnTap { Haptic.chromeControlPress() }
            action()
        } label: {
            ZStack {
                ZStack {
                    if let drawnIcon {
                        drawnIcon
                    } else {
                        Image(systemName: systemName)
                            .font(.system(size: GhosttyKeyboardChromeSizing.toolbarSymbolPointSize, weight: .semibold))
                            .symbolRenderingMode(.monochrome)
                            .contentTransition(.symbolEffect(.replace))
                            .opticalOffset(GhosttyKeyboardChromeSizing.opticalOffset(forSymbol: systemName))
                    }

                    if dot != nil {
                        Circle()
                            .frame(
                                width: Self.dotDiameter + 2 * Self.dotClearance,
                                height: Self.dotDiameter + 2 * Self.dotClearance
                            )
                            .dockCorner(box: Self.dotBox)
                            .blendMode(.destinationOut)
                    }
                }
                .compositingGroup()

                if let badge {
                    dockBadge(badge)
                }
                if let dot {
                    TerminalAgentDot(status: dot, size: Self.dotDiameter)
                        .dockCorner(box: Self.dotBox)
                }
            }
        }
        .buttonStyle(GhosttyChromeDockButtonStyle(
            isEnabled: isEnabled,
            width: width,
            height: height,
            clicksOnPress: !clicksOnTap
        ))
        .disabled(!isEnabled)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(accessibilityValue ?? "")
        .accessibilityHint(accessibilityHint ?? "")
        .accessibilityIdentifier(accessibilityIdentifier)
    }

    private func dockBadge(_ value: String) -> some View {
        let horizontalPadding: CGFloat = value.count > 1 ? 3 : 0

        return Text(value)
            .font(.system(size: 8, weight: .semibold).monospacedDigit())
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .foregroundStyle(RemuxAccent.onFill)
            .frame(minWidth: 12.5, minHeight: 12.5)
            .padding(.horizontal, horizontalPadding)
            .background(RemuxAccent.fill.opacity(0.88), in: Capsule())
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            .padding(.top, 4)
            .padding(.trailing, 4)
    }
}

private extension View {
    /// Centres the view where a dock button's count sits: in a box of `box` points, 4 points in from the
    /// button's top and trailing edges.
    func dockCorner(box: CGFloat) -> some View {
        frame(width: box, height: box)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            .padding(.top, 4)
            .padding(.trailing, 4)
    }
}

/// A toolbar key as the toolbar draws it, shared by the toolbar and the Toolbar Keys settings. Names are text; symbols
/// come from SF Symbols, as the toolbar's other buttons, and the ⇧ of ⇧tab sits inline on the name's baseline.
struct TerminalToolbarKeyLabelView: View {
    let label: TerminalToolbarKeyLabel
    /// Draws the key larger than the toolbar does, its sizes and measured optical corrections alike.
    var scale: CGFloat = 1

    var body: some View {
        let nameFont = Font.system(size: GhosttyKeyboardChromeSizing.keyLabelFontSize * scale, weight: .bold)
        let modifierFont = Font.system(
            size: GhosttyKeyboardChromeSizing.keyLabelFontSize * GhosttyKeyboardChromeSizing.comboModifierScale * scale,
            weight: .bold
        )
        let nameLift = CGSize(width: 0, height: -GhosttyKeyboardChromeSizing.nameOpticalLift * scale)
        switch label {
        case .name(let name):
            Text(name)
                .font(nameFont)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .opticalOffset(nameLift)
        case .symbol(let symbol):
            let offset = GhosttyKeyboardChromeSizing.opticalOffset(forSymbol: symbol)
            Image(systemName: symbol)
                .font(.system(size: GhosttyKeyboardChromeSizing.toolbarSymbolPointSize * scale, weight: .semibold))
                .opticalOffset(CGSize(width: offset.width * scale, height: offset.height * scale))
        case .modifierThenName(let modifier, let name):
            // The modifier a size down, so ⇧ stands no taller than "tab" beside it and the label fits inside the key's
            // disc.
            (Text(Image(systemName: modifier)).font(modifierFont) + Text(name).font(nameFont))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .opticalOffset(nameLift)
        case .modifierThenSymbol(let modifier, let symbol):
            // Two images on one baseline, centred as a pair: a single symbol key's optical nudge isn't measured for a
            // pair. The modifier is drawn as in ⇧tab and lifted onto the key symbol's main shape.
            HStack(alignment: .firstTextBaseline, spacing: GhosttyKeyboardChromeSizing.comboSymbolSpacing * scale) {
                Image(systemName: modifier)
                    .font(modifierFont)
                    .offset(y: -GhosttyKeyboardChromeSizing.comboModifierLift(forSymbol: modifier) * scale)
                Image(systemName: symbol)
                    .font(.system(size: GhosttyKeyboardChromeSizing.comboSymbolPointSize * scale, weight: .bold))
            }
            // One element, as the key's other labels are, so the key reads and is found once.
            .accessibilityElement(children: .combine)
            .fixedSize()
        }
    }
}

struct GhosttyKeyboardKeyButton: View {
    /// How long a key is held to open Shortcuts: as long as iOS's own controls that act on a tap and open a menu on a
    /// hold, such as a button with a menu.
    static let holdDuration = 0.4

    let label: TerminalToolbarKeyLabel
    let accessibilityLabel: String
    let accessibilityHint: String?
    let accessibilityIdentifier: String
    let accessibilityValue: String?
    var width: CGFloat = GhosttyKeyboardChromeSizing.dockButtonWidth
    var height: CGFloat = GhosttyKeyboardChromeSizing.dockButtonHeight
    var isArmed = false
    let isEnabled: Bool
    var onLongPress: (() -> Void)?
    /// Clicks as a tap lands rather than at touch-down, for a key in a scroll view, where a touch can be a scroll.
    var clicksOnTap = false
    let action: () -> Bool

    @State private var isPressed = false
    /// Set when the hold fired, so lifting the finger afterwards isn't also a tap.
    @State private var didHold = false
    private let discDiameter = GhosttyKeyboardChromeSizing.keyDiscDiameter

    var body: some View {
        TerminalToolbarKeyLabelView(label: label)
            .foregroundStyle(isArmed ? GhosttyPhoneChromePalette.armedKeyLabel : GhosttyPhoneChromePalette.chromeForeground)
            .frame(width: width, height: height)
            .background {
                if isArmed {
                    Circle()
                        .fill(GhosttyPhoneChromePalette.armedKeyFill)
                        .frame(width: discDiameter, height: discDiameter)
                }
            }
            // Pressed the way every other button on the bar is: a disc that fills the key, so it holds the widest label.
            .ghosttyToolbarButtonSurface(isPressed: isPressed, isEnabled: isEnabled)
            .scaleEffect(isPressed && isEnabled ? 0.96 : 1)
            // Dimmed as one image, so a disabled button's symbol doesn't show through its badge or surface.
            .compositingGroup()
            .opacity(isEnabled ? 1 : 0.42)
            .contentShape(Rectangle())
            .accessibilityLabel(accessibilityLabel)
            .accessibilityHint(accessibilityHint ?? "")
            .accessibilityValue(accessibilityValue ?? "")
            .accessibilityIdentifier(accessibilityIdentifier)
            .accessibilityAddTraits(.isButton)
            .accessibilityActions {
                if isEnabled, let onLongPress {
                    Button("Open Shortcuts", action: onLongPress)
                }
            }
            .onTapGesture {
                guard isEnabled else { return }
                isPressed = false
                if didHold {
                    didHold = false
                    return
                }
                // A key that opens Shortcuts when held clicks as its tap lands, not at touch-down, so a hold plays a
                // single beat as Shortcuts opens, the way iOS's own tap-or-hold buttons give nothing at touch-down.
                if onLongPress != nil || clicksOnTap {
                    Haptic.keyboardPress()
                }
                _ = action()
            }
            // The press feedback comes from a UIKit recognizer: in the page scroll view a SwiftUI press would report
            // the finger only after the scroll view's touch delay, and only on lifting for a quick tap, so the click
            // and the pressed look would trail the touch. A recognizer sees the touch at once, and a swipe still
            // turns the page.
            .gesture(
                GhosttyKeyPressGesture(maximumDistance: 18) { pressing in
                    guard isEnabled else {
                        isPressed = false
                        return
                    }
                    if pressing {
                        didHold = false
                        if onLongPress == nil, !clicksOnTap {
                            Haptic.keyboardPress()
                        } else if onLongPress != nil {
                            Haptic.prepareKeyHold()
                        }
                    }
                    isPressed = pressing
                }
            )
            // The hold runs beside the tap rather than after it: chained after a tap, SwiftUI holds a long press back
            // about a quarter of a second longer than its own duration.
            .simultaneousGesture(
                LongPressGesture(minimumDuration: Self.holdDuration, maximumDistance: 18)
                    .onEnded { _ in
                        guard isEnabled, let onLongPress else { return }
                        didHold = true
                        Haptic.keyHold()
                        onLongPress()
                    }
            )
            .disabled(!isEnabled)
    }
}

/// Reports a finger going down on the view at once, and lifting or travelling past `maximumDistance`. Other gestures,
/// the page scroll view's swipe among them, recognize alongside it.
private struct GhosttyKeyPressGesture: UIGestureRecognizerRepresentable {
    let maximumDistance: CGFloat
    let onChange: (Bool) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var start: CGPoint = .zero
        var isPressed = false

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator()
    }

    func makeUIGestureRecognizer(context: Context) -> UILongPressGestureRecognizer {
        let recognizer = UILongPressGestureRecognizer()
        recognizer.minimumPressDuration = 0
        recognizer.allowableMovement = .greatestFiniteMagnitude
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesEnded = false
        recognizer.delegate = context.coordinator
        return recognizer
    }

    func handleUIGestureRecognizerAction(_ recognizer: UILongPressGestureRecognizer, context: Context) {
        let coordinator = context.coordinator
        let point = recognizer.location(in: nil)
        switch recognizer.state {
        case .began:
            coordinator.start = point
            coordinator.isPressed = true
            onChange(true)
        case .changed:
            let distance = hypot(point.x - coordinator.start.x, point.y - coordinator.start.y)
            if coordinator.isPressed, distance > maximumDistance {
                coordinator.isPressed = false
                onChange(false)
            }
        default:
            if coordinator.isPressed {
                coordinator.isPressed = false
                onChange(false)
            }
        }
    }
}

private struct GhosttyChromePressBody<Content: View>: View {
    let isPressed: Bool
    let isEnabled: Bool
    let onPressDown: () -> Void
    @ViewBuilder let content: () -> Content
    @State private var lastPressed = false

    var body: some View {
        content()
            .scaleEffect(isPressed && isEnabled ? 0.96 : 1)
            // Dimmed as one image, so a disabled button's symbol doesn't show through its badge or surface.
            .compositingGroup()
            .opacity(isEnabled ? 1 : 0.42)
            .onChange(of: isPressed) { _, nowPressed in
                let wasPressed = lastPressed
                lastPressed = nowPressed
                guard isEnabled, nowPressed, !wasPressed else { return }
                onPressDown()
            }
    }
}

private struct GhosttyChromeDockButtonStyle: ButtonStyle {
    let isEnabled: Bool
    let width: CGFloat
    let height: CGFloat
    let clicksOnPress: Bool

    func makeBody(configuration: Configuration) -> some View {
        GhosttyChromePressBody(
            isPressed: configuration.isPressed,
            isEnabled: isEnabled,
            onPressDown: { if clicksOnPress { Haptic.chromeControlPress() } }
        ) {
            configuration.label
                .foregroundStyle(GhosttyPhoneChromePalette.chromeForeground)
                .frame(width: width, height: height)
                .ghosttyToolbarButtonSurface(isPressed: configuration.isPressed, isEnabled: isEnabled)
                .contentShape(Rectangle())
        }
    }
}

/// "Latest Output": over a terminal whose history a person reads toward its live rows, the way back to them, centred
/// above the toolbar. The system's own round button, glass from iOS 26 and bordered on a material before it, showing
/// only its arrow; its name is what VoiceOver reads.
struct GhosttyLatestOutputButton: View {
    let action: () -> Void

    var body: some View {
        Button("Latest Output", systemImage: "arrow.down", action: action)
            .labelStyle(.iconOnly)
            .buttonBorderShape(.circle)
            // Regular is smaller than a 44 pt touch target.
            .controlSize(.large)
            .modifier(GhosttyFloatingButtonStyle(shape: Circle()))
            .accessibilityIdentifier("terminal.latestOutput")
    }
}

/// The system's own button over a terminal's text: glass; before Liquid Glass, as floating controls were then, on the
/// regular material in `shape`, its label in the label colour. It keeps its size at the default text size whatever the
/// text size setting: an icon, with no text to read, that would only cover more of the terminal by growing.
struct GhosttyFloatingButtonStyle<S: Shape>: ViewModifier {
    let shape: S

    func body(content: Content) -> some View {
        styled(content).dynamicTypeSize(.large)
    }

    @ViewBuilder
    private func styled(_ content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.buttonStyle(.glass)
        } else {
            content
                .buttonStyle(.bordered)
                .tint(.primary)
                .background(.regularMaterial, in: shape)
        }
    }
}

extension View {
    /// The toolbar's glass: tinted Liquid Glass with its hairline and shadow, or a solid fill before iOS 26.
    /// `isInteractive` lets the glass answer touches, as the toolbar's buttons do.
    @ViewBuilder
    func ghosttyChromeGlass<S: InsettableShape>(in shape: S, isInteractive: Bool) -> some View {
        if #available(iOS 26.0, *) {
            self
                .glassEffect(
                    .regular
                        .tint(GhosttyPhoneChromePalette.toolbarGlassTint)
                        .interactive(isInteractive),
                    in: shape
                )
                .overlay {
                    shape.strokeBorder(
                        GhosttyPhoneChromePalette.toolbarGlassStroke,
                        lineWidth: 0.75
                    )
                }
                .shadow(color: GhosttyPhoneChromePalette.toolbarGlassShadow, radius: 13, y: 7)
        } else {
            self
                .background(GhosttyPhoneChromePalette.toolbarFallbackFill, in: shape)
                .overlay {
                    shape.strokeBorder(
                        GhosttyPhoneChromePalette.toolbarStroke,
                        lineWidth: 1
                    )
                }
                .shadow(color: GhosttyPhoneChromePalette.toolbarShadow, radius: 8, y: 4)
        }
    }
}

/// Moves a glyph by whole device pixels, so a correction never leaves it drawn between pixels.
private struct GhosttyOpticalOffset: ViewModifier {
    let offset: CGSize
    @Environment(\.displayScale) private var displayScale

    func body(content: Content) -> some View {
        content.offset(x: snapped(offset.width), y: snapped(offset.height))
    }

    private func snapped(_ value: CGFloat) -> CGFloat {
        (value * displayScale).rounded() / displayScale
    }
}

private extension View {
    func opticalOffset(_ offset: CGSize) -> some View {
        modifier(GhosttyOpticalOffset(offset: offset))
    }

    func ghosttyToolbarGroupSurface() -> some View {
        ghosttyChromeGlass(in: Capsule(), isInteractive: true)
    }

    /// The press feedback every toolbar button and key shares: a faint disc filling the button while a finger is down.
    func ghosttyToolbarButtonSurface(isPressed: Bool, isEnabled: Bool) -> some View {
        overlay {
            Circle()
                .fill(isPressed && isEnabled ? GhosttyPhoneChromePalette.toolbarButtonPressedFill : Color.clear)
        }
    }
}

enum GhosttyPhoneChromePalette {
    static let screenBackground = Color(red: 0.18, green: 0.20, blue: 0.24)
    static let tray = screenBackground
    static let dock = Color(red: 0.15, green: 0.16, blue: 0.20)
    static let groupSurface = Color(red: 0.14, green: 0.15, blue: 0.19)
    static let pill = Color(red: 0.23, green: 0.25, blue: 0.30)
    static let keySurface = Color(red: 0.22, green: 0.24, blue: 0.30)
    static let keySurfacePressed = Color(red: 0.30, green: 0.32, blue: 0.39)
    static let keySurfaceActivePressedOverlay = Color.black.opacity(0.12)
    static let chromeControlPressedOverlay = Color.white.opacity(0.10)
    static let chromeForeground = Color.primary.opacity(0.84)
    static let chromeSecondaryForeground = Color.secondary.opacity(0.78)
    static let toolbarGlassTint = Color.primary.opacity(0.065)
    static let toolbarGlassStroke = Color.primary.opacity(0.16)
    static let toolbarGlassShadow = Color.black.opacity(0.16)
    static let toolbarFallbackFill = Color(uiColor: .secondarySystemBackground).opacity(0.88)
    static let toolbarStroke = Color.primary.opacity(0.12)
    static let toolbarShadow = Color.black.opacity(0.18)
    static let toolbarButtonPressedFill = Color.primary.opacity(0.08)
    /// An armed key reads like the keyboard's latched Shift: a light disc with a dark label in dark, the reverse in
    /// light.
    static let armedKeyFill = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? .white : UIColor(white: 0.11, alpha: 1)
    })
    static let armedKeyLabel = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(white: 0.11, alpha: 1) : .white
    })

    static let uiBackground = UIColor(
        red: 0.18,
        green: 0.20,
        blue: 0.24,
        alpha: 1.0
    )
}

extension View {
    func ghosttyTerminalChromePresentation(_ colorScheme: ColorScheme) -> some View {
        preferredColorScheme(colorScheme)
    }
}
