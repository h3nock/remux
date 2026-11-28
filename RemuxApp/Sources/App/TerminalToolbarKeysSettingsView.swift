import SwiftUI

/// Settings › Toolbar Keys: the toolbar's pages as rows of keys drawn as the toolbar draws them. Tapping a key opens a
/// panel of every key it can hold, and a choice applies at once; the pages stay in reach behind the panel, so another
/// key can be picked without closing it.
struct TerminalToolbarKeysSettingsView: View {
    @Binding var toolbarKeys: TerminalToolbarKeys
    let shortcutStore: ShortcutStore

    @State private var editingSlot: TerminalToolbarKeySlot?
    @State private var isConfirmingReset = false
    @State private var showsShortcuts = false
    @State private var panelHeight: CGFloat = 0
    /// Where each page's row and the panel's top edge sit on screen, to keep the page being edited clear of the panel.
    @State private var pageBottoms: [Int: CGFloat] = [:]
    @State private var panelTop: CGFloat = .infinity

    var body: some View {
        ScrollViewReader { proxy in
            form
                .onChange(of: editingSlot) { revealEditedPage(proxy) }
                .onChange(of: panelTop) { revealEditedPage(proxy) }
        }
    }

    private var form: some View {
        Form {
            ForEach(toolbarKeys.pages.indices, id: \.self) { page in
                Section {
                    pageRow(page)
                        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { pageBottoms[page] = $0 }
                } header: {
                    Text("Page \(page + 1)")
                } footer: {
                    if page == toolbarKeys.pages.count - 1 {
                        Text("Tap a key to change it. On the toolbar, swipe the keys to switch pages, and touch and hold a page’s first key to open Shortcuts.")
                    }
                }
                .id(page)
            }

            if toolbarKeys != .default {
                Section {
                    Button("Reset to Defaults") {
                        isConfirmingReset = true
                    }
                    .accessibilityIdentifier("settings.toolbar-keys.reset")
                }
            }
        }
        .contentMargins(.bottom, editingSlot == nil ? 0 : panelHeight, for: .scrollContent)
        .navigationTitle("Toolbar Keys")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("settings.toolbar-keys.form")
        .alert("Reset Toolbar Keys?", isPresented: $isConfirmingReset) {
            Button("Cancel", role: .cancel) {}
            Button("Reset", role: .destructive) {
                editingSlot = nil
                toolbarKeys = .default
            }
        } message: {
            Text("Every key goes back to its default.")
        }
        .sheet(isPresented: isPanelPresented) {
            if let editingSlot {
                TerminalToolbarKeyPanel(
                    slot: editingSlot,
                    key: binding(for: editingSlot),
                    onShowShortcuts: showShortcuts,
                    onHeightChange: { panelHeight = $0 },
                    onTopChange: { panelTop = $0 }
                )
                .presentationDetents([.height(max(panelHeight, 1))])
                .presentationBackgroundInteraction(.enabled)
                .presentationDragIndicator(.visible)
                .presentationContentInteraction(.scrolls)
            }
        }
        .navigationDestination(isPresented: $showsShortcuts) {
            ShortcutsSettingsView(store: shortcutStore)
        }
    }

    private var isPanelPresented: Binding<Bool> {
        Binding(
            get: { editingSlot != nil },
            set: { if !$0 { editingSlot = nil } }
        )
    }

    /// The page's three keys share the row as a segmented control's segments share its track: each takes an equal
    /// cell set in by the same gap from the row's edges and from its neighbours, so the cell being edited is outlined
    /// clear of everything around it.
    private func pageRow(_ page: Int) -> some View {
        HStack(alignment: .top, spacing: TerminalToolbarKeyCardMetrics.inset) {
            ForEach(TerminalToolbarKeySlot.Position.allCases, id: \.self) { position in
                let slot = TerminalToolbarKeySlot(page: page, position: position)
                TerminalToolbarKeyCard(
                    key: toolbarKeys[page: page][keyPath: position.keyPath],
                    isEditing: editingSlot == slot
                ) {
                    editingSlot = slot
                }
                .accessibilityLabel("Page \(page + 1), \(position.title)")
                .accessibilityIdentifier("settings.toolbar-keys.slot.\(slot.index)")
            }
        }
        .padding(TerminalToolbarKeyCardMetrics.inset)
        .listRowInsets(EdgeInsets())
    }

    private func binding(for slot: TerminalToolbarKeySlot) -> Binding<TerminalToolbarKey> {
        Binding(
            get: { toolbarKeys[page: slot.page][keyPath: slot.position.keyPath] },
            set: { toolbarKeys[page: slot.page][keyPath: slot.position.keyPath] = $0 }
        )
    }

    private func showShortcuts() {
        editingSlot = nil
        showsShortcuts = true
    }

    /// A page the panel would cover scrolls up to the top, as a form scrolls a field clear of the keyboard.
    private func revealEditedPage(_ proxy: ScrollViewProxy) {
        guard let editingSlot, let bottom = pageBottoms[editingSlot.page], bottom > panelTop else { return }
        withAnimation {
            proxy.scrollTo(editingSlot.page, anchor: .top)
        }
    }
}

/// One key on one page.
struct TerminalToolbarKeySlot: Hashable {
    enum Position: CaseIterable {
        case first, second, third

        var title: String {
            switch self {
            case .first: "First Key"
            case .second: "Second Key"
            case .third: "Third Key"
            }
        }

        var keyPath: WritableKeyPath<TerminalToolbarKeyPage, TerminalToolbarKey> {
            switch self {
            case .first: \.first
            case .second: \.second
            case .third: \.third
            }
        }
    }

    let page: Int
    let position: Position

    /// Slots are numbered across pages, as the toolbar numbers its keys.
    var index: Int {
        page * Position.allCases.count + (Position.allCases.firstIndex(of: position) ?? 0)
    }
}

/// A page row's cells. A grouped row's corners measure 26 pt on iOS 26 and are 10 pt before it; a cell's corners are
/// that less the inset, so a cell against the row's end follows its corner at an even distance.
private enum TerminalToolbarKeyCardMetrics {
    static let inset: CGFloat = 4

    static var cornerRadius: CGFloat {
        if #available(iOS 26.0, *) {
            26 - inset
        } else {
            10 - inset
        }
    }

    static var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }

    /// The key drawn as on the toolbar, a quarter larger so it reads at Settings' scale.
    static let label = TerminalToolbarKeyLabelMetrics.toolbar(scaledBy: 1.25)
    /// Room for the tallest label, so every key's drawing sits on the same line.
    static let labelHeight: CGFloat = 26
}

/// A key as the toolbar draws it, over its name.
private struct TerminalToolbarKeyCard: View {
    let key: TerminalToolbarKey
    let isEditing: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                TerminalToolbarKeyLabelView(label: key.toolbarLabel, metrics: TerminalToolbarKeyCardMetrics.label)
                    .foregroundStyle(.primary)
                    .frame(height: TerminalToolbarKeyCardMetrics.labelHeight)
                Text(key.name)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .buttonStyle(TerminalToolbarKeyCardStyle(isEditing: isEditing))
        .accessibilityValue(key.spokenName)
        .accessibilityAddTraits(isEditing ? .isSelected : [])
        .accessibilityHint("Opens the keys this key can be.")
    }
}

/// A pressed cell takes the fill a pressed list row takes; the cell being edited is outlined on its own edge.
private struct TerminalToolbarKeyCardStyle: ButtonStyle {
    let isEditing: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                if configuration.isPressed {
                    TerminalToolbarKeyCardMetrics.shape.fill(.fill)
                }
            }
            .overlay {
                if isEditing {
                    TerminalToolbarKeyCardMetrics.shape.strokeBorder(Color.accentColor, lineWidth: 2)
                }
            }
            .contentShape(TerminalToolbarKeyCardMetrics.shape)
    }
}

/// The keys one slot can hold, a set at a time as a segmented control picks: single keys, Ctrl, Alt or Shift held with
/// a second key, or one typed character. A choice applies at once and stays shown, so the slot can be changed again.
private struct TerminalToolbarKeyPanel: View {
    enum KeySet: Hashable, CaseIterable {
        case keys
        case control
        case alt
        case shift
        case character

        var title: String {
            switch self {
            case .keys: "Keys"
            case .control: "Ctrl +"
            case .alt: "Alt +"
            case .shift: "Shift +"
            case .character: "Character"
            }
        }

        var modifier: TerminalToolbarModifier? {
            switch self {
            case .control: .control
            case .alt: .alt
            case .shift: .shift
            case .keys, .character: nil
            }
        }

        /// The set a key is found in.
        init(holding key: TerminalToolbarKey) {
            switch key {
            case .combo(.shift, .tab), .modifier, .key: self = .keys
            case .combo(.control, _), .letter(.control, _): self = .control
            case .combo(.alt, _), .letter(.alt, _), .letter(.altShift, _): self = .alt
            case .combo(.shift, _): self = .shift
            case .character: self = .character
            }
        }
    }

    let slot: TerminalToolbarKeySlot
    @Binding var key: TerminalToolbarKey
    let onShowShortcuts: () -> Void
    let onHeightChange: (CGFloat) -> Void
    let onTopChange: (CGFloat) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var keySet: KeySet = .keys
    @State private var capitals = false

    var body: some View {
        NavigationStack {
            TerminalToolbarKeyPanelPage(onHeightChange: onHeightChange) {
                VStack(alignment: .leading, spacing: 14) {
                    Picker("Keys to choose from", selection: $keySet) {
                        ForEach(KeySet.allCases, id: \.self) { set in
                            Text(set.title).tag(set)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("settings.toolbar-keys.sets")

                    // Every set takes the tallest set's room, so the panel keeps its height as the sets change.
                    ZStack(alignment: .topLeading) {
                        TerminalToolbarCombinationGrid(modifier: .alt, capitals: .constant(false), key: .constant(key))
                            .hidden()
                            .accessibilityHidden(true)
                        keySetContent
                    }

                    Text("For longer combinations or text, use [Shortcuts](remux-settings:shortcuts).")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .environment(\.openURL, OpenURLAction { _ in
                            onShowShortcuts()
                            return .handled
                        })
                }
            }
            .navigationTitle(slot.position.title, withSubtitle: "Page \(slot.page + 1)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    TerminalToolbarKeyPanelCloseButton { dismiss() }
                }
            }
        }
        .accessibilityIdentifier("settings.toolbar-keys.panel")
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { onTopChange($0) }
        .onAppear(perform: showSetHoldingKey)
        // Another key picked behind the panel opens at the set that key is in.
        .onChange(of: slot) { showSetHoldingKey() }
    }

    @ViewBuilder
    private var keySetContent: some View {
        switch keySet {
        case .keys:
            TerminalToolbarKeyGrid(rows: TerminalToolbarKey.panelRows, key: $key)
        case .control, .alt, .shift:
            if let modifier = keySet.modifier {
                TerminalToolbarCombinationGrid(modifier: modifier, capitals: $capitals, key: $key)
            }
        case .character:
            TerminalToolbarCharacterField(key: $key)
        }
    }

    private func showSetHoldingKey() {
        keySet = KeySet(holding: key)
        if case .letter(.altShift, _) = key {
            capitals = true
        } else {
            capitals = false
        }
    }
}

/// Single keys, as keyboard rows.
private struct TerminalToolbarKeyGrid: View {
    let rows: [[TerminalToolbarKey]]
    @Binding var key: TerminalToolbarKey

    var body: some View {
        Grid(horizontalSpacing: TerminalToolbarKeyTileMetrics.spacing, verticalSpacing: TerminalToolbarKeyTileMetrics.spacing) {
            ForEach(rows, id: \.self) { row in
                GridRow {
                    ForEach(row, id: \.self) { choice in
                        TerminalToolbarKeyTile(choice: choice, label: choice.toolbarLabel, key: $key)
                    }
                }
            }
        }
    }
}

/// A modifier held with a second key: Ctrl or Alt with Tab, Return, Delete, an arrow or a letter, Shift with the
/// first five. Tiles show only the second key; the set's name says the modifier. Alt's letters can be capitals, which
/// add Shift, as the keyboard's Shift key does.
private struct TerminalToolbarCombinationGrid: View {
    let modifier: TerminalToolbarModifier
    @Binding var capitals: Bool
    @Binding var key: TerminalToolbarKey

    /// The letters seven across, as wide as the row of keys above them.
    private static let letterRows: [[TerminalToolbarLetter]] = stride(from: 0, to: TerminalToolbarLetter.all.count, by: 7).map {
        Array(TerminalToolbarLetter.all[$0 ..< min($0 + 7, TerminalToolbarLetter.all.count)])
    }

    var body: some View {
        Grid(horizontalSpacing: TerminalToolbarKeyTileMetrics.spacing, verticalSpacing: TerminalToolbarKeyTileMetrics.spacing) {
            GridRow {
                ForEach(TerminalToolbarComboKey.allCases, id: \.self) { comboKey in
                    TerminalToolbarKeyTile(
                        choice: .combo(modifier, comboKey),
                        label: TerminalToolbarKey.key(comboKey.shortcutKey).toolbarLabel,
                        key: $key
                    )
                }
            }
            if let letterModifiers {
                ForEach(Self.letterRows, id: \.self) { row in
                    GridRow {
                        ForEach(row, id: \.self) { letter in
                            TerminalToolbarKeyTile(
                                choice: .letter(letterModifiers, letter),
                                label: .name(capitals ? letter.capital : letter.text),
                                key: $key
                            )
                        }
                        if row == Self.letterRows.last, modifier == .alt {
                            capitalsTile
                                .gridCellColumns(2)
                        }
                    }
                }
            }
        }
    }

    private var letterModifiers: TerminalToolbarLetterModifiers? {
        switch modifier {
        case .control: .control
        case .alt: capitals ? .altShift : .alt
        case .shift: nil
        }
    }

    private var capitalsTile: some View {
        Button {
            capitals.toggle()
        } label: {
            Image(systemName: capitals ? "shift.fill" : "shift")
                .font(.system(size: TerminalToolbarKeyLabelMetrics.keyboardKey.symbolSize, weight: .regular))
        }
        .buttonStyle(TerminalToolbarKeyTileStyle(isCurrent: false))
        .accessibilityLabel("Shift")
        .accessibilityValue(capitals ? "On" : "Off")
        .accessibilityHint("Shows the letters with Shift.")
        .accessibilityIdentifier("settings.toolbar-keys.capitals")
    }
}

/// One choice in a grid, drawn as a keyboard key.
private struct TerminalToolbarKeyTile: View {
    let choice: TerminalToolbarKey
    let label: TerminalToolbarKeyLabel
    @Binding var key: TerminalToolbarKey

    var body: some View {
        Button {
            key = choice
        } label: {
            TerminalToolbarKeyLabelView(label: label, metrics: .keyboardKey)
        }
        .buttonStyle(TerminalToolbarKeyTileStyle(isCurrent: key == choice))
        .accessibilityLabel(choice.spokenName)
        .accessibilityAddTraits(key == choice ? .isSelected : [])
        .accessibilityShowsLargeContentViewer {
            Text(choice.name)
        }
        .accessibilityIdentifier("settings.toolbar-keys.choice.\(choice.savedName)")
    }
}

/// One character the key types: a letter, digit or symbol, entered with the keyboard.
private struct TerminalToolbarCharacterField: View {
    @Binding var key: TerminalToolbarKey

    @State private var text = ""
    @State private var rejected = false
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Type a character", text: $text)
                .textFieldStyle(.roundedBorder)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($isFocused)
                .accessibilityIdentifier("settings.toolbar-keys.character.field")
            Text(rejected ? "A key types one letter, digit or symbol. For other text, use Shortcuts." : "The key types this character, as the keyboard would.")
                .font(.footnote)
                .foregroundStyle(rejected ? Color(uiColor: .systemRed) : .secondary)
        }
        .onAppear {
            text = key.characterText ?? ""
            isFocused = true
        }
        .onChange(of: text) { _, typed in
            // The last character typed is the key's. Anything else is refused: the field goes back to the key's
            // character, and the change that makes doesn't clear the refusal.
            let current = key.characterText ?? ""
            guard typed != current else { return }
            if typed.isEmpty {
                rejected = false
            } else if let last = typed.last, let character = TerminalToolbarCharacter(last) {
                rejected = false
                key = .character(character)
                text = character.text
            } else {
                rejected = true
                text = current
            }
        }
    }
}

/// A panel page: its content measured, so the panel's height follows what the page shows.
private struct TerminalToolbarKeyPanelPage<Content: View>: View {
    let onHeightChange: (CGFloat) -> Void
    @ViewBuilder let content: Content

    @State private var topInset: CGFloat = 0
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        ScrollView {
            content
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 12)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    contentHeight = height
                    report()
                }
        }
        .scrollBounceBehavior(.basedOnSize)
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { inset in
            topInset = inset
            report()
        }
        .onAppear(perform: report)
    }

    private func report() {
        guard contentHeight > 0 else { return }
        onHeightChange(contentHeight + topInset)
    }
}

/// The panel's tiles, sized as the iOS keyboard's keys: 45 pt tall with a 6 pt gap and the keys' corner radius.
private enum TerminalToolbarKeyTileMetrics {
    static let height: CGFloat = 45
    static let spacing: CGFloat = 6
    static let cornerRadius: CGFloat = 8.5

    static var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }
}

/// A keyboard key: the secondary system fill, which stands off the panel about as the keyboard's keys stand off the
/// keyboard, with the system fill laid over it while pressed. The current choice is outlined on the key's own edge.
private struct TerminalToolbarKeyTileStyle: ButtonStyle {
    let isCurrent: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity, minHeight: TerminalToolbarKeyTileMetrics.height)
            .background(TerminalToolbarKeyTileMetrics.shape.fill(.fill.secondary))
            .overlay {
                if configuration.isPressed {
                    TerminalToolbarKeyTileMetrics.shape.fill(.fill)
                }
            }
            .overlay {
                if isCurrent {
                    TerminalToolbarKeyTileMetrics.shape.strokeBorder(Color.accentColor, lineWidth: 2)
                }
            }
            .contentShape(TerminalToolbarKeyTileMetrics.shape)
    }
}

private struct TerminalToolbarKeyPanelCloseButton: View {
    let action: () -> Void

    var body: some View {
        if #available(iOS 26.0, *) {
            Button(role: .close, action: action)
                .accessibilityIdentifier("settings.toolbar-keys.panel.close")
        } else {
            Button("Done", action: action)
                .accessibilityIdentifier("settings.toolbar-keys.panel.close")
        }
    }
}

private extension TerminalToolbarKey {
    /// The panel's single keys, six to a row: the modifiers and the keys beside Escape, then Return, Delete and the
    /// arrows, then the rest.
    static let panelRows: [[Self]] = [
        [.control, .alt, .shift, .escape, .tab, .shiftTab],
        [.enter, .backspace, .arrowUp, .arrowDown, .arrowLeft, .arrowRight],
        [.delete, .home, .end, .pageUp, .pageDown],
    ]

    var characterText: String? {
        if case .character(let character) = self { return character.text }
        return nil
    }
}
