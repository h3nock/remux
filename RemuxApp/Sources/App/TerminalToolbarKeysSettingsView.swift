import SwiftUI
import UIKit

/// Settings › Toolbar Keys: each toolbar page as a card of its three keys, drawn as the toolbar draws them over their
/// names. Tapping a key opens a panel of every key it can hold, and a choice applies at once; the cards stay in reach
/// behind the panel, so another key can be picked without closing it.
struct TerminalToolbarKeysSettingsView: View {
    @Binding var toolbarKeys: TerminalToolbarKeys
    let shortcutStore: ShortcutStore

    @State private var editingSlot: TerminalToolbarKeySlot?
    @State private var isConfirmingReset = false
    @State private var showsShortcuts = false
    /// Where the form's foot, the panel's top edge and the foot of each page's card sit on screen, to keep the card
    /// being edited clear of the panel.
    @State private var formBottom: CGFloat = 0
    @State private var panelTop: CGFloat = .infinity
    @State private var cardBottoms = TerminalToolbarKeyCardBottoms()
    /// The system's side margin, read here, where the page is on screen before the panel opens, so the panel's keys
    /// line up with its navigation bar's buttons from its first frame.
    @State private var panelSideMargin = TerminalSelectionSheetLayout.horizontalContentPadding

    /// The gap a card keeps above the panel.
    private static let panelGap: CGFloat = 9

    var body: some View {
        ScrollViewReader(content: form)
    }

    private func form(_ proxy: ScrollViewProxy) -> some View {
        Form {
            ForEach(toolbarKeys.pages.indices, id: \.self) { page in
                Section {
                    pageCard(page, proxy)
                } header: {
                    Text("Page \(page + 1)")
                } footer: {
                    if page == toolbarKeys.pages.count - 1 {
                        // How to open the panel: while it's open its top edge would cut through these lines.
                        Text("Tap a key to change it. On the toolbar, swipe the keys to switch pages, and touch and hold a page’s first key to open Shortcuts.")
                            .opacity(editingSlot == nil ? 1 : 0)
                            .animation(.default, value: editingSlot == nil)
                            .accessibilityHidden(editingSlot != nil)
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
                .remuxAppListRowSurface()
            }
        }
        .remuxAppGroupedScrollBackground()
        // The card being edited is brought clear when the panel moves to its key, when the card grows, and when the
        // form has taken the room made below for the panel. The form's own inset says when that is: a moment after
        // this view's state.
        .onChange(of: editingSlot) { revealEditedCard(proxy) }
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentInsets.bottom } action: { _, _ in
            revealEditedCard(proxy)
        }
        // The panel covers the form's foot as the keyboard would. This stands in the form's safe area for that cover
        // and the gap above it, so a card can scroll clear of the panel, and marks where the form's foot is.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Color.clear
                .frame(height: editingSlot == nil ? 0 : max(0, formBottom - panelTop) + Self.panelGap)
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { formBottom = $0 }
        }
        .navigationTitle("Toolbar Keys")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("settings.toolbar-keys.form")
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { _ in
            panelSideMargin = UIApplication.shared.systemSideMargin ?? TerminalSelectionSheetLayout.horizontalContentPadding
        }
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
            panelTop = .infinity
        } content: {
            if let editingSlot {
                TerminalToolbarKeyPanel(
                    slot: editingSlot,
                    key: binding(for: editingSlot),
                    sideMargin: panelSideMargin,
                    onShowShortcuts: showShortcuts,
                    onTopChange: { panelTop = $0 }
                )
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

    /// A page's three keys share its card as a segmented control's segments share its track: each takes an equal
    /// cell, set in by one gap from the card's edges and from its neighbours.
    private func pageCard(_ page: Int, _ proxy: ScrollViewProxy) -> some View {
        HStack(spacing: TerminalToolbarKeyCardMetrics.cellGap) {
            ForEach(TerminalToolbarKeySlot.Position.allCases, id: \.self) { position in
                let slot = TerminalToolbarKeySlot(page: page, position: position)
                TerminalToolbarKeyCell(
                    key: toolbarKeys[page: page][keyPath: position.keyPath],
                    isEditing: editingSlot == slot
                ) {
                    editingSlot = slot
                }
                .accessibilityLabel("Page \(page + 1), \(position.title)")
                .accessibilityIdentifier("settings.toolbar-keys.slot.\(slot.index)")
            }
        }
        .padding(TerminalToolbarKeyCardMetrics.cellGap)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { old, new in
            cardBottoms[page] = new.maxY
            // A key whose name takes a second line grows its card towards the panel.
            if new.height != old.height {
                revealEditedCard(proxy)
            }
        }
        .listRowInsets(EdgeInsets())
        .remuxAppListRowSurface()
        .id(page)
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

    /// A card the panel would cover scrolls up to rest just above it, as a form scrolls a field clear of the keyboard.
    /// A card already clear of the panel stays where it is.
    private func revealEditedCard(_ proxy: ScrollViewProxy) {
        guard let editingSlot, let bottom = cardBottoms[editingSlot.page], bottom > panelTop else { return }
        withAnimation {
            proxy.scrollTo(editingSlot.page, anchor: .bottom)
        }
    }
}

/// The foot of each page's card on screen. It is read only as the panel opens or moves, so it is kept out of view
/// state, where every scrolled frame would redraw the form and the panel.
private final class TerminalToolbarKeyCardBottoms {
    private var bottoms: [Int: CGFloat] = [:]

    subscript(page: Int) -> CGFloat? {
        get { bottoms[page] }
        set { bottoms[page] = newValue }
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

// MARK: - Cards

/// A card's cells. A grouped row's corners measure 26 pt on iOS 26 and are 10 pt before it; a cell's corners are that
/// less the gap around it, so a cell at the card's end follows the card's corner at an even distance.
private enum TerminalToolbarKeyCardMetrics {
    static let cellGap: CGFloat = 4

    static var cellShape: RoundedRectangle {
        if #available(iOS 26.0, *) {
            RoundedRectangle(cornerRadius: 26 - cellGap, style: .continuous)
        } else {
            RoundedRectangle(cornerRadius: 10 - cellGap, style: .continuous)
        }
    }

    /// The key drawn as on the toolbar, a quarter larger so it reads at Settings' scale, in room for the tallest
    /// drawing, so every key's sits on the same line.
    static let drawingScale: CGFloat = 1.25
    static let drawingHeight: CGFloat = 24
}

/// A key as the toolbar draws it, over its name.
private struct TerminalToolbarKeyCell: View {
    let key: TerminalToolbarKey
    let isEditing: Bool
    let action: () -> Void

    /// Footnote's 13 pt on a 16 pt line, which makes a card of one-line names 72 pt tall.
    @ScaledMetric(relativeTo: .footnote) private var nameLineHeight: CGFloat = 16

    var body: some View {
        Button(action: action) {
            VStack(spacing: 2) {
                TerminalToolbarKeyLabelView(label: key.toolbarLabel, scale: TerminalToolbarKeyCardMetrics.drawingScale)
                    .frame(height: TerminalToolbarKeyCardMetrics.drawingHeight)
                Text(key.cardName)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .lineHeight(exactly: nameLineHeight)
            }
            .padding(.vertical, 11)
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .buttonStyle(TerminalToolbarKeyCellStyle(isEditing: isEditing))
        .accessibilityValue(key.spokenName)
        .accessibilityAddTraits(isEditing ? .isSelected : [])
        .accessibilityHint("Opens the keys this key can be.")
    }
}

/// The cell being edited stays filled as a list keeps the row whose detail is showing, and a pressed cell takes the
/// same fill.
private struct TerminalToolbarKeyCellStyle: ButtonStyle {
    let isEditing: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                if isEditing || configuration.isPressed {
                    TerminalToolbarKeyCardMetrics.cellShape.fill(RemuxAppPalette.selectedRowSurface)
                }
            }
            .contentShape(TerminalToolbarKeyCardMetrics.cellShape)
    }
}

private extension View {
    /// Sets text on lines of one height. Before iOS 26 the lines keep the font's own height.
    @ViewBuilder
    func lineHeight(exactly height: CGFloat) -> some View {
        if #available(iOS 26.0, *) {
            lineHeight(.exact(points: height))
        } else {
            self
        }
    }
}

// MARK: - Panel

/// The keys one slot can hold: every single key, then a page each for Ctrl, Alt and Shift held with a second key, and
/// one typed character, asked for in an alert. A choice applies at once and stays shown, so the slot can be changed
/// again. The panel keeps one height throughout: the Character alert comes up over it with the keyboard.
private struct TerminalToolbarKeyPanel: View {
    let slot: TerminalToolbarKeySlot
    @Binding var key: TerminalToolbarKey
    /// The keys' and the footnote's inset from the sheet's sides: the system's margin, which the navigation bar's
    /// buttons sit on, so the keys' outer edges line up with the buttons' glass.
    let sideMargin: CGFloat
    let onShowShortcuts: () -> Void
    let onTopChange: (CGFloat) -> Void

    @Environment(\.dismiss) private var dismiss
    /// The modifiers whose combinations are pushed.
    @State private var path: [TerminalToolbarModifier] = []
    /// The heights the sheet fits: the tallest page of keys with the navigation bar over it, and the footnote under it.
    @State private var keyPagesHeight: CGFloat = 0
    @State private var footnoteHeight: CGFloat = 0
    @State private var isEnteringCharacter = false
    /// The Character alert's text: one character a key can type, or none. It opens on the slot's character.
    @State private var typedCharacter = ""

    var body: some View {
        VStack(spacing: 0) {
            pages
            // The way to Shortcuts, under every page at the sheet's foot, so it keeps one place from page to page.
            TerminalToolbarShortcutsFootnote(action: onShowShortcuts)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, sideMargin)
                .padding(.vertical, 2)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { footnoteHeight = $0 }
        }
        // The keyboard comes up for the Character alert, over the sheet: the pages and the footnote stay put under it.
        .ignoresSafeArea(.keyboard)
        .alert("Custom Character", isPresented: $isEnteringCharacter) {
            TextField("e.g., /, |, ~", text: $typedCharacter)
                .keyboardType(.asciiCapable)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier("settings.toolbar-keys.character.field")
            Button("Cancel", role: .cancel) {}
            Button("Set") {
                if let character = TerminalToolbarCharacter(typedCharacter) {
                    key = .character(character)
                }
            }
            .disabled(TerminalToolbarCharacter(typedCharacter) == nil)
        } message: {
            Text("Enter one letter, digit, or symbol for this key.")
        }
        .onChange(of: typedCharacter) { previous, edited in
            let kept = Self.characterField(after: edited, replacing: previous)
            if kept != edited {
                typedCharacter = kept
            }
        }
        .presentationDetents([.height(max(keyPagesHeight + footnoteHeight, 1))])
        .presentationBackgroundInteraction(.enabled)
        .presentationContentInteraction(.scrolls)
        // One surface, the keyboard's backdrop, from the navigation bar to the sheet's foot, as the keys on it are the
        // keyboard's.
        .presentationBackground(TerminalKeyboardPalette.backdrop)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.toolbar-keys.panel")
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { onTopChange($0) }
        // Another key picked behind the panel starts at the panel's first page, with that key in its subtitle, and
        // ends a Character alert opened for the key before.
        .onChange(of: slot) {
            path = []
            isEnteringCharacter = false
        }
    }

    /// The slot being edited, under every page's title, so the panel says where its choice goes on each page.
    private var place: String {
        "Page \(slot.page + 1) · \(slot.position.title)"
    }

    private var pages: some View {
        NavigationStack(path: $path) {
            TerminalToolbarKeyPanelPage(sideMargin: sideMargin, onFittedHeightChange: { keyPagesHeight = $0 }) {
                // The pages of keys share one height, the tallest's, so the sheet and the cards behind it stay put
                // from page to page. A page of letters, the tallest of the pushed ones, is laid out unseen under this
                // one to give the pair's height.
                ZStack(alignment: .top) {
                    TerminalToolbarCombinationKeys(modifier: .alt, key: .constant(key))
                        .hidden()
                        .accessibilityHidden(true)
                    allKeys
                }
            }
            .navigationTitle("Choose Key", withSubtitle: place)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { closeButton }
            .navigationDestination(for: TerminalToolbarModifier.self) { modifier in
                TerminalToolbarKeyPanelPage(sideMargin: sideMargin) {
                    TerminalToolbarCombinationKeys(modifier: modifier, key: $key)
                }
                .navigationTitle("\(modifier.name) + Key", withSubtitle: place)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { closeButton }
            }
        }
    }

    /// Every single key, six to a row, with the Character tile ending the last row; then the way into each
    /// modifier's combinations.
    private var allKeys: some View {
        VStack(alignment: .leading, spacing: 22) {
            Grid(
                horizontalSpacing: TerminalKeyboardKeyMetrics.columnSpacing,
                verticalSpacing: TerminalKeyboardKeyMetrics.rowSpacing
            ) {
                ForEach(TerminalToolbarKey.panelRows, id: \.self) { row in
                    GridRow {
                        ForEach(row, id: \.self) { choice in
                            TerminalToolbarKeyTile(choice: choice, face: choice.toolbarLabel, key: $key)
                        }
                        if row == TerminalToolbarKey.panelRows.last {
                            characterTile
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    // Secondary, as the page's section headers behind the panel are.
                    Text("Combinations")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("Two keys, one tap")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                // On the grid's own spacing, so each button spans two of its columns.
                HStack(spacing: TerminalKeyboardKeyMetrics.columnSpacing) {
                    ForEach(TerminalToolbarModifier.allCases, id: \.self) { modifier in
                        TerminalToolbarCombinationButton(modifier: modifier, key: key)
                    }
                }
            }
        }
    }

    /// What the Character field keeps of an edit: one character a key can type, or none. A character typed replaces the
    /// one there, wherever the cursor was; anything a key can't type is dropped, and deleting empties the field. Only
    /// the edit's and the previous text's valid characters count, so what it keeps is always one of those.
    private static func characterField(after edit: String, replacing previous: String) -> String {
        let before = previous.compactMap(TerminalToolbarCharacter.init).last
        let characters = edit.compactMap(TerminalToolbarCharacter.init)
        if let kept = characters.last(where: { $0 != before }) ?? characters.last {
            return kept.text
        }
        return edit.isEmpty ? "" : before?.text ?? ""
    }

    /// "abc" with a chevron, as the Combinations buttons lead to their second step; holding a character, the character
    /// at its own key size, so the tile lit for a character says which.
    private var characterTile: some View {
        Button {
            typedCharacter = key.characterText ?? ""
            isEnteringCharacter = true
        } label: {
            HStack(spacing: TerminalPanelChevron.spacing) {
                TerminalKeyboardKeyFace(label: .name(key.characterText ?? "abc"))
                TerminalPanelChevron(isLit: key.characterText != nil)
            }
            .frame(maxWidth: .infinity, minHeight: TerminalKeyboardKeyMetrics.height)
        }
        .buttonStyle(TerminalKeyboardKeyStyle(isCurrent: key.characterText != nil))
        .accessibilityLabel("Character")
        .accessibilityValue(key.characterText ?? "")
        .accessibilityAddTraits(key.characterText == nil ? [] : .isSelected)
        .accessibilityHint("Asks for the character this key types.")
        .accessibilityShowsLargeContentViewer {
            Text("Character")
        }
        .accessibilityIdentifier("settings.toolbar-keys.choice.character")
    }

    @ToolbarContentBuilder
    private var closeButton: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            if #available(iOS 26.0, *) {
                Button(role: .close) {
                    dismiss()
                }
                .accessibilityIdentifier("settings.toolbar-keys.panel.close")
            } else {
                Button {
                    dismiss()
                } label: {
                    Label("Close", systemImage: "xmark")
                }
                .accessibilityIdentifier("settings.toolbar-keys.panel.close")
            }
        }
    }
}

/// A panel page of keys, on the keyboard's backdrop. The page scrolls only when the screen is too short for it, and
/// reports the height that fits it.
private struct TerminalToolbarKeyPanelPage<Content: View>: View {
    let sideMargin: CGFloat
    var onFittedHeightChange: (CGFloat) -> Void = { _ in }
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            content
                .padding(.horizontal, sideMargin)
                .padding(.top, TerminalSelectionSheetLayout.navigationToContextSpacing)
        }
        .scrollBounceBehavior(.basedOnSize)
        // A pushed page draws the system background of its own unless it has one.
        .background(TerminalKeyboardPalette.backdrop.ignoresSafeArea())
        // The content and the navigation bar over it.
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height + $0.contentInsets.top } action: { _, height in
            onFittedHeightChange(height)
        }
    }
}

/// A modifier's second keys, seven to a row: Tab, Return, Delete and the arrows, then for Ctrl and Alt the letters.
/// Tiles show only the second key; the page's title names the modifier. Alt's letters can be capitals, which add
/// Shift, as the keyboard's Shift key does. Shift has no letters: Shift with a letter is its capital, a character.
private struct TerminalToolbarCombinationKeys: View {
    let modifier: TerminalToolbarModifier
    @Binding var key: TerminalToolbarKey

    @State private var capitals = false

    private static let letterRows: [[TerminalToolbarLetter]] = stride(from: 0, to: TerminalToolbarLetter.all.count, by: 7).map {
        Array(TerminalToolbarLetter.all[$0 ..< min($0 + 7, TerminalToolbarLetter.all.count)])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            keys
            if modifier == .shift {
                Text("Shift with a letter types its capital. For a key that types one, use the last key on the first page.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear {
            if case .letter(.altShift, _) = key { capitals = true }
        }
    }

    private var keys: some View {
        Grid(
            horizontalSpacing: TerminalKeyboardKeyMetrics.columnSpacing,
            verticalSpacing: TerminalKeyboardKeyMetrics.rowSpacing
        ) {
            GridRow {
                ForEach(TerminalToolbarComboKey.allCases, id: \.self) { comboKey in
                    TerminalToolbarKeyTile(
                        choice: .combo(modifier, comboKey),
                        face: TerminalToolbarKey.key(comboKey.shortcutKey).toolbarLabel,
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
                                face: .name(letterModifiers.holdsShift ? letter.capital : letter.text),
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
            TerminalKeyboardKeyFace(label: .symbol(capitals ? "shift.fill" : "shift"))
        }
        .buttonStyle(TerminalKeyboardKeyStyle(isCurrent: false))
        .accessibilityLabel("Shift")
        .accessibilityValue(capitals ? "On" : "Off")
        .accessibilityHint("Shows the letters with Shift.")
        .accessibilityShowsLargeContentViewer {
            Label("Shift", systemImage: capitals ? "shift.fill" : "shift")
        }
        .accessibilityIdentifier("settings.toolbar-keys.capitals")
    }
}

/// The way from a page of keys to Shortcuts, for what one key can't hold. The whole line is the button, at least
/// 44 pt tall and 14 pt above and below its text, so it isn't a 15 pt word at the sheet's foot. "Shortcuts" is
/// underlined where colour alone mustn't mark it, as a link would be.
private struct TerminalToolbarShortcutsFootnote: View {
    let action: () -> Void

    @Environment(\.accessibilityShowButtonShapes) private var showsButtonShapes
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiatesWithoutColor

    var body: some View {
        Button(action: action) {
            (Text("For longer combinations or text, use ").foregroundStyle(.secondary)
                + Text("Shortcuts").foregroundStyle(.tint).underline(showsButtonShapes || differentiatesWithoutColor)
                + Text(".").foregroundStyle(.secondary))
                .font(.footnote)
                .multilineTextAlignment(.center)
                .padding(.vertical, 14)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Shortcuts")
        .accessibilityHint("For longer combinations or text.")
        .accessibilityIdentifier("settings.toolbar-keys.shortcuts-footnote")
    }
}

/// One choice on a page of keys, drawn as a keyboard key.
private struct TerminalToolbarKeyTile: View {
    let choice: TerminalToolbarKey
    let face: TerminalToolbarKeyLabel
    @Binding var key: TerminalToolbarKey

    var body: some View {
        Button {
            key = choice
        } label: {
            TerminalKeyboardKeyFace(label: face)
        }
        .buttonStyle(TerminalKeyboardKeyStyle(isCurrent: key == choice))
        .accessibilityLabel(choice.spokenName)
        .accessibilityAddTraits(key == choice ? .isSelected : [])
        .accessibilityShowsLargeContentViewer {
            Text(choice.name)
        }
        .accessibilityIdentifier("settings.toolbar-keys.choice.\(choice.savedName)")
    }
}

/// The way into one modifier's combinations, drawn as a key. With no combination of its own in the slot it reads
/// "Ctrl +" and a blank where the second key goes; holding one, it is lit and names it.
private struct TerminalToolbarCombinationButton: View {
    let modifier: TerminalToolbarModifier
    let key: TerminalToolbarKey

    /// Body's size, fixed as the keys' type is: the panel's keys keep the keyboard's sizes at every text size, and
    /// show in the Large Content Viewer instead.
    private static let fontSize: CGFloat = 17

    var body: some View {
        let secondKey = key.combination.flatMap { $0.modifier == modifier ? $0.secondKey : nil }
        NavigationLink(value: modifier) {
            HStack(spacing: TerminalPanelChevron.spacing) {
                if let secondKey {
                    Text("\(modifier.name) + \(secondKey)")
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text("\(modifier.name) +")
                        blank
                    }
                }
                TerminalPanelChevron(isLit: secondKey != nil)
            }
            .font(.system(size: Self.fontSize))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(height: TerminalKeyboardKeyMetrics.height)
        }
        .buttonStyle(TerminalKeyboardKeyStyle(isCurrent: secondKey != nil))
        .accessibilityLabel("\(modifier.spokenName) with another key")
        .accessibilityValue(secondKey == nil ? "" : key.spokenName)
        .accessibilityAddTraits(secondKey == nil ? [] : .isSelected)
        .accessibilityShowsLargeContentViewer {
            Text("\(modifier.name) + Key")
        }
        .accessibilityIdentifier("settings.toolbar-keys.combinations.\(modifier.rawValue)")
    }

    /// A short rule under the baseline, as a form leaves a blank to fill in: one more key goes here.
    private var blank: some View {
        Rectangle()
            .fill(Color(uiColor: .secondaryLabel))
            .frame(width: Self.fontSize * 1.1, height: 5.0 / 3)
            .alignmentGuide(.firstTextBaseline) { _ in -1 }
            .padding(.horizontal, 1)
            .accessibilityHidden(true)
    }
}

/// The chevron after a key's or button's legend when it leads to a second step, spaced and weighted as Apple's
/// compact value controls draw theirs (Contacts' "mobile ›"), so it trails the legend rather than reading as part of it:
/// its ink 9 pt from the legend's, and as faint against the key as Apple's chevrons are against their ground (2.1:1 on a
/// grey key). On a lit key the white legend has only about 3:1 against the accent, so the chevron is white at 40%.
private struct TerminalPanelChevron: View {
    /// With the glyphs' own side room, this sets the chevron's ink 9 pt from the legend's at the panel's scale.
    static let spacing: CGFloat = 6.7

    let isLit: Bool

    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(isLit ? AnyShapeStyle(RemuxAccent.onFill.opacity(0.4)) : AnyShapeStyle(.tertiary))
            .accessibilityHidden(true)
    }
}

// MARK: - Keyboard keys

/// The panel's keys, sized as the iOS keyboard's: 45 pt tall, 6 pt apart across and 11 pt down, with the keyboard
/// keys' corners.
private enum TerminalKeyboardKeyMetrics {
    static let height: CGFloat = 45
    static let columnSpacing: CGFloat = 6
    static let rowSpacing: CGFloat = 11

    static var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 8.5, style: .continuous)
    }
}

/// The iOS keyboard's backdrop and keys, as measured on the keyboard. UIKit has a colour for neither, and its
/// `UIInputView` in the keyboard's style draws nothing outside the keyboard.
private enum TerminalKeyboardPalette {
    static let backdrop = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 34 / 255, green: 34 / 255, blue: 35 / 255, alpha: 1)
            : UIColor(red: 224 / 255, green: 225 / 255, blue: 232 / 255, alpha: 1)
    })
    static let key = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(white: 70 / 255, alpha: 1) : .white
    })
}

/// A keyboard key: its shape and fill, with the system fill laid over it while pressed. The slot's current key is
/// filled with the accent.
private struct TerminalKeyboardKeyStyle: ButtonStyle {
    let isCurrent: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isCurrent ? RemuxAccent.onFill : Color.primary)
            .frame(maxWidth: .infinity)
            .background(isCurrent ? RemuxAccent.fill : TerminalKeyboardPalette.key, in: TerminalKeyboardKeyMetrics.shape)
            .overlay {
                if configuration.isPressed {
                    TerminalKeyboardKeyMetrics.shape.fill(.fill)
                }
            }
            .contentShape(TerminalKeyboardKeyMetrics.shape)
    }
}

/// The type the iOS keyboard sets a key's legend in, as measured on its keys. The keyboard places a legend by its
/// letters, not its line: a word as its "123", at 18 pt with the foot of its figures 5.83 pt under the key's centre;
/// a lowercase letter at 25 pt with its x-height centred on the key; a capital at 22 pt with its middle 1.17 pt above
/// the key's.
private enum TerminalKeyboardLegendType {
    case word
    case lowercase
    case capital

    /// The size that draws Delete as wide as the keyboard's own.
    static let symbolPointSize: CGFloat = 19.25

    init(for legend: String) {
        self = legend.count > 1 ? .word : legend == legend.lowercased() ? .lowercase : .capital
    }

    var pointSize: CGFloat {
        switch self {
        case .word: 18
        case .lowercase: 25
        case .capital: 22
        }
    }

    /// How far above its baseline the legend crosses the key's centre line. A word's is the baseline that draws the
    /// foot of its letters where the keyboard's figures have theirs: round ones hang a little under the baseline.
    var centreAboveBaseline: CGFloat {
        let font = UIFont.systemFont(ofSize: pointSize)
        return switch self {
        case .word: 5.6
        case .lowercase: font.xHeight / 2
        case .capital: font.capHeight / 2 - 1.17
        }
    }
}

/// A key's legend in the keyboard's type, placed in a key's height.
private struct TerminalKeyboardKeyFace: View {
    let label: TerminalToolbarKeyLabel

    /// The toolbar's sideways corrections for lopsided symbols were measured at its own symbol size.
    private static let symbolScale = TerminalKeyboardLegendType.symbolPointSize / GhosttyKeyboardChromeSizing.toolbarSymbolPointSize

    var body: some View {
        legend
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(height: TerminalKeyboardKeyMetrics.height)
    }

    @ViewBuilder
    private var legend: some View {
        switch label {
        case .name(let name):
            let type = TerminalKeyboardLegendType(for: name)
            Text(name)
                .font(.system(size: type.pointSize))
                .keyCentre(type)
        case .symbol(let symbol):
            symbolImage(symbol)
                .offset(x: GhosttyKeyboardChromeSizing.opticalOffset(forSymbol: symbol).width * Self.symbolScale)
        case .modifierThenName(let modifier, let name):
            // The modifier a size down, as the toolbar draws it, so ⇧ stands no taller than "tab" beside it.
            let type = TerminalKeyboardLegendType(for: name)
            let modifierSize = type.pointSize * GhosttyKeyboardChromeSizing.comboModifierScale
            (Text(Image(systemName: modifier)).font(.system(size: modifierSize)) + Text(name).font(.system(size: type.pointSize)))
                .keyCentre(type)
        case .modifierThenSymbol(let modifier, let symbol):
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                symbolImage(modifier)
                symbolImage(symbol)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func symbolImage(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: TerminalKeyboardLegendType.symbolPointSize))
    }
}

private extension View {
    /// Sets a legend on its key's centre line by its letters, as its type places it.
    func keyCentre(_ type: TerminalKeyboardLegendType) -> some View {
        alignmentGuide(VerticalAlignment.center) { $0[.firstTextBaseline] - type.centreAboveBaseline }
    }
}

// MARK: - Keys

private extension TerminalToolbarKey {
    /// The panel's single keys, six to a row: the modifiers and the keys beside Escape, then Return, Delete and the
    /// arrows, then the rest. The Character tile ends the last row.
    static let panelRows: [[Self]] = [
        [.control, .alt, .shift, .escape, .tab, .shiftTab],
        [.enter, .backspace, .arrowUp, .arrowDown, .arrowLeft, .arrowRight],
        [.delete, .home, .end, .pageUp, .pageDown],
    ]

    var characterText: String? {
        if case .character(let character) = self { return character.text }
        return nil
    }

    /// The key's name on a card, which may break it only after a "+": "Shift + Right Arrow" keeps "Right Arrow"
    /// whole and never starts a line with the plus.
    var cardName: String {
        // A character's name is the character, which the card already draws.
        if case .character = self { return "Character" }
        return name.split(separator: " + ")
            .map { $0.replacing(" ", with: "\u{00A0}") }
            .joined(separator: "\u{00A0}+ ")
    }

    /// The modifier this key holds with a second key, and that key as the modifier's combination button writes it: a
    /// symbol for a key known by one, so that "Shift + ↓" fits the button's one line, and a capital for a letter held
    /// with Shift, as that letter's tile shows it. Shift-Tab is a single key in the panel.
    var combination: (modifier: TerminalToolbarModifier, secondKey: Text)? {
        switch self {
        case .combo(.shift, .tab), .modifier, .key, .character:
            nil
        case .combo(let modifier, let key):
            (modifier, key.shortcutKey.toolbarSymbol.map { Text(Image(systemName: $0)) } ?? Text(key.shortcutKey.toolbarName))
        case .letter(let modifiers, let letter):
            (modifiers.modifier, Text(modifiers.holdsShift ? letter.capital : letter.text))
        }
    }
}
