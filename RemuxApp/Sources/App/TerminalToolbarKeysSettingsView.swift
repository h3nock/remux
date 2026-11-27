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

    var body: some View {
        Form {
            ForEach(toolbarKeys.pages.indices, id: \.self) { page in
                Section {
                    pageRow(page)
                } header: {
                    pageHeader(page)
                } footer: {
                    if page == toolbarKeys.pages.count - 1 {
                        Text("Tap a key to change it. On the toolbar, swipe the keys to switch pages, and touch and hold a page’s first key to open Shortcuts.")
                    }
                }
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
                    onHeightChange: { panelHeight = $0 }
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

    private func pageHeader(_ page: Int) -> some View {
        HStack {
            Text("Page \(page + 1)")
            Spacer()
            TerminalToolbarPageDots(count: toolbarKeys.pages.count, current: page)
        }
    }

    private func pageRow(_ page: Int) -> some View {
        HStack(spacing: 0) {
            ForEach(TerminalToolbarKeySlot.Position.allCases, id: \.self) { position in
                let slot = TerminalToolbarKeySlot(page: page, position: position)
                if position != .first {
                    Divider()
                        .padding(.vertical, 10)
                }
                TerminalToolbarKeyCard(
                    key: toolbarKeys[page: page][keyPath: position.keyPath],
                    isSelected: editingSlot == slot
                ) {
                    editingSlot = slot
                }
                .accessibilityLabel("Page \(page + 1), \(position.title)")
                .accessibilityIdentifier("settings.toolbar-keys.slot.\(slot.index)")
            }
        }
        .listRowInsets(EdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6))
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

/// A key as the toolbar draws it, over its name.
private struct TerminalToolbarKeyCard: View {
    let key: TerminalToolbarKey
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                TerminalToolbarKeyLabelView(label: key.toolbarLabel, fontSize: GhosttyKeyboardChromeSizing.keyLabelFontSize)
                    .foregroundStyle(.primary)
                    .frame(height: 22)
                Text(key.name)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 56)
            .contentShape(Rectangle())
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                        .padding(.horizontal, 2)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityValue(key.spokenName)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint("Opens the keys this key can be.")
    }
}

/// Which page a row is, as the toolbar's own page dots show it.
private struct TerminalToolbarPageDots: View {
    let count: Int
    let current: Int

    var body: some View {
        HStack(spacing: GhosttyKeyboardChromeSizing.pageDotSpacing) {
            ForEach(0 ..< count, id: \.self) { index in
                Circle()
                    .fill(index == current ? Color.primary : Color.secondary.opacity(0.5))
                    .frame(width: GhosttyKeyboardChromeSizing.pageDotSize, height: GhosttyKeyboardChromeSizing.pageDotSize)
            }
        }
        .accessibilityHidden(true)
    }
}

/// The keys one slot can hold: single keys, a modifier held with a key, and one typed character. A choice applies at
/// once and stays shown, so the slot can be changed again.
private struct TerminalToolbarKeyPanel: View {
    enum Page: Hashable {
        case combinations(TerminalToolbarModifier)
        case character
    }

    let slot: TerminalToolbarKeySlot
    @Binding var key: TerminalToolbarKey
    let onShowShortcuts: () -> Void
    let onHeightChange: (CGFloat) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var path: [Page] = []

    var body: some View {
        NavigationStack(path: $path) {
            TerminalToolbarKeyPanelPage(onHeightChange: onHeightChange) {
                VStack(alignment: .leading, spacing: 16) {
                    Grid(horizontalSpacing: TerminalToolbarKeyTileMetrics.spacing, verticalSpacing: TerminalToolbarKeyTileMetrics.spacing) {
                        ForEach(TerminalToolbarKey.panelRows, id: \.self) { row in
                            GridRow {
                                ForEach(row, id: \.self) { choice in
                                    tile(choice)
                                }
                                if row == TerminalToolbarKey.panelRows.last {
                                    characterTile
                                }
                            }
                        }
                    }


                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .firstTextBaseline) {
                            Text("Combinations")
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            Text("Two keys, one tap")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        HStack(spacing: 8) {
                            ForEach(TerminalToolbarModifier.allCases, id: \.self) { modifier in
                                NavigationLink(value: Page.combinations(modifier)) {
                                    TerminalToolbarKeyTileLabel(isSelected: key.heldModifier == modifier) {
                                        HStack(spacing: 4) {
                                            Text("\(modifier.name) + …")
                                            Image(systemName: "chevron.right")
                                                .font(.footnote.weight(.semibold))
                                                .foregroundStyle(.tertiary)
                                        }
                                        .font(.body)
                                    }
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("\(modifier.spokenName) with another key")
                                .accessibilityIdentifier("settings.toolbar-keys.combinations.\(modifier.rawValue)")
                            }
                        }
                    }

                    shortcutsFooter
                }
            }
            .navigationTitle(slot.position.title, withSubtitle: "Page \(slot.page + 1)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { closeButton }
            .navigationDestination(for: Page.self) { page in
                switch page {
                case .combinations(let modifier):
                    TerminalToolbarCombinationPage(
                        modifier: modifier,
                        slot: slot,
                        key: $key,
                        onShowShortcuts: onShowShortcuts,
                        onHeightChange: onHeightChange
                    )
                    .toolbar { closeButton }
                case .character:
                    TerminalToolbarCharacterPage(slot: slot, key: $key, onHeightChange: onHeightChange)
                        .toolbar { closeButton }
                }
            }
        }
        .accessibilityIdentifier("settings.toolbar-keys.panel")
        // Another key picked behind the panel starts at the panel's first page, titled for that key.
        .onChange(of: slot) { path = [] }
    }

    private var characterTile: some View {
        NavigationLink(value: Page.character) {
            TerminalToolbarKeyTileLabel(isSelected: key.isCharacter) {
                Text(key.characterText.map { "\($0)…" } ?? "abc…")
                    .font(.system(size: GhosttyKeyboardChromeSizing.keyLabelFontSize, weight: .bold))
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Character")
        .accessibilityValue(key.characterText ?? "")
        .accessibilityHint("Opens a field to type the character this key types.")
        .accessibilityIdentifier("settings.toolbar-keys.choice.character")
    }

    private func tile(_ choice: TerminalToolbarKey) -> some View {
        Button {
            key = choice
        } label: {
            TerminalToolbarKeyTileLabel(isSelected: key == choice) {
                TerminalToolbarKeyLabelView(label: choice.toolbarLabel, fontSize: GhosttyKeyboardChromeSizing.keyLabelFontSize)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(choice.spokenName)
        .accessibilityAddTraits(key == choice ? .isSelected : [])
        .accessibilityShowsLargeContentViewer {
            Text(choice.name)
        }
        .accessibilityIdentifier("settings.toolbar-keys.choice.\(choice.savedName)")
    }

    private var shortcutsFooter: some View {
        Text("For longer combinations or text, use [Shortcuts](remux-settings:shortcuts).")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .multilineTextAlignment(.center)
            .environment(\.openURL, OpenURLAction { _ in
                onShowShortcuts()
                return .handled
            })
    }

    @ToolbarContentBuilder
    private var closeButton: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            TerminalToolbarKeyPanelCloseButton { dismiss() }
        }
    }
}

/// A modifier held with a second key: Ctrl or Alt with Tab, Return, Delete, an arrow or a letter, Shift with the
/// first five. Tiles show only the second key; the title names the modifier. Alt's letters can be capitals, which add
/// Shift, as the keyboard's Shift key does.
private struct TerminalToolbarCombinationPage: View {
    let modifier: TerminalToolbarModifier
    let slot: TerminalToolbarKeySlot
    @Binding var key: TerminalToolbarKey
    let onShowShortcuts: () -> Void
    let onHeightChange: (CGFloat) -> Void

    @State private var capitals = false

    var body: some View {
        TerminalToolbarKeyPanelPage(onHeightChange: onHeightChange) {
            VStack(spacing: 16) {
                Grid(horizontalSpacing: TerminalToolbarKeyTileMetrics.spacing, verticalSpacing: TerminalToolbarKeyTileMetrics.spacing) {
                    GridRow {
                        ForEach(TerminalToolbarComboKey.allCases, id: \.self) { comboKey in
                            tile(.combo(modifier, comboKey), shows: comboKey.secondKeyLabel)
                        }
                    }
                    if let letterModifiers {
                        ForEach(Self.letterRows, id: \.self) { row in
                            GridRow {
                                ForEach(row, id: \.self) { letter in
                                    tile(.letter(letterModifiers, letter), shows: .name(capitals ? letter.capital : letter.text))
                                }
                                if row == Self.letterRows.last, modifier == .alt {
                                    capitalsTile
                                        .gridCellColumns(2)
                                }
                            }
                        }
                    }
                }
                Text("For longer combinations or text, use [Shortcuts](remux-settings:shortcuts).")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .multilineTextAlignment(.center)
                    .environment(\.openURL, OpenURLAction { _ in
                        onShowShortcuts()
                        return .handled
                    })
            }
        }
        .navigationTitle("\(modifier.name) + …", withSubtitle: "Page \(slot.page + 1) · \(slot.position.title)")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if case .letter(.altShift, _) = key { capitals = true }
        }
    }

    /// The letters seven across, as wide as the row of keys above them.
    private static let letterRows: [[TerminalToolbarLetter]] = stride(from: 0, to: TerminalToolbarLetter.all.count, by: 7).map {
        Array(TerminalToolbarLetter.all[$0 ..< min($0 + 7, TerminalToolbarLetter.all.count)])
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
            TerminalToolbarKeyTileLabel(isSelected: false) {
                Image(systemName: capitals ? "shift.fill" : "shift")
                    .font(.system(size: GhosttyKeyboardChromeSizing.toolbarSymbolPointSize, weight: .semibold))
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Shift")
        .accessibilityValue(capitals ? "On" : "Off")
        .accessibilityHint("Shows the letters with Shift.")
        .accessibilityIdentifier("settings.toolbar-keys.capitals")
    }

    private func tile(_ choice: TerminalToolbarKey, shows label: TerminalToolbarKeyLabel) -> some View {
        Button {
            key = choice
        } label: {
            TerminalToolbarKeyTileLabel(isSelected: key == choice) {
                TerminalToolbarKeyLabelView(label: label, fontSize: GhosttyKeyboardChromeSizing.keyLabelFontSize)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(choice.spokenName)
        .accessibilityAddTraits(key == choice ? .isSelected : [])
        .accessibilityShowsLargeContentViewer {
            Text(choice.name)
        }
        .accessibilityIdentifier("settings.toolbar-keys.choice.\(choice.savedName)")
    }
}

/// One character the key types: a letter, digit or symbol, entered with the keyboard.
private struct TerminalToolbarCharacterPage: View {
    let slot: TerminalToolbarKeySlot
    @Binding var key: TerminalToolbarKey
    let onHeightChange: (CGFloat) -> Void

    @State private var text = ""
    @State private var rejected = false
    @FocusState private var isFocused: Bool

    var body: some View {
        TerminalToolbarKeyPanelPage(onHeightChange: onHeightChange) {
            VStack(alignment: .leading, spacing: 10) {
                TextField("Type a character", text: $text)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.title3)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 48)
                    .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .focused($isFocused)
                    .accessibilityIdentifier("settings.toolbar-keys.character.field")
                Text(rejected ? "A key types one letter, digit or symbol. For other text, use Shortcuts." : "The key types this character, as the keyboard would.")
                    .font(.footnote)
                    .foregroundStyle(rejected ? Color(uiColor: .systemRed) : .secondary)
            }
        }
        .navigationTitle("Character", withSubtitle: "Page \(slot.page + 1) · \(slot.position.title)")
        .navigationBarTitleDisplayMode(.inline)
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
}

/// A tile shaped and sized as a keyboard key; the current choice is filled with the accent.
private struct TerminalToolbarKeyTileLabel<Label: View>: View {
    let isSelected: Bool
    @ViewBuilder let label: Label

    var body: some View {
        label
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .frame(maxWidth: .infinity, minHeight: TerminalToolbarKeyTileMetrics.height)
            .background(
                isSelected ? Color.accentColor : Color(uiColor: .tertiarySystemFill),
                in: RoundedRectangle(cornerRadius: TerminalToolbarKeyTileMetrics.cornerRadius, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: TerminalToolbarKeyTileMetrics.cornerRadius, style: .continuous))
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
    /// arrows, then the rest. The Character tile ends the last row.
    static let panelRows: [[Self]] = [
        [.control, .alt, .shift, .escape, .tab, .shiftTab],
        [.enter, .backspace, .arrowUp, .arrowDown, .arrowLeft, .arrowRight],
        [.delete, .home, .end, .pageUp, .pageDown],
    ]

    var isCharacter: Bool {
        if case .character = self { return true }
        return false
    }

    var characterText: String? {
        if case .character(let character) = self { return character.text }
        return nil
    }

    /// The modifier this key holds with another key, if it holds one. Shift-Tab is a single key in the panel.
    var heldModifier: TerminalToolbarModifier? {
        switch self {
        case .combo(.shift, .tab): nil
        case .combo(let modifier, _): modifier
        case .letter(let modifiers, _): modifiers.modifier
        case .modifier, .key, .character: nil
        }
    }
}

private extension TerminalToolbarComboKey {
    /// The second key alone, as a combination tile shows it.
    var secondKeyLabel: TerminalToolbarKeyLabel {
        TerminalToolbarKey.key(shortcutKey).toolbarLabel
    }
}
