import XCTest
@testable import Neiro

@MainActor
final class AppearanceSettingsTests: XCTestCase {
    func testDefaultsFollowSystemAndKeepOriginalAccent() throws {
        let suite = "AppearanceSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppearanceSettings(defaults: defaults)
        XCTAssertEqual(settings.mode, .system)
        XCTAssertNil(settings.mode.colorScheme)
        XCTAssertEqual(settings.effectiveAccentRGB, 0xBE4041)
        XCTAssertEqual(settings.customRGB, 0xBE4041)
    }

    func testSelectionsSurviveRelaunchAndCanReturnToSystem() throws {
        let suite = "AppearanceSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppearanceSettings(defaults: defaults)
        settings.setMode(.light)
        settings.setAccent(.dawn)
        let restored = AppearanceSettings(defaults: defaults)
        XCTAssertEqual(restored.mode, .light)
        XCTAssertEqual(restored.accent, .dawn)
        restored.setMode(.dark)
        XCTAssertEqual(restored.mode.colorScheme, .dark)
        restored.setMode(.system)
        XCTAssertNil(AppearanceSettings(defaults: defaults).mode.colorScheme)
    }

    func testUnknownStoredValuesUseSupportedDefaults() throws {
        let suite = "AppearanceSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("unsupported", forKey: AppearanceSettings.modeKey)
        defaults.set("unsupported", forKey: AppearanceSettings.accentKey)
        let settings = AppearanceSettings(defaults: defaults)
        XCTAssertEqual(settings.mode, .system)
        XCTAssertEqual(settings.accent, .crimson)
    }

    func testAccentPresetsKeepWhiteButtonTextReadable() {
        for accent in AppAccent.allCases {
            guard let preset = accent.presetRGB else { continue }
            let rgb = AccentColorContrast.readableRGB(preset)
            let channels = [16, 8, 0].map { shift -> Double in
                let value = Double((rgb >> shift) & 0xFF) / 255
                return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            let luminance = 0.2126 * channels[0] + 0.7152 * channels[1] + 0.0722 * channels[2]
            XCTAssertGreaterThanOrEqual(1.05 / (luminance + 0.05), 4.5, accent.rawValue)
        }
    }

    func testCustomColorPreservesRawSelectionAcrossRelaunchAndPresetChanges() throws {
        let suite = "AppearanceSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppearanceSettings(defaults: defaults)
        settings.setCustomRGB(0xFFFF00)
        let restored = AppearanceSettings(defaults: defaults)
        XCTAssertEqual(restored.accent, .custom)
        XCTAssertEqual(restored.customRGB, 0xFFFF00)
        XCTAssertEqual(restored.effectiveAccentRGB, settings.effectiveAccentRGB)
        XCTAssertNotEqual(restored.effectiveAccentRGB, restored.customRGB)
        restored.setAccent(.dawn)
        XCTAssertEqual(restored.effectiveAccentRGB, 0x3B699E)
        restored.setAccent(.custom)
        XCTAssertEqual(restored.customRGB, 0xFFFF00)
    }

    func testInvalidStoredCustomColorsUseDefaultWithoutChangingExistingPreset() throws {
        let suite = "AppearanceSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(AppAccent.seiji.rawValue, forKey: AppearanceSettings.accentKey)
        let invalidValues: [Any] = [-1, 0x1000000, 1.5, "123456", true, [1, 2, 3]]
        for invalid in invalidValues {
            defaults.set(invalid, forKey: AppearanceSettings.customRGBKey)
            let settings = AppearanceSettings(defaults: defaults)
            XCTAssertEqual(settings.customRGB, AppAccent.defaultRGB)
            XCTAssertEqual(settings.accent, .seiji)
            XCTAssertEqual(settings.effectiveAccentRGB, 0x2B7873)
            settings.setAccent(.custom)
            XCTAssertEqual(settings.effectiveAccentRGB, AppAccent.defaultRGB)
            settings.setAccent(.seiji)
        }
    }

    func testWhiteYellowAndBlackHaveReadableWhiteText() {
        let colors: [UInt32] = [0xFFFFFF, 0xFFFF00, 0x000000]
        for rgb in colors {
            let effective = AccentColorContrast.readableRGB(rgb)
            XCTAssertGreaterThanOrEqual(AccentColorContrast.whiteTextContrast(rgb: effective), 4.5)
            XCTAssertEqual(AccentColorContrast.readableRGB(effective), effective)
        }
        XCTAssertEqual(AccentColorContrast.readableRGB(0), 0)
        XCTAssertLessThan(AccentColorContrast.readableRGB(0xFFFFFF), 0xFFFFFF)
        XCTAssertEqual(AccentColorContrast.readableRGB(0xFFFF00) & 0xFF, 0)
    }

    func testCustomTextColorsRemainReadableOnBothPageSurfaces() {
        let colors: [UInt32] = [0x000000, 0xFFFFFF, 0xFFFF00, 0x123456]
        let backgrounds: [UInt32] = [0x101013, 0xF5F5F7]
        for raw in colors {
            let fill = AccentColorContrast.readableRGB(raw)
            for background in backgrounds {
                let text = AccentColorContrast.readableTextRGB(fill, background: background)
                XCTAssertGreaterThanOrEqual(
                    AccentColorContrast.contrast(foreground: text, background: background), 4.5)
            }
            XCTAssertGreaterThanOrEqual(AccentColorContrast.whiteTextContrast(rgb: fill), 4.5)
        }
    }

    func testStoredRGBIncludesBlackAndWhiteEndpoints() throws {
        let suite = "AppearanceSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let colors: [UInt32] = [0, 0xFFFFFF]
        for rgb in colors {
            AppearanceSettings(defaults: defaults).setCustomRGB(rgb)
            let restored = AppearanceSettings(defaults: defaults)
            XCTAssertEqual(restored.customRGB, rgb)
            XCTAssertEqual(restored.accent, .custom)
            XCTAssertGreaterThanOrEqual(
                AccentColorContrast.whiteTextContrast(rgb: restored.effectiveAccentRGB), 4.5
            )
        }
    }

    func testLegacyPresetsMigrateWithoutLosingCustomColor() throws {
        let suite = "AppearanceSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let mappings: [(String, AppAccent)] = [
            ("blue", .dawn), ("violet", .eveningMauve), ("green", .seiji), ("amber", .rikyucha)
        ]
        for (legacy, expected) in mappings {
            defaults.set(legacy, forKey: AppearanceSettings.accentKey)
            defaults.set(0xBADA55, forKey: AppearanceSettings.customRGBKey)
            let settings = AppearanceSettings(defaults: defaults)
            XCTAssertEqual(settings.accent, expected)
            XCTAssertEqual(defaults.string(forKey: AppearanceSettings.accentKey), expected.rawValue)
            XCTAssertEqual(AppearanceSettings(defaults: defaults).accent, expected)
            settings.setAccent(.custom)
            XCTAssertEqual(settings.customRGB, 0xBADA55)
        }
    }

    func testEveryNewPalettePersistsAndRemainsReadableOnPageAndCard() throws {
        let suite = "AppearanceSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(AppAccent.allCases.count, 13)
        XCTAssertEqual(AppAccent.allCases.first, .crimson)
        XCTAssertEqual(AppAccent.allCases.last, .custom)
        XCTAssertEqual(AppAccent.crimson.presetRGB, 0xBE4041)
        for accent in AppAccent.allCases {
            let settings = AppearanceSettings(defaults: defaults)
            settings.setAccent(accent)
            XCTAssertEqual(AppearanceSettings(defaults: defaults).accent, accent)
            XCTAssertGreaterThanOrEqual(
                AccentColorContrast.whiteTextContrast(rgb: settings.effectiveAccentRGB), 4.5)
            for (dark, backgrounds) in [(true, [UInt32(0x101013), 0x1B1A1E]),
                                       (false, [UInt32(0xF5F5F7), 0xFFFFFF])] {
                for background in backgrounds {
                    XCTAssertGreaterThanOrEqual(AccentColorContrast.contrast(
                        foreground: settings.accentTextRGB(isDark: dark), background: background), 4.5)
                }
            }
        }
    }

    func testPiPColorsFollowAppearanceByDefaultAndResetRestoresAutoFollow() throws {
        let suite = "AppearanceSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppearanceSettings(defaults: defaults)
        XCTAssertTrue(settings.pipFollowsAppearance)
        XCTAssertEqual(settings.resolvedPiPColors(isDarkSystemStyle: true).background, 0x000000)
        XCTAssertEqual(settings.resolvedPiPColors(isDarkSystemStyle: true).text, 0xFFFFFF)
        XCTAssertEqual(settings.resolvedPiPColors(isDarkSystemStyle: false).background, 0xFFFFFF)
        XCTAssertEqual(settings.resolvedPiPColors(isDarkSystemStyle: false).text, 0x000000)

        settings.setMode(.light)
        XCTAssertEqual(settings.resolvedPiPColors(isDarkSystemStyle: true).background, 0xFFFFFF)
        XCTAssertEqual(settings.resolvedPiPColors(isDarkSystemStyle: true).text, 0x000000)

        // 在浅色跟随态下单独修改背景时，文字应继续保持浅色下的黑色而不跳回白色。
        settings.setPiPBackgroundRGB(0xF6F4EF, isDarkSystemStyle: false)
        XCTAssertFalse(settings.pipFollowsAppearance)
        XCTAssertEqual(settings.resolvedPiPColors().background, 0xF6F4EF)
        XCTAssertEqual(settings.resolvedPiPColors().text, 0x000000)

        let restored = AppearanceSettings(defaults: defaults)
        XCTAssertFalse(restored.pipFollowsAppearance)
        XCTAssertEqual(restored.pipBackgroundRGB, 0xF6F4EF)
        XCTAssertEqual(restored.pipTextRGB, 0x000000)

        restored.resetPiPColors()
        XCTAssertTrue(restored.pipFollowsAppearance)
        XCTAssertEqual(restored.resolvedPiPColors().background, 0xFFFFFF)
    }

    func testSavedColorSwatchesDeduplicateCapAndPersist() throws {
        let suite = "AppearanceSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppearanceSettings(defaults: defaults)
        XCTAssertEqual(settings.savedColorSwatches, AppearanceSettings.defaultSavedColorSwatches)

        settings.addSavedColorSwatch(0x39C5BB)
        let countAfterDup = settings.savedColorSwatches.count
        XCTAssertEqual(countAfterDup, AppearanceSettings.defaultSavedColorSwatches.count)

        for idx in 1...10 {
            settings.addSavedColorSwatch(UInt32(0x101000 + idx))
        }
        XCTAssertEqual(settings.savedColorSwatches.count, AppearanceSettings.maxSavedColorSwatches)
        XCTAssertEqual(settings.savedColorSwatches.last, 0x10100A)

        settings.removeSavedColorSwatch(0x10100A)
        XCTAssertFalse(settings.savedColorSwatches.contains(0x10100A))

        let reloaded = AppearanceSettings(defaults: defaults)
        XCTAssertEqual(reloaded.savedColorSwatches, settings.savedColorSwatches)

        for swatch in settings.savedColorSwatches {
            settings.removeSavedColorSwatch(swatch)
        }
        XCTAssertEqual(AppearanceSettings(defaults: defaults).savedColorSwatches, [])
    }
}
