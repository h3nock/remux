import XCTest
@testable import Remux

final class TerminalSettingsTests: XCTestCase {
    func testDefaultSettingsProduceNoGhosttyConfig() {
        XCTAssertNil(TerminalSettings.default.ghosttyConfigContents)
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

    /// On by default, as Herdr's desktop has `clipboard_write`, also for settings saved before it; off is saved.
    func testProgramsMayCopyByDefaultAndOffIsSaved() throws {
        XCTAssertTrue(TerminalSettings.default.allowProgramsToCopy)
        let older = try JSONDecoder().decode(TerminalSettings.self, from: Data(#"{"fontSize":16,"theme":"remuxLight"}"#.utf8))
        XCTAssertTrue(older.allowProgramsToCopy)

        var settings = TerminalSettings.default
        settings.allowProgramsToCopy = false
        let decoded = try JSONDecoder().decode(TerminalSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertFalse(decoded.allowProgramsToCopy)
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
