// SpatialAudioTests.swift
// ytsplayerTests
//
// Automated verification suite for YM Pro Multichannel & Spatial Audio (v1):
//   - Phase 1: MultichannelMediaProber against ffmpeg-generated 5.1 fixtures,
//              DEC3 Atmos JOC parsing, SpatialAudioTypes defaults isolation,
//              and GRDB v10 -> v11 non-destructive migration.
//   - Phase 2: MultichannelRingBuffer wrap-around & 6ch/12ch isolation,
//              MultichannelDecoder exact MPEG_5_1_A channel-ID decoding across
//              AC-3, E-AC-3, M4A (AC-3/E-AC-3), FLAC, and WAV fixtures,
//              and SpatialDownmix ITU-R BS.775 weights + gain trim + peak safety.
//   - Phase 3: SpatialMixerRenderer headless rendering across Factory Presets
//              0 (BuiltInSpeakers), 1 (Headphones Default), and 2 (Headphones Movie),
//              spatial L/R differential vs flat downmix, and crash-free live switching.
//   - Phase 4: SignalPathDetails reporting non-bit-perfect spatial/downmix state
//              and Bypassed (Spatial) DSP details across Default, Movie, and Off modes.

import XCTest
import CoreAudio
import AudioToolbox
import AVFoundation
import GRDB
@testable import YM_Pro

final class SpatialAudioTests: XCTestCase {

    private static let ffmpegPath = "/opt/homebrew/bin/ffmpeg"
    private static let testSampleRate: Int = 48_000
    private static let fixtureDurationSeconds: Double = 0.5

    /// Canonical MPEG_5_1_A channel-ID test frequencies: L, R, C, LFE, Ls, Rs.
    private static let channelIDFrequencies: [Double] = [220.0, 330.0, 440.0, 60.0, 880.0, 1320.0]

    private var tempDir: URL!
    private var suiteDefaults: UserDefaults!
    private var suiteName: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "com.ytsplayer.tests.spatial.\(UUID().uuidString)"
        suiteDefaults = UserDefaults(suiteName: suiteName)
        suiteDefaults.removePersistentDomain(forName: suiteName)

        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpatialAudioTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let suiteName {
            suiteDefaults?.removePersistentDomain(forName: suiteName)
        }
        suiteDefaults = nil
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
        try super.tearDownWithError()
    }

    // MARK: - Phase 1: SpatialAudioTypes Defaults Isolation

    func testSpatialAudioTypesDefaultsIsolation() {
        XCTAssertEqual(SpatialAudioMode.load(from: suiteDefaults), .default)
        XCTAssertEqual(SpatialGainTrim.load(from: suiteDefaults), .unity)
        XCTAssertEqual(SpatialGainTrim.unity.linearGain, 1.0, accuracy: 1e-6)
        XCTAssertEqual(SpatialGainTrim.plus6dB.linearGain, powf(10.0, 6.0 / 20.0), accuracy: 1e-5)

        SpatialAudioMode.movie.save(to: suiteDefaults)
        SpatialGainTrim.plus6dB.save(to: suiteDefaults)

        XCTAssertEqual(SpatialAudioMode.load(from: suiteDefaults), .movie)
        XCTAssertEqual(SpatialGainTrim.load(from: suiteDefaults), .plus6dB)

        SpatialAudioMode.off.save(to: suiteDefaults)
        XCTAssertEqual(SpatialAudioMode.load(from: suiteDefaults), .off)
    }

    // MARK: - Phase 1: MultichannelMediaProber Fixtures

    func testMultichannelMediaProberFixtures() async throws {
        let ffmpeg = try requireFFmpeg()
        let fixtures = try generateAllProberFixtures(ffmpeg: ffmpeg)

        struct Expectation {
            let filename: String
            let codecName: String
            let hasVideoTrack: Bool
        }

        let expectations: [Expectation] = [
            Expectation(filename: "test_51.ac3", codecName: "AC-3", hasVideoTrack: false),
            Expectation(filename: "test_51.eac3", codecName: "E-AC-3", hasVideoTrack: false),
            Expectation(filename: "test_51_ac3.m4a", codecName: "AC-3", hasVideoTrack: false),
            Expectation(filename: "test_51_eac3.m4a", codecName: "E-AC-3", hasVideoTrack: false),
            Expectation(filename: "test_51.flac", codecName: "FLAC", hasVideoTrack: false),
            Expectation(filename: "test_51.wav", codecName: "PCM", hasVideoTrack: false),
            Expectation(filename: "audio_only.mp4", codecName: "E-AC-3", hasVideoTrack: false),
            Expectation(filename: "with_video.mp4", codecName: "E-AC-3", hasVideoTrack: true)
        ]

        for exp in expectations {
            let url = try XCTUnwrap(fixtures[exp.filename], "Missing generated fixture \(exp.filename)")
            let result = await MultichannelMediaProber.probe(url)

            XCTAssertEqual(result.codecName, exp.codecName, "codecName mismatch for \(exp.filename)")
            XCTAssertEqual(result.channelCount, 6, "channelCount mismatch for \(exp.filename)")
            XCTAssertEqual(result.channelLayoutLabel, "5.1", "channelLayoutLabel mismatch for \(exp.filename)")
            XCTAssertEqual(result.sampleRate, Self.testSampleRate, "sampleRate mismatch for \(exp.filename)")
            XCTAssertEqual(result.hasVideoTrack, exp.hasVideoTrack, "hasVideoTrack mismatch for \(exp.filename)")
            XCTAssertFalse(result.isAtmosJOC, "Synthetic 5.1 fixture must not flag isAtmosJOC for \(exp.filename)")
            XCTAssertGreaterThan(result.duration, 0.3, "duration too short for \(exp.filename)")
        }
    }

    func testParseDEC3BoxForAtmosJOC() {
        // Empty / truncated payload
        XCTAssertFalse(MultichannelMediaProber.parseDEC3BoxForAtmosJOC(data: Data()))
        XCTAssertFalse(MultichannelMediaProber.parseDEC3BoxForAtmosJOC(data: Data([0x00, 0x00, 0x00])))

        // Raw non-Atmos dec3 payload (1 independent substream, no extension trailer)
        XCTAssertFalse(MultichannelMediaProber.parseDEC3BoxForAtmosJOC(data: Data([0x00, 0x00, 0x00, 0x00, 0x00])))

        // Raw payload with flag=0, complexity=16
        XCTAssertFalse(MultichannelMediaProber.parseDEC3BoxForAtmosJOC(data: Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10])))

        // Raw payload with flag=1, complexity=0
        XCTAssertFalse(MultichannelMediaProber.parseDEC3BoxForAtmosJOC(data: Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00])))

        // Raw Atmos JOC payload: flag_ec3_extension_type_a = 1, complexity_index_type_a = 16
        XCTAssertTrue(MultichannelMediaProber.parseDEC3BoxForAtmosJOC(data: Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x10])))

        // Full MP4 `dec3` box header ([size=15]['dec3']) + Atmos JOC payload
        let fullBox = Data([
            0x00, 0x00, 0x00, 0x0F,
            0x64, 0x65, 0x63, 0x33, // "dec3"
            0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x10
        ])
        XCTAssertTrue(MultichannelMediaProber.parseDEC3BoxForAtmosJOC(data: fullBox))
    }

    // MARK: - Phase 1: GRDB v10 -> v11 Migration

    func testGRDBv10ToV11MigrationPreservesExistingTracksAndPlaylists() throws {
        let dbURL = tempDir.appendingPathComponent("v10_library.db")
        var config = Configuration()
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA journal_mode = WAL")
            try db.execute(sql: "PRAGMA foreign_keys = ON")
        }

        let pool = try DatabasePool(path: dbURL.path, configuration: config)
        let nowTimestamp = Date().timeIntervalSince1970

        // Seed exact v10 schema and migration history (before v11_spatial_audio_metadata).
        try pool.write { db in
            try db.execute(sql: """
                CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
                INSERT INTO grdb_migrations (identifier) VALUES
                    ('v1_schema'),
                    ('v1_fts_setup'),
                    ('v2'),
                    ('v3'),
                    ('v4_play_metrics'),
                    ('v5_playlists'),
                    ('v6_favorites'),
                    ('v7_indexes'),
                    ('v8_extra_metadata'),
                    ('v9_smart_playlists'),
                    ('v10_artist_enrichment');

                CREATE TABLE artists (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    name TEXT NOT NULL UNIQUE ON CONFLICT IGNORE,
                    photoCachePath TEXT,
                    bio TEXT,
                    artistType TEXT,
                    origin TEXT,
                    activeYears TEXT,
                    genres TEXT,
                    photoSource TEXT,
                    metadataUpdatedAt DOUBLE
                );

                CREATE TABLE albums (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    title TEXT NOT NULL,
                    artistId INTEGER REFERENCES artists(id) ON DELETE CASCADE,
                    albumArtist TEXT,
                    year INTEGER,
                    artworkCachePath TEXT,
                    UNIQUE (title, artistId, year) ON CONFLICT IGNORE
                );

                CREATE TABLE tracks (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    filePath TEXT NOT NULL UNIQUE ON CONFLICT REPLACE,
                    title TEXT NOT NULL,
                    albumId INTEGER REFERENCES albums(id) ON DELETE CASCADE,
                    artistId INTEGER REFERENCES artists(id) ON DELETE CASCADE,
                    trackNumber INTEGER,
                    discNumber INTEGER,
                    duration DOUBLE NOT NULL,
                    sampleRate INTEGER NOT NULL,
                    bitDepth INTEGER NOT NULL,
                    channels INTEGER NOT NULL,
                    lyrics TEXT,
                    fileSize INTEGER,
                    bitrate INTEGER,
                    playCount INTEGER NOT NULL DEFAULT 0,
                    lastPlayedAt DOUBLE,
                    isFavorite BOOLEAN NOT NULL DEFAULT 0,
                    genre TEXT,
                    composer TEXT,
                    comment TEXT,
                    publisher TEXT,
                    isrc TEXT,
                    bpm INTEGER,
                    addedAt DOUBLE
                );

                CREATE VIRTUAL TABLE tracks_fts USING fts5(
                    title,
                    content='tracks',
                    content_rowid='id',
                    tokenize='unicode61'
                );
                CREATE TRIGGER tracks_ai AFTER INSERT ON tracks BEGIN
                    INSERT INTO tracks_fts(rowid, title) VALUES (new.id, new.title);
                END;
                CREATE TRIGGER tracks_au AFTER UPDATE OF title ON tracks BEGIN
                    INSERT INTO tracks_fts(tracks_fts, rowid, title) VALUES ('delete', old.id, old.title);
                    INSERT INTO tracks_fts(rowid, title) VALUES (new.id, new.title);
                END;
                CREATE TRIGGER tracks_ad AFTER DELETE ON tracks BEGIN
                    INSERT INTO tracks_fts(tracks_fts, rowid, title) VALUES ('delete', old.id, old.title);
                END;
                CREATE TRIGGER tracks_set_added_at AFTER INSERT ON tracks WHEN new.addedAt IS NULL BEGIN
                    UPDATE tracks SET addedAt = CAST(strftime('%s', 'now') AS REAL) WHERE id = new.id;
                END;

                CREATE TABLE playlists (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    name TEXT NOT NULL,
                    createdAt DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    isSmart INTEGER NOT NULL DEFAULT 0,
                    smartRulesJSON TEXT
                );

                CREATE TABLE playlist_tracks (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    playlistId INTEGER NOT NULL REFERENCES playlists(id) ON DELETE CASCADE,
                    trackId INTEGER NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
                    orderIndex INTEGER NOT NULL,
                    addedAt DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP
                );

                CREATE INDEX idx_tracks_albumId ON tracks(albumId);
                CREATE INDEX idx_tracks_artistId ON tracks(artistId);
                CREATE INDEX idx_albums_artistId ON albums(artistId);
                CREATE INDEX idx_tracks_isFavorite ON tracks(isFavorite);
            """)

            try db.execute(
                sql: "INSERT INTO artists (id, name) VALUES (1, 'Migration Artist')"
            )
            try db.execute(
                sql: "INSERT INTO albums (id, title, artistId, albumArtist, year) VALUES (1, 'Migration Album', 1, 'Migration Artist', 2025)"
            )
            try db.execute(
                sql: """
                    INSERT INTO tracks
                        (id, filePath, title, albumId, artistId, trackNumber, discNumber,
                         duration, sampleRate, bitDepth, channels, fileSize, bitrate,
                         playCount, isFavorite, genre, addedAt)
                    VALUES
                        (1, '/music/stereo.flac', 'Stereo Track', 1, 1, 1, 1,
                         210.5, 96000, 24, 2, 42000000, 2304000,
                         7, 1, 'Jazz', ?)
                """,
                arguments: [nowTimestamp]
            )
            try db.execute(
                sql: """
                    INSERT INTO tracks
                        (id, filePath, title, albumId, artistId, trackNumber, discNumber,
                         duration, sampleRate, bitDepth, channels, fileSize, bitrate,
                         playCount, isFavorite, genre, addedAt)
                    VALUES
                        (2, '/music/surround.m4a', 'Surround Track', 1, 1, 2, 1,
                         184.0, 48000, 0, 6, 17664000, 768000,
                         3, 0, 'Electronic', ?)
                """,
                arguments: [nowTimestamp]
            )
            try db.execute(
                sql: "INSERT INTO playlists (id, name, createdAt, isSmart) VALUES (1, 'Preserved Mix', ?, 0)",
                arguments: [Date(timeIntervalSince1970: 1_700_000_000)]
            )
            try db.execute(sql: """
                INSERT INTO playlist_tracks (playlistId, trackId, orderIndex) VALUES
                    (1, 2, 0),
                    (1, 1, 1)
            """)
        }

        // Run real AppDatabase migrator (v10 -> v11).
        try AppDatabase.migrate(pool)

        try pool.read { db in
            let migrations = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations")
            XCTAssertTrue(migrations.contains("v11_spatial_audio_metadata"))

            let columnNames = try String.fetchAll(db, sql: "SELECT name FROM pragma_table_info('tracks')")
            XCTAssertTrue(columnNames.contains("codecName"))
            XCTAssertTrue(columnNames.contains("channelLayout"))
            XCTAssertTrue(columnNames.contains("isAtmosJOC"))
        }

        // Existing tracks preserved with nil / false defaults for new spatial columns.
        let tracks = try pool.fetchTrackViewModelsPage(limit: 10, offset: 0, sortBy: "trackNumber", ascending: true)
        XCTAssertEqual(tracks.count, 2)
        XCTAssertEqual(tracks[0].title, "Stereo Track")
        XCTAssertEqual(tracks[0].channels, 2)
        XCTAssertEqual(tracks[0].playCount, 7)
        XCTAssertTrue(tracks[0].isFavorite)
        XCTAssertNil(tracks[0].codecName)
        XCTAssertNil(tracks[0].channelLayout)
        XCTAssertFalse(tracks[0].isAtmosJOC)

        XCTAssertEqual(tracks[1].title, "Surround Track")
        XCTAssertEqual(tracks[1].channels, 6)
        XCTAssertEqual(tracks[1].bitrate, 768000)
        XCTAssertNil(tracks[1].codecName)
        XCTAssertNil(tracks[1].channelLayout)
        XCTAssertFalse(tracks[1].isAtmosJOC)

        // Existing playlist and track order preserved.
        let playlists = try pool.fetchPlaylists()
        XCTAssertEqual(playlists.count, 1)
        XCTAssertEqual(playlists[0].name, "Preserved Mix")
        XCTAssertEqual(playlists[0].trackCount, 2)

        let playlistTracks = try pool.fetchTracksForPlaylist(playlistId: 1)
        XCTAssertEqual(playlistTracks.map(\.id), [2, 1])

        // Updating spatial metadata columns round-trips cleanly.
        try pool.write { db in
            var record = try XCTUnwrap(TrackRecord.fetchOne(db, key: 2))
            record.codecName = "E-AC-3"
            record.channelLayout = "5.1"
            record.isAtmosJOC = true
            try record.update(db)
        }

        let updatedTracks = try pool.fetchTrackViewModelsPage(limit: 10, offset: 0, sortBy: "trackNumber", ascending: true)
        XCTAssertEqual(updatedTracks[1].codecName, "E-AC-3")
        XCTAssertEqual(updatedTracks[1].channelLayout, "5.1")
        XCTAssertTrue(updatedTracks[1].isAtmosJOC)
    }

    // MARK: - Phase 2: MultichannelRingBuffer Wrap-Around & 6ch/12ch Isolation

    func testMultichannelRingBufferWrapAroundAndChannelIsolation() {
        // Invalid configurations rejected.
        XCTAssertNil(MCRingBuffer_Create(0, 6))
        XCTAssertNil(MCRingBuffer_Create(10, 6))   // non-power-of-two
        XCTAssertNil(MCRingBuffer_Create(16, 0))   // 0 channels
        XCTAssertNil(MCRingBuffer_Create(16, 13))  // > MAX_MC_CHANNELS (12)

        verifyRingBufferWrapAndIsolation(channelCount: 6, capacity: 8)
        verifyRingBufferWrapAndIsolation(channelCount: 12, capacity: 16)
    }

    private func verifyRingBufferWrapAndIsolation(channelCount: Int, capacity: Int) {
        let rb = MCRingBuffer_Create(capacity, UInt32(channelCount))!
        defer { MCRingBuffer_Destroy(rb) }

        XCTAssertEqual(MCRingBuffer_AvailableToRead(rb), 0)
        XCTAssertEqual(MCRingBuffer_AvailableToWrite(rb), capacity)

        // Write `capacity - 2` frames with unique per-channel, per-frame values.
        let firstBatchCount = capacity - 2
        let firstPlanes = makeUniquePlanes(channelCount: channelCount, frameCount: firstBatchCount, baseOffset: 0)
        XCTAssertEqual(writePlanes(rb, firstPlanes, frames: firstBatchCount), firstBatchCount)
        XCTAssertEqual(MCRingBuffer_AvailableToRead(rb), firstBatchCount)

        // Read `capacity - 3` frames to advance readIndex near end of ring.
        let readFirstCount = capacity - 3
        let drainedFirst = readPlanes(rb, channelCount: channelCount, frames: readFirstCount)
        XCTAssertEqual(drainedFirst.framesRead, readFirstCount)
        for ch in 0..<channelCount {
            for f in 0..<readFirstCount {
                XCTAssertEqual(
                    drainedFirst.planes[ch][f],
                    firstPlanes[ch][f],
                    "\(channelCount)ch initial read mismatch at ch=\(ch) frame=\(f)"
                )
            }
        }

        // Write `capacity - 1` frames wrapping across the buffer boundary.
        let secondBatchCount = capacity - 1
        let secondPlanes = makeUniquePlanes(channelCount: channelCount, frameCount: secondBatchCount, baseOffset: 100)
        XCTAssertEqual(writePlanes(rb, secondPlanes, frames: secondBatchCount), secondBatchCount)
        XCTAssertEqual(MCRingBuffer_AvailableToRead(rb), capacity)
        XCTAssertEqual(MCRingBuffer_AvailableToWrite(rb), 0)

        // Overflow write returns 0.
        let overflowPlanes = makeUniquePlanes(channelCount: channelCount, frameCount: 2, baseOffset: 999)
        XCTAssertEqual(writePlanes(rb, overflowPlanes, frames: 2), 0)

        // Drain full capacity: 1 remaining frame from firstBatch + all of secondBatch.
        let drainedSecond = readPlanes(rb, channelCount: channelCount, frames: capacity)
        XCTAssertEqual(drainedSecond.framesRead, capacity)
        for ch in 0..<channelCount {
            XCTAssertEqual(
                drainedSecond.planes[ch][0],
                firstPlanes[ch][firstBatchCount - 1],
                "\(channelCount)ch leftover frame mismatch at ch=\(ch)"
            )
            for f in 0..<secondBatchCount {
                XCTAssertEqual(
                    drainedSecond.planes[ch][f + 1],
                    secondPlanes[ch][f],
                    "\(channelCount)ch wrap-around mismatch at ch=\(ch) frame=\(f)"
                )
            }
        }

        // Underrun read returns 0.
        XCTAssertEqual(readPlanes(rb, channelCount: channelCount, frames: 4).framesRead, 0)

        // Write with fewer source channels zero-fills missing channels.
        let partialPlanes = makeUniquePlanes(channelCount: 2, frameCount: 2, baseOffset: 500)
        XCTAssertEqual(writePlanes(rb, partialPlanes, frames: 2), 2)
        let partialRead = readPlanes(rb, channelCount: channelCount, frames: 2)
        XCTAssertEqual(partialRead.framesRead, 2)
        for ch in 2..<channelCount {
            XCTAssertEqual(partialRead.planes[ch][0], 0.0, "\(channelCount)ch missing src plane ch=\(ch) must zero-fill")
            XCTAssertEqual(partialRead.planes[ch][1], 0.0)
        }

        // Reset clears unread frames.
        XCTAssertEqual(writePlanes(rb, firstPlanes, frames: 3), 3)
        MCRingBuffer_Reset(rb)
        XCTAssertEqual(MCRingBuffer_AvailableToRead(rb), 0)
        XCTAssertEqual(MCRingBuffer_AvailableToWrite(rb), capacity)
    }

    // MARK: - Phase 2: MultichannelDecoder 5.1 Channel-ID Verification

    func testMultichannelDecoderChannelIDMappingAllFixtures() throws {
        let ffmpeg = try requireFFmpeg()
        let fixtureSpecs: [(filename: String, codecArgs: [String])] = [
            ("test_51.ac3", ["-c:a", "ac3", "-b:a", "448k"]),
            ("test_51.eac3", ["-c:a", "eac3", "-b:a", "640k"]),
            ("test_51_ac3.m4a", ["-c:a", "ac3", "-b:a", "448k", "-f", "mp4", "-movflags", "+faststart"]),
            ("test_51_eac3.m4a", ["-c:a", "eac3", "-b:a", "640k", "-f", "mp4", "-movflags", "+faststart"]),
            ("test_51.flac", ["-c:a", "flac"]),
            ("test_51.wav", ["-c:a", "pcm_s16le"])
        ]

        let slotNames = ["L", "R", "C", "LFE", "Ls", "Rs"]

        for spec in fixtureSpecs {
            let url = try generate51Fixture(
                ffmpeg: ffmpeg,
                filename: spec.filename,
                codecArgs: spec.codecArgs,
                includeVideo: false
            )

            let rb = MCRingBuffer_Create(65_536, 6)!
            defer { MCRingBuffer_Destroy(rb) }

            let decoder = try XCTUnwrap(
                MultichannelDecoder(fileURL: url, ringBuffer: rb),
                "MultichannelDecoder failed to initialize for \(spec.filename)"
            )
            defer { decoder.stop() }

            XCTAssertEqual(decoder.channelCount, 6, "\(spec.filename): expected 6 channels")
            XCTAssertEqual(decoder.sampleRate, Self.testSampleRate, "\(spec.filename): expected 48kHz")
            XCTAssertEqual(
                decoder.channelLayoutTag,
                kAudioChannelLayoutTag_MPEG_5_1_A,
                "\(spec.filename): expected MPEG_5_1_A layout tag"
            )

            decoder.start()
            let planes = drainDecoder(decoder, ringBuffer: rb, channelCount: 6, timeout: 5.0)
            XCTAssertNil(decoder.lastError, "\(spec.filename): unexpected decode error \(decoder.lastError ?? "")")

            let totalDecoded = planes[0].count
            XCTAssertGreaterThan(totalDecoded, 12_000, "\(spec.filename): too few decoded frames (\(totalDecoded))")

            // Skip priming frames at start of codec output and analyze a clean interior window.
            let start = min(4096, totalDecoded / 4)
            let windowLen = min(8192, totalDecoded - start)

            for ch in 0..<6 {
                let slice = Array(planes[ch][start..<(start + windowLen)])
                let magnitudes = Self.channelIDFrequencies.map {
                    goertzelHannMagnitude(samples: slice, frequency: $0, sampleRate: Double(Self.testSampleRate))
                }

                let expectedMag = magnitudes[ch]
                let maxOtherMag = magnitudes.enumerated()
                    .filter { $0.offset != ch }
                    .map(\.element)
                    .max() ?? 0.0

                XCTAssertGreaterThan(
                    expectedMag,
                    0.02,
                    "\(spec.filename) slot \(ch) (\(slotNames[ch])): missing \(Self.channelIDFrequencies[ch]) Hz tone (mags=\(magnitudes))"
                )
                XCTAssertGreaterThan(
                    expectedMag,
                    maxOtherMag * 6.0,
                    "\(spec.filename) slot \(ch) (\(slotNames[ch])): channel bleed or swap detected (expected \(Self.channelIDFrequencies[ch]) Hz mag=\(expectedMag), maxOther=\(maxOtherMag), mags=\(magnitudes))"
                )
            }
        }
    }

    // MARK: - Phase 2: SpatialDownmix ITU-R BS.775 Weights & Peak Safety

    func testSpatialDownmixITUBS775WeightsAndPeakSafety() {
        let frames = 4
        let cWeight = Float(SPATIAL_DOWNMIX_CENTER_WEIGHT)
        let sWeight = Float(SPATIAL_DOWNMIX_SURROUND_WEIGHT)
        let lfeWeight = Float(SPATIAL_DOWNMIX_LFE_WEIGHT)
        let plus6dB = Float(SPATIAL_GAIN_TRIM_PLUS_6DB)

        XCTAssertEqual(lfeWeight, 0.0, accuracy: 1e-6, "Strict ITU-R BS.775 excludes LFE from stereo downmix")

        let cases: [(name: String, activeChannel: Int, expectedL: Float, expectedR: Float)] = [
            ("L",   0, 1.0,     0.0),
            ("R",   1, 0.0,     1.0),
            ("C",   2, cWeight, cWeight),
            ("LFE", 3, lfeWeight, lfeWeight),
            ("Ls",  4, sWeight, 0.0),
            ("Rs",  5, 0.0,     sWeight)
        ]

        for tc in cases {
            var planes = Array(repeating: [Float](repeating: 0.0, count: frames), count: 6)
            planes[tc.activeChannel] = [Float](repeating: 1.0, count: frames)
            let (outL, outR) = runDownmix(
                planes: planes,
                frames: frames,
                gainTrim: Float(SPATIAL_GAIN_TRIM_UNITY),
                enableSoftLimiter: false
            )
            for f in 0..<frames {
                XCTAssertEqual(outL[f], tc.expectedL, accuracy: 1e-6, "\(tc.name) L mismatch at frame \(f)")
                XCTAssertEqual(outR[f], tc.expectedR, accuracy: 1e-6, "\(tc.name) R mismatch at frame \(f)")
            }
        }

        // +6 dB gain trim stays linear when result is below soft-limiter threshold (0.95).
        var centerLow = Array(repeating: [Float](repeating: 0.0, count: frames), count: 6)
        centerLow[2] = [Float](repeating: 0.25, count: frames)
        let (trimL, trimR) = runDownmix(
            planes: centerLow,
            frames: frames,
            gainTrim: plus6dB,
            enableSoftLimiter: true
        )
        let expectedTrimmed = 0.25 * cWeight * plus6dB
        XCTAssertLessThan(expectedTrimmed, Float(SPATIAL_DOWNMIX_SAFETY_THRESHOLD))
        XCTAssertEqual(trimL[0], expectedTrimmed, accuracy: 1e-5)
        XCTAssertEqual(trimR[0], expectedTrimmed, accuracy: 1e-5)

        // Peak safety clamps full-scale simultaneous 6ch sum + +6 dB trim smoothly inside [-1, 1].
        let fullPos = Array(repeating: [Float](repeating: 1.0, count: frames), count: 6)
        let (safePosL, safePosR) = runDownmix(
            planes: fullPos,
            frames: frames,
            gainTrim: plus6dB,
            enableSoftLimiter: true
        )
        let fullNeg = Array(repeating: [Float](repeating: -1.0, count: frames), count: 6)
        let (safeNegL, safeNegR) = runDownmix(
            planes: fullNeg,
            frames: frames,
            gainTrim: plus6dB,
            enableSoftLimiter: true
        )
        for f in 0..<frames {
            XCTAssertTrue(safePosL[f].isFinite && safePosR[f].isFinite)
            XCTAssertGreaterThan(safePosL[f], 0.95)
            XCTAssertLessThanOrEqual(safePosL[f], 1.0)
            XCTAssertLessThanOrEqual(safePosR[f], 1.0)
            XCTAssertTrue(safeNegL[f].isFinite && safeNegR[f].isFinite)
            XCTAssertLessThan(safeNegL[f], -0.95)
            XCTAssertGreaterThanOrEqual(safeNegL[f], -1.0)
            XCTAssertGreaterThanOrEqual(safeNegR[f], -1.0)
        }
    }

    // MARK: - Phase 3: SpatialMixerRenderer Headless Render & Live Switching

    func testSpatialMixerRendererHeadlessPresetsAndLiveSwitching() throws {
        let sampleRate = Double(Self.testSampleRate)
        let sliceFrames: UInt32 = 512
        let maxFramesPerSlice: UInt32 = 1024
        let renderSlices = 20 // 10,240 frames (~213 ms)

        let pullState = UnsafeMutablePointer<SinePullState>.allocate(capacity: 1)
        pullState.initialize(to: SinePullState(sampleRate: sampleRate, amplitude: 0.25, mode: .allChannels))
        defer {
            pullState.deinitialize(count: 1)
            pullState.deallocate()
        }

        let callback: SpatialMixerPullCallback = { userData, channelBuffers, channelCount, frameCount in
            guard let userData else { return 0 }
            let state = userData.assumingMemoryBound(to: SinePullState.self)
            let sr = state.pointee.sampleRate
            let amp = state.pointee.amplitude
            let startFrame = state.pointee.frameCursor
            let chCount = Int(min(channelCount, 6))

            for f in 0..<Int(frameCount) {
                let t = Double(startFrame + UInt64(f)) / sr
                switch state.pointee.mode {
                case .allChannels:
                    for ch in 0..<chCount {
                        let freq = SpatialAudioTests.channelIDFrequencies[ch]
                        channelBuffers[ch][f] = Float(sin(2.0 * .pi * freq * t)) * amp
                    }
                case .lsOnly:
                    if chCount > 4 {
                        channelBuffers[4][f] = Float(sin(2.0 * .pi * 880.0 * t)) * amp
                    }
                case .centerOnly:
                    // Deterministic broadband white noise avoids single-tone room comb-filtering artifacts
                    // when macOS asynchronously activates HeadphoneDefault's binaural room model.
                    if chCount > 2 {
                        state.pointee.noiseSeed = state.pointee.noiseSeed &* 1_664_525 &+ 1_013_904_223
                        let normalized = Float(state.pointee.noiseSeed >> 8) / Float(0x00FF_FFFF)
                        channelBuffers[2][f] = (normalized * 2.0 - 1.0) * amp
                    }
                case .lfeOnly:
                    if chCount > 3 {
                        channelBuffers[3][f] = Float(sin(2.0 * .pi * 60.0 * t)) * amp
                    }
                }
            }
            state.pointee.frameCursor += UInt64(frameCount)
            return frameCount
        }

        XCTAssertEqual(SpatialOutputAU.factoryPresetID(for: .dryStudio, outputType: .spatialMixerOutputType_Headphones), Int32(SMR_Preset_DryStudio.rawValue))
        XCTAssertEqual(SpatialOutputAU.factoryPresetID(for: .dryStudio, outputType: .spatialMixerOutputType_BuiltInSpeakers), Int32(SMR_Preset_DryStudio.rawValue))
        let defaultDeviceID = CoreAudioController.shared.getDefaultOutputDevice() ?? AudioObjectID(kAudioObjectUnknown)
        let outChannelCount = SpatialOutputAU.queryOutputChannelCount(for: defaultDeviceID)
        XCTAssertGreaterThanOrEqual(outChannelCount, 0)

        var status: Int32 = 0
        guard let renderer = SpatialMixerRenderer_Create(
            6,
            sampleRate,
            sampleRate,
            maxFramesPerSlice,
            UInt32(SMR_OutputType_BuiltInSpeakers.rawValue),
            Int32(SMR_Preset_BuiltInSpeakerMediaPlayback.rawValue),
            &status
        ) else {
            XCTFail("SpatialMixerRenderer_Create failed with OSStatus \(status)")
            return
        }
        defer { SpatialMixerRenderer_Destroy(renderer) }

        SpatialMixerRenderer_SetPullCallback(renderer, callback, pullState)

        // 1. Verify Preset 0 (BuiltInSpeakers), Preset 1 (Headphones Default), Preset 2 (Headphones Movie)
        let presets: [(name: String, preset: SMR_Preset, outputType: SMR_OutputType)] = [
            ("BuiltInSpeakers (Preset 0)", SMR_Preset_BuiltInSpeakerMediaPlayback, SMR_OutputType_BuiltInSpeakers),
            ("Headphones Default (Preset 1)", SMR_Preset_HeadphoneDefault, SMR_OutputType_Headphones),
            ("Headphones Movie (Preset 2)", SMR_Preset_HeadphoneMovie, SMR_OutputType_Headphones)
        ]

        for entry in presets {
            let applyStatus = SpatialMixerRenderer_ApplyPresetAndOutputType(
                renderer,
                Int32(entry.preset.rawValue),
                UInt32(entry.outputType.rawValue)
            )
            XCTAssertEqual(applyStatus, noErr, "\(entry.name): ApplyPresetAndOutputType failed")
            XCTAssertEqual(SpatialMixerRenderer_GetPresetID(renderer), Int32(entry.preset.rawValue))
            XCTAssertEqual(SpatialMixerRenderer_GetOutputType(renderer), UInt32(entry.outputType.rawValue))
            XCTAssertFalse(
                SpatialMixerRenderer_IsUsingPersonalizedHRTF(renderer),
                "\(entry.name): v1 must stay on Generic HRTF (PersonalizedHRTF == false)"
            )

            pullState.pointee.mode = .allChannels
            pullState.pointee.frameCursor = 0
            let (outL, outR) = renderMixer(renderer: renderer, slices: renderSlices, sliceFrames: sliceFrames)
            assertFiniteAndNonSilent(outL, outR, label: entry.name)
        }

        // 2. Spatial L/R differential vs flat ITU downmix on isolated Ls (880 Hz)
        XCTAssertEqual(
            SpatialMixerRenderer_ApplyPresetAndOutputType(
                renderer,
                Int32(SMR_Preset_HeadphoneDefault.rawValue),
                UInt32(SMR_OutputType_Headphones.rawValue)
            ),
            noErr
        )
        pullState.pointee.mode = .lsOnly
        pullState.pointee.frameCursor = 0
        let (lsOutL, lsOutR) = renderMixer(renderer: renderer, slices: renderSlices, sliceFrames: sliceFrames)
        let lsTailStart = lsOutL.count / 2
        let lsRmsL = rms(Array(lsOutL[lsTailStart...]))
        let lsRmsR = rms(Array(lsOutR[lsTailStart...]))
        assertFiniteAndNonSilent(lsOutL, lsOutR, label: "Headphones Default Ls-only")

        // Compare against flat ITU downmix (where Ls produces strictly 0.0 in R).
        let flatFrames = 2048
        var flatPlanes = Array(repeating: [Float](repeating: 0.0, count: flatFrames), count: 6)
        for f in 0..<flatFrames {
            flatPlanes[4][f] = Float(sin(2.0 * .pi * 880.0 * Double(f) / sampleRate)) * 0.25
        }
        let (flatL, flatR) = runDownmix(planes: flatPlanes, frames: flatFrames, gainTrim: 1.0, enableSoftLimiter: false)
        XCTAssertEqual(rms(flatR), 0.0, accuracy: 1e-7, "Flat ITU downmix must have zero Ls bleed into R")
        XCTAssertGreaterThan(rms(flatL), 0.05)

        // Spatial HRTF must deliver louder ipsilateral Left energy while introducing contralateral Right cues.
        XCTAssertGreaterThan(lsRmsL, lsRmsR, "Ls-only HRTF render must be louder in L than R")
        XCTAssertGreaterThan(lsRmsR, 1e-4, "Ls-only HRTF render should differ from flat downmix with non-zero contralateral energy")

        // Isolated Center (deterministic broadband noise) stays balanced between L and R.
        XCTAssertEqual(SpatialMixerRenderer_Reset(renderer), noErr)
        pullState.pointee.mode = .centerOnly
        pullState.pointee.frameCursor = 0
        pullState.pointee.noiseSeed = 0x1234_5678
        let (cOutL, cOutR) = renderMixer(renderer: renderer, slices: 60, sliceFrames: sliceFrames)
        let cTailStart = 12 * Int(sliceFrames)
        let cRmsL = rms(Array(cOutL[cTailStart...]))
        let cRmsR = rms(Array(cOutR[cTailStart...]))
        XCTAssertGreaterThan(cRmsL, 1e-3)
        XCTAssertEqual(cRmsL, cRmsR, accuracy: max(cRmsL, cRmsR) * 0.05, "Center channel broadband RMS should remain balanced in L/R")

        // Isolated 60 Hz LFE (channel 3) passes through Preset 1 (HeadphoneDefault) finitely and audibly.
        XCTAssertEqual(SpatialMixerRenderer_Reset(renderer), noErr)
        pullState.pointee.mode = .lfeOnly
        pullState.pointee.frameCursor = 0
        let (lfeOutL, lfeOutR) = renderMixer(renderer: renderer, slices: renderSlices, sliceFrames: sliceFrames)
        assertFiniteAndNonSilent(lfeOutL, lfeOutR, label: "Headphones Default LFE 60Hz pass-through")
        let lfeTailStart = lfeOutL.count / 2
        let lfeMagL = goertzelHannMagnitude(samples: Array(lfeOutL[lfeTailStart...]), frequency: 60.0, sampleRate: sampleRate)
        let lfeMagR = goertzelHannMagnitude(samples: Array(lfeOutR[lfeTailStart...]), frequency: 60.0, sampleRate: sampleRate)
        XCTAssertGreaterThan(lfeMagL, 0.01, "Expected audible 60 Hz LFE pass-through in L (mag=\(lfeMagL))")
        XCTAssertGreaterThan(lfeMagR, 0.01, "Expected audible 60 Hz LFE pass-through in R (mag=\(lfeMagR))")

        // 3. Crash-free live switching sequence: 0 -> 1 -> 2 -> 1 -> 0
        pullState.pointee.mode = .allChannels
        let sequence: [(SMR_Preset, SMR_OutputType)] = [
            (SMR_Preset_BuiltInSpeakerMediaPlayback, SMR_OutputType_BuiltInSpeakers),
            (SMR_Preset_HeadphoneDefault, SMR_OutputType_Headphones),
            (SMR_Preset_HeadphoneMovie, SMR_OutputType_Headphones),
            (SMR_Preset_HeadphoneDefault, SMR_OutputType_Headphones),
            (SMR_Preset_BuiltInSpeakerMediaPlayback, SMR_OutputType_BuiltInSpeakers)
        ]
        for (idx, step) in sequence.enumerated() {
            let st = SpatialMixerRenderer_ApplyPresetAndOutputType(
                renderer,
                Int32(step.0.rawValue),
                UInt32(step.1.rawValue)
            )
            XCTAssertEqual(st, noErr, "Live switch step \(idx) failed")
            let (swL, swR) = renderMixer(renderer: renderer, slices: 8, sliceFrames: sliceFrames)
            assertFiniteAndNonSilent(swL, swR, label: "Live switch step \(idx)")
        }
    }

    func testSpatialRenderSyncMasterVolumeMuteAndQuadFiveZeroLayouts() {
        let sync = SpatialRenderSync_Create()!
        defer { SpatialRenderSync_Destroy(sync) }

        XCTAssertEqual(SpatialRenderSync_GetTargetMasterVolume(sync), 1.0, accuracy: 1e-6)
        XCTAssertFalse(SpatialRenderSync_IsMasterMuted(sync))

        SpatialRenderSync_SetTargetMasterVolume(sync, 0.42)
        XCTAssertEqual(SpatialRenderSync_GetTargetMasterVolume(sync), 0.42, accuracy: 1e-6)
        SpatialRenderSync_SetTargetMasterVolume(sync, 2.5)
        XCTAssertEqual(SpatialRenderSync_GetTargetMasterVolume(sync), 1.0, accuracy: 1e-6)
        SpatialRenderSync_SetTargetMasterVolume(sync, -0.5)
        XCTAssertEqual(SpatialRenderSync_GetTargetMasterVolume(sync), 0.0, accuracy: 1e-6)
        SpatialRenderSync_SetTargetMasterVolume(sync, .nan)
        XCTAssertEqual(SpatialRenderSync_GetTargetMasterVolume(sync), 0.0, accuracy: 1e-6)

        SpatialRenderSync_SetMasterMuted(sync, true)
        XCTAssertTrue(SpatialRenderSync_IsMasterMuted(sync))
        SpatialRenderSync_SetMasterMuted(sync, false)
        XCTAssertFalse(SpatialRenderSync_IsMasterMuted(sync))

        for ch in [UInt32(4), UInt32(5)] {
            var status: Int32 = 0
            let renderer = SpatialMixerRenderer_Create(
                ch,
                Double(Self.testSampleRate),
                Double(Self.testSampleRate),
                1024,
                UInt32(SMR_OutputType_Headphones.rawValue),
                Int32(SMR_Preset_HeadphoneDefault.rawValue),
                &status
            )
            XCTAssertNotNil(renderer, "\(ch)ch SpatialMixerRenderer_Create failed with OSStatus \(status)")
            XCTAssertEqual(status, noErr)
            if let renderer {
                XCTAssertEqual(SpatialMixerRenderer_GetInputChannelCount(renderer), ch)
                SpatialMixerRenderer_Destroy(renderer)
            }
        }
    }

    // MARK: - v2.3.3: Dry Studio, New Modes, OutputEQProfileStore, Pre-Roll, Atmos Engine

    func testSpatialAudioTypesNewModesAndFlags() {
        XCTAssertEqual(SpatialAudioMode.dryStudio.displayName, "Spatial (Dry Studio)")
        XCTAssertEqual(AudioPlaybackMode.discreteSurround.displayName, "Discrete Surround (LPCM)")

        SpatialAudioMode.dryStudio.save(to: suiteDefaults)
        XCTAssertEqual(SpatialAudioMode.load(from: suiteDefaults), .dryStudio)

        XCTAssertTrue(SpatialAudioMode.loadHDMIDiscreteSurround(from: suiteDefaults))
        suiteDefaults.set(false, forKey: SpatialAudioMode.hdmiDiscreteSurroundKey)
        XCTAssertFalse(SpatialAudioMode.loadHDMIDiscreteSurround(from: suiteDefaults))

        XCTAssertFalse(SpatialAudioMode.loadUseAppleAtmosDecoder(from: suiteDefaults))
        suiteDefaults.set(true, forKey: SpatialAudioMode.useAppleAtmosDecoderKey)
        XCTAssertTrue(SpatialAudioMode.loadUseAppleAtmosDecoder(from: suiteDefaults))
    }

    func testSpatialMixerRendererDryStudioZeroReverbAndLiveSwitching() {
        let sampleRate = Double(Self.testSampleRate)
        let sliceFrames: UInt32 = 512

        let pullState = UnsafeMutablePointer<SinePullState>.allocate(capacity: 1)
        pullState.initialize(to: SinePullState(sampleRate: sampleRate, amplitude: 0.25, mode: .lsOnly))
        defer {
            pullState.deinitialize(count: 1)
            pullState.deallocate()
        }

        let callback: SpatialMixerPullCallback = { userData, channelBuffers, channelCount, frameCount in
            guard let userData else { return 0 }
            let state = userData.assumingMemoryBound(to: SinePullState.self)
            let sr = state.pointee.sampleRate
            let amp = state.pointee.amplitude
            let startFrame = state.pointee.frameCursor
            let chCount = Int(min(channelCount, 6))

            for f in 0..<Int(frameCount) {
                let t = Double(startFrame + UInt64(f)) / sr
                switch state.pointee.mode {
                case .allChannels:
                    for ch in 0..<chCount {
                        let freq = SpatialAudioTests.channelIDFrequencies[ch]
                        channelBuffers[ch][f] = Float(sin(2.0 * .pi * freq * t)) * amp
                    }
                case .lsOnly:
                    if chCount > 4 {
                        channelBuffers[4][f] = Float(sin(2.0 * .pi * 880.0 * t)) * amp
                    }
                case .centerOnly:
                    if chCount > 2 {
                        state.pointee.noiseSeed = state.pointee.noiseSeed &* 1_664_525 &+ 1_013_904_223
                        let normalized = Float(state.pointee.noiseSeed >> 8) / Float(0x00FF_FFFF)
                        channelBuffers[2][f] = (normalized * 2.0 - 1.0) * amp
                    }
                case .lfeOnly:
                    if chCount > 3 {
                        channelBuffers[3][f] = Float(sin(2.0 * .pi * 60.0 * t)) * amp
                    }
                }
            }
            state.pointee.frameCursor += UInt64(frameCount)
            return frameCount
        }

        XCTAssertEqual(SpatialOutputAU.factoryPresetID(for: .dryStudio, outputType: .spatialMixerOutputType_Headphones), Int32(SMR_Preset_DryStudio.rawValue))
        XCTAssertEqual(SpatialOutputAU.factoryPresetID(for: .dryStudio, outputType: .spatialMixerOutputType_BuiltInSpeakers), Int32(SMR_Preset_DryStudio.rawValue))
        let defaultDeviceID = CoreAudioController.shared.getDefaultOutputDevice() ?? AudioObjectID(kAudioObjectUnknown)
        let outChannelCount = SpatialOutputAU.queryOutputChannelCount(for: defaultDeviceID)
        XCTAssertGreaterThanOrEqual(outChannelCount, 0)

        var status: Int32 = 0
        guard let renderer = SpatialMixerRenderer_Create(
            6,
            sampleRate,
            sampleRate,
            1024,
            UInt32(SMR_OutputType_Headphones.rawValue),
            Int32(SMR_Preset_DryStudio.rawValue),
            &status
        ) else {
            XCTFail("SpatialMixerRenderer_Create DryStudio failed with OSStatus \(status)")
            return
        }
        defer { SpatialMixerRenderer_Destroy(renderer) }

        XCTAssertEqual(SpatialMixerRenderer_GetPresetID(renderer), Int32(SMR_Preset_DryStudio.rawValue))
        XCTAssertEqual(SpatialMixerRenderer_GetUsesInternalReverb(renderer), 0, "DryStudio must disable internal reverb")
        XCTAssertFalse(SpatialMixerRenderer_IsUsingPersonalizedHRTF(renderer))

        SpatialMixerRenderer_SetPullCallback(renderer, callback, pullState)

        // Ls-only produces HRTF L/R differential.
        let (lsL, lsR) = renderMixer(renderer: renderer, slices: 12, sliceFrames: sliceFrames)
        assertFiniteAndNonSilent(lsL, lsR, label: "DryStudio Ls-only")
        let lsTailStart = lsL.count / 2
        let lsRmsL = rms(Array(lsL[lsTailStart...]))
        let lsRmsR = rms(Array(lsR[lsTailStart...]))
        XCTAssertGreaterThan(lsRmsL, lsRmsR)
        XCTAssertGreaterThan(lsRmsR, 1e-4)

        // Switching input to silence decays cleanly (no lingering internal reverb tail).
        pullState.pointee.amplitude = 0.0
        let (silL, silR) = renderMixer(renderer: renderer, slices: 12, sliceFrames: sliceFrames)
        let tailStart = silL.count / 2
        XCTAssertLessThan(rms(Array(silL[tailStart...])), 1e-4, "DryStudio should have no lingering L reverb tail")
        XCTAssertLessThan(rms(Array(silR[tailStart...])), 1e-4, "DryStudio should have no lingering R reverb tail")

        // Center broadband noise stays balanced.
        pullState.pointee.amplitude = 0.25
        pullState.pointee.mode = .centerOnly
        pullState.pointee.noiseSeed = 0x2468_1357
        let (cL, cR) = renderMixer(renderer: renderer, slices: 24, sliceFrames: sliceFrames)
        let cStart = 6 * Int(sliceFrames)
        let cRmsL = rms(Array(cL[cStart...]))
        let cRmsR = rms(Array(cR[cStart...]))
        XCTAssertGreaterThan(cRmsL, 1e-3)
        // Measured dry generic HRTF broadband Center asymmetry on macOS is steady at ~5.8% (~0.52 dB);
        // assert L/R stays well balanced within 10% (< 1 dB).
        XCTAssertEqual(cRmsL, cRmsR, accuracy: max(cRmsL, cRmsR) * 0.10)

        // Live switching: DryStudio(3) -> Default(1) -> Movie(2) -> DryStudio(3) -> BuiltIn(0) -> DryStudio(3)
        pullState.pointee.mode = .allChannels
        let switches: [(SMR_Preset, SMR_OutputType)] = [
            (SMR_Preset_HeadphoneDefault, SMR_OutputType_Headphones),
            (SMR_Preset_HeadphoneMovie, SMR_OutputType_Headphones),
            (SMR_Preset_DryStudio, SMR_OutputType_Headphones),
            (SMR_Preset_BuiltInSpeakerMediaPlayback, SMR_OutputType_BuiltInSpeakers),
            (SMR_Preset_DryStudio, SMR_OutputType_Headphones)
        ]
        for (idx, step) in switches.enumerated() {
            let st = SpatialMixerRenderer_ApplyPresetAndOutputType(
                renderer,
                Int32(step.0.rawValue),
                UInt32(step.1.rawValue)
            )
            XCTAssertEqual(st, noErr, "DryStudio switch step \(idx) failed")
            XCTAssertEqual(SpatialMixerRenderer_GetPresetID(renderer), Int32(step.0.rawValue))
            XCTAssertFalse(SpatialMixerRenderer_IsUsingPersonalizedHRTF(renderer))
            if step.0 == SMR_Preset_DryStudio {
                XCTAssertEqual(SpatialMixerRenderer_GetUsesInternalReverb(renderer), 0)
            }
            let (swL, swR) = renderMixer(renderer: renderer, slices: 6, sliceFrames: sliceFrames)
            assertFiniteAndNonSilent(swL, swR, label: "DryStudio switch step \(idx)")
        }
    }

    @MainActor
    func testAppleAtmosPlayerEngineLifecycleWithFixture() async throws {
        let engine = AppleAtmosPlayerEngine()
        XCTAssertFalse(engine.isLoaded)
        XCTAssertFalse(engine.isPlaying)
        XCTAssertEqual(engine.currentTimeSeconds, 0.0, accuracy: 1e-6)

        engine.setVolume(0.5)
        engine.setMuted(true)
        engine.pause()
        engine.stop()

        XCTAssertFalse(engine.loadTrack(filePath: "/nonexistent/missing_atmos_track.m4a", deviceUID: nil))
        XCTAssertNotNil(engine.lastError)
        XCTAssertFalse(engine.isLoaded)
        XCTAssertFalse(engine.isPlaying)

        let ffmpeg = try requireFFmpeg()
        let fixtureURL = try generate51Fixture(
            ffmpeg: ffmpeg,
            filename: "test_51_eac3.m4a",
            codecArgs: ["-c:a", "eac3", "-b:a", "640k", "-f", "mp4", "-movflags", "+faststart"],
            includeVideo: false
        )

        XCTAssertTrue(engine.loadTrack(filePath: fixtureURL.path, deviceUID: nil), "Expected loadTrack success (error=\(engine.lastError ?? "none"))")
        defer { engine.stop() }
        XCTAssertTrue(engine.isLoaded)

        engine.setVolume(0.35)
        engine.setMuted(true)
        engine.setMuted(false)
        engine.seek(to: 0.25)
        engine.pause()
        XCTAssertFalse(engine.isPlaying)

        engine.stop()
        XCTAssertFalse(engine.isLoaded)
        XCTAssertFalse(engine.isPlaying)
    }

    // MARK: - Phase 4: SignalPathDetails Spatial & Downmix Reporting

    @MainActor
    func testSignalPathReportsSpatialAndDownmixState() async throws {
        guard CoreAudioController.shared.getDefaultOutputDevice() != nil else {
            throw XCTSkip("No audio output device available for SpatialAudioEngine load")
        }
        let ffmpeg = try requireFFmpeg()
        let silentURL = try generateSilent51WAV(ffmpeg: ffmpeg, filename: "silent_51.wav", durationSeconds: 2.0)

        let defaultsKeys = [
            "isBitPerfect",
            "dspEqEnabled",
            "dspCrossfeedEnabled",
            "perOutputEQLockEnabled",
            SpatialAudioMode.userDefaultsKey,
            SpatialGainTrim.userDefaultsKey,
            SpatialAudioMode.useAppleAtmosDecoderKey,
            SpatialAudioMode.hdmiDiscreteSurroundKey
        ]
        let previousValues = Dictionary(
            uniqueKeysWithValues: defaultsKeys.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        )
        defer {
            for (key, value) in previousValues {
                if let value {
                    UserDefaults.standard.set(value, forKey: key)
                } else {
                    UserDefaults.standard.removeObject(forKey: key)
                }
            }
        }

        let engine = CoreAudioHALEngine()
        let spatialEngine = SpatialAudioEngine(defaults: suiteDefaults)
        let vm = PlaybackViewModel(halEngine: engine, spatialEngine: spatialEngine)
        defer {
            vm.clearQueueAndStop()
            engine.stopPlayback()
        }

        vm.eqEnabled = true
        vm.crossfeedEnabled = true
        vm.isBitPerfect = true
        vm.useAppleAtmosDecoder = false
        vm.hdmiDiscreteSurroundEnabled = false
        vm.spatialMode = .default
        vm.spatialGainTrim = .plus6dB

        let track = TrackViewModel(
            id: 99,
            filePath: silentURL.path,
            title: "Spatial Signal Path Test",
            trackNumber: 1,
            discNumber: 1,
            duration: 2.0,
            sampleRate: Self.testSampleRate,
            bitDepth: 16,
            artistName: "Test Artist",
            albumTitle: "Test Album",
            albumArtworkPath: nil,
            fileSize: 0,
            bitrate: 768_000,
            channels: 6,
            playCount: 0,
            isFavorite: false,
            codecName: "E-AC-3",
            channelLayout: "5.1",
            isAtmosJOC: true
        )

        vm.play(track: track, queue: [track], startIndex: 0)

        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline && !vm.isSpatialActive {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(vm.isSpatialActive, "PlaybackViewModel should route 6ch track to SpatialAudioEngine (error=\(vm.errorMessage ?? "none"))")
        XCTAssertTrue(vm.isBitPerfect, "Multichannel routing must not mutate user's saved isBitPerfect preference")

        // 1. Spatial (Default) + +6 dB trim
        XCTAssertEqual(vm.activeAudioPlaybackMode, .spatialBinaural)
        let defaultDetails = SignalPathDetails.from(playbackVM: vm, replayGainMode: "album")
        XCTAssertEqual(defaultDetails.qualityTitle, "Spatial Audio (Binaural)")
        XCTAssertFalse(defaultDetails.qualityTitle.contains("Bit-Perfect"))
        XCTAssertFalse(defaultDetails.isBitPerfect)
        XCTAssertFalse(defaultDetails.isHogMode)
        XCTAssertTrue(defaultDetails.isMultichannel)
        XCTAssertEqual(defaultDetails.dspFormatLabel, "Apple AUSpatialMixer (Default) · Generic HRTF")
        XCTAssertEqual(defaultDetails.equalizerDetail, "Bypassed (Spatial)")
        XCTAssertEqual(defaultDetails.crossfeedDetail, "Bypassed (Spatial)")
        XCTAssertEqual(defaultDetails.replayGainDetail, "Bypassed (Spatial)")
        XCTAssertTrue(defaultDetails.dspSummary.contains("Apple AUSpatialMixer (Default)"))
        XCTAssertTrue(defaultDetails.dspSummary.contains("+6 dB"))
        XCTAssertTrue(defaultDetails.dspSummary.contains("Bypassed (Spatial)"))
        XCTAssertEqual(defaultDetails.codecName, "E-AC-3")
        XCTAssertEqual(defaultDetails.channelLayout, "5.1")
        XCTAssertTrue(defaultDetails.isAtmosJOC)
        XCTAssertEqual(defaultDetails.spatialMode, SpatialAudioMode.default.rawValue)
        XCTAssertEqual(defaultDetails.spatialGainTrim, SpatialGainTrim.plus6dB.rawValue)
        XCTAssertTrue(defaultDetails.outputFormatLabel.hasSuffix("Stereo"))

        // 2. Spatial (Movie)
        vm.spatialMode = .movie
        XCTAssertEqual(vm.activeAudioPlaybackMode, .spatialBinaural)
        let movieDetails = SignalPathDetails.from(playbackVM: vm, replayGainMode: "track")
        XCTAssertEqual(movieDetails.qualityTitle, "Spatial Audio (Binaural)")
        XCTAssertFalse(movieDetails.isBitPerfect)
        XCTAssertEqual(movieDetails.dspFormatLabel, "Apple AUSpatialMixer (Movie) · Generic HRTF")
        XCTAssertEqual(movieDetails.equalizerDetail, "Bypassed (Spatial)")
        XCTAssertEqual(movieDetails.crossfeedDetail, "Bypassed (Spatial)")
        XCTAssertEqual(movieDetails.replayGainDetail, "Bypassed (Spatial)")
        XCTAssertTrue(movieDetails.dspSummary.contains("Apple AUSpatialMixer (Movie)"))
        XCTAssertEqual(movieDetails.spatialMode, SpatialAudioMode.movie.rawValue)

        // 3. Off (Clean Downmix) + 0 dB trim
        vm.spatialMode = .off
        vm.spatialGainTrim = .unity
        XCTAssertEqual(vm.activeAudioPlaybackMode, .multichannelDownmix)
        let downmixDetails = SignalPathDetails.from(playbackVM: vm, replayGainMode: "album")
        XCTAssertEqual(downmixDetails.qualityTitle, "Multichannel Downmix")
        XCTAssertFalse(downmixDetails.qualityTitle.contains("Bit-Perfect"))
        XCTAssertFalse(downmixDetails.isBitPerfect)
        XCTAssertTrue(downmixDetails.isMultichannel)
        XCTAssertEqual(downmixDetails.dspFormatLabel, "ITU-R BS.775 Downmix")
        XCTAssertEqual(downmixDetails.equalizerDetail, "Bypassed (Spatial)")
        XCTAssertEqual(downmixDetails.crossfeedDetail, "Bypassed (Spatial)")
        XCTAssertEqual(downmixDetails.replayGainDetail, "Bypassed (Spatial)")
        XCTAssertTrue(downmixDetails.dspSummary.contains("ITU-R BS.775 Downmix"))
        XCTAssertTrue(downmixDetails.dspSummary.contains("0 dB"))
        XCTAssertTrue(downmixDetails.dspSummary.contains("Bypassed (Spatial)"))
        XCTAssertEqual(downmixDetails.spatialMode, SpatialAudioMode.off.rawValue)
        XCTAssertEqual(downmixDetails.spatialGainTrim, SpatialGainTrim.unity.rawValue)
    }

    // MARK: - Helpers: ffmpeg Fixture Generation

    private func requireFFmpeg() throws -> String {
        guard FileManager.default.isExecutableFile(atPath: Self.ffmpegPath) else {
            throw XCTSkip("ffmpeg not installed at \(Self.ffmpegPath)")
        }
        return Self.ffmpegPath
    }

    private func generateAllProberFixtures(ffmpeg: String) throws -> [String: URL] {
        let specs: [(String, [String], Bool)] = [
            ("test_51.ac3", ["-c:a", "ac3", "-b:a", "448k"], false),
            ("test_51.eac3", ["-c:a", "eac3", "-b:a", "640k"], false),
            ("test_51_ac3.m4a", ["-c:a", "ac3", "-b:a", "448k", "-f", "mp4", "-movflags", "+faststart"], false),
            ("test_51_eac3.m4a", ["-c:a", "eac3", "-b:a", "640k", "-f", "mp4", "-movflags", "+faststart"], false),
            ("test_51.flac", ["-c:a", "flac"], false),
            ("test_51.wav", ["-c:a", "pcm_s16le"], false),
            ("audio_only.mp4", ["-c:a", "eac3", "-b:a", "640k"], false),
            ("with_video.mp4", ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "eac3", "-b:a", "640k"], true)
        ]

        var map: [String: URL] = [:]
        for (name, args, includeVideo) in specs {
            map[name] = try generate51Fixture(
                ffmpeg: ffmpeg,
                filename: name,
                codecArgs: args,
                includeVideo: includeVideo
            )
        }
        return map
    }

    private func generate51Fixture(
        ffmpeg: String,
        filename: String,
        codecArgs: [String],
        includeVideo: Bool
    ) throws -> URL {
        let outURL = tempDir.appendingPathComponent(filename)
        if FileManager.default.fileExists(atPath: outURL.path) {
            return outURL
        }

        let dur = Self.fixtureDurationSeconds
        var args = ["-y", "-v", "error"]
        if includeVideo {
            args += ["-f", "lavfi", "-i", "color=c=black:s=160x120:d=\(dur):r=24"]
        }
        for freq in Self.channelIDFrequencies {
            args += ["-f", "lavfi", "-i", "sine=frequency=\(Int(freq)):sample_rate=\(Self.testSampleRate):duration=\(dur)"]
        }

        let filter = includeVideo
            ? "[1:a][2:a][3:a][4:a][5:a][6:a]amerge=inputs=6,channelmap=channel_layout=5.1[a]"
            : "[0:a][1:a][2:a][3:a][4:a][5:a]amerge=inputs=6,channelmap=channel_layout=5.1[a]"
        args += ["-filter_complex", filter]
        if includeVideo {
            args += ["-map", "0:v"]
        }
        args += ["-map", "[a]"]
        args += codecArgs
        args.append(outURL.path)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = args
        let errPipe = Pipe()
        process.standardError = errPipe
        process.standardOutput = Pipe()

        try process.run()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw NSError(
                domain: "SpatialAudioTests",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "ffmpeg failed for \(filename): \(errText)"]
            )
        }
        return outURL
    }

    private func generateSilent51WAV(ffmpeg: String, filename: String, durationSeconds: Double) throws -> URL {
        let outURL = tempDir.appendingPathComponent(filename)
        if FileManager.default.fileExists(atPath: outURL.path) {
            return outURL
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = [
            "-y", "-v", "error",
            "-f", "lavfi",
            "-i", "anullsrc=channel_layout=5.1:sample_rate=\(Self.testSampleRate)",
            "-t", "\(durationSeconds)",
            "-c:a", "pcm_s16le",
            outURL.path
        ]
        let errPipe = Pipe()
        process.standardError = errPipe
        process.standardOutput = Pipe()

        try process.run()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw NSError(
                domain: "SpatialAudioTests",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "ffmpeg failed for \(filename): \(errText)"]
            )
        }
        return outURL
    }

    // MARK: - Helpers: Ring Buffer, Downmix, Decoder, DSP Analysis

    private func makeUniquePlanes(channelCount: Int, frameCount: Int, baseOffset: Int) -> [[Float]] {
        (0..<channelCount).map { ch in
            (0..<frameCount).map { f in
                Float((ch + 1) * 10_000 + baseOffset + f) * 0.0001
            }
        }
    }

    private func writePlanes(
        _ rb: UnsafeMutablePointer<MultichannelRingBuffer>,
        _ planes: [[Float]],
        frames: Int
    ) -> Int {
        let chCount = planes.count
        var flat = [Float]()
        flat.reserveCapacity(chCount * frames)
        for plane in planes {
            flat.append(contentsOf: plane.prefix(frames))
        }
        return flat.withUnsafeBufferPointer { buf in
            var ptrs = [UnsafePointer<Float>?](repeating: nil, count: chCount)
            for ch in 0..<chCount {
                ptrs[ch] = buf.baseAddress!.advanced(by: ch * frames)
            }
            return ptrs.withUnsafeBufferPointer { pp in
                MCRingBuffer_Write(rb, pp.baseAddress, UInt32(chCount), frames)
            }
        }
    }

    private func readPlanes(
        _ rb: UnsafeMutablePointer<MultichannelRingBuffer>,
        channelCount: Int,
        frames: Int
    ) -> (framesRead: Int, planes: [[Float]]) {
        var flat = [Float](repeating: -999.0, count: channelCount * frames)
        let readCount = flat.withUnsafeMutableBufferPointer { buf in
            var ptrs = [UnsafeMutablePointer<Float>?](repeating: nil, count: channelCount)
            for ch in 0..<channelCount {
                ptrs[ch] = buf.baseAddress!.advanced(by: ch * frames)
            }
            return ptrs.withUnsafeBufferPointer { pp in
                MCRingBuffer_Read(rb, pp.baseAddress, UInt32(channelCount), frames)
            }
        }
        let planes = (0..<channelCount).map { ch in
            Array(flat[(ch * frames)..<(ch * frames + readCount)])
        }
        return (readCount, planes)
    }

    private func drainDecoder(
        _ decoder: MultichannelDecoder,
        ringBuffer: UnsafeMutablePointer<MultichannelRingBuffer>,
        channelCount: Int,
        timeout: TimeInterval
    ) -> [[Float]] {
        var out = Array(repeating: [Float](), count: channelCount)
        let chunk = 4096
        let deadline = Date().addingTimeInterval(timeout)

        while Date() < deadline {
            let avail = MCRingBuffer_AvailableToRead(ringBuffer)
            if avail > 0 {
                let toRead = min(avail, chunk)
                let res = readPlanes(ringBuffer, channelCount: channelCount, frames: toRead)
                for ch in 0..<channelCount {
                    out[ch].append(contentsOf: res.planes[ch])
                }
            } else if decoder.isEOF || decoder.lastError != nil {
                break
            } else {
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
        return out
    }

    private func runDownmix(
        planes: [[Float]],
        frames: Int,
        gainTrim: Float,
        enableSoftLimiter: Bool
    ) -> (left: [Float], right: [Float]) {
        let chCount = planes.count
        var flat = [Float]()
        flat.reserveCapacity(chCount * frames)
        for plane in planes {
            flat.append(contentsOf: plane.prefix(frames))
        }
        var outL = [Float](repeating: 0.0, count: frames)
        var outR = [Float](repeating: 0.0, count: frames)

        flat.withUnsafeBufferPointer { buf in
            var ptrs = [UnsafePointer<Float>?](repeating: nil, count: chCount)
            for ch in 0..<chCount {
                ptrs[ch] = buf.baseAddress!.advanced(by: ch * frames)
            }
            ptrs.withUnsafeBufferPointer { pp in
                SpatialDownmix_Process(pp.baseAddress, UInt32(chCount), &outL, &outR, frames, gainTrim, enableSoftLimiter)
            }
        }
        return (outL, outR)
    }

    /// Exact-frequency Hann-windowed Goertzel/DFT magnitude (zero bin-rounding scalloping loss).
    private func goertzelHannMagnitude(samples: [Float], frequency: Double, sampleRate: Double) -> Double {
        let n = samples.count
        guard n > 1 else { return 0.0 }
        let omega = 2.0 * .pi * frequency / sampleRate
        var real = 0.0
        var imag = 0.0
        var windowSum = 0.0
        let denom = Double(n - 1)
        for i in 0..<n {
            let w = 0.5 * (1.0 - cos(2.0 * .pi * Double(i) / denom))
            let x = Double(samples[i]) * w
            let angle = omega * Double(i)
            real += x * cos(angle)
            imag -= x * sin(angle)
            windowSum += w
        }
        guard windowSum > 0 else { return 0.0 }
        return 2.0 * hypot(real, imag) / windowSum
    }

    // MARK: - Helpers: SpatialMixerRenderer

    private enum PullMode {
        case allChannels
        case lsOnly
        case centerOnly
        case lfeOnly
    }

    private struct SinePullState {
        var sampleRate: Double
        var amplitude: Float
        var mode: PullMode
        var frameCursor: UInt64 = 0
        var noiseSeed: UInt32 = 0x1234_5678
    }

    private func renderMixer(
        renderer: SpatialMixerRendererRef,
        slices: Int,
        sliceFrames: UInt32
    ) -> (left: [Float], right: [Float]) {
        var allL = [Float]()
        var allR = [Float]()
        allL.reserveCapacity(slices * Int(sliceFrames))
        allR.reserveCapacity(slices * Int(sliceFrames))

        var sliceL = [Float](repeating: 0.0, count: Int(sliceFrames))
        var sliceR = [Float](repeating: 0.0, count: Int(sliceFrames))
        var sampleTime: UInt64 = 0

        for s in 0..<slices {
            let st = SpatialMixerRenderer_Render(renderer, sliceFrames, &sliceL, &sliceR, sampleTime)
            XCTAssertEqual(st, noErr, "SpatialMixerRenderer_Render failed at slice \(s) with OSStatus \(st)")
            allL.append(contentsOf: sliceL)
            allR.append(contentsOf: sliceR)
            sampleTime += UInt64(sliceFrames)
        }
        return (allL, allR)
    }

    private func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0.0 }
        var sumSq: Double = 0.0
        for s in samples {
            let d = Double(s)
            sumSq += d * d
        }
        return Float(sqrt(sumSq / Double(samples.count)))
    }

    private func assertFiniteAndNonSilent(_ left: [Float], _ right: [Float], label: String) {
        XCTAssertEqual(left.count, right.count)
        XCTAssertTrue(left.allSatisfy(\.isFinite), "\(label): non-finite sample in L")
        XCTAssertTrue(right.allSatisfy(\.isFinite), "\(label): non-finite sample in R")
        XCTAssertGreaterThan(rms(left), 1e-4, "\(label): L output is silent")
        XCTAssertGreaterThan(rms(right), 1e-4, "\(label): R output is silent")
    }
}
