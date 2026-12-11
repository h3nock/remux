import SwiftUI

enum GhosttySurfaceSelectionSheet: Identifiable {
    /// The window sheet, with its previews; nil for a backend whose sheet lists its windows as rows.
    case windows(GhosttyPanePreviewSession?)
    case panes(topLevelID: UUID)

    var id: String {
        switch self {
        case .windows:
            "windows"
        case .panes(let topLevelID):
            "panes-\(topLevelID.uuidString)"
        }
    }

    var paneTopLevelIDForTopologyValidation: UUID? {
        switch self {
        case .windows:
            nil
        case .panes(let topLevelID):
            topLevelID
        }
    }
}

struct GhosttyWindowSelectionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var removal = GhosttyTileRemoval<GhosttyWindowSelectionSheetRenderProjection.Window>()
    @State private var renamePrompt: TerminalRenamePrompt?
    @State private var renameName = ""
    @State private var keepsCurrentWindowInView = true

    /// The windows' previews; nil lists the windows as rows.
    let session: GhosttyPanePreviewSession?
    let projection: GhosttyWindowSelectionSheetRenderProjection
    let topLevelNoun: GhosttyTopLevelNoun
    let sessionName: String
    /// The terminal theme's background, which a preview sits on.
    let terminalBackground: Color
    let terminalSeparator: Color
    let layout: PanePreviewLayout.Metrics
    let contentHeight: CGFloat
    let commandFailureMessage: String?
    /// The close the backend's server asked about, which the sheet asks while it is open.
    let askedCloseQuestion: GhosttyCloseQuestion?
    /// Whether the session makes windows: a sheet for one that doesn't has no row of actions, and gives its room to
    /// the windows.
    let hasActions: Bool
    /// Nil when the session can't make one, and left out.
    let onCreateWindow: (() -> Void)?
    let onSelect: (UUID) -> Void
    /// Nil when the session can't close one, and left out.
    let onRemoveWindow: ((UUID) -> Void)?
    let onRenameWindow: (UUID, String) -> Void
    /// Picking a group changes only which windows the sheet lists.
    let onShowGroup: (UUID) -> Void
    let onCreateGroup: () -> Void

    var body: some View {
        NavigationStack {
            TerminalSelectionSheetContent(hasActions: hasActions) {
                if let grouping = projection.grouping {
                    GhosttyWindowGroupPicker(grouping: grouping, onShow: onShowGroup, onCreate: onCreateGroup)
                } else {
                    TerminalSelectionSheetContextLabel(
                        text: "\(sessionName) · \(projection.windows.count) \((projection.windows.count == 1 ? topLevelNoun.singular : topLevelNoun.plural).lowercased())"
                    )
                }
            } content: {
                Group {
                    if let session {
                        // The grid takes the sheet's height, which a sheet with more windows than it
                        // shows can be pulled taller.
                        ScrollViewReader { scroll in
                            ScrollView(showsIndicators: false) {
                                GhosttyWindowPreviewGrid(
                                    session: session,
                                    projection: projection,
                                    topLevelNoun: topLevelNoun,
                                    terminalBackground: terminalBackground,
                                    terminalSeparator: terminalSeparator,
                                    layout: layout,
                                    onSelect: select,
                                    onClose: closeAction
                                )
                            }
                            .contentMargins(
                                .horizontal,
                                TerminalSelectionSheetLayout.horizontalContentPadding,
                                for: .scrollContent
                            )
                            .terminalSelectionSheetScrollFades()
                            // The current window stays in view as the sheet takes its height, until
                            // the grid is scrolled by hand.
                            .onScrollPhaseChange { _, phase in
                                if phase == .interacting { keepsCurrentWindowInView = false }
                            }
                            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                                geometry.containerSize.height
                            } action: { _, _ in
                                guard keepsCurrentWindowInView,
                                      let current = projection.windows.first(where: \.isSelected)
                                else { return }
                                scroll.scrollTo(current.id, anchor: .bottom)
                            }
                        }
                    } else {
                        GhosttyWindowRowList(
                            windows: projection.windows,
                            topLevelNoun: topLevelNoun,
                            onSelect: select,
                            onClose: closeAction,
                            onRename: rename
                        )
                        .frame(height: contentHeight)
                    }
                }
                .accessibilityIdentifier("terminal.windows.scroll")
            } actions: {
                if let onCreateWindow {
                    TerminalSelectionSheetActionButton(
                        title: "New \(topLevelNoun.singular)",
                        systemName: "plus",
                        accessibilityIdentifier: "terminal.window.new",
                        action: onCreateWindow
                    )
                }
            }
            .navigationTitle(topLevelNoun.plural)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        Haptic.tap()
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("Close \(topLevelNoun.plural)")
                    .accessibilityIdentifier("terminal.windows.close")
                }
            }
        }
        .onChange(of: projection.windows.map(\.id)) { _, newValue in
            removal.keep(among: newValue)
        }
        .ghosttyCloseQuestionAlert(closeQuestion)
        .terminalRenameAlert($renamePrompt, name: $renameName)
        .overlay(alignment: .bottom) {
            if let commandFailureMessage {
                GhosttySelectionSheetFailureBanner(message: commandFailureMessage)
                    .padding(.horizontal, 24)
                    .padding(.bottom, (hasActions ? TerminalSelectionSheetLayout.actionBarHeight : 0) + 20)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.18), value: commandFailureMessage)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("terminal.windows.sheet")
    }

    private func select(_ window: GhosttyWindowSelectionSheetRenderProjection.Window) {
        removal.end()
        Haptic.selection()
        onSelect(window.id)
    }

    /// Closing a window; nil when the session can't.
    private var closeAction: ((GhosttyWindowSelectionSheetRenderProjection.Window) -> Void)? {
        guard onRemoveWindow != nil else { return nil }
        return { window in close(window) }
    }

    /// Closes the window, after the question its backend asks first, if any.
    private func close(_ window: GhosttyWindowSelectionSheetRenderProjection.Window) {
        Haptic.warning()
        if let window = removal.remove(window.id, among: projection.windows) {
            onRemoveWindow?(window.id)
        }
    }

    private func rename(_ window: GhosttyWindowSelectionSheetRenderProjection.Window) {
        guard let field = window.renameField else { return }
        Haptic.tap()
        renameName = field.name
        renamePrompt = TerminalRenamePrompt(
            title: "Rename \(topLevelNoun.singular)", placeholder: field.placeholder, allowsEmpty: field.allowsEmpty
        ) { name in onRenameWindow(window.id, name) }
    }

    /// The window's removal asked about, else the close the backend's server asked about.
    private var closeQuestion: GhosttyCloseQuestion? {
        guard let window = removal.asked, let confirmation = window.closeConfirmation else { return askedCloseQuestion }
        return GhosttyCloseQuestion(
            confirmation: confirmation,
            confirmIdentifier: "terminal.window.remove.confirm.\(window.displayIndex)"
        ) { agreed in
            if agreed { onRemoveWindow?(window.id) }
            removal.end()
        }
    }
}

struct GhosttyPaneSelectionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var removal = GhosttyTileRemoval<GhosttyPaneSelectionSheetRenderProjection.Pane>()
    @State private var renamePrompt: TerminalRenamePrompt?
    @State private var renameName = ""

    let projection: GhosttyPaneSelectionSheetRenderProjection
    let topologySize: CGSize
    let commandFailureMessage: String?
    /// The close the backend's server asked about, which the sheet asks while it is open.
    let askedCloseQuestion: GhosttyCloseQuestion?
    /// Whether the session splits or zooms: a sheet for one that does neither has no row of actions, and gives its
    /// room to the map.
    let hasActions: Bool
    /// An action the session can't do is nil, and left out.
    let onSplitPane: (() -> Void)?
    let onStackPane: (() -> Void)?
    let onSetZoomed: ((Bool) -> Void)?
    let onSelect: (UUID) -> Void
    let onRemovePane: ((UUID) -> Void)?
    let onRenamePane: (UUID, String) -> Void
    var onFindPane: ((UUID) -> Void)? = nil

    /// Zoom, offered once there is another pane to zoom past.
    private var onZoom: ((Bool) -> Void)? {
        projection.paneCount > 1 ? onSetZoomed : nil
    }

    var body: some View {
        NavigationStack {
            TerminalSelectionSheetContent(
                context: "\(projection.paneCount) \(projection.paneCount == 1 ? "pane" : "panes")",
                hasActions: hasActions
            ) {
                panePicker
                    .padding(
                        .horizontal,
                        TerminalSelectionSheetLayout.horizontalContentPadding
                    )
            } actions: {
                if onSplitPane != nil || onStackPane != nil || onZoom != nil {
                    HStack(spacing: 0) {
                        if let onSplitPane {
                            GhosttyPaneSheetActionButton(
                                title: "Split",
                                systemName: "arrow.right",
                                accessibilityLabel: "Split right",
                                accessibilityIdentifier: "terminal.pane.split.right",
                                action: onSplitPane
                            )
                        }

                        if let onStackPane {
                            if onSplitPane != nil { GhosttyPaneSheetControlDivider() }

                            GhosttyPaneSheetActionButton(
                                title: "Split",
                                systemName: "arrow.down",
                                accessibilityLabel: "Split down",
                                accessibilityIdentifier: "terminal.pane.split.down",
                                action: onStackPane
                            )
                        }

                        if let onZoom {
                            if onSplitPane != nil || onStackPane != nil { GhosttyPaneSheetControlDivider() }

                            GhosttyPaneSheetZoomControl(
                                isOn: Binding(
                                    get: { projection.isServerZoomed },
                                    set: { zoomed in onZoom(zoomed) }
                                )
                            )
                        }
                    }
                    .frame(height: TerminalSelectionSheetLayout.actionBarHeight)
                    .terminalSelectionSheetControlGroupSurface()
                }
            }
            .navigationTitle("Panes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        Haptic.tap()
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("Close Panes")
                    .accessibilityIdentifier("terminal.panes.close")
                }
            }
        }
        .onChange(of: projection.panes.map(\.id)) { _, newValue in
            removal.keep(among: newValue)
        }
        .ghosttyCloseQuestionAlert(closeQuestion)
        .terminalRenameAlert($renamePrompt, name: $renameName)
        .overlay(alignment: .bottom) {
            if let commandFailureMessage {
                GhosttySelectionSheetFailureBanner(message: commandFailureMessage)
                    .padding(.horizontal, 24)
                    .padding(.bottom, (hasActions ? TerminalSelectionSheetLayout.actionBarHeight : 0) + 20)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.18), value: commandFailureMessage)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("terminal.panes.sheet")
    }

    private var panePicker: some View {
        GhosttyPaneTopologyDiagram(
            panes: projection.panes,
            selectedPaneID: projection.selectedPaneID,
            size: topologySize,
            onSelect: { paneID in
                Haptic.selection()
                removal.end()
                onSelect(paneID)
            },
            onClose: closeAction,
            onRename: rename,
            onClearName: { pane in onRenamePane(pane.id, "") },
            onFind: onFindPane
        )
        .frame(height: topologySize.height, alignment: .top)
    }

    /// Closing a pane; nil when the session can't.
    private var closeAction: ((GhosttyPaneSelectionSheetRenderProjection.Pane) -> Void)? {
        guard onRemovePane != nil else { return nil }
        return { pane in close(pane) }
    }

    private func close(_ pane: GhosttyPaneSelectionSheetRenderProjection.Pane) {
        Haptic.warning()
        if let pane = removal.remove(pane.id, among: projection.panes) { onRemovePane?(pane.id) }
    }

    private func rename(_ pane: GhosttyPaneSelectionSheetRenderProjection.Pane) {
        guard let field = pane.renameField else { return }
        Haptic.tap()
        renameName = field.name
        renamePrompt = TerminalRenamePrompt(title: "Rename Pane", placeholder: field.placeholder, allowsEmpty: true) { name in
            onRenamePane(pane.id, name)
        }
    }

    /// The pane's removal asked about, else the close the backend's server asked about.
    private var closeQuestion: GhosttyCloseQuestion? {
        guard let pane = removal.asked, let confirmation = pane.closeConfirmation else { return askedCloseQuestion }
        return GhosttyCloseQuestion(confirmation: confirmation, confirmIdentifier: "terminal.pane.remove.confirm") { agreed in
            if agreed { onRemovePane?(pane.id) }
            removal.end()
        }
    }
}

/// The windows as a grid of previews of their focused panes. A long press on a tile offers its removal.
private struct GhosttyWindowPreviewGrid: View {
    @Environment(\.displayScale) private var displayScale
    @ObservedObject var session: GhosttyPanePreviewSession

    let projection: GhosttyWindowSelectionSheetRenderProjection
    let topLevelNoun: GhosttyTopLevelNoun
    let terminalBackground: Color
    let terminalSeparator: Color
    let layout: PanePreviewLayout.Metrics
    let onSelect: (GhosttyWindowSelectionSheetRenderProjection.Window) -> Void
    /// Nil when the session can't close a window, and left out.
    let onClose: ((GhosttyWindowSelectionSheetRenderProjection.Window) -> Void)?

    var body: some View {
        LazyVGrid(
            columns: Array(
                repeating: GridItem(.fixed(layout.tilePointSize.width), spacing: layout.gridSpacing),
                count: layout.columnCount
            ),
            alignment: .center,
            spacing: layout.rowSpacing
        ) {
            ForEach(projection.windows) { window in
                Button {
                    onSelect(window)
                } label: {
                    GhosttyWindowSelectionTile(
                        topLevelNoun: topLevelNoun,
                        displayIndex: window.displayIndex,
                        displayName: window.displayName,
                        totalCount: window.totalCount,
                        paneCount: window.paneCount,
                        isSelected: window.isSelected,
                        agentStatus: window.agentStatus,
                        previewState: window.focusedPreviewPaneID.flatMap { pane in
                            projection.previewLeafIDs.contains(pane) ? session.imagesByPaneID[pane] : .failed
                        },
                        terminalBackground: terminalBackground,
                        terminalSeparator: terminalSeparator,
                        layout: layout
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("terminal.window.tile.\(window.displayIndex)")
                .contextMenu {
                    if let onClose {
                        Button(role: .destructive) {
                            onClose(window)
                        } label: {
                            Label("Close", systemImage: "xmark")
                        }
                        .accessibilityIdentifier("terminal.window.remove.\(window.displayIndex)")
                    }
                }
                .frame(width: layout.tilePointSize.width, height: layout.tilePointSize.height)
                .accessibilityActions {
                    if let onClose { Button("Close \(topLevelNoun.singular)") { onClose(window) } }
                }
            }

        }
        .frame(maxWidth: .infinity, alignment: .top)
        .onAppear {
            session.reconcile(leafIDs: projection.previewLeafIDs)
            session.present(pixelBudget: pixelBudget)
            GhosttyRuntimeTrace.perf("panePreview.presentation activate kind=windows")
        }
        .onChange(of: projection.previewLeafIDs) { _, newValue in
            session.reconcile(leafIDs: newValue)
        }
        .onChange(of: pixelBudget) { _, newValue in
            session.present(pixelBudget: newValue)
        }
    }

    /// The size the tiles draw their previews at, which is the size the previews are captured at.
    private var pixelBudget: GhosttyPanePreviewSession.PixelBudget {
        PanePreviewLayout.windowPhysicalPixelBudget(metrics: layout, scale: displayScale)
    }
}

/// A tile that a selection sheet's long-press can remove.
protocol GhosttyRemovableTile: Identifiable where ID == UUID {
    /// What closing the tile asks the user first; nil when it closes at once.
    var closeConfirmation: GhosttyCloseConfirmation? { get }
}

extension GhosttyWindowSelectionSheetRenderProjection.Window: GhosttyRemovableTile {}
extension GhosttyPaneSelectionSheetRenderProjection.Pane: GhosttyRemovableTile {}

/// A selection sheet's pending close question. The backend remains responsible for the actual close.
struct GhosttyTileRemoval<Tile: GhosttyRemovableTile> {
    private(set) var asked: Tile?

    /// Returns the tile when it closes at once; otherwise retain its confirmation until answered.
    mutating func remove(_ id: UUID, among tiles: [Tile]) -> Tile? {
        guard let tile = tiles.first(where: { $0.id == id }) else { return nil }
        guard tile.closeConfirmation != nil else { return tile }
        asked = tile
        return nil
    }

    mutating func keep(among ids: [UUID]) {
        if let id = asked?.id, !ids.contains(id) { asked = nil }
    }

    mutating func end() { asked = nil }
}

/// A close the user is asked to confirm, and what their answer does.
struct GhosttyCloseQuestion {
    let confirmation: GhosttyCloseConfirmation
    let confirmIdentifier: String
    /// Hears the answer once, from the alert's button tapped (`ghosttyCloseAlert`).
    let answer: (Bool) -> Void
}

/// What a close's alert says: its question, with the button that closes, or why a close didn't happen.
struct GhosttyCloseAlert: Equatable {
    let title: String
    /// What happens, or why not; empty when there is nothing more to say than the title.
    let message: String
    /// The destructive button's title, for a question; a failure has OK alone.
    let action: String?
    let confirmIdentifier: String
}

extension GhosttyCloseAlert {
    init(_ confirmation: GhosttyCloseConfirmation, confirmIdentifier: String) {
        self.init(
            title: confirmation.title,
            message: confirmation.message,
            action: confirmation.action,
            confirmIdentifier: confirmIdentifier
        )
    }
}

/// The native rename alert's presentation. Its caller owns the text until the alert is dismissed.
struct TerminalRenamePrompt {
    let title: String
    let placeholder: String
    let allowsEmpty: Bool
    let save: (String) -> Void
}

extension View {
    func terminalRenameAlert(_ prompt: Binding<TerminalRenamePrompt?>, name: Binding<String>) -> some View {
        alert(
            prompt.wrappedValue?.title ?? "",
            isPresented: Binding(
                get: { prompt.wrappedValue != nil },
                set: { if !$0 { prompt.wrappedValue = nil } }
            ),
            presenting: prompt.wrappedValue
        ) { prompt in
            TextField(prompt.placeholder, text: name)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityLabel("Name")
                .accessibilityIdentifier("terminal.rename.name")
            Button("Cancel", role: .cancel) {}
            Button("Save") { prompt.save(name.wrappedValue) }
                .disabled(!prompt.allowsEmpty && name.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("terminal.rename.save")
        }
    }

    /// The selection sheets' question before a close, in its backend's words, in the alert every close is asked with.
    func ghosttyCloseQuestionAlert(_ question: GhosttyCloseQuestion?) -> some View {
        ghosttyCloseAlert(question.map { GhosttyCloseAlert($0.confirmation, confirmIdentifier: $0.confirmIdentifier) }) {
            question?.answer($0)
        }
    }

    /// A close's question, the same alert wherever it is asked: a session's Tabs and Panes sheets, and Delete from
    /// every list (`sessionDeleteAlert`). An alert sits in the middle of the screen whatever it comes from, leaves what
    /// it asks about in view, and has Cancel. `answer` hears whether the person agreed, and that a failure was read,
    /// once, from the button tapped: every way out of an alert is one of its buttons, so the presentation's own
    /// dismissal, which can come before the button's action, answers nothing.
    func ghosttyCloseAlert(_ shown: GhosttyCloseAlert?, answer: @escaping (Bool) -> Void) -> some View {
        alert(
            shown?.title ?? "",
            isPresented: Binding(get: { shown != nil }, set: { _ in }),
            presenting: shown
        ) { shown in
            if let action = shown.action {
                Button("Cancel", role: .cancel) { answer(false) }
                Button(action, role: .destructive) { answer(true) }
                    .accessibilityIdentifier(shown.confirmIdentifier)
            } else {
                Button("OK", role: .cancel) { answer(false) }
            }
        } message: { shown in
            if !shown.message.isEmpty {
                Text(shown.message)
            }
        }
    }
}

/// A backend's groups of windows, as Herdr's workspaces: the most recent as capsules, and the rest behind
/// More, which shows the group it lists when that one is picked. A new group ends the capsules when they
/// all fit, and ends More's menu otherwise. The order follows the backend's recency, so it holds as groups
/// are added. Each group shows its most urgent agent's dot before its name.
private struct GhosttyWindowGroupPicker: View {
    @Environment(\.colorScheme) private var colorScheme

    let grouping: GhosttyWindowSelectionSheetRenderProjection.Grouping
    let onShow: (UUID) -> Void
    let onCreate: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            ForEach(Array(grouping.capsules.enumerated()), id: \.element.id) { index, group in
                let isShown = group.id == grouping.shownGroupID
                Button {
                    Haptic.selection()
                    onShow(group.id)
                } label: {
                    GhosttyWindowGroupCapsule(title: group.name, agentStatus: group.agentStatus, isShown: isShown)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(accessibilityName(of: group))
                .accessibilityAddTraits(isShown ? [.isSelected, .isButton] : .isButton)
                .accessibilityIdentifier("terminal.windows.group.\(index + 1)")
            }

            if grouping.overflow.isEmpty {
                newGroupCapsule
            } else {
                more
            }

            Spacer(minLength: 0)
        }
        .frame(height: TerminalSelectionSheetLayout.groupPickerHeight)
    }

    private var newGroupCapsule: some View {
        Button {
            Haptic.tap()
            onCreate()
        } label: {
            Image(systemName: "plus")
                .windowGroupCapsule(isShown: false)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("New \(grouping.noun.singular)")
        .accessibilityIdentifier("terminal.windows.group.new")
    }

    private var more: some View {
        let shownInMore = grouping.overflow.first { $0.id == grouping.shownGroupID }
        return Menu {
            // A toggle for each group, which a menu draws as a checkmark, not a picker: the group shown may be
            // a capsule, which the menu doesn't list.
            Section {
                ForEach(grouping.overflow) { group in
                    Toggle(
                        isOn: Binding(
                            get: { group.id == grouping.shownGroupID },
                            set: { isOn in if isOn { onShow(group.id) } }
                        )
                    ) {
                        if let status = group.agentStatus {
                            Label {
                                Text(group.name)
                            } icon: {
                                Image(uiImage: status.dotImage(for: colorScheme))
                            }
                            .accessibilityLabel("\(group.name), agent \(status.word)")
                        } else {
                            Text(group.name)
                        }
                    }
                }
            }

            Button {
                onCreate()
            } label: {
                Label("New \(grouping.noun.singular)", systemImage: "plus")
            }
            .accessibilityIdentifier("terminal.windows.group.new")
        } label: {
            GhosttyWindowGroupCapsule(
                title: shownInMore?.name ?? "More",
                agentStatus: shownInMore?.agentStatus,
                isShown: shownInMore != nil,
                showsMenuIndicator: true
            )
        }
        // Top to bottom in the groups' order, as the Sessions list has them, then a new group, whichever way
        // the menu opens.
        .menuOrder(.fixed)
        .accessibilityLabel(
            shownInMore.map { "\(accessibilityName(of: $0)), more \(grouping.noun.plural.lowercased())" }
                ?? "More \(grouping.noun.plural.lowercased())"
        )
        .accessibilityIdentifier("terminal.windows.group.more")
    }

    private func accessibilityName(of group: GhosttyWindowSelectionSheetRenderProjection.Grouping.Group) -> String {
        let agent = group.agentStatus.map { ", agent \($0.word)" } ?? ""
        return "\(grouping.noun.singular) \(group.name)\(agent)"
    }
}

private struct GhosttyWindowGroupCapsule: View {
    @Environment(\.colorScheme) private var colorScheme

    let title: String
    let agentStatus: TerminalAgentStatus?
    let isShown: Bool
    var showsMenuIndicator = false

    var body: some View {
        HStack(spacing: 5) {
            if let agentStatus {
                TerminalAgentDot(status: agentStatus)
                    // A shown capsule is filled in the opposite appearance's colours.
                    .environment(\.colorScheme, isShown ? (colorScheme == .dark ? .light : .dark) : colorScheme)
            }

            Text(title)
                .lineLimit(1)
                .truncationMode(.tail)

            if showsMenuIndicator {
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.bold))
                    .accessibilityHidden(true)
            }
        }
        .windowGroupCapsule(isShown: isShown)
    }
}

private extension View {
    /// The group picker's capsule: a shown group's is filled in the opposite appearance.
    func windowGroupCapsule(isShown: Bool) -> some View {
        font(.subheadline.weight(.semibold))
            .foregroundStyle(isShown ? Color(uiColor: .systemBackground) : TerminalSelectionSheetPalette.primary)
            .padding(.horizontal, 14)
            .frame(height: TerminalSelectionSheetLayout.groupPickerHeight)
            .background(
                isShown ? TerminalSelectionSheetPalette.primary : TerminalSelectionSheetPalette.controlFill,
                in: Capsule()
            )
            .contentShape(Capsule())
    }
}

struct GhosttySelectionSheetFailureBanner: View {
    let message: String
    var accessibilityIdentifier = "terminal.selection.failure"

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color(uiColor: .systemRed))
                .accessibilityHidden(true)

            Text(message)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(TerminalSelectionSheetPalette.primary)
                .lineLimit(2)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: Capsule())
        .overlay {
            Capsule().strokeBorder(TerminalSelectionSheetPalette.stroke, lineWidth: 0.75)
        }
        .shadow(color: Color.black.opacity(0.18), radius: 12, y: 7)
        .accessibilityIdentifier(accessibilityIdentifier)
    }
}

/// A window as a picture of its focused pane over a caption: its number, its agent's state, its name
/// and, when it is split, how many panes it has.
private struct GhosttyWindowSelectionTile: View {
    let topLevelNoun: GhosttyTopLevelNoun
    let displayIndex: Int
    let displayName: String
    let totalCount: Int
    let paneCount: Int
    let isSelected: Bool
    let agentStatus: TerminalAgentStatus?
    let previewState: GhosttyPanePreviewSession.PreviewState?
    let terminalBackground: Color
    let terminalSeparator: Color
    let layout: PanePreviewLayout.Metrics

    private static let pictureShape = RoundedRectangle(cornerRadius: 12, style: .continuous)

    var body: some View {
        VStack(spacing: PanePreviewLayout.pictureToCaptionSpacing) {
            picture
            caption
        }
        .frame(
            width: layout.tilePointSize.width,
            height: layout.tilePointSize.height,
            alignment: .top
        )
        .contentShape(Self.pictureShape)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(previewState.accessibilityValue)
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
    }

    private var picture: some View {
        ZStack(alignment: .topLeading) {
            terminalBackground

            switch previewState {
            case .ready(let preview):
                GhosttyWindowPreviewPicture(preview: preview, separator: terminalSeparator)
                    .padding(PanePreviewLayout.pictureInset)
                    .transition(.opacity)

            case .failed:
                Image(systemName: "apple.terminal")
                    .font(.system(size: 22, weight: .regular))
                    .foregroundStyle(TerminalSelectionSheetPalette.tertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

            case .pending, .none:
                EmptyView()
            }
        }
        .frame(
            width: layout.picturePointSize.width,
            height: layout.picturePointSize.height,
            alignment: .topLeading
        )
        .clipShape(Self.pictureShape)
        .overlay {
            Self.pictureShape.strokeBorder(
                isSelected ? RemuxAccent.fill : TerminalSelectionSheetPalette.stroke,
                lineWidth: isSelected ? 2 : 1
            )
        }
        .animation(.easeOut(duration: 0.18), value: previewState.isReady)
    }

    private var caption: some View {
        HStack(spacing: 6) {
            GhosttyWindowIndexBadge(displayIndex: displayIndex)

            if let agentStatus {
                TerminalAgentDot(status: agentStatus)
            }

            // A long name keeps both its ends, where window names differ.
            Text(displayName.isEmpty ? "\(topLevelNoun.singular) \(displayIndex)" : displayName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(TerminalSelectionSheetPalette.primary)
                .truncationMode(.middle)

            if paneCount > 1 {
                Text("\(paneCount) panes")
                    .font(.system(size: 12))
                    .foregroundStyle(TerminalSelectionSheetPalette.secondary)
                    .layoutPriority(1)
            }

            Spacer(minLength: 0)
        }
        .lineLimit(1)
        .frame(height: PanePreviewLayout.captionHeight)
    }

    private var accessibilityLabel: String {
        let paneText = "\(paneCount) \(paneCount == 1 ? "pane" : "panes")"
        let positional = "\(topLevelNoun.singular) \(displayIndex) of \(totalCount)"
        let named = displayName.isEmpty ? positional : "\(positional), \(displayName)"
        let agent = agentStatus.map { ", agent \($0.word)" } ?? ""
        if isSelected {
            return "\(named), \(paneText)\(agent), active"
        }
        return "\(named), \(paneText)\(agent)"
    }
}

/// A window's number, as tmux counts it, filled for the current window.
/// A window's preview as the window has it: each pane's own pixels, scaled once, as they are drawn,
/// and the lines between panes.
private struct GhosttyWindowPreviewPicture: View {
    @Environment(\.displayScale) private var displayScale

    let preview: GhosttyPanePreviewSession.Preview
    let separator: Color

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(preview.panes.indices, id: \.self) { index in
                Image(uiImage: preview.panes[index].image)
                    .offset(x: preview.panes[index].origin.x, y: preview.panes[index].origin.y)
            }
            Path { path in
                for line in preview.separators {
                    path.move(to: line.start)
                    path.addLine(to: line.end)
                }
            }
            .stroke(separator, lineWidth: 1 / max(displayScale, 1))
        }
        .frame(width: preview.size.width, height: preview.size.height, alignment: .topLeading)
    }
}

/// A window's number. The ring around the picture alone marks the current window.
private struct GhosttyWindowIndexBadge: View {
    let displayIndex: Int

    var body: some View {
        Text("\(displayIndex)")
            .font(.system(size: 12, weight: .bold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(TerminalSelectionSheetPalette.primary)
            .padding(.horizontal, 5)
            .frame(minWidth: PanePreviewLayout.captionHeight)
            .frame(height: PanePreviewLayout.captionHeight)
            .background(
                TerminalSelectionSheetPalette.controlFill,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
    }
}

private struct GhosttyPaneTopologyDiagram: View {
    @Environment(\.colorScheme) private var colorScheme

    static let contentInset: CGFloat = 6
    private static let outerCornerRadius: CGFloat = 12
    private static let tileInset: CGFloat = 2

    let panes: [GhosttyPaneSelectionSheetRenderProjection.Pane]
    let selectedPaneID: UUID?
    let size: CGSize
    let onSelect: (UUID) -> Void
    /// Nil when the session can't close a pane, and left out.
    let onClose: ((GhosttyPaneSelectionSheetRenderProjection.Pane) -> Void)?
    let onRename: (GhosttyPaneSelectionSheetRenderProjection.Pane) -> Void
    let onClearName: (GhosttyPaneSelectionSheetRenderProjection.Pane) -> Void
    var onFind: ((UUID) -> Void)? = nil

    static func contentSize(for outerSize: CGSize) -> CGSize {
        CGSize(
            width: max(1, outerSize.width - contentInset * 2),
            height: max(1, outerSize.height - contentInset * 2)
        )
    }

    private var layout: PaneTopologyLayout.Frames? {
        let topologyPanes = panes.compactMap { pane in
            pane.frame.map { PaneTopologyLayout.Pane(id: pane.id, frame: $0) }
        }
        guard topologyPanes.count == panes.count else { return nil }
        return PaneTopologyLayout.frames(
            panes: topologyPanes,
            size: Self.contentSize(for: size)
        )
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let layout {
                ForEach(panes) { pane in
                    if let frame = layout.frame(for: pane.id) {
                        let tile = frame.insetBy(dx: Self.tileInset, dy: Self.tileInset)
                        paneTile(for: pane, size: tile.size)
                            .position(x: tile.midX, y: tile.midY)
                    }
                }
            }
        }
        .frame(width: Self.contentSize(for: size).width, height: Self.contentSize(for: size).height)
        .padding(Self.contentInset)
        .frame(width: size.width, height: size.height)
        .background(wellFill, in: RoundedRectangle(cornerRadius: Self.outerCornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Self.outerCornerRadius, style: .continuous)
                .strokeBorder(TerminalSelectionSheetPalette.stroke, lineWidth: 1)
        }
    }

    /// The panes sit lifted from a well: in the light look as in the dark one, a pane is lighter than
    /// what it sits in.
    private var wellFill: Color {
        colorScheme == .dark ? Color.black.opacity(0.18) : Color.black.opacity(0.06)
    }

    private var paneFill: Color {
        colorScheme == .dark ? TerminalSelectionSheetPalette.row.opacity(0.84) : Color.white.opacity(0.6)
    }

    private func paneTile(
        for pane: GhosttyPaneSelectionSheetRenderProjection.Pane,
        size: CGSize
    ) -> some View {
        let selected = pane.id == selectedPaneID
        let radius = max(1, min(6, min(size.width, size.height) * 0.18))

        return Button {
            onSelect(pane.id)
        } label: {
            paneLabel(for: pane, size: size)
        }
        .buttonStyle(.plain)
        .contextMenu {
            if let onFind {
                Button { onFind(pane.id) } label: { Label("Find in pane", systemImage: "magnifyingglass") }
                    .accessibilityIdentifier("terminal.pane.find.\(pane.id.uuidString)")
            }
            if let field = pane.renameField {
                Button {
                    onRename(pane)
                } label: {
                    Label("Rename", systemImage: "pencil")
                }
                .accessibilityIdentifier("terminal.pane.rename.\(pane.id.uuidString)")
                if !field.name.isEmpty {
                    Button {
                        onClearName(pane)
                    } label: {
                        Label("Clear Name", systemImage: "eraser")
                    }
                    .accessibilityIdentifier("terminal.pane.clear-name.\(pane.id.uuidString)")
                }
            }
            if let onClose {
                Button(role: .destructive) {
                    onClose(pane)
                } label: {
                    Label("Close", systemImage: "xmark")
                }
                .accessibilityIdentifier("terminal.pane.remove.\(pane.id.uuidString)")
            }
        }
        .accessibilityIdentifier("terminal.pane.tile.\(pane.id.uuidString)")
        .accessibilityLabel(accessibilityLabel(for: pane))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityActions {
            if let onFind { Button("Find in pane") { onFind(pane.id) } }
            if let field = pane.renameField {
                Button("Rename Pane") { onRename(pane) }
                if !field.name.isEmpty { Button("Clear Name") { onClearName(pane) } }
            }
            if let onClose { Button("Close Pane") { onClose(pane) } }
        }
        .frame(width: size.width, height: size.height)
        .background(
            selected ? RemuxAccent.selectedFill : .clear,
            in: RoundedRectangle(cornerRadius: radius, style: .continuous)
        )
        .background(paneFill, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(
                    selected ? RemuxAccent.fill : TerminalSelectionSheetPalette.stroke,
                    lineWidth: selected ? 2 : 1
                )
        }
    }

    private func directoryName(
        _ pane: GhosttyPaneSelectionSheetRenderProjection.Pane
    ) -> String {
        pane.currentPath.isEmpty ? "—" : GhosttyPaneSelectionSheetRenderProjection.Pane.folderName(pane.currentPath)
    }

    private func paneLabel(
        for pane: GhosttyPaneSelectionSheetRenderProjection.Pane,
        size: CGSize
    ) -> some View {
        // A pane's folder over its program; a pane without a folder is named by its program alone.
        let hasFolder = !pane.currentPath.isEmpty
        return VStack(spacing: 2) {
            Text(pane.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(TerminalSelectionSheetPalette.primary)
                .lineLimit(1)
                .truncationMode(.middle)

            if hasFolder {
                Text(commandName(for: pane))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(TerminalSelectionSheetPalette.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            if let agent = pane.agent {
                TerminalAgentStateLine(state: agent)
            }
        }
        .multilineTextAlignment(.center)
        .frame(width: max(0, size.width - 16))
        .frame(width: size.width, height: size.height, alignment: .center)
        .clipped()
        .contentShape(Rectangle())
    }

    private func commandName(
        for pane: GhosttyPaneSelectionSheetRenderProjection.Pane
    ) -> String {
        pane.currentCommand.isEmpty ? "—" : pane.currentCommand
    }

    private func accessibilityLabel(
        for pane: GhosttyPaneSelectionSheetRenderProjection.Pane
    ) -> String {
        let label = "\(directoryName(pane)), \(commandName(for: pane))"
        guard let agent = pane.agent else { return label }
        return "\(label), \(agent.word)"
    }
}

private struct GhosttyPaneSheetActionButton: View {
    let title: String
    let systemName: String
    let accessibilityLabel: String
    let accessibilityIdentifier: String
    let action: (() -> Void)?

    var body: some View {
        Button {
            Haptic.tap()
            action?()
        } label: {
            HStack(spacing: 6) {
                Text(title)
                Image(systemName: systemName)
            }
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(TerminalSelectionSheetPalette.primary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .buttonStyle(GhosttyPaneSheetActionButtonStyle(isEnabled: action != nil))
        .frame(maxWidth: .infinity)
        .frame(height: TerminalSelectionSheetLayout.actionBarHeight)
        .contentShape(Rectangle())
        .disabled(action == nil)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier(accessibilityIdentifier)
    }
}

private struct GhosttyPaneSheetActionButtonStyle: ButtonStyle {
    let isEnabled: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                configuration.isPressed && isEnabled
                    ? TerminalSelectionSheetPalette.controlPressedFill
                    : Color.clear
            )
            .opacity(isEnabled ? 1 : 0.45)
    }
}

private struct GhosttyPaneSheetZoomControl: View {
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            Text("Zoom")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(TerminalSelectionSheetPalette.primary)
                .lineLimit(1)
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .tint(RemuxAccent.fill)
        .padding(.horizontal, 11)
        .frame(height: TerminalSelectionSheetLayout.actionBarHeight)
        .fixedSize(horizontal: true, vertical: false)
        .layoutPriority(1)
        .accessibilityLabel("Zoom")
        .accessibilityIdentifier("terminal.pane.zoom")
    }
}

private struct GhosttyPaneSheetControlDivider: View {
    var body: some View {
        Rectangle()
            .fill(TerminalSelectionSheetPalette.stroke)
            .frame(width: 0.75, height: 24)
            .accessibilityHidden(true)
    }
}

private extension Optional where Wrapped == GhosttyPanePreviewSession.PreviewState {
    var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    var accessibilityValue: String {
        switch self {
        case .ready:
            "Preview ready"
        case .failed:
            "Preview unavailable"
        case .pending, .none:
            "Preview loading"
        }
    }
}
