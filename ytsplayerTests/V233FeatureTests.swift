// V233FeatureTests.swift
// ytsplayerTests
//
// Automated verification for YM Pro v2.3.3 features:
//   - OutputEQProfileStore persistence, normalization, ordering, and device switching (dac-A vs iem-B)
//   - CoreAudioHALEngine.sampleRatePreRollMs defaults, normalization, and UserDefaults persistence
//   - AppThemeMode.nsAppearance and ThemePalette Light/Dark contrast separation

import XCTest
import AppKit
import SwiftUI
@testable import YM_Pro

final class V233FeatureTests: XCTestCase {

    private var suiteDefaults: UserDefaults!
    private var suiteName: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "com.ytsplayer.tests.v233.\(UUID().uuidString)"
        suiteDefaults = UserDefaults(suiteName: suiteName)
        suiteDefaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDownWithError() throws {
        if let suiteName {
            suiteDefaults?.removePersistentDomain(forName: suiteName)
        }
        suiteDefaults = nil
        suiteName = nil
        try super.tearDownWithError()
    }

    // MARK: - OutputEQProfileStore

    func testOutputEQProfileStoreDefaultsClampingOrderingAndDeviceSwitching() throws {
        let store1 = OutputEQProfileStore(defaults: suiteDefaults)
        XCTAssertFalse(store1.isEnabled)
        XCTAssertTrue(store1.allProfiles().isEmpty)

        store1.isEnabled = true

        let noisyGains: [Float] = [-20.0, 15.0, .nan, .infinity, -.infinity, 3.5, -2.0, 0.0, 1.0, 2.0, 9.0]
        let dacProfile = OutputEQProfile(
            deviceUID: "dac-A",
            deviceName: "USB DAC A",
            eqEnabled: true,
            presetName: "HD600",
            gains: noisyGains,
            preampDB: -30.0,
            crossfeedEnabled: true,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let iemProfile = OutputEQProfile(
            deviceUID: "iem-B",
            deviceName: "Alpha IEM B",
            eqEnabled: false,
            presetName: "Flat",
            gains: [1.5, -1.0],
            preampDB: 12.0,
            crossfeedEnabled: false,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_100)
        )

        store1.save(dacProfile)
        store1.save(iemProfile)

        // Reload from a fresh instance backed by the same isolated UserDefaults suite.
        let store2 = OutputEQProfileStore(defaults: suiteDefaults)
        XCTAssertTrue(store2.isEnabled)
        // Sorted by deviceName ("Alpha IEM B" before "USB DAC A").
        XCTAssertEqual(store2.allProfiles().map(\.deviceUID), ["iem-B", "dac-A"])

        let loadedDAC = try XCTUnwrap(store2.profile(for: "dac-A"))
        XCTAssertEqual(loadedDAC.gains.count, 10)
        XCTAssertEqual(loadedDAC.gains[0], -12.0, accuracy: 1e-6)
        XCTAssertEqual(loadedDAC.gains[1], 12.0, accuracy: 1e-6)
        XCTAssertEqual(loadedDAC.gains[2], 0.0, accuracy: 1e-6)
        XCTAssertEqual(loadedDAC.gains[3], 0.0, accuracy: 1e-6)
        XCTAssertEqual(loadedDAC.gains[4], 0.0, accuracy: 1e-6)
        XCTAssertEqual(loadedDAC.gains[5], 3.5, accuracy: 1e-6)
        XCTAssertEqual(loadedDAC.preampDB, -15.0, accuracy: 1e-6)
        XCTAssertTrue(loadedDAC.crossfeedEnabled)

        let loadedIEM = try XCTUnwrap(store2.profile(for: "iem-B"))
        XCTAssertEqual(loadedIEM.gains.count, 10)
        XCTAssertEqual(loadedIEM.gains[0], 1.5, accuracy: 1e-6)
        XCTAssertEqual(loadedIEM.gains[1], -1.0, accuracy: 1e-6)
        XCTAssertEqual(loadedIEM.gains[9], 0.0, accuracy: 1e-6)
        XCTAssertEqual(loadedIEM.preampDB, 6.0, accuracy: 1e-6)
        XCTAssertFalse(loadedIEM.eqEnabled)
        XCTAssertFalse(loadedIEM.crossfeedEnabled)

        // Switching between dac-A and iem-B preserves each device's distinct profile.
        var active = try XCTUnwrap(store2.profile(for: "dac-A"))
        XCTAssertEqual(active.presetName, "HD600")
        active = try XCTUnwrap(store2.profile(for: "iem-B"))
        XCTAssertEqual(active.presetName, "Flat")
        XCTAssertEqual(store2.profile(for: "dac-A")?.presetName, "HD600")

        // Removing one device leaves the other intact.
        store2.removeProfile(for: "dac-A")
        XCTAssertNil(store2.profile(for: "dac-A"))
        XCTAssertNotNil(store2.profile(for: "iem-B"))

        // UTF-8 String JSON fallback compatibility.
        let stringEncoded = try JSONEncoder().encode(["string-device": iemProfile])
        suiteDefaults.set(String(decoding: stringEncoded, as: UTF8.self), forKey: OutputEQProfileStore.profilesDefaultsKey)
        let store3 = OutputEQProfileStore(defaults: suiteDefaults)
        XCTAssertNotNil(store3.profile(for: "string-device"))
    }

    // MARK: - CoreAudioHALEngine Sample-Rate Pre-Roll Delay

    @MainActor
    func testCoreAudioHALEngineSampleRatePreRollDefaultsNormalizationAndPersistence() {
        let key = CoreAudioHALEngine.sampleRatePreRollDefaultsKey
        let previous = UserDefaults.standard.object(forKey: key)
        defer {
            if let previous {
                UserDefaults.standard.set(previous, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        // Allowed values & clamping/snapping.
        XCTAssertEqual(CoreAudioHALEngine.normalizeSampleRatePreRollMs(0), 0)
        XCTAssertEqual(CoreAudioHALEngine.normalizeSampleRatePreRollMs(100), 100)
        XCTAssertEqual(CoreAudioHALEngine.normalizeSampleRatePreRollMs(250), 250)
        XCTAssertEqual(CoreAudioHALEngine.normalizeSampleRatePreRollMs(500), 500)
        XCTAssertEqual(CoreAudioHALEngine.normalizeSampleRatePreRollMs(1000), 1000)
        XCTAssertEqual(CoreAudioHALEngine.normalizeSampleRatePreRollMs(-50), 0)
        XCTAssertEqual(CoreAudioHALEngine.normalizeSampleRatePreRollMs(90), 100)
        XCTAssertEqual(CoreAudioHALEngine.normalizeSampleRatePreRollMs(300), 250)
        XCTAssertEqual(CoreAudioHALEngine.normalizeSampleRatePreRollMs(800), 1000)
        XCTAssertEqual(CoreAudioHALEngine.normalizeSampleRatePreRollMs(5000), 1000)

        // Default is 0 when unset.
        UserDefaults.standard.removeObject(forKey: key)
        let engine = CoreAudioHALEngine()
        XCTAssertEqual(engine.sampleRatePreRollMs, 0)

        // Setting normalizes and persists to UserDefaults.
        engine.sampleRatePreRollMs = 490
        XCTAssertEqual(engine.sampleRatePreRollMs, 500)
        XCTAssertEqual(UserDefaults.standard.integer(forKey: key), 500)

        let engine2 = CoreAudioHALEngine()
        XCTAssertEqual(engine2.sampleRatePreRollMs, 500)
    }

    // MARK: - ThemeManager Light vs Dark Appearance & Palette

    func testAppThemeModeAppearanceAndPaletteContrastSeparation() {
        XCTAssertNil(AppThemeMode.system.nsAppearance)
        XCTAssertEqual(AppThemeMode.light.nsAppearance?.name, .aqua)
        XCTAssertEqual(AppThemeMode.dark.nsAppearance?.name, .darkAqua)

        let lightCanvas = ThemePalette.canvasGradientColors(for: .light)
        let darkCanvas = ThemePalette.canvasGradientColors(for: .dark)
        XCTAssertEqual(lightCanvas.count, darkCanvas.count)
        XCTAssertFalse(lightCanvas.isEmpty)

        // Compare first canvas gradient stop luminance in sRGB to ensure Light != Dark.
        let lightRGBA = sRGBComponents(lightCanvas[0])
        let darkRGBA = sRGBComponents(darkCanvas[0])
        let lightLum = 0.2126 * lightRGBA.r + 0.7152 * lightRGBA.g + 0.0722 * lightRGBA.b
        let darkLum = 0.2126 * darkRGBA.r + 0.7152 * darkRGBA.g + 0.0722 * darkRGBA.b
        XCTAssertGreaterThan(lightLum, darkLum + 0.4, "Light canvas must be substantially brighter than Dark canvas")

        let lightHeader = ThemePalette.headerGradientColors(for: .light)
        let darkHeader = ThemePalette.headerGradientColors(for: .dark)
        let lightHeaderRGBA = sRGBComponents(lightHeader[0])
        let darkHeaderRGBA = sRGBComponents(darkHeader[0])
        let lightHeaderLum = 0.2126 * lightHeaderRGBA.r + 0.7152 * lightHeaderRGBA.g + 0.0722 * lightHeaderRGBA.b
        let darkHeaderLum = 0.2126 * darkHeaderRGBA.r + 0.7152 * darkHeaderRGBA.g + 0.0722 * darkHeaderRGBA.b
        XCTAssertLessThan(lightHeaderLum, darkHeaderLum - 0.4, "Light header text must be substantially darker than Dark header text")
    }

    private func sRGBComponents(_ color: Color) -> (r: Double, g: Double, b: Double, a: Double) {
        let nsColor = NSColor(color).usingColorSpace(.sRGB) ?? .gray
        return (
            Double(nsColor.redComponent),
            Double(nsColor.greenComponent),
            Double(nsColor.blueComponent),
            Double(nsColor.alphaComponent)
        )
    }
}
