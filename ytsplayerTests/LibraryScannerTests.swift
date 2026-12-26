// LibraryScannerTests.swift
// ytsplayerTests

import XCTest
import AVFoundation
import GRDB
@testable import YM_Pro

final class LibraryScannerTests: XCTestCase {

    private var tempDir: URL!
    private var db: DatabasePool!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("YMProTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        tempDir = base

        var config = Configuration()
        config.prepareDatabase { dbConn in
            try dbConn.execute(sql: "PRAGMA journal_mode = WAL")
            try dbConn.execute(sql: "PRAGMA synchronous = NORMAL")
            try dbConn.execute(sql: "PRAGMA foreign_keys = ON")
        }
        let dbURL = base.appendingPathComponent("test_library.db")
        db = try DatabasePool(path: dbURL.path, configuration: config)
        try Self.createAppSchema(in: db)
    }

    override func tearDownWithError() throws {
        db = nil
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    // MARK: - Tests

    @MainActor
    func testComplexNestedFoldersWithUnderscoreAndOverFiftyTracks() async throws {
        let libraryRoot = tempDir.appendingPathComponent("Hindi", isDirectory: true)
        let singlesDir = libraryRoot.appendingPathComponent("1Singles", isDirectory: true)
        let underscoreDir = libraryRoot.appendingPathComponent("Enna Sona (From _OK Jaanu_)", isDirectory: true)
        let underscoreSiblingDir = libraryRoot.appendingPathComponent("Enna Sona (From XOK JaanuX)", isDirectory: true)
        let albumDisc1Dir = libraryRoot.appendingPathComponent("Brahmastra/Disc 1", isDirectory: true)
        let albumDisc2Dir = libraryRoot.appendingPathComponent("Brahmastra/Disc 2", isDirectory: true)

        for dir in [singlesDir, underscoreDir, underscoreSiblingDir, albumDisc1Dir, albumDisc2Dir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        // Create 56 tracks (> 50-track batch size) with overlapping album/artist/year metadata
        // across subfolders to verify the batch DB foreign-key/lastInsertedRowID fix.
        for i in 1...30 {
            let fileURL = singlesDir.appendingPathComponent("Single_\(String(format: "%02d", i)).wav")
            try Self.writeWAVWithID3Tag(
                at: fileURL,
                sampleRate: 44100,
                bitsPerSample: 24,
                durationSeconds: 0.1,
                title: "Single \(i)",
                artist: "Shared Artist",
                album: "Singles Collection",
                year: 2023
            )
        }

        let ennaURL = underscoreDir.appendingPathComponent("Enna Sona.wav")
        try Self.writeWAVWithID3Tag(
            at: ennaURL,
            sampleRate: 48000,
            bitsPerSample: 24,
            durationSeconds: 0.1,
            title: "Enna Sona",
            artist: "A. R. Rahman",
            album: "OK Jaanu",
            year: 2017
        )

        let siblingURL = underscoreSiblingDir.appendingPathComponent("Not Underscore.wav")
        try Self.writeWAVWithID3Tag(
            at: siblingURL,
            sampleRate: 44100,
            bitsPerSample: 16,
            durationSeconds: 0.1,
            title: "Sibling Track",
            artist: "Other Artist",
            album: "Other Album",
            year: 2018
        )

        for i in 1...12 {
            let disc1URL = albumDisc1Dir.appendingPathComponent("Track_\(i).wav")
            try Self.writeWAVWithID3Tag(
                at: disc1URL,
                sampleRate: 96000,
                bitsPerSample: 24,
                durationSeconds: 0.1,
                title: "Brahmastra D1 \(i)",
                artist: "Pritam",
                album: "Brahmastra",
                year: 2022
            )
            let disc2URL = albumDisc2Dir.appendingPathComponent("Track_\(i).wav")
            try Self.writeWAVWithID3Tag(
                at: disc2URL,
                sampleRate: 96000,
                bitsPerSample: 24,
                durationSeconds: 0.1,
                title: "Brahmastra D2 \(i)",
                artist: "Pritam",
                album: "Brahmastra",
                year: 2022
            )
        }

        let scanner = LibraryScanner(db: db)
        await scanner.scan(folders: [libraryRoot])

        XCTAssertNil(scanner.lastError)
        XCTAssertFalse(scanner.isScanning)
        XCTAssertEqual(try db.countAllTracks(), 56, "All 56 tracks across complex folders must persist without batch rollback")

        // Verify SQLite LIKE wildcard escaping for folders containing '_'
        XCTAssertEqual(try db.countAllTracks(filterPath: underscoreDir.path), 1)
        let firstUnderscoreTrack = try db.fetchFirstTrackInFolder(path: underscoreDir.path)
        XCTAssertEqual(firstUnderscoreTrack?.filePath, ennaURL.path)

        let ennaRecord = try db.fetchTrack(byPath: ennaURL.path)
        XCTAssertEqual(ennaRecord?.title, "Enna Sona")
        XCTAssertEqual(ennaRecord?.artistName, "A. R. Rahman")
        XCTAssertEqual(ennaRecord?.albumTitle, "OK Jaanu")
        XCTAssertEqual(ennaRecord?.sampleRate, 48000)
        XCTAssertEqual(ennaRecord?.bitDepth, 24)
        XCTAssertGreaterThan(ennaRecord?.duration ?? 0, 0)

        let albums = try db.fetchAlbumViewModels()
        XCTAssertTrue(albums.contains(where: { $0.title == "Brahmastra" && $0.trackCount == 24 }))
        XCTAssertTrue(albums.contains(where: { $0.title == "Singles Collection" && $0.trackCount == 30 }))
    }

    @MainActor
    func testAVFoundationFallbackAndNullYearAlbumGroupingWithoutDrop() async throws {
        let albumDir = tempDir.appendingPathComponent("Untagged Album", isDirectory: true)
        try FileManager.default.createDirectory(at: albumDir, withIntermediateDirectories: true)

        // Plain PCM WAV with NO ID3/TagLib metadata tags — exercises AVAudioFile/AVURLAsset + folder fallback
        let track1 = albumDir.appendingPathComponent("01 First Song.wav")
        let track2 = albumDir.appendingPathComponent("02 Second Song.wav")
        try Self.writePlainPCMWAV(at: track1, sampleRate: 48000, bitsPerSample: 24, durationSeconds: 0.15)
        try Self.writePlainPCMWAV(at: track2, sampleRate: 48000, bitsPerSample: 24, durationSeconds: 0.15)

        let scanner = LibraryScanner(db: db)
        await scanner.scan(folders: [tempDir])

        XCTAssertEqual(try db.countAllTracks(), 2)
        let t1 = try db.fetchTrack(byPath: track1.path)
        let t2 = try db.fetchTrack(byPath: track2.path)
        XCTAssertEqual(t1?.title, "01 First Song")
        XCTAssertEqual(t1?.albumTitle, "Untagged Album")
        XCTAssertEqual(t1?.sampleRate, 48000)
        XCTAssertEqual(t1?.bitDepth, 24)
        XCTAssertEqual(t2?.albumTitle, "Untagged Album")

        let albumCount = try await db.read { dbConn in
            try Int.fetchOne(dbConn, sql: "SELECT COUNT(*) FROM albums WHERE title = 'Untagged Album'")
        }
        XCTAssertEqual(albumCount, 1, "Tracks with nil year in same folder/album must share one album row cleanly")
    }

    @MainActor
    func testSidecarLrcLyricsAndPreservationAcrossIncrementalRescan() async throws {
        let folder = tempDir.appendingPathComponent("Watched", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let audioURL = folder.appendingPathComponent("Midnight.wav")
        let lrcURL = folder.appendingPathComponent("Midnight.lrc")
        try Self.writeWAVWithID3Tag(
            at: audioURL,
            sampleRate: 44100,
            bitsPerSample: 16,
            durationSeconds: 0.1,
            title: "Midnight",
            artist: "Artist One",
            album: "Night Album",
            year: 2024
        )
        try "[00:01.00]Initial sidecar lyric".write(to: lrcURL, atomically: true, encoding: .utf8)

        let scanner = LibraryScanner(db: db)
        await scanner.scan(folders: [folder])

        let initialTrack = try XCTUnwrap(try db.fetchTrack(byPath: audioURL.path))
        XCTAssertEqual(initialTrack.lyrics, "[00:01.00]Initial sidecar lyric")

        // Attach playlist membership, play count, and favorite state
        let playlistId = try db.createPlaylist(name: "Test Playlist")
        try db.addTracksToPlaylist(playlistId: playlistId, trackIds: [initialTrack.id])
        try db.incrementPlayCount(forTrackId: initialTrack.id)
        let favResult = try db.toggleFavorite(forTrackId: initialTrack.id)
        XCTAssertTrue(favResult)

        // Update .lrc sidecar and trigger incremental scan on the .lrc URL
        try "[00:02.50]Updated sidecar lyric".write(to: lrcURL, atomically: true, encoding: .utf8)
        await scanner.scanFiles([lrcURL], folders: [folder])

        let updatedTrack = try XCTUnwrap(try db.fetchTrack(byPath: audioURL.path))
        XCTAssertEqual(updatedTrack.id, initialTrack.id, "Incremental update must update in-place without changing track ID")
        XCTAssertEqual(updatedTrack.lyrics, "[00:02.50]Updated sidecar lyric")
        XCTAssertEqual(updatedTrack.playCount, 1, "playCount must be preserved across incremental updates")
        XCTAssertTrue(updatedTrack.isFavorite, "isFavorite must be preserved across incremental updates")

        let playlistTracks = try db.fetchTracksForPlaylist(playlistId: playlistId)
        XCTAssertEqual(playlistTracks.map(\.id), [initialTrack.id], "playlist_tracks must not be deleted by ON CONFLICT REPLACE")
    }

    @MainActor
    func testIncrementalAdditionAndPruneMissingFiles() async throws {
        let folder = tempDir.appendingPathComponent("SyncFolder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let oneURL = folder.appendingPathComponent("One.wav")
        let twoURL = folder.appendingPathComponent("Two.wav")
        let threeURL = folder.appendingPathComponent("Three.wav")

        try Self.writeWAVWithID3Tag(
            at: oneURL, sampleRate: 44100, bitsPerSample: 16, durationSeconds: 0.1,
            title: "One", artist: "Artist A", album: "Album A", year: 2020
        )
        try Self.writeWAVWithID3Tag(
            at: twoURL, sampleRate: 44100, bitsPerSample: 16, durationSeconds: 0.1,
            title: "Two", artist: "Artist B", album: "Album B", year: 2021
        )

        let scanner = LibraryScanner(db: db)
        await scanner.scan(folders: [folder])
        XCTAssertEqual(try db.countAllTracks(), 2)

        // Add Three.wav incrementally
        try Self.writeWAVWithID3Tag(
            at: threeURL, sampleRate: 44100, bitsPerSample: 16, durationSeconds: 0.1,
            title: "Three", artist: "Artist C", album: "Album C", year: 2022
        )
        await scanner.scanFiles([threeURL], folders: [folder])
        XCTAssertEqual(try db.countAllTracks(), 3)

        // Delete Two.wav and prune
        try FileManager.default.removeItem(at: twoURL)
        let deleted = await scanner.pruneMissingFiles(in: [folder])
        XCTAssertEqual(deleted, 1)
        XCTAssertEqual(try db.countAllTracks(), 2)
        XCTAssertNil(try db.fetchTrack(byPath: twoURL.path))
        XCTAssertNotNil(try db.fetchTrack(byPath: oneURL.path))
        XCTAssertNotNil(try db.fetchTrack(byPath: threeURL.path))

        // Orphaned Artist B / Album B should also be cleaned up
        let remainingAlbums = try db.fetchAlbumViewModels()
        XCTAssertFalse(remainingAlbums.contains(where: { $0.title == "Album B" }))
    }

    func testFileStabilityCheckRejectsZeroByteFileAndAcceptsValidFile() async throws {
        let zeroURL = tempDir.appendingPathComponent("empty.wav")
        FileManager.default.createFile(atPath: zeroURL.path, contents: Data())
        let zeroStable = await LibraryScanner.waitForFileStability(
            zeroURL,
            maxAttempts: 2,
            pollIntervalNanoseconds: 10_000_000
        )
        XCTAssertFalse(zeroStable)

        let validURL = tempDir.appendingPathComponent("ready.wav")
        try Self.writePlainPCMWAV(at: validURL, sampleRate: 44100, bitsPerSample: 16, durationSeconds: 0.05)
        let validStable = await LibraryScanner.waitForFileStability(
            validURL,
            maxAttempts: 3,
            pollIntervalNanoseconds: 10_000_000
        )
        XCTAssertTrue(validStable)
    }

    func testID3v2USLTAndBitsPerSampleExtractionViaMetadataBridge() throws {
        let wavURL = tempDir.appendingPathComponent("uslt_24bit.wav")
        try Self.writeWAVWithID3Tag(
            at: wavURL,
            sampleRate: 96000,
            bitsPerSample: 24,
            durationSeconds: 0.1,
            title: "HiRes Song",
            artist: "Test Artist",
            album: "HiRes Album",
            year: 2025,
            lyrics: "Line 1\nLine 2"
        )

        var meta = ExtractedTrackMetadata()
        let ok = ExtractFLACMetadata(wavURL.path, &meta)
        defer { ExtractedMetadata_FreeArtwork(&meta) }

        XCTAssertTrue(ok)
        XCTAssertEqual(meta.sampleRate, 96000)
        XCTAssertEqual(meta.bitDepth, 24)
        let extractedLyrics = meta.lyricsData.map { String(cString: $0) }
        XCTAssertEqual(extractedLyrics, "Line 1\nLine 2")
    }

    @MainActor
    func testUpdateTrackMetadataCleansOrphansAndKeepsAlbumsPopulated() async throws {
        let folderA = tempDir.appendingPathComponent("FolderA", isDirectory: true)
        let folderB = tempDir.appendingPathComponent("FolderB", isDirectory: true)
        try FileManager.default.createDirectory(at: folderA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folderB, withIntermediateDirectories: true)

        let soloURL = folderA.appendingPathComponent("Solo.wav")
        let duo1URL = folderB.appendingPathComponent("Duo1.wav")
        let duo2URL = folderB.appendingPathComponent("Duo2.wav")

        try Self.writeWAVWithID3Tag(
            at: soloURL, sampleRate: 44100, bitsPerSample: 16, durationSeconds: 0.2,
            title: "Solo Original", artist: "Old Solo Artist", album: "Old Solo Album", year: 2019
        )
        try Self.writeWAVWithID3Tag(
            at: duo1URL, sampleRate: 48000, bitsPerSample: 24, durationSeconds: 0.25,
            title: "Duo One", artist: "Old Duo Artist", album: "Old Duo Album", year: 2020
        )
        try Self.writeWAVWithID3Tag(
            at: duo2URL, sampleRate: 48000, bitsPerSample: 24, durationSeconds: 0.3,
            title: "Duo Two", artist: "Old Duo Artist", album: "Old Duo Album", year: 2020
        )

        let scanner = LibraryScanner(db: db)
        await scanner.scan(folders: [folderA, folderB])
        XCTAssertEqual(try db.countAllTracks(), 3)

        // Verify fetchTracksTotals unfiltered and filtered
        let allTotals = try db.fetchTracksTotals()
        XCTAssertEqual(allTotals.count, 3)
        XCTAssertGreaterThan(allTotals.duration, 0.5)
        XCTAssertGreaterThan(allTotals.size, 0)

        let folderATotals = try db.fetchTracksTotals(filterPath: folderA.path)
        XCTAssertEqual(folderATotals.count, 1)
        XCTAssertLessThan(folderATotals.size, allTotals.size)

        // 1. Edit the solo-album track to a new artist & album -> old album & artist must be pruned,
        // and the updated album must remain populated and fetchable via fetchTracks(forAlbumId:).
        let soloTrack = try XCTUnwrap(try db.fetchTrack(byPath: soloURL.path))
        try db.updateTrackMetadata(
            trackId: soloTrack.id,
            title: "Solo Renamed",
            artist: "New Solo Artist",
            album: "New Solo Album",
            albumArtist: "",
            year: 2025,
            trackNumber: 3,
            genre: "Ambient",
            composer: "Composer X",
            comment: "Updated note",
            publisher: "Label Y",
            isrc: "USRC12345678",
            bpm: 120,
            artworkCachePath: nil
        )

        let albumsAfterSoloEdit = try db.fetchAlbumViewModels()
        XCTAssertFalse(albumsAfterSoloEdit.contains(where: { $0.title == "Old Solo Album" }))
        let newSoloAlbum = try XCTUnwrap(albumsAfterSoloEdit.first(where: { $0.title == "New Solo Album" }))
        XCTAssertEqual(newSoloAlbum.trackCount, 1)
        XCTAssertEqual(newSoloAlbum.artistName, "New Solo Artist")
        XCTAssertEqual(newSoloAlbum.year, 2025)

        let newSoloAlbumTracks = try db.fetchTracks(forAlbumId: newSoloAlbum.id)
        XCTAssertEqual(newSoloAlbumTracks.count, 1)
        XCTAssertEqual(newSoloAlbumTracks[0].title, "Solo Renamed")
        XCTAssertEqual(newSoloAlbumTracks[0].genre, "Ambient")
        XCTAssertEqual(newSoloAlbumTracks[0].composer, "Composer X")
        XCTAssertEqual(newSoloAlbumTracks[0].bpm, 120)

        let orphanSoloCounts = try await db.read { dbConn in
            (
                albums: try Int.fetchOne(dbConn, sql: "SELECT COUNT(*) FROM albums WHERE title = 'Old Solo Album'") ?? -1,
                artists: try Int.fetchOne(dbConn, sql: "SELECT COUNT(*) FROM artists WHERE name = 'Old Solo Artist'") ?? -1
            )
        }
        XCTAssertEqual(orphanSoloCounts.albums, 0)
        XCTAssertEqual(orphanSoloCounts.artists, 0)

        // 2. Edit first track of 2-track album -> old album stays with 1 track, new album gets 1 track.
        let duo1 = try XCTUnwrap(try db.fetchTrack(byPath: duo1URL.path))
        let duo2 = try XCTUnwrap(try db.fetchTrack(byPath: duo2URL.path))

        try db.updateTrackMetadata(
            trackId: duo1.id,
            title: "Duo One Moved",
            artist: "New Duo Artist",
            album: "New Duo Album",
            albumArtist: "New Duo Artist",
            year: 2026,
            trackNumber: 1,
            genre: nil, composer: nil, comment: nil, publisher: nil, isrc: nil, bpm: nil,
            artworkCachePath: nil
        )

        let albumsAfterFirstMove = try db.fetchAlbumViewModels()
        let remainingOldDuo = try XCTUnwrap(albumsAfterFirstMove.first(where: { $0.title == "Old Duo Album" }))
        let createdNewDuo = try XCTUnwrap(albumsAfterFirstMove.first(where: { $0.title == "New Duo Album" }))
        XCTAssertEqual(remainingOldDuo.trackCount, 1)
        XCTAssertEqual(createdNewDuo.trackCount, 1)
        XCTAssertEqual(try db.fetchTracks(forAlbumId: remainingOldDuo.id).map(\.id), [duo2.id])
        XCTAssertEqual(try db.fetchTracks(forAlbumId: createdNewDuo.id).map(\.id), [duo1.id])

        // Move second track too -> Old Duo Album & Old Duo Artist are now orphaned and pruned
        try db.updateTrackMetadata(
            trackId: duo2.id,
            title: "Duo Two Moved",
            artist: "New Duo Artist",
            album: "New Duo Album",
            albumArtist: "New Duo Artist",
            year: 2026,
            trackNumber: 2,
            genre: nil, composer: nil, comment: nil, publisher: nil, isrc: nil, bpm: nil,
            artworkCachePath: nil
        )

        let albumsFinal = try db.fetchAlbumViewModels()
        XCTAssertFalse(albumsFinal.contains(where: { $0.title == "Old Duo Album" }))
        let finalNewDuo = try XCTUnwrap(albumsFinal.first(where: { $0.title == "New Duo Album" }))
        XCTAssertEqual(finalNewDuo.trackCount, 2)
        XCTAssertEqual(try db.fetchTracks(forAlbumId: finalNewDuo.id).count, 2)

        let orphanDuoCounts = try await db.read { dbConn in
            (
                albums: try Int.fetchOne(dbConn, sql: "SELECT COUNT(*) FROM albums WHERE title = 'Old Duo Album'") ?? -1,
                artists: try Int.fetchOne(dbConn, sql: "SELECT COUNT(*) FROM artists WHERE name = 'Old Duo Artist'") ?? -1
            )
        }
        XCTAssertEqual(orphanDuoCounts.albums, 0)
        XCTAssertEqual(orphanDuoCounts.artists, 0)
    }

    func testExpandAudioURLsNaturalSortRecursiveAndDeduplication() throws {
        let root = tempDir.appendingPathComponent("DropRoot", isDirectory: true)
        let nested = root.appendingPathComponent("Disc 1", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)

        let track10 = nested.appendingPathComponent("Track 10.wav")
        let track2 = nested.appendingPathComponent("Track 2.wav")
        let track1 = nested.appendingPathComponent("Track 1.wav")
        let hidden = nested.appendingPathComponent(".hidden.wav")
        let nonAudio = nested.appendingPathComponent("readme.txt")

        for url in [track10, track2, track1, hidden] {
            try Self.writePlainPCMWAV(at: url, sampleRate: 44100, bitsPerSample: 16, durationSeconds: 0.05)
        }
        try "ignore".write(to: nonAudio, atomically: true, encoding: .utf8)

        // Pass both parent folder and a duplicate child URL
        let expanded = LibraryScanner.expandAudioURLs(from: [root, track2])
        XCTAssertEqual(
            expanded.map(\.lastPathComponent),
            ["Track 1.wav", "Track 2.wav", "Track 10.wav"],
            "expandAudioURLs must recursively scan, skip hidden/non-audio files, deduplicate, and natural-sort"
        )
    }

    @MainActor
    func testExtractTracksEphemeralNegativeIDsAndZeroDBWrites() async throws {
        let dropDir = tempDir.appendingPathComponent("EphemeralDrop", isDirectory: true)
        try FileManager.default.createDirectory(at: dropDir, withIntermediateDirectories: true)

        let url1 = dropDir.appendingPathComponent("01 First.wav")
        let url2 = dropDir.appendingPathComponent("02 Second.wav")
        try Self.writeWAVWithID3Tag(
            at: url1, sampleRate: 48000, bitsPerSample: 24, durationSeconds: 0.1,
            title: "Ephemeral One", artist: "Temp Artist", album: "Temp Album", year: 2025
        )
        try Self.writeWAVWithID3Tag(
            at: url2, sampleRate: 96000, bitsPerSample: 24, durationSeconds: 0.1,
            title: "Ephemeral Two", artist: "Temp Artist", album: "Temp Album", year: 2025
        )

        let scanner = LibraryScanner(db: db)
        let result = await scanner.extractTracks(from: [dropDir])
        defer {
            for scoped in result.scopedURLs {
                scoped.stopAccessingSecurityScopedResource()
            }
        }

        XCTAssertEqual(result.tracks.count, 2)
        XCTAssertTrue(result.tracks.allSatisfy { $0.id < 0 }, "Ephemeral tracks must carry negative IDs")
        XCTAssertEqual(Set(result.tracks.map(\.id)).count, 2, "Ephemeral track IDs must be unique")
        XCTAssertEqual(result.tracks.map(\.title), ["Ephemeral One", "Ephemeral Two"])
        XCTAssertEqual(result.tracks[0].sampleRate, 48000)
        XCTAssertEqual(result.tracks[1].sampleRate, 96000)

        // Zero SQLite writes must occur
        let counts = try await db.read { dbConn in
            (
                tracks: try Int.fetchOne(dbConn, sql: "SELECT COUNT(*) FROM tracks") ?? -1,
                albums: try Int.fetchOne(dbConn, sql: "SELECT COUNT(*) FROM albums") ?? -1,
                artists: try Int.fetchOne(dbConn, sql: "SELECT COUNT(*) FROM artists") ?? -1
            )
        }
        XCTAssertEqual(counts.tracks, 0)
        XCTAssertEqual(counts.albums, 0)
        XCTAssertEqual(counts.artists, 0)
    }

    @MainActor
    func testRescanSkipsUnchangedFilesByPathAndSizeWhileReindexingChangedAndNewFiles() async throws {
        let folder = tempDir.appendingPathComponent("SkipUnchanged", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let trackA = folder.appendingPathComponent("TrackA.wav")
        let trackB = folder.appendingPathComponent("TrackB.wav")
        let trackC = folder.appendingPathComponent("TrackC.wav")

        try Self.writeWAVWithID3Tag(
            at: trackA, sampleRate: 44100, bitsPerSample: 16, durationSeconds: 0.1,
            title: "Original A", artist: "Artist A", album: "Album A", year: 2024
        )
        try Self.writeWAVWithID3Tag(
            at: trackB, sampleRate: 44100, bitsPerSample: 16, durationSeconds: 0.1,
            title: "Original B", artist: "Artist B", album: "Album B", year: 2024
        )

        let scanner = LibraryScanner(db: db)
        await scanner.scan(folders: [folder])
        XCTAssertNil(scanner.lastError)
        XCTAssertEqual(try db.countAllTracks(), 2)

        // Sentinel mutation in SQLite: proves TrackA is genuinely skipped (not re-extracted) when path+size match.
        try await db.write { dbConn in
            try dbConn.execute(
                sql: "UPDATE tracks SET title = ? WHERE filePath = ?",
                arguments: ["DB Sentinel A", trackA.path]
            )
        }

        // Rewrite TrackB with a different duration/size and add TrackC.
        try Self.writeWAVWithID3Tag(
            at: trackB, sampleRate: 48000, bitsPerSample: 24, durationSeconds: 0.25,
            title: "Updated B", artist: "Artist B", album: "Album B", year: 2024
        )
        try Self.writeWAVWithID3Tag(
            at: trackC, sampleRate: 44100, bitsPerSample: 16, durationSeconds: 0.1,
            title: "Added C", artist: "Artist C", album: "Album C", year: 2024
        )

        await scanner.scan(folders: [folder])
        XCTAssertNil(scanner.lastError)
        XCTAssertEqual(scanner.totalCount, 3)
        XCTAssertEqual(scanner.scannedCount, 3)
        XCTAssertEqual(scanner.progress, 1.0, accuracy: 0.0001)
        XCTAssertEqual(try db.countAllTracks(), 3)

        let fetchedA = try XCTUnwrap(try db.fetchTrack(byPath: trackA.path))
        let fetchedB = try XCTUnwrap(try db.fetchTrack(byPath: trackB.path))
        let fetchedC = try XCTUnwrap(try db.fetchTrack(byPath: trackC.path))
        XCTAssertEqual(fetchedA.title, "DB Sentinel A", "Unchanged path + fileSize must skip re-extraction")
        XCTAssertEqual(fetchedB.title, "Updated B", "Changed fileSize must trigger re-extraction")
        XCTAssertEqual(fetchedB.sampleRate, 48000)
        XCTAssertEqual(fetchedC.title, "Added C")
    }

    @MainActor
    func testConcurrentBatchExtractionPreservesAllTracksAcrossMultipleBatches() async throws {
        let folder = tempDir.appendingPathComponent("ConcurrentBatches", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let totalTracks = 65
        for idx in 1...totalTracks {
            let name = String(format: "%02d Concurrent Song.wav", idx)
            let url = folder.appendingPathComponent(name)
            try Self.writeWAVWithID3Tag(
                at: url,
                sampleRate: 44100,
                bitsPerSample: 16,
                durationSeconds: 0.08,
                title: "Song \(idx)",
                artist: "Batch Artist",
                album: "Batch Album",
                year: 2025
            )
        }

        let scanner = LibraryScanner(db: db)
        await scanner.scan(folders: [folder])

        XCTAssertNil(scanner.lastError)
        XCTAssertEqual(scanner.totalCount, totalTracks)
        XCTAssertEqual(scanner.scannedCount, totalTracks)
        XCTAssertEqual(scanner.progress, 1.0, accuracy: 0.0001)
        XCTAssertEqual(try db.countAllTracks(), totalTracks)
    }

    // MARK: - Test Schema & Fixture Helpers

    private static func createAppSchema(in pool: DatabasePool) throws {
        try AppDatabase.migrate(pool)
    }

    private static func writePlainPCMWAV(
        at url: URL,
        sampleRate: UInt32,
        bitsPerSample: UInt16,
        channels: UInt16 = 2,
        durationSeconds: Double
    ) throws {
        let data = buildPCMWAVData(
            sampleRate: sampleRate,
            bitsPerSample: bitsPerSample,
            channels: channels,
            durationSeconds: durationSeconds,
            id3Chunk: nil
        )
        try data.write(to: url)
    }

    private static func writeWAVWithID3Tag(
        at url: URL,
        sampleRate: UInt32,
        bitsPerSample: UInt16,
        channels: UInt16 = 2,
        durationSeconds: Double,
        title: String,
        artist: String,
        album: String,
        year: Int,
        lyrics: String? = nil
    ) throws {
        let id3 = buildID3v23Tag(
            title: title,
            artist: artist,
            album: album,
            year: String(year),
            lyrics: lyrics
        )
        let data = buildPCMWAVData(
            sampleRate: sampleRate,
            bitsPerSample: bitsPerSample,
            channels: channels,
            durationSeconds: durationSeconds,
            id3Chunk: id3
        )
        try data.write(to: url)
    }

    private static func buildPCMWAVData(
        sampleRate: UInt32,
        bitsPerSample: UInt16,
        channels: UInt16,
        durationSeconds: Double,
        id3Chunk: Data?
    ) -> Data {
        let bytesPerSample = UInt32(bitsPerSample / 8)
        let frameCount = max(1, UInt32(Double(sampleRate) * durationSeconds))
        let pcmByteCount = frameCount * UInt32(channels) * bytesPerSample
        let blockAlign = channels * (bitsPerSample / 8)
        let byteRate = sampleRate * UInt32(blockAlign)

        var chunks = Data()
        // fmt  chunk
        chunks.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16), to: &chunks)
        appendLE(UInt16(1), to: &chunks) // PCM
        appendLE(channels, to: &chunks)
        appendLE(sampleRate, to: &chunks)
        appendLE(byteRate, to: &chunks)
        appendLE(blockAlign, to: &chunks)
        appendLE(bitsPerSample, to: &chunks)

        // data chunk
        chunks.append(contentsOf: "data".utf8)
        appendLE(pcmByteCount, to: &chunks)
        chunks.append(Data(count: Int(pcmByteCount)))
        if pcmByteCount % 2 == 1 {
            chunks.append(0)
        }

        if let id3Chunk {
            chunks.append(contentsOf: "id3 ".utf8)
            appendLE(UInt32(id3Chunk.count), to: &chunks)
            chunks.append(id3Chunk)
            if id3Chunk.count % 2 == 1 {
                chunks.append(0)
            }
        }

        var riff = Data()
        riff.append(contentsOf: "RIFF".utf8)
        appendLE(UInt32(4 + chunks.count), to: &riff)
        riff.append(contentsOf: "WAVE".utf8)
        riff.append(chunks)
        return riff
    }

    private static func buildID3v23Tag(
        title: String,
        artist: String,
        album: String,
        year: String,
        lyrics: String?
    ) -> Data {
        var frames = Data()
        func appendTextFrame(_ id: String, value: String) {
            var payload = Data([0x03]) // UTF-8
            payload.append(contentsOf: value.utf8)
            frames.append(contentsOf: id.utf8)
            appendBE(UInt32(payload.count), to: &frames)
            appendBE(UInt16(0), to: &frames)
            frames.append(payload)
        }
        appendTextFrame("TIT2", value: title)
        appendTextFrame("TPE1", value: artist)
        appendTextFrame("TALB", value: album)
        appendTextFrame("TYER", value: year)

        if let lyrics {
            var payload = Data([0x03]) // UTF-8
            payload.append(contentsOf: "eng".utf8)
            payload.append(0x00) // empty descriptor
            payload.append(contentsOf: lyrics.utf8)
            frames.append(contentsOf: "USLT".utf8)
            appendBE(UInt32(payload.count), to: &frames)
            appendBE(UInt16(0), to: &frames)
            frames.append(payload)
        }

        var tag = Data()
        tag.append(contentsOf: "ID3".utf8)
        tag.append(contentsOf: [0x03, 0x00, 0x00]) // v2.3.0, no flags
        tag.append(contentsOf: syncsafeBytes(UInt32(frames.count)))
        tag.append(frames)
        return tag
    }

    func testV12AlbumFavoritesMetadataAndSortOrders() throws {
        let appliedMigrations = try db.read { conn in
            try String.fetchAll(conn, sql: "SELECT identifier FROM grdb_migrations")
        }
        XCTAssertTrue(appliedMigrations.contains("v12_album_favorites_and_metadata"))

        let (albumA, albumB, albumC) = try db.write { conn -> (Int64, Int64, Int64) in
            try conn.execute(sql: "INSERT INTO artists (name) VALUES ('Zeta')")
            let a1 = conn.lastInsertedRowID
            try conn.execute(sql: "INSERT INTO artists (name) VALUES ('Alpha')")
            let a2 = conn.lastInsertedRowID
            try conn.execute(sql: "INSERT INTO artists (name) VALUES ('Middle')")
            let a3 = conn.lastInsertedRowID

            try conn.execute(sql: "INSERT INTO albums (title, artistId, year) VALUES ('Zulu', ?, 2020)", arguments: [a1])
            let id1 = conn.lastInsertedRowID
            try conn.execute(sql: "INSERT INTO albums (title, artistId, year) VALUES ('Bravo', ?, 2010)", arguments: [a2])
            let id2 = conn.lastInsertedRowID
            try conn.execute(sql: "INSERT INTO albums (title, artistId, year) VALUES ('Echo', ?, 2024)", arguments: [a3])
            let id3 = conn.lastInsertedRowID

            try conn.execute(sql: """
                INSERT INTO tracks (filePath, title, albumId, artistId, trackNumber, discNumber, duration, sampleRate, bitDepth, channels, genre, playCount)
                VALUES
                ('/m/z.flac', 'T1', ?, ?, 1, 1, 180, 44100, 16, 2, 'Rock', 2),
                ('/m/b.flac', 'T2', ?, ?, 1, 1, 180, 44100, 16, 2, 'Ambient', 10),
                ('/m/e.flac', 'T3', ?, ?, 1, 1, 180, 44100, 16, 2, 'Jazz', 5)
                """, arguments: [id1, a1, id2, a2, id3, a3])
            return (id1, id2, id3)
        }

        // Toggle favorite on Bravo
        XCTAssertTrue(try db.toggleAlbumFavorite(forAlbumId: albumB))
        XCTAssertEqual(try db.fetchAlbum(byId: albumB)?.isFavorite, true)

        // Update online metadata on Zulu
        try db.updateAlbumMetadata(
            albumId: albumA,
            releaseDate: "April 24, 2020",
            recordLabel: "Test Records",
            summary: "Concise album summary.",
            genre: "Progressive Rock"
        )
        let updatedA = try XCTUnwrap(try db.fetchAlbum(byId: albumA))
        XCTAssertEqual(updatedA.releaseDate, "April 24, 2020")
        XCTAssertEqual(updatedA.recordLabel, "Test Records")
        XCTAssertEqual(updatedA.summary, "Concise album summary.")
        XCTAssertEqual(updatedA.genre, "Progressive Rock")
        XCTAssertNotNil(updatedA.metadataUpdatedAt)

        // Only Favorites filter across full query
        let favOnly = try db.fetchAlbumViewModelsPage(limit: 10, offset: 0, onlyFavorites: true)
        XCTAssertEqual(favOnly.map(\.id), [albumB])

        // Sort orders (title, artist, genre, year, recentlyAdded, mostListened) asc & desc
        XCTAssertEqual(try db.fetchAlbumViewModelsPage(limit: 10, offset: 0, sortBy: LibraryViewModel.AlbumSortOrder.title.sqlField, ascending: true).map(\.title), ["Bravo", "Echo", "Zulu"])
        XCTAssertEqual(try db.fetchAlbumViewModelsPage(limit: 10, offset: 0, sortBy: LibraryViewModel.AlbumSortOrder.title.sqlField, ascending: false).map(\.title), ["Zulu", "Echo", "Bravo"])
        XCTAssertEqual(try db.fetchAlbumViewModelsPage(limit: 10, offset: 0, sortBy: LibraryViewModel.AlbumSortOrder.artist.sqlField, ascending: true).map(\.id), [albumB, albumC, albumA])
        XCTAssertEqual(try db.fetchAlbumViewModelsPage(limit: 10, offset: 0, sortBy: LibraryViewModel.AlbumSortOrder.genre.sqlField, ascending: true).map(\.id), [albumB, albumC, albumA])
        XCTAssertEqual(try db.fetchAlbumViewModelsPage(limit: 10, offset: 0, sortBy: LibraryViewModel.AlbumSortOrder.year.sqlField, ascending: true).map(\.id), [albumB, albumA, albumC])
        XCTAssertEqual(try db.fetchAlbumViewModelsPage(limit: 10, offset: 0, sortBy: LibraryViewModel.AlbumSortOrder.year.sqlField, ascending: false).map(\.id), [albumC, albumA, albumB])
        XCTAssertEqual(try db.fetchAlbumViewModelsPage(limit: 10, offset: 0, sortBy: LibraryViewModel.AlbumSortOrder.recentlyAdded.sqlField, ascending: false).map(\.id), [albumC, albumB, albumA])
        XCTAssertEqual(try db.fetchAlbumViewModelsPage(limit: 10, offset: 0, sortBy: LibraryViewModel.AlbumSortOrder.mostListened.sqlField, ascending: false).map(\.id), [albumB, albumC, albumA])

        // Undo favorite
        XCTAssertFalse(try db.toggleAlbumFavorite(forAlbumId: albumB))
        XCTAssertTrue(try db.fetchAlbumViewModelsPage(limit: 10, offset: 0, onlyFavorites: true).isEmpty)

        // Isolate UserDefaults keys for album sort/filter persistence sanity check
        let keys = ["albumSortOrder", "albumSortAscending", "albumsOnlyFavorites"]
        let saved = keys.map { UserDefaults.standard.object(forKey: $0) }
        defer {
            for (k, v) in zip(keys, saved) {
                if let v { UserDefaults.standard.set(v, forKey: k) } else { UserDefaults.standard.removeObject(forKey: k) }
            }
        }
        UserDefaults.standard.removeObject(forKey: "albumSortOrder")
        UserDefaults.standard.removeObject(forKey: "albumSortAscending")
        UserDefaults.standard.removeObject(forKey: "albumsOnlyFavorites")
        XCTAssertEqual(LibraryViewModel.AlbumSortOrder.allCases.count, 6)
    }

    func testParseiTunesAlbumJSONValidEditionSuffixAndNonMatch() {
        let json = """
        {
          "resultCount": 2,
          "results": [
            {
              "collectionName": "Random Access Memories (Deluxe Edition)",
              "artistName": "Daft Punk",
              "releaseDate": "2013-05-17T07:00:00Z",
              "copyright": "℗ 2013 Daft Life Limited",
              "primaryGenreName": "Electronic"
            },
            {
              "collectionName": "Completely Different Album",
              "artistName": "Other Artist",
              "releaseDate": "2020-01-01T00:00:00Z",
              "copyright": "Other Label",
              "primaryGenreName": "Pop"
            }
          ]
        }
        """.data(using: .utf8)!

        let matched = ArtistMetadataService.parseiTunesAlbumJSON(
            json,
            targetTitle: "Random Access Memories",
            targetArtist: "Daft Punk"
        )
        XCTAssertEqual(matched?.releaseDate, "May 17, 2013")
        XCTAssertEqual(matched?.recordLabel, "℗ 2013 Daft Life Limited")
        XCTAssertEqual(matched?.genre, "Electronic")

        let nonMatch = ArtistMetadataService.parseiTunesAlbumJSON(
            json,
            targetTitle: "Nonexistent Record",
            targetArtist: "Nobody"
        )
        XCTAssertNil(nonMatch)
    }

    func testClearDatabaseOptionsPresetsAndSnapshotRestore() throws {
        // Preset sanity checks
        XCTAssertFalse(ClearDatabaseOptions.diagnosticsPreserveUserData.clearLibraryIndex)
        XCTAssertFalse(ClearDatabaseOptions.diagnosticsPreserveUserData.clearPlayCounts)
        XCTAssertFalse(ClearDatabaseOptions.diagnosticsPreserveUserData.clearFavorites)
        XCTAssertFalse(ClearDatabaseOptions.diagnosticsPreserveUserData.clearManualPlaylists)
        XCTAssertFalse(ClearDatabaseOptions.diagnosticsPreserveUserData.clearSmartPlaylists)
        XCTAssertTrue(ClearDatabaseOptions.diagnosticsPreserveUserData.clearAlbumArtworkCache)
        XCTAssertTrue(ClearDatabaseOptions.diagnosticsPreserveUserData.clearArtistPhotoCache)
        XCTAssertTrue(ClearDatabaseOptions.diagnosticsPreserveUserData.clearOnlineAlbumMetadata)
        XCTAssertTrue(ClearDatabaseOptions.diagnosticsPreserveUserData.clearArtistMetadata)
        XCTAssertTrue(ClearDatabaseOptions.diagnosticsPreserveUserData.clearCachedLyrics)
        XCTAssertTrue(ClearDatabaseOptions.artworkCacheOnly.clearAlbumArtworkCache)
        XCTAssertFalse(ClearDatabaseOptions.artworkCacheOnly.clearLibraryIndex)
        XCTAssertTrue(ClearDatabaseOptions.statsOnly.clearPlayCounts)
        XCTAssertFalse(ClearDatabaseOptions.statsOnly.clearFavorites)
        XCTAssertTrue(ClearDatabaseOptions.fullWipe.clearLibraryIndex)
        XCTAssertTrue(ClearDatabaseOptions.fullWipe.clearManualPlaylists)
        XCTAssertTrue(ClearDatabaseOptions.fullWipe.clearSmartPlaylists)

        // Seed artist, album (with online metadata + favorite), track (with playCount, favorite, lyrics), manual + smart playlists
        let (artistId, albumId, trackId) = try db.write { conn -> (Int64, Int64, Int64) in
            try conn.execute(sql: "INSERT INTO artists (name, bio) VALUES ('Miles Davis', 'Jazz legend')")
            let aId = conn.lastInsertedRowID
            try conn.execute(
                sql: "INSERT INTO albums (title, artistId, year, isFavorite, releaseDate, recordLabel, summary, metadataUpdatedAt) VALUES ('Kind of Blue', ?, 1959, 1, 'August 17, 1959', 'Columbia', 'Classic.', 1700000000)",
                arguments: [aId]
            )
            let alId = conn.lastInsertedRowID
            try conn.execute(
                sql: """
                    INSERT INTO tracks (filePath, title, albumId, artistId, trackNumber, discNumber, duration, sampleRate, bitDepth, channels, genre, playCount, lastPlayedAt, isFavorite, lyrics)
                    VALUES ('/music/so_what.flac', 'So What', ?, ?, 1, 1, 562, 96000, 24, 2, 'Jazz', 12, 1700000100, 1, '[00:01.00]Horn line')
                    """,
                arguments: [alId, aId]
            )
            return (aId, alId, conn.lastInsertedRowID)
        }
        let manualId = try db.createPlaylist(name: "Late Night")
        try db.addTracksToPlaylist(playlistId: manualId, trackIds: [trackId])
        let smartDef = SmartPlaylistDefinition(matchMode: .all, rules: [
            SmartPlaylistRule(field: .genre, op: .contains, value: "Jazz")
        ])
        _ = try db.createSmartPlaylist(name: "All Jazz", definition: smartDef)

        // 1. .artworkCacheOnly leaves all DB metadata & user data untouched
        try db.clearDatabase(options: .artworkCacheOnly)
        XCTAssertEqual(try db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM tracks") }, 1)
        XCTAssertEqual(try db.read { try Int.fetchOne($0, sql: "SELECT playCount FROM tracks WHERE id = ?", arguments: [trackId]) }, 12)

        // 2. .diagnosticsPreserveUserData clears online metadata, artist bio, lyrics — keeps track, plays, favorites, playlists
        try db.clearDatabase(options: .diagnosticsPreserveUserData)
        XCTAssertEqual(try db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM tracks") }, 1)
        XCTAssertEqual(try db.read { try Int.fetchOne($0, sql: "SELECT playCount FROM tracks WHERE id = ?", arguments: [trackId]) }, 12)
        XCTAssertEqual(try db.read { try Bool.fetchOne($0, sql: "SELECT isFavorite FROM tracks WHERE id = ?", arguments: [trackId]) }, true)
        XCTAssertEqual(try db.read { try Bool.fetchOne($0, sql: "SELECT isFavorite FROM albums WHERE id = ?", arguments: [albumId]) }, true)
        XCTAssertNil(try db.read { try String.fetchOne($0, sql: "SELECT lyrics FROM tracks WHERE id = ?", arguments: [trackId]) })
        XCTAssertNil(try db.read { try String.fetchOne($0, sql: "SELECT releaseDate FROM albums WHERE id = ?", arguments: [albumId]) })
        XCTAssertNil(try db.read { try String.fetchOne($0, sql: "SELECT bio FROM artists WHERE id = ?", arguments: [artistId]) })
        XCTAssertEqual(try db.fetchPlaylists().count, 2)

        // 3. .statsOnly clears playCount only, preserving favorites & playlists
        try db.clearDatabase(options: .statsOnly)
        XCTAssertEqual(try db.read { try Int.fetchOne($0, sql: "SELECT playCount FROM tracks WHERE id = ?", arguments: [trackId]) }, 0)
        XCTAssertEqual(try db.read { try Bool.fetchOne($0, sql: "SELECT isFavorite FROM tracks WHERE id = ?", arguments: [trackId]) }, true)

        // Restore non-zero playCount before testing snapshot preservation on clearLibraryIndex
        try db.write { conn in
            try conn.execute(sql: "UPDATE tracks SET playCount = 7, lastPlayedAt = 1700000200 WHERE id = ?", arguments: [trackId])
        }

        // 4. clearLibraryIndex alone saves preserved_user_data.json and wipes index tables
        try db.clearDatabase(options: ClearDatabaseOptions(clearLibraryIndex: true))
        XCTAssertEqual(try db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM tracks") }, 0)
        XCTAssertEqual(try db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM albums") }, 0)
        XCTAssertTrue(db.hasPreservedUserDataSnapshot())

        // Re-insert track & album as a re-scan would, then restore snapshot
        let (reAlbumId, reTrackId) = try db.write { conn -> (Int64, Int64) in
            try conn.execute(sql: "INSERT INTO artists (name) VALUES ('Miles Davis')")
            let aId = conn.lastInsertedRowID
            try conn.execute(sql: "INSERT INTO albums (title, artistId, year, isFavorite) VALUES ('Kind of Blue', ?, 1959, 0)", arguments: [aId])
            let alId = conn.lastInsertedRowID
            try conn.execute(
                sql: """
                    INSERT INTO tracks (filePath, title, albumId, artistId, trackNumber, discNumber, duration, sampleRate, bitDepth, channels, genre, playCount, isFavorite)
                    VALUES ('/music/so_what.flac', 'So What', ?, ?, 1, 1, 562, 96000, 24, 2, 'Jazz', 0, 0)
                    """,
                arguments: [alId, aId]
            )
            return (alId, conn.lastInsertedRowID)
        }
        XCTAssertTrue(try db.restorePreservedUserDataSnapshotIfPresent())
        XCTAssertEqual(try db.read { try Int.fetchOne($0, sql: "SELECT playCount FROM tracks WHERE id = ?", arguments: [reTrackId]) }, 7)
        XCTAssertEqual(try db.read { try Bool.fetchOne($0, sql: "SELECT isFavorite FROM tracks WHERE id = ?", arguments: [reTrackId]) }, true)
        XCTAssertEqual(try db.read { try Bool.fetchOne($0, sql: "SELECT isFavorite FROM albums WHERE id = ?", arguments: [reAlbumId]) }, true)
        let restoredPlaylists = try db.fetchPlaylists()
        XCTAssertTrue(restoredPlaylists.contains(where: { $0.name == "Late Night" && !$0.isSmart && $0.trackCount == 1 }))
        XCTAssertTrue(restoredPlaylists.contains(where: { $0.name == "All Jazz" && $0.isSmart && $0.smartDefinition == smartDef }))
        XCTAssertFalse(db.hasPreservedUserDataSnapshot())

        // 5. .fullWipe removes everything including snapshot
        try db.clearDatabase(options: .fullWipe)
        XCTAssertEqual(try db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM tracks") }, 0)
        XCTAssertEqual(try db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM playlists") }, 0)
        XCTAssertFalse(db.hasPreservedUserDataSnapshot())
    }

    func testCloudSafeProfileResolutionAndWatcherFiltering() {
        let suiteName = "CloudSafeProfileTests_\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let localFolder = tempDir.appendingPathComponent("LocalMusic", isDirectory: true)
        let remoteFolder = URL(fileURLWithPath: "/Users/test/pCloud Drive/English", isDirectory: true)

        // Auto on local -> Local Fast (5x, batchSize 50, 0ms delay)
        let autoLocal = ScanExecutionProfile.resolve(
            for: [localFolder],
            defaults: defaults,
            remoteDetector: { _ in false }
        )
        XCTAssertFalse(autoLocal.isCloudSafe)
        XCTAssertEqual(autoLocal.concurrency, 5)
        XCTAssertEqual(autoLocal.batchSize, 50)
        XCTAssertEqual(autoLocal.interFileDelayNanoseconds, 0)

        // Auto with a remote / pCloud Drive folder -> Cloud Safe (1x, batchSize 12, 100ms delay)
        defaults.set(true, forKey: ScanThrottleMode.lightweightCloudScanDefaultsKey)
        let autoRemote = ScanExecutionProfile.resolve(
            for: [localFolder, remoteFolder],
            defaults: defaults,
            remoteDetector: { LibraryScanner.isRemoteOrCloudVolume($0) }
        )
        XCTAssertTrue(autoRemote.isCloudSafe)
        XCTAssertEqual(autoRemote.concurrency, 1)
        XCTAssertEqual(autoRemote.batchSize, 12)
        XCTAssertEqual(autoRemote.interFileDelayNanoseconds, 100_000_000)
        XCTAssertTrue(autoRemote.lightweightCloudMode)

        // Explicit Local Fast (5x) overrides even remote volumes and skips lightweight cloud flag
        defaults.set(ScanThrottleMode.localFast.rawValue, forKey: ScanThrottleMode.userDefaultsKey)
        let forcedFast = ScanExecutionProfile.resolve(
            for: [remoteFolder],
            defaults: defaults,
            remoteDetector: { _ in true }
        )
        XCTAssertEqual(forcedFast, .localFast)

        // Explicit Cloud Safe (1x) applies to local folders too
        defaults.set(ScanThrottleMode.cloudSafe.rawValue, forKey: ScanThrottleMode.userDefaultsKey)
        let forcedSafe = ScanExecutionProfile.resolve(
            for: [localFolder],
            defaults: defaults,
            remoteDetector: { _ in false }
        )
        XCTAssertTrue(forcedSafe.isCloudSafe)
        XCTAssertEqual(forcedSafe.concurrency, 1)
        XCTAssertEqual(forcedSafe.batchSize, 12)

        // LibraryWatcher skips remote/cloud folders and unreachable paths, keeping reachable local folders
        let watchable = LibraryWatcher.watchablePaths(
            from: [localFolder, remoteFolder],
            remoteDetector: { LibraryScanner.isRemoteOrCloudVolume($0) },
            reachabilityChecker: { _ in true }
        )
        XCTAssertEqual(watchable, [localFolder.path])
    }

    func testMountAnchorDetectsDisconnectAndFileSystemChange() throws {
        let folder = tempDir.appendingPathComponent("MountedDrive", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let anchors = LibraryScanner.captureMountAnchors(for: [folder])
        XCTAssertEqual(anchors.count, 1)
        XCTAssertNil(LibraryScanner.detectDisconnectedMount(in: anchors))

        // Mount mismatch simulation (e.g. FUSE unmount falling back to root filesystem)
        let mismatchedMountAnchor = ScanMountAnchor(
            folderURL: folder,
            initialMountPoint: "/Volumes/FakeCloudMount",
            initialFileSystemType: "pcloudfs"
        )
        XCTAssertEqual(LibraryScanner.detectDisconnectedMount(in: [mismatchedMountAnchor]), folder)

        // Directory removal simulation
        try FileManager.default.removeItem(at: folder)
        XCTAssertEqual(LibraryScanner.detectDisconnectedMount(in: anchors), folder)
    }

    @MainActor
    func testCloudSafeSequentialScanPauseAndResumePersistence() async throws {
        let folder = tempDir.appendingPathComponent("CloudFolder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        // 15 tracks (> Cloud-Safe 12-track batchSize) with core tags and NO artwork/lyrics
        for i in 1...15 {
            let wavURL = folder.appendingPathComponent("Track_\(String(format: "%02d", i)).wav")
            try Self.writeWAVWithID3Tag(
                at: wavURL,
                sampleRate: 48000,
                bitsPerSample: 24,
                durationSeconds: 0.1,
                title: "Cloud Song \(i)",
                artist: "Cloud Artist",
                album: "Cloud Album",
                year: 2026
            )
        }

        let scanner = LibraryScanner(db: db)
        let slowSafeProfile = ScanExecutionProfile(
            isCloudSafe: true,
            concurrency: 1,
            batchSize: 4,
            interFileDelayNanoseconds: 30_000_000,
            interBatchDelayNanoseconds: 20_000_000,
            lightweightCloudMode: true
        )

        // Start scan, pause cleanly mid-way, verify partial progress & paused state, then resume to completion
        let scanTask = Task {
            await scanner.scan(folders: [folder], profileOverride: slowSafeProfile)
        }

        // Wait until scanning has begun and at least a short window elapses, then pause
        try await Task.sleep(nanoseconds: 140_000_000)
        scanner.pauseScan()
        await scanTask.value

        XCTAssertTrue(scanner.isPaused, "Pausing during an active Cloud-Safe scan must preserve paused state")
        XCTAssertFalse(scanner.isScanning)
        XCTAssertNotNil(scanner.pauseReason)
        let countBeforeResume = try db.countAllTracks()
        XCTAssertLessThan(countBeforeResume, 15, "Scan should have paused before completing all 15 tracks")

        // Resume and verify all 15 tracks complete cleanly without duplicates
        await scanner.resumeScanAsync()
        XCTAssertFalse(scanner.isPaused)
        XCTAssertFalse(scanner.isScanning)
        XCTAssertEqual(try db.countAllTracks(), 15)
        XCTAssertEqual(scanner.progress, 1.0, accuracy: 0.0001)
    }

    private static func syncsafeBytes(_ value: UInt32) -> [UInt8] {
        [
            UInt8((value >> 21) & 0x7F),
            UInt8((value >> 14) & 0x7F),
            UInt8((value >> 7) & 0x7F),
            UInt8(value & 0x7F)
        ]
    }

    private static func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendBE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }
}
