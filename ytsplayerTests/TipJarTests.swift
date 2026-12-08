import XCTest
import SwiftUI
import AppKit
import GRDB
@testable import YM_Pro

@MainActor
final class TipJarTests: XCTestCase {

    func testTipTierIdentifiersMatchBundlePrefixAndAreUnique() {
        let tiers = TipJarManager.tiers
        XCTAssertEqual(tiers.count, 4)

        let ids = tiers.map(\.id)
        XCTAssertTrue(ids.contains("com.yonesh.ympro.mac.tip.small"))
        XCTAssertEqual(Set(ids).count, tiers.count, "Tip tier product IDs must be unique")
        for id in ids {
            XCTAssertTrue(id.hasPrefix("com.yonesh.ympro.mac.tip."), "Unexpected product ID prefix: \(id)")
        }
    }

    func testStoreKitConfigurationContainsAllTipProducts() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let storekitURL = projectRoot.appendingPathComponent("YMPro.storekit")
        XCTAssertTrue(FileManager.default.fileExists(atPath: storekitURL.path), "YMPro.storekit should exist at project root")

        let data = try Data(contentsOf: storekitURL)
        let json = try XCTSerializationHelper.decodeStoreKitJSON(from: data)
        let products = json["products"] as? [[String: Any]] ?? []
        let configuredIDs = Set(products.compactMap { $0["productID"] as? String })

        for tier in TipJarManager.tiers {
            XCTAssertTrue(configuredIDs.contains(tier.id), "YMPro.storekit missing product \(tier.id)")
        }
        for product in products {
            XCTAssertEqual(product["type"] as? String, "Consumable")
        }
    }

    func testRecordSuccessfulTipPersistsTipCountAndThankYouMessage() {
        let suiteName = "com.yonesh.ympro.tests.tipjar.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = TipJarManager(userDefaults: defaults, startTransactionListener: false)
        XCTAssertEqual(manager.totalTipsCount, 0)

        manager.recordSuccessfulTip(productName: "Buy Me a Coffee")
        XCTAssertEqual(manager.totalTipsCount, 1)
        XCTAssertFalse(manager.statusIsError)
        XCTAssertTrue(manager.statusMessage?.contains("Buy Me a Coffee") == true)

        let reloaded = TipJarManager(userDefaults: defaults, startTransactionListener: false)
        XCTAssertEqual(reloaded.totalTipsCount, 1)
    }

    func testTipJarSupporterStatusTransitionsAcrossMultipleTips() {
        let suiteName = "com.yonesh.ympro.tests.tipjar.transitions.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = TipJarManager(userDefaults: defaults, startTransactionListener: false)
        XCTAssertEqual(manager.totalTipsCount, 0)
        XCTAssertNil(manager.statusMessage)
        XCTAssertFalse(manager.statusIsError)
        XCTAssertTrue(TipJarManager.tiers.allSatisfy { manager.product(for: $0) == nil })

        manager.recordSuccessfulTip(productName: "Coffee")
        XCTAssertEqual(manager.totalTipsCount, 1)
        XCTAssertFalse(manager.statusIsError)
        XCTAssertTrue(manager.statusMessage?.contains("Coffee") == true)

        manager.recordSuccessfulTip(productName: "Hi-Res Supporter")
        XCTAssertEqual(manager.totalTipsCount, 2)
        XCTAssertFalse(manager.statusIsError)
        XCTAssertTrue(manager.statusMessage?.contains("Hi-Res Supporter") == true)

        let reloaded = TipJarManager(userDefaults: defaults, startTransactionListener: false)
        XCTAssertEqual(reloaded.totalTipsCount, 2)
        XCTAssertNil(reloaded.statusMessage)
        XCTAssertFalse(reloaded.statusIsError)
    }

    func testWhatsNewSheetViewLayoutAndCallbacks() {
        var continueCalls = 0
        var supportCalls = 0

        let sheet = WhatsNewSheetView(
            version: "2.3.1",
            onContinue: { continueCalls += 1 },
            onSupport: { supportCalls += 1 }
        )
        XCTAssertEqual(sheet.version, "2.3.1")

        let hostingView = NSHostingView(rootView: sheet)
        hostingView.layoutSubtreeIfNeeded()
        XCTAssertEqual(hostingView.fittingSize.width, 560, accuracy: 1.0)
        XCTAssertGreaterThan(hostingView.fittingSize.height, 200)

        sheet.onSupport()
        sheet.onContinue()
        XCTAssertEqual(supportCalls, 1)
        XCTAssertEqual(continueCalls, 1)
    }

    func testAppDatabaseFetchTotalPlayCountEmptyAndMultipleTracks() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TipJarPlayCountTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var config = Configuration()
        config.prepareDatabase { dbConn in
            try dbConn.execute(sql: "PRAGMA journal_mode = WAL")
            try dbConn.execute(sql: "PRAGMA foreign_keys = ON")
        }
        let db = try DatabasePool(path: tempDir.appendingPathComponent("playcount_test.db").path, configuration: config)
        try AppDatabase.migrate(db)

        XCTAssertEqual(try db.fetchTotalPlayCount(), 0)

        let firstTrackId: Int64 = try db.write { dbConn in
            try dbConn.execute(sql: "INSERT INTO artists (name) VALUES ('Test Artist')")
            let artistId = dbConn.lastInsertedRowID
            try dbConn.execute(sql: "INSERT INTO albums (title, artistId, year) VALUES ('Test Album', ?, 2026)", arguments: [artistId])
            let albumId = dbConn.lastInsertedRowID

            try dbConn.execute(sql: """
                INSERT INTO tracks (filePath, title, albumId, artistId, trackNumber, discNumber, duration, sampleRate, bitDepth, channels, playCount)
                VALUES
                ('/music/t1.flac', 'Track One', ?, ?, 1, 1, 200.0, 96000, 24, 2, 4),
                ('/music/t2.flac', 'Track Two', ?, ?, 2, 1, 240.0, 44100, 16, 2, 11),
                ('/music/t3.flac', 'Track Three', ?, ?, 3, 1, 180.0, 48000, 24, 2, 0),
                ('/music/t4.flac', 'Track Four', ?, ?, 4, 1, 320.0, 192000, 24, 2, 7)
            """, arguments: [albumId, artistId, albumId, artistId, albumId, artistId, albumId, artistId])

            return try Int64.fetchOne(dbConn, sql: "SELECT id FROM tracks WHERE filePath = '/music/t1.flac'")!
        }

        XCTAssertEqual(try db.fetchTotalPlayCount(), 22)

        try db.incrementPlayCount(forTrackId: firstTrackId)
        XCTAssertEqual(try db.fetchTotalPlayCount(), 23)
    }

    func testSignalPathCardExporterRendersRetinaImageAndPNGData() throws {
        let sampleArtwork = NSImage(size: NSSize(width: 64, height: 64))
        sampleArtwork.lockFocus()
        NSColor.systemPurple.setFill()
        NSRect(x: 0, y: 0, width: 64, height: 64).fill()
        sampleArtwork.unlockFocus()

        let hiResSnapshot = SignalPathCardSnapshot(
            trackTitle: "So What",
            artistName: "Miles Davis",
            albumTitle: "Kind of Blue",
            artworkImage: sampleArtwork,
            statusTitle: "Lossless · Bit-Perfect",
            statusIcon: "checkmark.seal.fill",
            isHiRes: true,
            isBitPerfect: true,
            isHogMode: true,
            sourceFormat: "FLAC · 192 kHz · 24-bit · Stereo",
            sourceBadge: "HI-RES",
            dspSummary: "Bypassed (Bit-Transparent)",
            dspActive: false,
            halRateSummary: "Native 192 kHz",
            halRatioBadge: "1:1",
            outputDeviceName: "Topping E30 II"
        )

        let hiResImage = try XCTUnwrap(SignalPathCardExporter.renderImage(snapshot: hiResSnapshot))
        XCTAssertEqual(hiResImage.size, SignalPathCardExporter.cardSize)

        let hiResBitmap = try XCTUnwrap(hiResImage.representations.compactMap { $0 as? NSBitmapImageRep }.first)
        XCTAssertEqual(
            hiResBitmap.pixelsWide,
            Int(SignalPathCardExporter.cardSize.width * SignalPathCardExporter.renderScale)
        )
        XCTAssertEqual(
            hiResBitmap.pixelsHigh,
            Int(SignalPathCardExporter.cardSize.height * SignalPathCardExporter.renderScale)
        )

        let png = try XCTUnwrap(SignalPathCardExporter.pngData(snapshot: hiResSnapshot))
        XCTAssertGreaterThan(png.count, 1000)
        XCTAssertEqual(Array(png.prefix(4)), [0x89, 0x50, 0x4E, 0x47])

        let idleSnapshot = SignalPathCardSnapshot(
            trackTitle: "YM Pro Audio Engine",
            artistName: "Ready for Bit-Perfect Playback",
            artworkImage: nil,
            statusTitle: "Signal Path Idle",
            statusIcon: "waveform",
            statusColor: .secondary,
            isHiRes: false,
            isBitPerfect: false,
            isHogMode: false,
            sourceFormat: "No track playing",
            sourceBadge: nil,
            dspSummary: "EQ: Harman Target",
            dspActive: true,
            halRateSummary: "Standby",
            halRatioBadge: nil,
            outputDeviceName: "MacBook Pro Speakers"
        )

        let idleImage = try XCTUnwrap(SignalPathCardExporter.renderImage(snapshot: idleSnapshot))
        XCTAssertEqual(idleImage.size, SignalPathCardExporter.cardSize)
        let idleBitmap = try XCTUnwrap(idleImage.representations.compactMap { $0 as? NSBitmapImageRep }.first)
        XCTAssertEqual(
            idleBitmap.pixelsWide,
            Int(SignalPathCardExporter.cardSize.width * SignalPathCardExporter.renderScale)
        )
        XCTAssertEqual(
            idleBitmap.pixelsHigh,
            Int(SignalPathCardExporter.cardSize.height * SignalPathCardExporter.renderScale)
        )

        let pasteboard = NSPasteboard(name: NSPasteboard.Name("com.yonesh.ympro.tests.signalpath.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(SignalPathCardExporter.copyToPasteboard(snapshot: hiResSnapshot, pasteboard: pasteboard))
        let copiedPNG = try XCTUnwrap(pasteboard.data(forType: .png))
        XCTAssertEqual(Array(copiedPNG.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
    }

    func testNormalizedVersionAndSemverUpdateComparison() {
        XCTAssertEqual(TipJarManager.normalizedVersionString("V2.3.1"), "2.3.1")
        XCTAssertEqual(TipJarManager.normalizedVersionString("  v2.4.0 "), "2.4.0")
        XCTAssertEqual(TipJarManager.normalizedVersionString("2.3.1"), "2.3.1")

        XCTAssertTrue(TipJarManager.isVersion("V2.3.2", newerThan: "2.3.1"))
        XCTAssertTrue(TipJarManager.isVersion("v2.4.0", newerThan: "2.3.1"))
        XCTAssertTrue(TipJarManager.isVersion("2.3.10", newerThan: "2.3.2"))
        XCTAssertFalse(TipJarManager.isVersion("V2.3.1", newerThan: "2.3.1"))
        XCTAssertFalse(TipJarManager.isVersion("v2.2.2", newerThan: "2.3.1"))
    }
}

private enum XCTSerializationHelper {
    static func decodeStoreKitJSON(from data: Data) throws -> [String: Any] {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "TipJarTests", code: 1)
        }
        return obj
    }
}
