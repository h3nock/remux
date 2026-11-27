import Foundation

/// What a toolbar key shows.
enum TerminalToolbarKeyLabel: Equatable, Sendable {
    case name(String)
    /// An SF Symbol.
    case symbol(String)
    /// A modifier's SF Symbol set inline before a key's name, as in ⇧tab and ⌥p.
    case modifierThenName(modifier: String, name: String)
    /// A modifier's SF Symbol beside a key's SF Symbol, as in ⌃↩.
    case modifierThenSymbol(modifier: String, symbol: String)
}

/// Ctrl, Alt or Shift: armed by its own key for the next key, or held by a key that sends both in one tap.
enum TerminalToolbarModifier: String, CaseIterable, Sendable {
    case control
    case alt
    case shift

    var shortcutModifier: ShortcutModifiers {
        switch self {
        case .control: .control
        case .alt: .option
        case .shift: .shift
        }
    }

    var name: String {
        switch self {
        case .control: "Ctrl"
        case .alt: "Alt"
        case .shift: "Shift"
        }
    }

    /// The name VoiceOver reads: Ctrl spelled out.
    var spokenName: String {
        self == .control ? "Control" : name
    }

    var toolbarTitle: String {
        switch self {
        case .control: "ctrl"
        case .alt: "alt"
        case .shift: "shift"
        }
    }

    /// The SF Symbol drawn for the modifier inside a key that holds it.
    var symbolName: String {
        switch self {
        case .control: "control"
        case .alt: "option"
        case .shift: "shift"
        }
    }

    /// The modifier's mark in text, as menus write it.
    var mark: String {
        switch self {
        case .control: "⌃"
        case .alt: "⌥"
        case .shift: "⇧"
        }
    }
}

/// A key Ctrl, Alt or Shift can hold in one tap. The other named keys are kept plain.
enum TerminalToolbarComboKey: String, CaseIterable, Sendable {
    case tab
    case enter
    case backspace
    case arrowUp
    case arrowDown
    case arrowLeft
    case arrowRight

    var shortcutKey: ShortcutKey {
        switch self {
        case .tab: .tab
        case .enter: .enter
        case .backspace: .backspace
        case .arrowUp: .arrowUp
        case .arrowDown: .arrowDown
        case .arrowLeft: .arrowLeft
        case .arrowRight: .arrowRight
        }
    }
}

/// One of the letters a to z.
struct TerminalToolbarLetter: Hashable, Sendable {
    let character: Character

    init?(_ character: Character) {
        guard let ascii = character.asciiValue, (0x61 ... 0x7A).contains(ascii) else { return nil }
        self.character = character
    }

    static let all: [Self] = (UInt8(ascii: "a") ... UInt8(ascii: "z")).compactMap { Self(Character(UnicodeScalar($0))) }

    var text: String { String(character) }
    var capital: String { text.uppercased() }
}

/// What a letter key holds with its letter. Shift shows as the letter's capital. There is no Ctrl with Shift: Ctrl
/// makes the same control character from a letter in either case. Shift alone makes a capital, a character key.
enum TerminalToolbarLetterModifiers: String, CaseIterable, Sendable {
    case control
    case alt
    case altShift

    var modifiers: ShortcutModifiers {
        switch self {
        case .control: .control
        case .alt: .option
        case .altShift: [.option, .shift]
        }
    }

    var modifier: TerminalToolbarModifier {
        self == .control ? .control : .alt
    }

    var holdsShift: Bool {
        self == .altShift
    }
}

/// One printable ASCII character other than space, typed as it is: a letter, digit or symbol a program asks for.
struct TerminalToolbarCharacter: Hashable, Sendable {
    let character: Character

    init?(_ character: Character) {
        guard let ascii = character.asciiValue, (0x21 ... 0x7E).contains(ascii) else { return nil }
        self.character = character
    }

    init?(_ text: String) {
        guard text.count == 1, let character = text.first else { return nil }
        self.init(character)
    }

    static let all: [Self] = (UInt8(0x21) ... UInt8(0x7E)).compactMap { Self(Character(UnicodeScalar($0))) }

    var text: String { String(character) }
}

/// What pressing a toolbar key does.
enum TerminalToolbarKeyAction: Equatable, Sendable {
    /// Arms a modifier for the next key.
    case arm(ShortcutModifiers)
    /// Sends a key with modifiers, as a hardware keyboard would.
    case key(ShortcutKey, modifiers: ShortcutModifiers)
    /// Types text with modifiers, as the keyboard's typing does with armed ones.
    case text(String, modifiers: ShortcutModifiers)
}

/// One toolbar key: a modifier to arm, a key, a modifier held with a key, or a character. A key holds at most one
/// modifier, and only with the keys it combines with, so a key that can't be drawn or sent can't be made.
enum TerminalToolbarKey: Hashable, Sendable {
    case modifier(TerminalToolbarModifier)
    case key(ShortcutKey)
    case combo(TerminalToolbarModifier, TerminalToolbarComboKey)
    case letter(TerminalToolbarLetterModifiers, TerminalToolbarLetter)
    case character(TerminalToolbarCharacter)

    static let control = Self.modifier(.control)
    static let alt = Self.modifier(.alt)
    static let shift = Self.modifier(.shift)
    static let escape = Self.key(.escape)
    static let tab = Self.key(.tab)
    static let shiftTab = Self.combo(.shift, .tab)
    static let enter = Self.key(.enter)
    static let backspace = Self.key(.backspace)
    static let delete = Self.key(.delete)
    static let arrowUp = Self.key(.arrowUp)
    static let arrowDown = Self.key(.arrowDown)
    static let arrowLeft = Self.key(.arrowLeft)
    static let arrowRight = Self.key(.arrowRight)
    static let home = Self.key(.home)
    static let end = Self.key(.end)
    static let pageUp = Self.key(.pageUp)
    static let pageDown = Self.key(.pageDown)

    /// Control, Shift and Alt, which apply to the next key instead of sending anything.
    static let modifierKeys: [Self] = [.control, .shift, .alt]
    /// The keys that send themselves with one name: every named key, and Shift-Tab.
    static let sendingKeys: [Self] = [
        .escape, .tab, .shiftTab, .enter, .backspace, .delete,
        .arrowUp, .arrowDown, .arrowLeft, .arrowRight, .home, .end, .pageUp, .pageDown,
    ]

    /// The modifier this key arms for the next key. A key that holds a modifier sends it instead, so it has none.
    var modifier: ShortcutModifiers? {
        guard case .modifier(let modifier) = self else { return nil }
        return modifier.shortcutModifier
    }

    var action: TerminalToolbarKeyAction {
        switch self {
        case .modifier(let modifier):
            .arm(modifier.shortcutModifier)
        case .key(let key):
            .key(key, modifiers: [])
        case .combo(let modifier, let key):
            .key(key.shortcutKey, modifiers: modifier.shortcutModifier)
        case .letter(let modifiers, let letter):
            .text(letter.text, modifiers: modifiers.modifiers)
        case .character(let character):
            .text(character.text, modifiers: [])
        }
    }

    /// The key's name in Settings, as "Escape", "Ctrl + c" or "Alt + Shift + P".
    var name: String {
        name(modifierName: \.name)
    }

    /// The key's name to VoiceOver, as `name` with Ctrl spelled out: "Control + c".
    var spokenName: String {
        name(modifierName: \.spokenName)
    }

    private func name(modifierName: KeyPath<TerminalToolbarModifier, String>) -> String {
        switch self {
        case .modifier(let modifier):
            modifier[keyPath: modifierName]
        case .key(let key):
            key.toolbarName
        case .combo(let modifier, let key):
            "\(modifier[keyPath: modifierName]) + \(key.shortcutKey.toolbarName)"
        case .letter(let modifiers, let letter):
            modifiers.holdsShift
                ? "\(modifiers.modifier[keyPath: modifierName]) + Shift + \(letter.capital)"
                : "\(modifiers.modifier[keyPath: modifierName]) + \(letter.text)"
        case .character(let character):
            character.text
        }
    }

    /// The key as text in a summary, as "ctrl", "⇧tab" or "⌥P".
    var toolbarTitle: String {
        switch self {
        case .modifier(let modifier):
            modifier.toolbarTitle
        case .key(let key):
            key.toolbarTitle
        case .combo(let modifier, let key):
            modifier.mark + key.shortcutKey.toolbarTitle
        case .letter(let modifiers, let letter):
            modifiers.modifier.mark + (modifiers.holdsShift ? letter.capital : letter.text)
        case .character(let character):
            character.text
        }
    }

    /// How the toolbar draws the key: keys known by name show their name, and keys known by a symbol (arrows,
    /// Return, Delete) show that symbol in the family the toolbar's other buttons use. A held modifier's symbol comes
    /// first, and a letter held with Shift shows its capital.
    var toolbarLabel: TerminalToolbarKeyLabel {
        switch self {
        case .modifier(let modifier):
            .name(modifier.toolbarTitle)
        case .key(let key):
            key.toolbarSymbol.map(TerminalToolbarKeyLabel.symbol) ?? .name(key.toolbarTitle)
        case .combo(let modifier, let key):
            key.shortcutKey.toolbarSymbol.map { .modifierThenSymbol(modifier: modifier.symbolName, symbol: $0) }
                ?? .modifierThenName(modifier: modifier.symbolName, name: key.shortcutKey.toolbarTitle)
        case .letter(let modifiers, let letter):
            .modifierThenName(
                modifier: modifiers.modifier.symbolName,
                name: modifiers.holdsShift ? letter.capital : letter.text
            )
        case .character(let character):
            .name(character.text)
        }
    }
}

extension TerminalToolbarKey: CaseIterable {
    /// Every key a toolbar slot can hold.
    static let allCases: [Self] =
        TerminalToolbarModifier.allCases.map(Self.modifier)
            + ShortcutKey.allCases.map(Self.key)
            + TerminalToolbarModifier.allCases.flatMap { modifier in
                TerminalToolbarComboKey.allCases.map { Self.combo(modifier, $0) }
            }
            + TerminalToolbarLetterModifiers.allCases.flatMap { modifiers in
                TerminalToolbarLetter.all.map { Self.letter(modifiers, $0) }
            }
            + TerminalToolbarCharacter.all.map(Self.character)
}

/// Saved as one string. The keys earlier builds knew keep their names, Shift-Tab included, so a layout of only those
/// reads the same in either build.
extension TerminalToolbarKey: Codable {
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let key = Self(savedName: raw) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown toolbar key \(raw)")
        }
        self = key
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(savedName)
    }

    private static let characterPrefix = "character:"

    var savedName: String {
        switch self {
        case .modifier(let modifier):
            modifier.rawValue
        case .key(let key):
            key.rawValue
        case .combo(.shift, .tab):
            "shiftTab"
        case .combo(let modifier, let key):
            "\(modifier.rawValue)+\(key.rawValue)"
        case .letter(let modifiers, let letter):
            switch modifiers {
            case .control: "control+\(letter.text)"
            case .alt: "alt+\(letter.text)"
            case .altShift: "alt+shift+\(letter.text)"
            }
        case .character(let character):
            Self.characterPrefix + character.text
        }
    }

    init?(savedName raw: String) {
        if let modifier = TerminalToolbarModifier(rawValue: raw) {
            self = .modifier(modifier)
        } else if let key = ShortcutKey(rawValue: raw) {
            self = .key(key)
        } else if raw == "shiftTab" {
            self = .shiftTab
        } else if raw.hasPrefix(Self.characterPrefix) {
            guard let character = TerminalToolbarCharacter(String(raw.dropFirst(Self.characterPrefix.count))) else {
                return nil
            }
            self = .character(character)
        } else {
            let parts = raw.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
            switch parts.count {
            case 2:
                guard let modifier = TerminalToolbarModifier(rawValue: parts[0]) else { return nil }
                if let key = TerminalToolbarComboKey(rawValue: parts[1]) {
                    self = .combo(modifier, key)
                } else if modifier != .shift, parts[1].count == 1, let letter = parts[1].first.flatMap({ TerminalToolbarLetter($0) }) {
                    self = .letter(modifier == .control ? .control : .alt, letter)
                } else {
                    return nil
                }
            case 3:
                guard parts[0] == "alt", parts[1] == "shift", parts[2].count == 1,
                      let letter = parts[2].first.flatMap({ TerminalToolbarLetter($0) }) else { return nil }
                self = .letter(.altShift, letter)
            default:
                return nil
            }
        }
    }
}

extension ShortcutKey {
    /// The key's name in Settings and to VoiceOver.
    var toolbarName: String {
        switch self {
        case .escape: "Escape"
        case .tab: "Tab"
        case .enter: "Enter"
        case .backspace: "Backspace"
        case .delete: "Delete"
        case .arrowUp: "Up Arrow"
        case .arrowDown: "Down Arrow"
        case .arrowLeft: "Left Arrow"
        case .arrowRight: "Right Arrow"
        case .home: "Home"
        case .end: "End"
        case .pageUp: "Page Up"
        case .pageDown: "Page Down"
        }
    }

    /// The key's short name on the toolbar and in summaries.
    var toolbarTitle: String {
        switch self {
        case .escape: "esc"
        case .tab: "tab"
        case .enter: "enter"
        case .backspace: "⌫"
        case .delete: "del"
        case .arrowUp: "↑"
        case .arrowDown: "↓"
        case .arrowLeft: "←"
        case .arrowRight: "→"
        case .home: "home"
        case .end: "end"
        case .pageUp: "pgup"
        case .pageDown: "pgdn"
        }
    }

    /// The SF Symbol the toolbar draws for a key known by its symbol, or nil for a key known by its name.
    var toolbarSymbol: String? {
        switch self {
        case .enter: "return"
        case .backspace: "delete.left"
        case .arrowUp: "arrow.up"
        case .arrowDown: "arrow.down"
        case .arrowLeft: "arrow.left"
        case .arrowRight: "arrow.right"
        case .escape, .tab, .delete, .home, .end, .pageUp, .pageDown: nil
        }
    }
}

/// Three toolbar keys shown together.
struct TerminalToolbarKeyPage: Equatable, Codable, Sendable {
    var first: TerminalToolbarKey
    var second: TerminalToolbarKey
    var third: TerminalToolbarKey

    var values: [TerminalToolbarKey] {
        [first, second, third]
    }

    /// The page's keys as VoiceOver reads them.
    var summary: String {
        values.map(\.spokenName).joined(separator: ", ")
    }

    var compactSummary: String {
        values.map(\.toolbarTitle).joined(separator: " · ")
    }
}

/// The toolbar's key pages, swiped through three keys at a time. Never empty.
struct TerminalToolbarKeys: Equatable, Codable, Sendable {
    /// The second page answers a program's prompt or menu with the keyboard down; it sits next to Escape because
    /// answering is pressed more often than the third page's keys. On the third page Alt comes before Shift, in the
    /// order keyboards list modifiers (Control, Option, Shift), and short "alt" beside ⇧tab keeps the two labels
    /// apart on compact keys.
    static let `default` = Self(pages: [
        TerminalToolbarKeyPage(first: .control, second: .escape, third: .tab),
        TerminalToolbarKeyPage(first: .enter, second: .arrowUp, third: .arrowDown),
        TerminalToolbarKeyPage(first: .shiftTab, second: .alt, third: .shift),
    ])

    private(set) var pages: [TerminalToolbarKeyPage]

    init(pages: [TerminalToolbarKeyPage]) {
        self.pages = pages.isEmpty ? Self.default.pages : pages
    }

    /// A single page.
    init(first: TerminalToolbarKey, second: TerminalToolbarKey, third: TerminalToolbarKey) {
        self.init(pages: [TerminalToolbarKeyPage(first: first, second: second, third: third)])
    }

    subscript(page index: Int) -> TerminalToolbarKeyPage {
        get { pages[index] }
        set { pages[index] = newValue }
    }

    /// Every key, page by page.
    var values: [TerminalToolbarKey] {
        pages.flatMap(\.values)
    }

    var summary: String {
        guard pages.count > 1 else { return pages[0].summary }
        return pages.enumerated()
            .map { "Page \($0.offset + 1): \($0.element.summary)" }
            .joined(separator: ". ")
    }

    /// The first page, which the toolbar shows until it is swiped.
    var compactSummary: String {
        pages[0].compactSummary
    }

    /// The modifiers some key on the toolbar can arm.
    var modifiers: ShortcutModifiers {
        values.reduce(into: []) { modifiers, key in
            if let modifier = key.modifier {
                modifiers.formUnion(modifier)
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case pages
    }

    /// A key this build doesn't know, saved by a newer build, takes the default key in its place; a page with no
    /// default to fall back on is left out. Every other key keeps what was saved.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let pages = try container.decode([DecodedPage].self, forKey: .pages)
        self.init(pages: pages.enumerated().compactMap { index, page in
            page.resolved(falling: Self.default.pages.indices.contains(index) ? Self.default.pages[index] : nil)
        })
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(pages, forKey: .pages)
    }

    private struct DecodedPage: Decodable {
        let first: TerminalToolbarKey?
        let second: TerminalToolbarKey?
        let third: TerminalToolbarKey?

        private enum CodingKeys: String, CodingKey {
            case first, second, third
        }

        init(from decoder: Decoder) throws {
            let container = try? decoder.container(keyedBy: CodingKeys.self)
            first = try? container?.decode(TerminalToolbarKey.self, forKey: .first)
            second = try? container?.decode(TerminalToolbarKey.self, forKey: .second)
            third = try? container?.decode(TerminalToolbarKey.self, forKey: .third)
        }

        func resolved(falling fallback: TerminalToolbarKeyPage?) -> TerminalToolbarKeyPage? {
            if let first, let second, let third {
                return TerminalToolbarKeyPage(first: first, second: second, third: third)
            }
            guard let fallback else { return nil }
            return TerminalToolbarKeyPage(
                first: first ?? fallback.first,
                second: second ?? fallback.second,
                third: third ?? fallback.third
            )
        }
    }
}
