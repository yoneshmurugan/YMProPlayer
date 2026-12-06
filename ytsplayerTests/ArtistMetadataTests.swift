// ArtistMetadataTests.swift
// ytsplayerTests

import XCTest
import CoreGraphics
import ImageIO
import GRDB
@testable import YM_Pro

final class ArtistMetadataTests: XCTestCase {

    private var tempDir: URL!
    private var db: DatabasePool!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ArtistMetadataTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        tempDir = base

        var config = Configuration()
        config.prepareDatabase { dbConn in
            try dbConn.execute(sql: "PRAGMA journal_mode = WAL")
            try dbConn.execute(sql: "PRAGMA foreign_keys = ON")
        }
        db = try DatabasePool(path: base.appendingPathComponent("artist_metadata_test.db").path, configuration: config)
        try AppDatabase.migrate(db)
    }

    override func tearDownWithError() throws {
        db = nil
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    // MARK: - Migration & Persistence

    func testV10MigrationUpdateAndClearPhotoOverridePersistence() throws {
        let appliedMigrations = try db.read { dbConn in
            try String.fetchAll(dbConn, sql: "SELECT identifier FROM grdb_migrations")
        }
        XCTAssertTrue(appliedMigrations.contains("v10_artist_enrichment"))

        let columns = try db.read { dbConn in
            try String.fetchAll(dbConn, sql: "SELECT name FROM pragma_table_info('artists')")
        }
        for expectedColumn in [
            "photoCachePath",
            "bio",
            "artistType",
            "origin",
            "activeYears",
            "genres",
            "photoSource",
            "metadataUpdatedAt"
        ] {
            XCTAssertTrue(columns.contains(expectedColumn), "Expected artists column \(expectedColumn)")
        }

        let artistId = try db.write { dbConn -> Int64 in
            try dbConn.execute(sql: "INSERT INTO artists (name) VALUES ('A. R. Rahman')")
            return dbConn.lastInsertedRowID
        }

        try db.updateArtistMetadata(
            artistId: artistId,
            photoCachePath: "artist_rahman.jpg",
            bio: "Indian film composer and singer.",
            artistType: "Person",
            origin: "Chennai, India",
            activeYears: "1992–present",
            genres: "Film Score, World, Classical",
            photoSource: "deezer",
            updatedAt: 1_700_000_000
        )

        let enriched = try XCTUnwrap(try db.fetchArtist(byId: artistId))
        XCTAssertEqual(enriched.artworkCachePath, "artist_rahman.jpg")
        XCTAssertEqual(enriched.bio, "Indian film composer and singer.")
        XCTAssertEqual(enriched.artistType, "Person")
        XCTAssertEqual(enriched.origin, "Chennai, India")
        XCTAssertEqual(enriched.activeYears, "1992–present")
        XCTAssertEqual(enriched.genres, "Film Score, World, Classical")
        XCTAssertEqual(enriched.photoSource, "deezer")
        XCTAssertEqual(enriched.metadataUpdatedAt, 1_700_000_000)

        // Setting a custom photo must survive subsequent non-custom enrichment updates.
        try db.updateArtistMetadata(
            artistId: artistId,
            photoCachePath: "artist_custom.jpg",
            bio: nil,
            artistType: nil,
            origin: nil,
            activeYears: nil,
            genres: nil,
            photoSource: "custom",
            updatedAt: 1_700_000_100,
            preserveExistingPhotoIfNil: false
        )

        try db.updateArtistMetadata(
            artistId: artistId,
            photoCachePath: "artist_online_overwrite.jpg",
            bio: "Updated biography.",
            artistType: nil,
            origin: nil,
            activeYears: nil,
            genres: nil,
            photoSource: "wikipedia",
            updatedAt: 1_700_000_200,
            preserveExistingPhotoIfNil: true
        )

        let afterOnlineAttempt = try XCTUnwrap(try db.fetchArtist(byId: artistId))
        XCTAssertEqual(afterOnlineAttempt.artworkCachePath, "artist_custom.jpg")
        XCTAssertEqual(afterOnlineAttempt.photoSource, "custom")
        XCTAssertEqual(afterOnlineAttempt.bio, "Updated biography.")
        XCTAssertEqual(afterOnlineAttempt.origin, "Chennai, India")

        // Clearing override removes photoCachePath & marks photoSource as album_fallback while keeping bio/details.
        try db.clearArtistPhotoOverride(artistId: artistId)

        let cleared = try XCTUnwrap(try db.fetchArtist(byId: artistId))
        XCTAssertNil(cleared.artworkCachePath)
        XCTAssertEqual(cleared.photoSource, "album_fallback")
        XCTAssertEqual(cleared.bio, "Updated biography.")
        XCTAssertEqual(cleared.artistType, "Person")
        XCTAssertEqual(cleared.origin, "Chennai, India")
        XCTAssertEqual(cleared.activeYears, "1992–present")
        XCTAssertEqual(cleared.genres, "Film Score, World, Classical")
        XCTAssertEqual(cleared.metadataUpdatedAt, 1_700_000_200)
    }

    // MARK: - Multi-Tier SQL Artwork Fallback

    func testMultiTierArtworkFallbackAcrossAllArtistQueries() throws {
        let seeded = try seedMultiTierArtworkLibrary()

        let byArtwork = try db.fetchArtistsWithArtwork()
        let mostPlayed = try db.fetchMostPlayedArtists(limit: 10)
        let recent = try db.fetchRecentArtists(limit: 10)
        let searchResults = try db.searchArtists(query: "Tier")

        let querySets: [(label: String, items: [ArtistViewModel])] = [
            ("fetchArtistsWithArtwork", byArtwork),
            ("fetchMostPlayedArtists", mostPlayed),
            ("fetchRecentArtists", recent),
            ("searchArtists", searchResults)
        ]

        for (label, items) in querySets {
            let tier1 = try XCTUnwrap(items.first { $0.id == seeded.onlineArtistId }, "\(label) missing online artist")
            let tier2 = try XCTUnwrap(items.first { $0.id == seeded.ownedAlbumArtistId }, "\(label) missing owned-album artist")
            let tier3 = try XCTUnwrap(items.first { $0.id == seeded.songAlbumOnlyArtistId }, "\(label) missing zero-album artist")

            XCTAssertEqual(tier1.artworkCachePath, "artist_tier1_online.jpg", "\(label) should prioritize artists.photoCachePath")
            XCTAssertEqual(tier2.artworkCachePath, "album_tier2_2023.jpg", "\(label) should fall back to latest owned album cover")
            XCTAssertEqual(tier3.artworkCachePath, "album_tier3_compilation.jpg", "\(label) should fall back to track's album cover when artist owns 0 albums")
            XCTAssertEqual(tier3.albumCount, 1)
            XCTAssertEqual(tier3.trackCount, 1)
        }

        let singleTier1 = try XCTUnwrap(try db.fetchArtist(byId: seeded.onlineArtistId))
        let singleTier2 = try XCTUnwrap(try db.fetchArtist(byId: seeded.ownedAlbumArtistId))
        let singleTier3 = try XCTUnwrap(try db.fetchArtist(byId: seeded.songAlbumOnlyArtistId))
        XCTAssertEqual(singleTier1.artworkCachePath, "artist_tier1_online.jpg")
        XCTAssertEqual(singleTier2.artworkCachePath, "album_tier2_2023.jpg")
        XCTAssertEqual(singleTier3.artworkCachePath, "album_tier3_compilation.jpg")

        // Clearing Tier 1 photo override drops back to its owned album artwork everywhere.
        try db.clearArtistPhotoOverride(artistId: seeded.onlineArtistId)
        let revertedSingle = try XCTUnwrap(try db.fetchArtist(byId: seeded.onlineArtistId))
        XCTAssertEqual(revertedSingle.artworkCachePath, "album_tier1_owned.jpg")
        XCTAssertEqual(revertedSingle.photoSource, "album_fallback")

        let revertedList = try db.fetchArtistsWithArtwork()
        XCTAssertEqual(
            revertedList.first { $0.id == seeded.onlineArtistId }?.artworkCachePath,
            "album_tier1_owned.jpg"
        )
    }

    func testEnrichmentCandidatesSkipGenericSentinelsAndResolveFirstTrack() throws {
        let (unknownId, realId, expectedPath) = try db.write { dbConn -> (Int64, Int64, String) in
            try dbConn.execute(sql: "INSERT INTO artists (name) VALUES ('Unknown Artist'), ('Various Artists'), ('Daft Punk')")
            let unknown = try Int64.fetchOne(dbConn, sql: "SELECT id FROM artists WHERE name = 'Unknown Artist'")!
            let real = try Int64.fetchOne(dbConn, sql: "SELECT id FROM artists WHERE name = 'Daft Punk'")!

            try dbConn.execute(sql: "INSERT INTO albums (title, artistId, year) VALUES ('Discovery', ?, 2001)", arguments: [real])
            let albumId = dbConn.lastInsertedRowID

            let path1 = "/music/daft/01_one_more_time.flac"
            let path2 = "/music/daft/02_aerodynamic.flac"
            try dbConn.execute(sql: """
                INSERT INTO tracks (filePath, title, albumId, artistId, trackNumber, discNumber, duration, sampleRate, bitDepth, channels, playCount)
                VALUES
                (?, 'Aerodynamic', ?, ?, 2, 1, 212.0, 44100, 16, 2, 1),
                (?, 'One More Time', ?, ?, 1, 1, 320.0, 44100, 16, 2, 5)
            """, arguments: [path2, albumId, real, path1, albumId, real])

            return (unknown, real, path1)
        }

        XCTAssertEqual(try db.firstTrackFilePath(forArtistId: realId), expectedPath)
        XCTAssertNil(try db.firstTrackFilePath(forArtistId: unknownId))

        let candidates = try db.fetchArtistsNeedingMetadataEnrichment(cooldownSeconds: 3600, limit: 10)
        XCTAssertEqual(candidates.map(\.id), [realId])
        XCTAssertEqual(candidates.first?.trackFilePath, expectedPath)
        XCTAssertEqual(candidates.first?.hasPhoto, false)
    }

    // MARK: - Pure JSON & String Parsing Tests (Offline Fixtures)

    func testDeezerBestMatchSelectionAndPlaceholderRejection() throws {
        XCTAssertTrue(ArtistMetadataService.isPlaceholderDeezerImageURL(""))
        XCTAssertTrue(ArtistMetadataService.isPlaceholderDeezerImageURL("   "))
        XCTAssertTrue(ArtistMetadataService.isPlaceholderDeezerImageURL("https://e-cdns-images.dzcdn.net/images/artist//500x500-000000-80-0-0.jpg"))
        XCTAssertTrue(ArtistMetadataService.isPlaceholderDeezerImageURL("https://e-cdns-images.dzcdn.net/images/artist/d41d8cd98f00b204e9800998ecf8427e/500x500-000000-80-0-0.jpg"))
        XCTAssertFalse(ArtistMetadataService.isPlaceholderDeezerImageURL("https://e-cdns-images.dzcdn.net/images/artist/abc123def456/1000x1000-000000-80-0-0.jpg"))

        let json = """
        {
          "data": [
            {
              "name": "Sigur Rós Tribute",
              "picture_xl": "https://cdn.example.com/tribute_xl.jpg",
              "nb_album": 20,
              "nb_fan": 999999
            },
            {
              "name": "Sigur Rós",
              "picture_xl": "https://e-cdns-images.dzcdn.net/images/artist/d41d8cd98f00b204e9800998ecf8427e/1000x1000.jpg",
              "picture_big": "https://e-cdns-images.dzcdn.net/images/artist//500x500.jpg",
              "picture_medium": "https://e-cdns-images.dzcdn.net/images/artist//250x250.jpg",
              "nb_album": 50,
              "nb_fan": 5000000
            },
            {
              "name": "Sigur Ros",
              "picture_xl": "https://cdn.example.com/sigur_ros_lower_fans_xl.jpg",
              "nb_album": 5,
              "nb_fan": 1200
            },
            {
              "name": "Sigur Rós",
              "picture_xl": "https://e-cdns-images.dzcdn.net/images/artist//1000x1000.jpg",
              "picture_big": "https://cdn.example.com/sigur_ros_exact_big.jpg",
              "picture_medium": "https://cdn.example.com/sigur_ros_exact_med.jpg",
              "nb_album": 14,
              "nb_fan": 850000
            }
          ]
        }
        """.data(using: .utf8)!

        let bestURL = ArtistMetadataService.parseDeezerBestArtistPhotoURL(from: json, targetArtist: "Sigur Rós")
        XCTAssertEqual(bestURL, "https://cdn.example.com/sigur_ros_exact_big.jpg")

        // Generic artist names must never return a photo match.
        XCTAssertNil(ArtistMetadataService.parseDeezerBestArtistPhotoURL(from: json, targetArtist: "Unknown Artist"))
    }

    func testMusicBrainzStructuredDetailsParsing() throws {
        let searchJSON = """
        {
          "artists": [
            {
              "id": "mbid-tribute",
              "name": "Radiohead Orchestra",
              "type": "Group",
              "score": 100,
              "country": "US"
            },
            {
              "id": "a74b1b7f-71a5-4011-9441-d0b5e4122711",
              "name": "Radiohead",
              "type": "Group",
              "score": 100,
              "area": { "name": "United Kingdom" },
              "begin-area": { "name": "Abingdon" },
              "life-span": { "begin": "1985-01-01", "ended": false },
              "genres": [
                { "name": "alternative rock", "count": 42 },
                { "name": "art rock", "count": 30 }
              ],
              "tags": [
                { "name": "seen live", "count": 999 },
                { "name": "electronic", "count": 18 }
              ],
              "relations": [
                {
                  "type": "wikipedia",
                  "url": { "resource": "https://en.wikipedia.org/wiki/Radiohead" }
                },
                {
                  "type": "wikidata",
                  "url": { "resource": "https://www.wikidata.org/wiki/Q44190" }
                }
              ]
            }
          ]
        }
        """.data(using: .utf8)!

        let parsed = ArtistMetadataService.parseMusicBrainzDetails(from: searchJSON, targetArtist: "Radiohead")
        XCTAssertEqual(parsed.artistType, "Group")
        XCTAssertEqual(parsed.origin, "Abingdon, United Kingdom")
        XCTAssertEqual(parsed.activeYears, "1985–present")
        XCTAssertEqual(parsed.genres, "Alternative Rock, Art Rock, Electronic")
        XCTAssertEqual(parsed.wikipediaTitle, "Radiohead")
        XCTAssertEqual(parsed.wikidataID, "Q44190")

        let endedBandJSON = """
        {
          "id": "b10bbbfc-cf9e-42e0-be17-e2c3e1d2600d",
          "name": "The Beatles",
          "type": "Group",
          "area": { "name": "Liverpool" },
          "begin-area": { "name": "Liverpool" },
          "life-span": { "begin": "1960", "end": "1970-04-10", "ended": true }
        }
        """.data(using: .utf8)!

        let beatles = ArtistMetadataService.parseMusicBrainzDetails(from: endedBandJSON, targetArtist: "Beatles")
        XCTAssertEqual(beatles.origin, "Liverpool")
        XCTAssertEqual(beatles.activeYears, "1960–1970")
    }

    func testWikipediaSummaryAndDisambiguationFiltering() throws {
        let disambiguationJSON = """
        {
          "type": "disambiguation",
          "title": "Genesis",
          "description": "Topics referred to by the same term",
          "extract": "Genesis may refer to:"
        }
        """.data(using: .utf8)!

        let disambig = ArtistMetadataService.parseWikipediaSummary(
            from: disambiguationJSON,
            targetArtist: "Genesis",
            requireMusicSignal: false
        )
        XCTAssertNil(disambig.bio)
        XCTAssertNil(disambig.description)
        XCTAssertNil(disambig.imageURL)

        let nonMusicJSON = """
        {
          "type": "standard",
          "title": "Nirvana (philosophy)",
          "description": "Soteriological goal in Indian religions",
          "extract": "Nirvana is a state of liberation from rebirth and suffering.",
          "originalimage": { "source": "https://upload.wikimedia.org/nirvana.jpg" }
        }
        """.data(using: .utf8)!

        let filteredOut = ArtistMetadataService.parseWikipediaSummary(
            from: nonMusicJSON,
            targetArtist: "Nirvana",
            requireMusicSignal: true
        )
        XCTAssertNil(filteredOut.bio)
        XCTAssertNil(filteredOut.imageURL)

        let musicianJSON = """
        {
          "type": "standard",
          "title": "Miles Davis",
          "description": "American jazz trumpeter and bandleader",
          "extract": "Miles Dewey Davis III was an American jazz trumpeter, bandleader, and composer.",
          "originalimage": { "source": "https://upload.wikimedia.org/signature.svg" },
          "thumbnail": { "source": "https://upload.wikimedia.org/miles_thumb.jpg" }
        }
        """.data(using: .utf8)!

        let valid = ArtistMetadataService.parseWikipediaSummary(
            from: musicianJSON,
            targetArtist: "Miles Davis",
            requireMusicSignal: true
        )
        XCTAssertEqual(valid.bio, "Miles Dewey Davis III was an American jazz trumpeter, bandleader, and composer.")
        XCTAssertEqual(valid.description, "American jazz trumpeter and bandleader")
        XCTAssertEqual(valid.imageURL, "https://upload.wikimedia.org/miles_thumb.jpg")
    }

    func testNormalizedNameMatchingAndGenericSentinels() {
        XCTAssertEqual(
            ArtistMetadataService.normalizeArtistName("Sigur Rós"),
            ArtistMetadataService.normalizeArtistName("sigur ros")
        )
        XCTAssertEqual(
            ArtistMetadataService.normalizeArtistName("Guns N' Roses"),
            "guns n roses"
        )
        XCTAssertEqual(
            ArtistMetadataService.normalizeArtistName("Simon & Garfunkel"),
            "simon and garfunkel"
        )

        XCTAssertTrue(ArtistMetadataService.isGenericArtistName("Unknown Artist"))
        XCTAssertTrue(ArtistMetadataService.isGenericArtistName("  unknown   artist "))
        XCTAssertTrue(ArtistMetadataService.isGenericArtistName("Various Artists"))
        XCTAssertTrue(ArtistMetadataService.isGenericArtistName("VA"))
        XCTAssertTrue(ArtistMetadataService.isGenericArtistName("V.A."))
        XCTAssertTrue(ArtistMetadataService.isGenericArtistName("Unknown"))
        XCTAssertTrue(ArtistMetadataService.isGenericArtistName(""))
        XCTAssertFalse(ArtistMetadataService.isGenericArtistName("Nils Frahm"))
    }

    // MARK: - ImageDownsampler Prefix Caching

    func testImageDownsamplerCachesWithArtistPrefix() throws {
        let cacheDir = tempDir.appendingPathComponent("artwork_cache", isDirectory: true)
        let pngData = try makeSolidPNGData(width: 640, height: 640)

        let cachedFilename = try XCTUnwrap(
            ImageDownsampler.downsampleAndCache(
                artworkData: pngData,
                cacheDirectory: cacheDir,
                filenamePrefix: "artist_"
            )
        )

        XCTAssertTrue(cachedFilename.hasPrefix("artist_"), "Expected artist_ prefix, got \(cachedFilename)")
        XCTAssertTrue(cachedFilename.hasSuffix(".jpg"))

        let cachedFileURL = cacheDir.appendingPathComponent(cachedFilename)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cachedFileURL.path))

        // Verify output is a valid downsampled JPEG <= 400px
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(cachedFileURL as CFURL, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let pixelWidth = try XCTUnwrap(props[kCGImagePropertyPixelWidth] as? Int)
        let pixelHeight = try XCTUnwrap(props[kCGImagePropertyPixelHeight] as? Int)
        XCTAssertLessThanOrEqual(pixelWidth, ImageDownsampler.maxPixelSize)
        XCTAssertLessThanOrEqual(pixelHeight, ImageDownsampler.maxPixelSize)

        // Second call hits cache and returns identical filename
        let secondFilename = ImageDownsampler.downsampleAndCache(
            artworkData: pngData,
            cacheDirectory: cacheDir,
            filenamePrefix: "artist_"
        )
        XCTAssertEqual(secondFilename, cachedFilename)

        // Default empty prefix produces non-prefixed filename
        let plainFilename = try XCTUnwrap(
            ImageDownsampler.downsampleAndCache(
                artworkData: pngData,
                cacheDirectory: cacheDir
            )
        )
        XCTAssertFalse(plainFilename.hasPrefix("artist_"))
        XCTAssertTrue(plainFilename.hasSuffix(".jpg"))
    }

    // MARK: - Helpers

    private func seedMultiTierArtworkLibrary() throws -> (
        onlineArtistId: Int64,
        ownedAlbumArtistId: Int64,
        songAlbumOnlyArtistId: Int64
    ) {
        try db.write { dbConn in
            try dbConn.execute(
                sql: "INSERT INTO artists (name, photoCachePath, photoSource) VALUES ('Tier 1 Online', 'artist_tier1_online.jpg', 'deezer')"
            )
            let tier1Id = dbConn.lastInsertedRowID

            try dbConn.execute(
                sql: "INSERT INTO artists (name) VALUES ('Tier 2 OwnedAlbum')"
            )
            let tier2Id = dbConn.lastInsertedRowID

            try dbConn.execute(
                sql: "INSERT INTO artists (name) VALUES ('Tier 3 SongAlbumOnly')"
            )
            let tier3Id = dbConn.lastInsertedRowID

            // Tier 1 owns an album (used after override clear)
            try dbConn.execute(
                sql: "INSERT INTO albums (title, artistId, year, artworkCachePath) VALUES ('Tier 1 Owned Album', ?, 2021, 'album_tier1_owned.jpg')",
                arguments: [tier1Id]
            )
            let tier1AlbumId = dbConn.lastInsertedRowID

            // Tier 2 owns two albums (newer year 2023 should win over 2018)
            try dbConn.execute(
                sql: "INSERT INTO albums (title, artistId, year, artworkCachePath) VALUES ('Tier 2 Old', ?, 2018, 'album_tier2_2018.jpg')",
                arguments: [tier2Id]
            )
            try dbConn.execute(
                sql: "INSERT INTO albums (title, artistId, year, artworkCachePath) VALUES ('Tier 2 New', ?, 2023, 'album_tier2_2023.jpg')",
                arguments: [tier2Id]
            )
            let tier2NewAlbumId = dbConn.lastInsertedRowID

            // Compilation album NOT owned by Tier 3 (owned by Tier 2 with NULL/other artist, wait: let's set artistId = NULL so Tier 2 doesn't pick it as owned, and Tier 3 owns zero albums!)
            try dbConn.execute(
                sql: "INSERT INTO albums (title, artistId, albumArtist, year, artworkCachePath) VALUES ('Compilation OST', NULL, 'Various Artists', 2024, 'album_tier3_compilation.jpg')"
            )
            let compilationAlbumId = dbConn.lastInsertedRowID

            try dbConn.execute(sql: """
                INSERT INTO tracks (filePath, title, albumId, artistId, trackNumber, discNumber, duration, sampleRate, bitDepth, channels, playCount)
                VALUES
                ('/music/tier1/song.flac', 'Tier 1 Song', ?, ?, 1, 1, 200.0, 44100, 16, 2, 10),
                ('/music/tier2/song.flac', 'Tier 2 Song', ?, ?, 1, 1, 210.0, 44100, 16, 2, 8),
                ('/music/tier3/comp.flac', 'Tier 3 Song', ?, ?, 1, 1, 220.0, 48000, 24, 2, 5)
            """, arguments: [tier1AlbumId, tier1Id, tier2NewAlbumId, tier2Id, compilationAlbumId, tier3Id])

            return (tier1Id, tier2Id, tier3Id)
        }
    }

    private func makeSolidPNGData(width: Int, height: Int) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw XCTSkip("Unable to create CGContext")
        }
        ctx.setFillColor(red: 0.25, green: 0.55, blue: 0.85, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = ctx.makeImage() else {
            throw XCTSkip("Unable to create CGImage")
        }

        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutableData, "public.png" as CFString, 1, nil) else {
            throw XCTSkip("Unable to create PNG destination")
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw XCTSkip("Unable to finalize PNG data")
        }
        return mutableData as Data
    }
}
