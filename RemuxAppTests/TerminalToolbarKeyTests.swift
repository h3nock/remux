import XCTest
@testable import Remux

final class TerminalToolbarKeyTests: XCTestCase {
    private func letter(_ character: Character) -> TerminalToolbarLetter {
        TerminalToolbarLetter(character)!
    }

    private func character(_ character: Character) -> TerminalToolbarCharacter {
        TerminalToolbarCharacter(character)!
    }

    func testNamedKeysExposeCompactVisibleAndSpokenNames() {
        XCTAssertEqual(TerminalToolbarKey.control.toolbarTitle, "ctrl")
        XCTAssertEqual(TerminalToolbarKey.control.name, "Ctrl")
        XCTAssertEqual(TerminalToolbarKey.control.spokenName, "Control")
        XCTAssertEqual(TerminalToolbarKey.pageDown.toolbarTitle, "pgdn")
        XCTAssertEqual(TerminalToolbarKey.pageDown.name, "Page Down")
        XCTAssertEqual(TerminalToolbarKey.shiftTab.name, "Shift + Tab")
        XCTAssertEqual(TerminalToolbarKey.shiftTab.toolbarTitle, "⇧tab")
    }

    func testNamedKeysSendTheirShortcutKey() {
        let mappings: [(TerminalToolbarKey, ShortcutKey, GhosttySurfaceKeyEvent.KeyCode)] = [
            (.escape, .escape, .escape),
            (.tab, .tab, .tab),
            (.enter, .enter, .enter),
            (.backspace, .backspace, .backspace),
            (.delete, .delete, .delete),
            (.arrowUp, .arrowUp, .arrowUp),
            (.arrowDown, .arrowDown, .arrowDown),
            (.arrowLeft, .arrowLeft, .arrowLeft),
            (.arrowRight, .arrowRight, .arrowRight),
            (.home, .home, .home),
            (.end, .end, .end),
            (.pageUp, .pageUp, .pageUp),
            (.pageDown, .pageDown, .pageDown),
        ]

        for (toolbarKey, shortcutKey, keyCode) in mappings {
            XCTAssertEqual(toolbarKey.action, .key(shortcutKey, modifiers: []))
            XCTAssertEqual(shortcutKey.ghosttyKeyCode, keyCode)
        }
    }

    func testModifierKeysArmAndShiftTabSendsTabWithShift() {
        XCTAssertEqual(TerminalToolbarKey.control.action, .arm(.control))
        XCTAssertEqual(TerminalToolbarKey.shift.action, .arm(.shift))
        XCTAssertEqual(TerminalToolbarKey.alt.action, .arm(.option))
        XCTAssertEqual(TerminalToolbarKey.alt.modifier, .option)
        XCTAssertEqual(TerminalToolbarKey.shiftTab.action, .key(.tab, modifiers: .shift))
        XCTAssertNil(TerminalToolbarKey.shiftTab.modifier)
        XCTAssertEqual(TerminalToolbarKeys(first: .shiftTab, second: .shift, third: .alt).modifiers, [.shift, .option])
    }

    func testKeysKnownBySymbolDrawTheSymbol() {
        XCTAssertEqual(TerminalToolbarKey.enter.toolbarLabel, .symbol("return"))
        XCTAssertEqual(TerminalToolbarKey.backspace.toolbarLabel, .symbol("delete.left"))
        XCTAssertEqual(
            [TerminalToolbarKey.arrowUp, .arrowDown, .arrowLeft, .arrowRight].map(\.toolbarLabel),
            [.symbol("arrow.up"), .symbol("arrow.down"), .symbol("arrow.left"), .symbol("arrow.right")]
        )
        XCTAssertEqual(TerminalToolbarKey.shiftTab.toolbarLabel, .modifierThenName(modifier: "shift", name: "tab"))
        XCTAssertEqual(TerminalToolbarKey.escape.toolbarLabel, .name("esc"))
        XCTAssertEqual(TerminalToolbarKey.pageUp.toolbarLabel, .name("pgup"))
    }

    func testAModifierWithANamedKeyIsSentAsOneKeyEvent() {
        let key = TerminalToolbarKey.combo(.alt, .enter)

        XCTAssertEqual(key.action, .key(.enter, modifiers: .option))
        XCTAssertEqual(key.name, "Alt + Enter")
        XCTAssertEqual(key.toolbarTitle, "⌥enter")
        XCTAssertEqual(key.toolbarLabel, .modifierThenSymbol(modifier: "option", symbol: "return"))
        XCTAssertEqual(TerminalToolbarKey.combo(.control, .tab).toolbarLabel, .modifierThenName(modifier: "control", name: "tab"))
        XCTAssertEqual(TerminalToolbarKey.combo(.control, .arrowUp).spokenName, "Control + Up Arrow")
    }

    func testALetterKeyTypesItsLetterWithItsModifiers() {
        let controlC = TerminalToolbarKey.letter(.control, letter("c"))
        XCTAssertEqual(controlC.action, .text("c", modifiers: .control))
        XCTAssertEqual(controlC.name, "Ctrl + c")
        XCTAssertEqual(controlC.spokenName, "Control + c")
        XCTAssertEqual(controlC.toolbarTitle, "⌃c")
        XCTAssertEqual(controlC.toolbarLabel, .modifierThenName(modifier: "control", name: "c"))

        let altShiftP = TerminalToolbarKey.letter(.altShift, letter("p"))
        XCTAssertEqual(altShiftP.action, .text("p", modifiers: [.option, .shift]))
        XCTAssertEqual(altShiftP.name, "Alt + Shift + P")
        XCTAssertEqual(altShiftP.toolbarTitle, "⌥P")
        XCTAssertEqual(altShiftP.toolbarLabel, .modifierThenName(modifier: "option", name: "P"))
        XCTAssertEqual(TerminalToolbarKey.letter(.alt, letter("p")).toolbarLabel, .modifierThenName(modifier: "option", name: "p"))

        let controlShiftC = TerminalToolbarKey.letter(.controlShift, letter("c"))
        XCTAssertEqual(controlShiftC.action, .text("c", modifiers: [.control, .shift]))
        XCTAssertEqual(controlShiftC.name, "Ctrl + Shift + C")
        XCTAssertEqual(controlShiftC.toolbarTitle, "⌃C")
        XCTAssertEqual(controlShiftC.toolbarLabel, .modifierThenName(modifier: "control", name: "C"))
    }

    func testACharacterKeyTypesItsCharacter() {
        let slash = TerminalToolbarKey.character(character("/"))

        XCTAssertEqual(slash.action, .text("/", modifiers: []))
        XCTAssertEqual(slash.name, "/")
        XCTAssertEqual(slash.toolbarLabel, .name("/"))
    }

    func testKeysThatHoldAModifierArmNone() {
        let keys = TerminalToolbarKeys(
            first: .combo(.control, .enter),
            second: .letter(.alt, letter("p")),
            third: .character(character("y"))
        )

        XCTAssertEqual(keys.modifiers, [])
        XCTAssertEqual(keys.compactSummary, "⌃enter · ⌥p · y")
    }

    func testACharacterIsOnePrintableASCIICharacterOtherThanSpace() {
        for accepted in ["y", "Y", "7", "/", "~", "!"] {
            XCTAssertNotNil(TerminalToolbarCharacter(accepted), accepted)
        }
        for rejected in [" ", "é", "\n", "\t", "ab", "", "🙂"] {
            XCTAssertNil(TerminalToolbarCharacter(rejected), rejected)
        }
        XCTAssertEqual(TerminalToolbarCharacter.all.count, 94)
        XCTAssertNil(TerminalToolbarLetter("C"))
        XCTAssertEqual(TerminalToolbarLetter.all.map(\.text).joined(), "abcdefghijklmnopqrstuvwxyz")
    }

    func testEveryKeyIsListedOnce() {
        XCTAssertEqual(TerminalToolbarKey.allCases.count, 3 + 13 + 3 * 7 + 4 * 26 + 94)
        XCTAssertEqual(Set(TerminalToolbarKey.allCases).count, TerminalToolbarKey.allCases.count)
    }

    func testKeysEarlierBuildsKnewKeepTheirSavedNames() throws {
        let names: [(TerminalToolbarKey, String)] = [
            (.control, "control"), (.shift, "shift"), (.alt, "alt"), (.escape, "escape"), (.tab, "tab"),
            (.shiftTab, "shiftTab"), (.enter, "enter"), (.backspace, "backspace"), (.delete, "delete"),
            (.arrowUp, "arrowUp"), (.arrowDown, "arrowDown"), (.arrowLeft, "arrowLeft"), (.arrowRight, "arrowRight"),
            (.home, "home"), (.end, "end"), (.pageUp, "pageUp"), (.pageDown, "pageDown"),
        ]

        for (key, name) in names {
            XCTAssertEqual(String(decoding: try JSONEncoder().encode(key), as: UTF8.self), "\"\(name)\"")
            XCTAssertEqual(try JSONDecoder().decode(TerminalToolbarKey.self, from: Data("\"\(name)\"".utf8)), key)
        }
    }

    func testEveryKeyRoundTripsThroughItsSavedName() throws {
        for key in TerminalToolbarKey.allCases {
            XCTAssertEqual(try JSONDecoder().decode(TerminalToolbarKey.self, from: JSONEncoder().encode(key)), key)
        }
        XCTAssertEqual(TerminalToolbarKey.combo(.control, .enter).savedName, "control+enter")
        XCTAssertEqual(TerminalToolbarKey.combo(.shift, .arrowUp).savedName, "shift+arrowUp")
        XCTAssertEqual(TerminalToolbarKey.letter(.control, letter("c")).savedName, "control+c")
        XCTAssertEqual(TerminalToolbarKey.letter(.altShift, letter("p")).savedName, "alt+shift+p")
        XCTAssertEqual(TerminalToolbarKey.letter(.controlShift, letter("c")).savedName, "control+shift+c")
        XCTAssertEqual(TerminalToolbarKey.character(character("+")).savedName, "character:+")
    }

    func testSavedNamesForKeysThatCannotBeMadeAreRejected() {
        for raw in [
            "meta", "shift+c", "shift+shift+c", "control+C", "alt+P", "control+escape", "alt+", "control+cc",
            "alt+shift+tab", "character:", "character: ", "character:é", "character:ab", "shift+shift",
        ] {
            XCTAssertNil(TerminalToolbarKey(savedName: raw), raw)
        }
    }

    func testDefaultToolbarHasThreePagesWithAnsweringSecond() {
        XCTAssertEqual(TerminalToolbarKeys.default.pages.map(\.values), [
            [.control, .escape, .tab],
            [.enter, .arrowUp, .arrowDown],
            [.shiftTab, .alt, .shift],
        ])
        XCTAssertEqual(TerminalToolbarKeys.default.compactSummary, "ctrl · esc · tab")
        XCTAssertEqual(
            TerminalToolbarKeys.default.summary,
            "Page 1: Control, Escape, Tab. Page 2: Enter, Up Arrow, Down Arrow. Page 3: Shift + Tab, Alt, Shift"
        )
        XCTAssertEqual(TerminalToolbarKeys.default.modifiers, [.control, .shift, .option])
    }

    func testToolbarKeysAllowDuplicatesAndNoControl() {
        let keys = TerminalToolbarKeys(first: .escape, second: .escape, third: .pageDown)

        XCTAssertEqual(keys.values, [.escape, .escape, .pageDown])
        XCTAssertEqual(keys.modifiers, [])
        XCTAssertEqual(keys.summary, "Escape, Escape, Page Down")
        XCTAssertEqual(keys.compactSummary, "esc · esc · pgdn")
    }

    func testKeyPagesAreSavedAsPagesOfThreeNamedKeys() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let keys = TerminalToolbarKeys(pages: [
            TerminalToolbarKeyPage(first: .control, second: .shiftTab, third: .letter(.altShift, letter("p"))),
            TerminalToolbarKeyPage(first: .combo(.control, .tab), second: .character(character("/")), third: .pageDown),
        ])
        XCTAssertEqual(
            String(decoding: try encoder.encode(keys), as: UTF8.self),
            #"{"pages":[{"first":"control","second":"shiftTab","third":"alt+shift+p"},{"first":"control+tab","second":"character:\/","third":"pageDown"}]}"#
        )
    }

    func testKeyPagesRoundTripAndAKeyThisBuildDoesNotKnowTakesItsDefault() throws {
        let keys = TerminalToolbarKeys(pages: [
            TerminalToolbarKeyPage(first: .alt, second: .letter(.control, letter("c")), third: .pageDown),
            TerminalToolbarKeyPage(first: .shift, second: .combo(.alt, .enter), third: .character(character("y"))),
        ])
        XCTAssertEqual(try JSONDecoder().decode(TerminalToolbarKeys.self, from: JSONEncoder().encode(keys)), keys)

        let newer = Data(#"{"pages":[{"first":"control","second":"meta","third":"tab"},{"first":"alt","second":"escape","third":"tab"}]}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(TerminalToolbarKeys.self, from: newer).pages.map(\.values), [
            [.control, .escape, .tab],
            [.alt, .escape, .tab],
        ])

        let fourthPage = Data(#"{"pages":[{"first":"control","second":"escape","third":"tab"},{"first":"enter","second":"arrowUp","third":"arrowDown"},{"first":"shiftTab","second":"alt","third":"shift"},{"first":"meta","second":"escape","third":"tab"}]}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(TerminalToolbarKeys.self, from: fourthPage), .default)
    }
}
