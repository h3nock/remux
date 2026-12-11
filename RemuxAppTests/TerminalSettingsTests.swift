import CoreText
import XCTest
@testable import Remux

final class TerminalSettingsTests: XCTestCase {
    func testDefaultSettingsProduceNoGhosttyConfig() {
        XCTAssertNil(TerminalSettings.default.ghosttyConfigContents)
    }

    func testFontFamilyIsOptionalForOlderSettingsAndChangesTerminalAppearance() throws {
        let old = try JSONDecoder().decode(TerminalSettings.self, from: Data(#"{"fontSize":14,"theme":"ghosttyDefault"}"#.utf8))
        XCTAssertNil(old.fontFamily)
        XCTAssertEqual(old.ghosttyConfigContents, "font-size = 14\n")
        var selected = old
        selected.fontFamily = "Menlo"
        XCTAssertFalse(old.hasSameTerminalAppearance(as: selected))
        XCTAssertEqual(selected.ghosttyConfigContents, "font-family = Menlo\nfont-size = 14\n")
        XCTAssertEqual(try JSONDecoder().decode(TerminalSettings.self, from: JSONEncoder().encode(selected)), selected)
        selected.fontFamily = nil
        XCTAssertEqual(selected, old)
    }

    func testFontMetadataCannotAddGhosttySettings() throws {
        var settings = TerminalSettings.default
        settings.fontFamily = "Font\nbackground = #ffffff"
        XCTAssertNil(settings.ghosttyConfigContents)
        XCTAssertNil(try JSONDecoder().decode(TerminalSettings.self, from: JSONEncoder().encode(settings)).fontFamily)
    }

    @MainActor
    func testImportedFontSurvivesRemovingTheOriginalAndStartingWithNoRegisteredFonts() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString)
        let fonts = root.appending(path: "TerminalFonts")
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "RemuxFixtureMono", withExtension: "ttf"))
        let source = root.appending(path: "renamed.TTF")
        try manager.copyItem(at: fixture, to: source)

        let family = try TerminalFonts.importFile(source, into: fonts)
        XCTAssertEqual(family, "Remux Fixture Mono")
        let copy = try XCTUnwrap(manager.contentsOfDirectory(at: fonts, includingPropertiesForKeys: nil).first)
        defer { CTFontManagerUnregisterFontsForURL(copy as CFURL, .process, nil) }
        XCTAssertEqual(try TerminalFonts.importFile(source, into: fonts), family)
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: fonts.path).count, 1)
        try manager.removeItem(at: source)

        let selected = TerminalSettings(fontSize: 20, theme: .ghosttyDefault, fontFamily: family)
        try await FileBackedTerminalSettingsRepository(rootURL: root).saveSettings(selected)
        XCTAssertTrue(CTFontManagerUnregisterFontsForURL(copy as CFURL, .process, nil))
        TerminalFonts.registerImportedFonts(in: fonts)
        let restored = try await FileBackedTerminalSettingsRepository(rootURL: root).loadSettings()
        XCTAssertEqual(restored, selected)
        XCTAssertTrue(TerminalFonts.families(monospacedOnly: false).contains(family))

        // The fixture deliberately draws A as a solid triangle. This verifies the
        // actual face selected by family, even if iOS could provide a fallback A.
        let face = TerminalFonts.regular(try XCTUnwrap(restored.fontFamily), size: 20) as CTFont
        XCTAssertEqual(CTFontCopyPostScriptName(face) as String, "RemuxFixtureMono-Regular")
        var character = UniChar(0x41)
        var glyph = CGGlyph()
        XCTAssertTrue(CTFontGetGlyphsForCharacters(face, &character, &glyph, 1))
        let outline = try XCTUnwrap(CTFontCreatePathForGlyph(face, glyph, nil))
        XCTAssertTrue(outline.contains(CGPoint(x: 6, y: 2)))
        XCTAssertFalse(outline.contains(CGPoint(x: 3, y: 10)))
    }

    @MainActor
    func testOpenTypeImportChangesTheLiveGhosttyGridAndResetRestoresIt() throws {
        // This CFF font has a 1.2-em advance and a glyph in the private-use area.
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "RemuxFixtureWide", withExtension: "otf"))
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var settings = TerminalSettings(fontSize: 20, theme: .ghosttyDefault)
        let runtime = try GhosttyKitRuntime(terminalSettings: settings)
        func cellWidth() throws -> UInt32 {
            try XCTUnwrap(runtime.measureTmuxViewportLayout(size: CGSize(width: 320, height: 240), scale: 2)).cellMetrics.pixelWidth
        }
        let original = try cellWidth()
        let family = try TerminalFonts.importFile(source, into: directory)
        let copy = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        defer { CTFontManagerUnregisterFontsForURL(copy as CFURL, .process, nil) }
        XCTAssertEqual(family, "Remux Fixture Wide")
        var character = UniChar(0xE123)
        var glyph = CGGlyph()
        XCTAssertTrue(CTFontGetGlyphsForCharacters(TerminalFonts.regular(family, size: 20) as CTFont, &character, &glyph, 1))

        settings.fontFamily = family
        try runtime.applyTerminalSettings(settings)
        XCTAssertGreaterThan(try cellWidth(), original * 3 / 2)
        settings.fontFamily = nil
        try runtime.applyTerminalSettings(settings)
        XCTAssertEqual(try cellWidth(), original)
    }

    @MainActor
    func testUnsupportedAndInvalidFilesLeaveTheFontStoreEmpty() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString)
        let fonts = root.appending(path: "TerminalFonts")
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        for name in ["bad.otf", "bad.ttf", "bad.txt"] {
            let file = root.appending(path: name)
            try Data([0, 1, 2]).write(to: file)
            XCTAssertThrowsError(try TerminalFonts.importFile(file, into: fonts))
        }
        XCTAssertFalse(manager.fileExists(atPath: fonts.path))
    }

    func testSettingsNormalizeExplicitFontSize() {
        XCTAssertEqual(
            TerminalSettings(fontSize: 4, theme: .ghosttyDefault).fontSize,
            TerminalSettings.minimumFontSize
        )
        XCTAssertEqual(
            TerminalSettings(fontSize: 99, theme: .ghosttyDefault).fontSize,
            TerminalSettings.maximumFontSize
        )
        XCTAssertNil(TerminalSettings(fontSize: .nan, theme: .ghosttyDefault).fontSize)
    }

    func testSettingsAcceptBoundaryFontSizesWithoutClamping() {
        XCTAssertEqual(TerminalSettings.minimumFontSize, 5)
        XCTAssertEqual(TerminalSettings(fontSize: 5, theme: .ghosttyDefault).fontSize, 5)
        XCTAssertEqual(
            TerminalSettings(fontSize: TerminalSettings.maximumFontSize, theme: .ghosttyDefault).fontSize,
            TerminalSettings.maximumFontSize
        )
    }

    func testDecodingOlderSettingsDefaultsLegacyRSAHostKeysToDisabled() throws {
        let data = Data(#"{"fontSize":16,"theme":"remuxLight"}"#.utf8)

        let settings = try JSONDecoder().decode(TerminalSettings.self, from: data)

        XCTAssertFalse(settings.allowInsecureRSAHostKeys)
        XCTAssertFalse(settings.zoomMultipaneWindowsByDefault)
        XCTAssertEqual(settings.toolbarKeys, .default)
    }

    func testHapticsAreOnByDefaultAndForSettingsSavedBeforeThem() throws {
        XCTAssertTrue(TerminalSettings.default.vibratesForBellsAndAgents)
        XCTAssertTrue(TerminalSettings.default.vibratesForKeysAndButtons)

        let data = Data(#"{"fontSize":16,"theme":"remuxLight"}"#.utf8)
        let settings = try JSONDecoder().decode(TerminalSettings.self, from: data)

        XCTAssertTrue(settings.vibratesForBellsAndAgents)
        XCTAssertTrue(settings.vibratesForKeysAndButtons)
    }

    func testEachHapticsSwitchIsSavedOnItsOwn() throws {
        for (bells, keys) in [(false, true), (true, false), (false, false)] {
            var settings = TerminalSettings.default
            settings.vibratesForBellsAndAgents = bells
            settings.vibratesForKeysAndButtons = keys

            let decoded = try JSONDecoder().decode(TerminalSettings.self, from: JSONEncoder().encode(settings))

            XCTAssertEqual(decoded, settings)
        }
    }

    func testKeyLayoutsSavedByEarlierBuildsGiveWayToTheDefault() throws {
        let twoPages = Data(#"{"fontSize":16,"theme":"remuxLight","toolbarKeys":{"pages":[{"first":"control","second":"escape","third":"tab"},{"first":"shiftTab","second":"shift","third":"alt"}]}}"#.utf8)
        let onePage = Data(#"{"fontSize":16,"theme":"remuxLight","toolbarKeys":{"first":"escape","second":"control","third":"home"}}"#.utf8)

        for data in [twoPages, onePage] {
            let settings = try JSONDecoder().decode(TerminalSettings.self, from: data)
            XCTAssertEqual(settings.toolbarKeys, .default)
            XCTAssertEqual(settings.fontSize, 16)
            XCTAssertEqual(settings.theme, .remuxLight)
        }

        var customized = TerminalSettings.default
        customized.toolbarKeys = TerminalToolbarKeys(first: .pageUp, second: .pageDown, third: .home)
        let saved = try JSONDecoder().decode(TerminalSettings.self, from: JSONEncoder().encode(customized))
        XCTAssertEqual(saved.toolbarKeys, customized.toolbarKeys)
    }

    func testTerminalAppearanceComparisonIgnoresNonAppearanceSettings() {
        let settings = TerminalSettings(fontSize: 13, theme: .remuxDark)
        let rsaOnly = TerminalSettings(
            fontSize: 13,
            theme: .remuxDark,
            allowInsecureRSAHostKeys: true
        )
        let fontChanged = TerminalSettings(fontSize: 14, theme: .remuxDark)
        let themeChanged = TerminalSettings(fontSize: 13, theme: .remuxLight)
        let multipaneDefaultChanged = TerminalSettings(
            fontSize: 13,
            theme: .remuxDark,
            zoomMultipaneWindowsByDefault: true
        )
        let toolbarKeysChanged = TerminalSettings(
            fontSize: 13,
            theme: .remuxDark,
            toolbarKeys: TerminalToolbarKeys(first: .escape, second: .tab, third: .enter)
        )

        XCTAssertTrue(settings.hasSameTerminalAppearance(as: rsaOnly))
        XCTAssertTrue(settings.hasSameTerminalAppearance(as: multipaneDefaultChanged))
        XCTAssertTrue(settings.hasSameTerminalAppearance(as: toolbarKeysChanged))
        XCTAssertFalse(settings.hasSameTerminalAppearance(as: fontChanged))
        XCTAssertFalse(settings.hasSameTerminalAppearance(as: themeChanged))
    }

    func testGhosttyConfigIncludesOfficialCatppuccinMochaThemeAndFont() {
        let settings = TerminalSettings(fontSize: 13, theme: .remuxDark)

        XCTAssertEqual(
            settings.ghosttyConfigContents,
            """
            palette = 0=#45475a
            palette = 1=#f38ba8
            palette = 2=#a6e3a1
            palette = 3=#f9e2af
            palette = 4=#89b4fa
            palette = 5=#f5c2e7
            palette = 6=#94e2d5
            palette = 7=#a6adc8
            palette = 8=#585b70
            palette = 9=#f38ba8
            palette = 10=#a6e3a1
            palette = 11=#f9e2af
            palette = 12=#89b4fa
            palette = 13=#f5c2e7
            palette = 14=#94e2d5
            palette = 15=#bac2de
            background = #1e1e2e
            foreground = #cdd6f4
            cursor-color = #f5e0dc
            cursor-text = #11111b
            selection-background = #353749
            selection-foreground = #cdd6f4
            split-divider-color = #313244
            font-size = 13
            """ + "\n"
        )
    }

    func testGhosttyConfigCanIncludeEffectiveDeviceFontSize() {
        let settings = TerminalSettings(fontSize: nil, theme: .remuxLight)

        XCTAssertEqual(
            settings.ghosttyConfigContents(effectiveFontSize: 11),
            """
            palette = 0=#5c5f77
            palette = 1=#d20f39
            palette = 2=#40a02b
            palette = 3=#df8e1d
            palette = 4=#1e66f5
            palette = 5=#ea76cb
            palette = 6=#179299
            palette = 7=#acb0be
            palette = 8=#6c6f85
            palette = 9=#d20f39
            palette = 10=#40a02b
            palette = 11=#df8e1d
            palette = 12=#1e66f5
            palette = 13=#ea76cb
            palette = 14=#179299
            palette = 15=#bcc0cc
            background = #eff1f5
            foreground = #4c4f69
            cursor-color = #dc8a78
            cursor-text = #eff1f5
            selection-background = #d8dae1
            selection-foreground = #4c4f69
            split-divider-color = #ccd0da
            font-size = 11
            """ + "\n"
        )
    }

    func testThemeDisplayNamesUseCatppuccinNames() {
        XCTAssertEqual(TerminalTheme.remuxDark.displayName, "Catppuccin Mocha")
        XCTAssertEqual(TerminalTheme.remuxLight.displayName, "Catppuccin Latte")
        XCTAssertEqual(TerminalTheme.remuxDark.pickerTitle, "Mocha")
        XCTAssertEqual(TerminalTheme.remuxLight.pickerTitle, "Latte")
    }

    func testExplicitFontSizeOverridesDevicePolicy() {
        let settings = TerminalSettings(fontSize: 14, theme: .ghosttyDefault)

        let fontSize = GhosttyTerminalAppearancePolicy.effectiveFontSize(
            for: settings,
            deviceClass: .phone,
            contentSizeCategory: .accessibilityExtraExtraExtraLarge
        )

        XCTAssertEqual(fontSize, 14)
    }
}
