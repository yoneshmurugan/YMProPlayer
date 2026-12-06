// SmartPlaylistTests.swift
// ytsplayerTests

import XCTest
import GRDB
@testable import YM_Pro

final class SmartPlaylistTests: XCTestCase {

    private var tempDir: URL!
    private var db: DatabasePool!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("SmartPlaylistTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        tempDir = base

        var config = Configuration()
        config.prepareDatabase { dbConn in
            try dbConn.execute(sql: "PRAGMA journal_mode = WAL")
            try dbConn.execute(sql: "PRAGMA foreign_keys = ON")
        }
        db = try DatabasePool(path: base.appendingPathComponent("smart_test.db").path, configuration: config)
        try AppDatabase.migrate(db)
        try seedSampleLibrary()
    }

    override func tearDownWithError() throws {
        db = nil
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    func testSmartPlaylistALLAndANYRules() throws {
        // ALL: Hi-Res FLAC (>= 96000 Hz AND format = flac)
        let allDef = SmartPlaylistDefinition(
            matchMode: .all,
            rules: [
                SmartPlaylistRule(field: .sampleRate, op: .atLeast, value: "96000"),
                SmartPlaylistRule(field: .format, op: .equals, value: "flac")
            ],
            sortBy: .title,
            sortAscending: true
        )
        let allResults = try db.evaluateSmartPlaylist(allDef)
        XCTAssertEqual(allResults.map(\.title), ["Alpha DSD-Style FLAC", "Gamma Jazz"])

        // ANY: Favorite OR Play Count >= 10
        let anyDef = SmartPlaylistDefinition(
            matchMode: .any,
            rules: [
                SmartPlaylistRule(field: .isFavorite, op: .isTrue),
                SmartPlaylistRule(field: .playCount, op: .atLeast, value: "10")
            ],
            sortBy: .playCount,
            sortAscending: false
        )
        let anyResults = try db.evaluateSmartPlaylist(anyDef)
        XCTAssertEqual(anyResults.map(\.title), ["Beta Rock MP3", "Alpha DSD-Style FLAC", "Delta Classical WAV"])
    }

    func testSmartPlaylistSampleRateBitDepthIsFavoriteFormatPlayCountSortAndLimit() throws {
        let def = SmartPlaylistDefinition(
            matchMode: .all,
            rules: [
                SmartPlaylistRule(field: .bitDepth, op: .atLeast, value: "24"),
                SmartPlaylistRule(field: .sampleRate, op: .greaterThan, value: "44100"),
                SmartPlaylistRule(field: .isFavorite, op: .isFalse),
                SmartPlaylistRule(field: .format, op: .notEquals, value: "mp3"),
                SmartPlaylistRule(field: .playCount, op: .atMost, value: "5")
            ],
            sortBy: .sampleRate,
            sortAscending: false,
            limit: 1
        )

        let tracks = try db.evaluateSmartPlaylist(def)
        XCTAssertEqual(tracks.count, 1)
        XCTAssertEqual(tracks.first?.title, "Gamma Jazz")
        XCTAssertEqual(try db.previewSmartPlaylistCount(definition: def), 1)
    }

    func testSmartPlaylistPersistenceAndDynamicCounts() throws {
        let initialDef = SmartPlaylistDefinition(
            matchMode: .all,
            rules: [
                SmartPlaylistRule(field: .genre, op: .contains, value: "Jazz"),
                SmartPlaylistRule(field: .year, op: .atLeast, value: "2020")
            ],
            sortBy: .year,
            sortAscending: false
        )

        let smartId = try db.createSmartPlaylist(name: "Modern Jazz", definition: initialDef)
        let playlistsBefore = try db.fetchPlaylists()
        let created = try XCTUnwrap(playlistsBefore.first { $0.id == smartId })
        XCTAssertTrue(created.isSmart)
        XCTAssertEqual(created.trackCount, 1)
        XCTAssertEqual(created.smartDefinition, initialDef)

        let fetchedTracks = try db.fetchTracks(forPlaylistId: smartId)
        XCTAssertEqual(fetchedTracks.map(\.title), ["Gamma Jazz"])

        // Update rules to match Favorites instead
        let updatedDef = SmartPlaylistDefinition(
            matchMode: .all,
            rules: [SmartPlaylistRule(field: .isFavorite, op: .isTrue)],
            sortBy: .title,
            sortAscending: true
        )
        try db.updateSmartPlaylist(id: smartId, name: "My Favorites", definition: updatedDef)

        let playlistsAfter = try db.fetchPlaylists()
        let updated = try XCTUnwrap(playlistsAfter.first { $0.id == smartId })
        XCTAssertEqual(updated.name, "My Favorites")
        XCTAssertEqual(updated.trackCount, 2)
        XCTAssertEqual(try db.fetchTracks(forSmartPlaylistId: smartId).map(\.title), [
            "Alpha DSD-Style FLAC",
            "Delta Classical WAV"
        ])
    }

    // MARK: - Helpers

    private func seedSampleLibrary() throws {
        try db.write { dbConn in
            try dbConn.execute(sql: "INSERT INTO artists (name) VALUES ('Miles'), ('Radiohead'), ('Berlin Phil')")
            let artist1 = try Int64.fetchOne(dbConn, sql: "SELECT id FROM artists WHERE name = 'Miles'")!
            let artist2 = try Int64.fetchOne(dbConn, sql: "SELECT id FROM artists WHERE name = 'Radiohead'")!
            let artist3 = try Int64.fetchOne(dbConn, sql: "SELECT id FROM artists WHERE name = 'Berlin Phil'")!

            try dbConn.execute(sql: "INSERT INTO albums (title, artistId, year) VALUES ('Blue Note', ?, 2022)", arguments: [artist1])
            let album1 = dbConn.lastInsertedRowID
            try dbConn.execute(sql: "INSERT INTO albums (title, artistId, year) VALUES ('OK Computer', ?, 1997)", arguments: [artist2])
            let album2 = dbConn.lastInsertedRowID
            try dbConn.execute(sql: "INSERT INTO albums (title, artistId, year) VALUES ('Symphony', ?, 2019)", arguments: [artist3])
            let album3 = dbConn.lastInsertedRowID

            try dbConn.execute(sql: """
                INSERT INTO tracks (filePath, title, albumId, artistId, trackNumber, discNumber, duration, sampleRate, bitDepth, channels, playCount, isFavorite, genre)
                VALUES
                ('/music/jazz/alpha.flac', 'Alpha DSD-Style FLAC', ?, ?, 1, 1, 240.0, 192000, 24, 2, 8, 1, 'Ambient'),
                ('/music/rock/beta.mp3',   'Beta Rock MP3',        ?, ?, 1, 1, 210.0, 44100,  16, 2, 15, 0, 'Alternative Rock'),
                ('/music/jazz/gamma.flac', 'Gamma Jazz',           ?, ?, 2, 1, 310.0, 96000,  24, 2, 2, 0, 'Modal Jazz'),
                ('/music/class/delta.wav', 'Delta Classical WAV',  ?, ?, 1, 1, 420.0, 48000,  24, 2, 1, 1, 'Classical')
            """, arguments: [album1, artist1, album2, artist2, album1, artist1, album3, artist3])
        }
    }
}
