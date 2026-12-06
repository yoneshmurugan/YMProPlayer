// PlaylistPortabilityTests.swift
// ytsplayerTests

import XCTest
import GRDB
@testable import YM_Pro

final class PlaylistPortabilityTests: XCTestCase {

    private var tempDir: URL!
    private var db: DatabasePool!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("PlaylistPortabilityTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        tempDir = base

        var config = Configuration()
        config.prepareDatabase { dbConn in
            try dbConn.execute(sql: "PRAGMA journal_mode = WAL")
            try dbConn.execute(sql: "PRAGMA foreign_keys = ON")
        }
        db = try DatabasePool(path: base.appendingPathComponent("test.db").path, configuration: config)
        try AppDatabase.migrate(db)
    }

    override func tearDownWithError() throws {
        db = nil
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    func testExportM3U8AbsoluteAndRelativeFormatting() throws {
        let musicDir = tempDir.appendingPathComponent("Music/Artist", isDirectory: true)
        let playlistsDir = tempDir.appendingPathComponent("Playlists", isDirectory: true)
        try FileManager.default.createDirectory(at: musicDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: playlistsDir, withIntermediateDirectories: true)

        let tracks = [
            makeTrackViewModel(
                id: 1,
                filePath: musicDir.appendingPathComponent("01 First.flac").path,
                title: "First\nTrack",
                artistName: "Artist A",
                duration: 185.6
            ),
            makeTrackViewModel(
                id: 2,
                filePath: musicDir.appendingPathComponent("02 Second.wav").path,
                title: "Second Track",
                artistName: nil,
                duration: 92.2
            )
        ]

        let absURL = playlistsDir.appendingPathComponent("Abs.m3u8")
        try PlaylistPortability.exportM3U8(name: "Abs", tracks: tracks, to: absURL, useRelativePaths: false)
        let absText = try String(contentsOf: absURL, encoding: .utf8)
        XCTAssertEqual(absText, """
        #EXTM3U
        #EXTINF:186,Artist A - First Track
        \(musicDir.appendingPathComponent("01 First.flac").path)
        #EXTINF:92,Second Track
        \(musicDir.appendingPathComponent("02 Second.wav").path)

        """)

        let relURL = playlistsDir.appendingPathComponent("Rel.m3u8")
        try PlaylistPortability.exportM3U8(name: "Rel", tracks: tracks, to: relURL, useRelativePaths: true)
        let relText = try String(contentsOf: relURL, encoding: .utf8)
        XCTAssertTrue(relText.hasPrefix("#EXTM3U\n"))
        XCTAssertTrue(relText.contains("../Music/Artist/01 First.flac"))
        XCTAssertTrue(relText.contains("../Music/Artist/02 Second.wav"))
    }

    @MainActor
    func testImportM3U8ResolvesDBTracksImportsDiskTracksAndReportsMissing() async throws {
        let libraryDir = tempDir.appendingPathComponent("Library", isDirectory: true)
        let externalDir = tempDir.appendingPathComponent("External", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)

        let dbTrackURL = libraryDir.appendingPathComponent("Existing DB Track.wav")
        try writeSilentWAV(at: dbTrackURL, sampleRate: 44_100, bitsPerSample: 16, durationSeconds: 0.1)
        let dbTrackId = try insertTrackRow(filePath: dbTrackURL.path, title: "Existing DB Track")

        let externalDiskURL = externalDir.appendingPathComponent("Unindexed Disk Track.wav")
        try writeSilentWAV(at: externalDiskURL, sampleRate: 48_000, bitsPerSample: 24, durationSeconds: 0.1)

        let missingURL = externalDir.appendingPathComponent("Missing Song.flac")

        let m3u8URL = externalDir.appendingPathComponent("Mixtape.m3u8")
        let content = """
        #EXTM3U
        #PLAYLIST:Weekend Mix
        #EXTINF:120,DB Artist - Existing DB Track
        \(dbTrackURL.path)
        #EXTINF:60,External - Unindexed Disk Track
        Unindexed Disk Track.wav
        #EXTINF:200,Ghost - Missing Song
        \(missingURL.path)
        """
        try content.write(to: m3u8URL, atomically: true, encoding: .utf8)

        let scanner = LibraryScanner(db: db)
        let result = try await PlaylistPortability.importPlaylist(from: m3u8URL, into: db, scanner: scanner)

        XCTAssertEqual(result.playlistName, "Weekend Mix")
        XCTAssertEqual(result.matchedCount, 1)
        XCTAssertEqual(result.importedCount, 1)
        XCTAssertEqual(result.missingPaths, [missingURL.standardizedFileURL.path])

        let fetchedTracks = try db.fetchTracks(forPlaylistId: result.playlistId)
        XCTAssertEqual(fetchedTracks.count, 2)
        XCTAssertEqual(fetchedTracks[0].id, dbTrackId)
        XCTAssertEqual(
            URL(fileURLWithPath: fetchedTracks[1].filePath).resolvingSymlinksInPath().path,
            externalDiskURL.resolvingSymlinksInPath().path
        )
    }

    @MainActor
    func testImportPLSAndFileURIWithPercentEncodingPreservesOrder() async throws {
        let dir = tempDir.appendingPathComponent("PLSDir", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let firstURL = dir.appendingPathComponent("01 Hello World.wav")
        let secondURL = dir.appendingPathComponent("02 Second Song.wav")
        try writeSilentWAV(at: firstURL, sampleRate: 44_100, bitsPerSample: 16, durationSeconds: 0.1)
        try writeSilentWAV(at: secondURL, sampleRate: 44_100, bitsPerSample: 16, durationSeconds: 0.1)

        let id1 = try insertTrackRow(filePath: firstURL.path, title: "Hello World")
        let id2 = try insertTrackRow(filePath: secondURL.path, title: "Second Song")

        // Deliberately write File2 before File1 to verify PLS index sorting + file:// percent decoding
        let encodedURI = firstURL.absoluteString
        let plsURL = dir.appendingPathComponent("Radio.pls")
        let plsContent = """
        [playlist]
        File2=02 Second Song.wav
        Title2=Second Song
        File1=\(encodedURI)
        Title1=Hello World
        NumberOfEntries=2
        Version=2
        """
        try plsContent.write(to: plsURL, atomically: true, encoding: .utf8)

        let scanner = LibraryScanner(db: db)
        let result = try await PlaylistPortability.importPlaylist(
            from: plsURL,
            playlistName: "My PLS",
            into: db,
            scanner: scanner
        )

        XCTAssertEqual(result.playlistName, "My PLS")
        XCTAssertEqual(result.matchedCount, 2)
        XCTAssertEqual(result.importedCount, 0)
        XCTAssertTrue(result.missingPaths.isEmpty)

        let tracks = try db.fetchTracks(forPlaylistId: result.playlistId)
        XCTAssertEqual(tracks.map(\.id), [id1, id2])
    }

    // MARK: - Helpers

    @discardableResult
    private func insertTrackRow(filePath: String, title: String) throws -> Int64 {
        try db.write { dbConn in
            try dbConn.execute(
                sql: """
                INSERT INTO tracks (filePath, title, trackNumber, discNumber, duration, sampleRate, bitDepth, channels)
                VALUES (?, ?, 1, 1, 100.0, 44100, 16, 2)
                """,
                arguments: [filePath, title]
            )
            return dbConn.lastInsertedRowID
        }
    }

    private func makeTrackViewModel(
        id: Int64,
        filePath: String,
        title: String,
        artistName: String?,
        duration: Double
    ) -> TrackViewModel {
        TrackViewModel(
            id: id,
            filePath: filePath,
            title: title,
            trackNumber: 1,
            discNumber: 1,
            duration: duration,
            sampleRate: 44_100,
            bitDepth: 16,
            artistName: artistName,
            albumTitle: "Album",
            albumArtworkPath: nil,
            lyrics: nil,
            fileSize: 1_000_000,
            bitrate: 900_000,
            channels: 2,
            playCount: 0,
            isFavorite: false,
            genre: nil,
            composer: nil,
            comment: nil,
            publisher: nil,
            isrc: nil,
            bpm: nil
        )
    }

    private func writeSilentWAV(at url: URL, sampleRate: UInt32, bitsPerSample: UInt16, durationSeconds: Double) throws {
        let channels: UInt16 = 2
        let bytesPerSample = UInt32(bitsPerSample / 8)
        let frameCount = max(1, UInt32(Double(sampleRate) * durationSeconds))
        let pcmByteCount = frameCount * UInt32(channels) * bytesPerSample
        let blockAlign = channels * (bitsPerSample / 8)
        let byteRate = sampleRate * UInt32(blockAlign)

        var data = Data()
        func appendLE<T: FixedWidthInteger>(_ val: T) {
            var le = val.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        appendLE(UInt32(36 + pcmByteCount))
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(channels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        data.append(contentsOf: "data".utf8)
        appendLE(pcmByteCount)
        data.append(Data(count: Int(pcmByteCount)))
        try data.write(to: url)
    }
}
