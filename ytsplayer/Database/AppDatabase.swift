// AppDatabase.swift
// ytsplayer
//
// GRDB DatabasePool setup, schema migrations, and fetch request helpers.
// WAL mode ensures zero read-lock contention while the metadata scanner writes.

import GRDB
import Foundation

// MARK: - Record Models

struct ArtistRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "artists"
    var id: Int64?
    var name: String
    var photoCachePath: String? = nil
    var bio: String? = nil
    var artistType: String? = nil
    var origin: String? = nil
    var activeYears: String? = nil
    var genres: String? = nil
    var photoSource: String? = nil
    var metadataUpdatedAt: Double? = nil
}

struct AlbumRecord: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "albums"
    var id: Int64?
    var title: String
    var artistId: Int64?
    var albumArtist: String?
    var year: Int?
    var artworkCachePath: String?   // Relative to ~/Library/Application Support/ytsplayer/artwork/
    var isFavorite: Bool = false
    var genre: String? = nil
    var releaseDate: String? = nil
    var recordLabel: String? = nil
    var summary: String? = nil
    var metadataUpdatedAt: Double? = nil
}

struct TrackRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "tracks"
    var id: Int64?
    var filePath: String            // Absolute path on disk / pCloud
    var title: String
    var albumId: Int64?
    var artistId: Int64?
    var trackNumber: Int?
    var discNumber: Int?
    var duration: Double
    var sampleRate: Int
    var bitDepth: Int
    var channels: Int
    var lyrics: String?
    var fileSize: Int64?
    var bitrate: Int?
    var playCount: Int = 0
    var lastPlayedAt: Double?
    var isFavorite: Bool = false
    
    var genre: String?
    var composer: String?
    var comment: String?
    var publisher: String?
    var isrc: String?
    var bpm: Int?
    var codecName: String? = nil
    var channelLayout: String? = nil
    var isAtmosJOC: Bool = false
    var cloudSourceId: String? = nil
    var cloudFileId: String? = nil
    var cloudHash: String? = nil
    var cloudModifiedAt: Double? = nil

    var isCloudTrack: Bool {
        cloudSourceId != nil || CloudMediaURI.isCloudURI(filePath)
    }
}

enum CloudProviderKind: String, Codable, Sendable {
    case pcloudOAuth = "pcloud_oauth"
    case pcloudPubLink = "pcloud_publink"
}

struct CloudSourceRecord: Codable, FetchableRecord, PersistableRecord, Identifiable, Equatable, Sendable {
    static let databaseTableName = "cloud_sources"
    var id: String
    var provider: String
    var accountId: String? = nil
    var apiHost: String
    var rootIdentifier: String
    var displayName: String
    var virtualRoot: String
    var lastSyncedAt: Double? = nil

    var providerKind: CloudProviderKind? {
        CloudProviderKind(rawValue: provider)
    }
}

enum CloudMediaURI: Sendable {
    static let pcloudPrefix = "ymcloud://pcloud/"

    static func isCloudURI(_ path: String) -> Bool {
        path.hasPrefix(pcloudPrefix)
    }

    static func virtualRoot(sourceId: String) -> String {
        let cleanSourceId = sourceId
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .replacingOccurrences(of: "/", with: "_")
        return "\(pcloudPrefix)\(cleanSourceId)"
    }

    static func virtualPath(sourceId: String, relativePath: String, fileName: String) -> String {
        let root = virtualRoot(sourceId: sourceId)
        let folderSegments = relativePath
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty && $0 != "." }
        let cleanFileName = fileName.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        var components = [root]
        components.append(contentsOf: folderSegments)
        if !cleanFileName.isEmpty {
            components.append(cleanFileName)
        }
        return components.joined(separator: "/")
    }

    static func parse(_ path: String) -> (sourceId: String, relativePath: String)? {
        guard isCloudURI(path) else { return nil }
        let remainder = String(path.dropFirst(pcloudPrefix.count))
        guard !remainder.isEmpty else { return nil }
        if let slashIndex = remainder.firstIndex(of: "/") {
            let sourceId = String(remainder[..<slashIndex])
            guard !sourceId.isEmpty else { return nil }
            let rawRel = String(remainder[remainder.index(after: slashIndex)...])
            let trimmedRel = rawRel.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return (sourceId: sourceId, relativePath: trimmedRel)
        } else {
            return (sourceId: remainder, relativePath: "")
        }
    }
}

// MARK: - Rich DTO for UI display

struct TrackViewModel: Identifiable, Equatable, Sendable {
    let id: Int64
    let filePath: String
    let title: String
    let trackNumber: Int?
    let discNumber: Int?
    let duration: Double
    let sampleRate: Int
    let bitDepth: Int
    let artistName: String?
    let albumTitle: String?
    let albumArtworkPath: String?
    var lyrics: String?
    let fileSize: Int64?
    let bitrate: Int?
    let channels: Int
    var playCount: Int
    var isFavorite: Bool
    
    var genre: String?
    var composer: String?
    var comment: String?
    var publisher: String?
    var isrc: String?
    var bpm: Int?
    var codecName: String? = nil
    var channelLayout: String? = nil
    var isAtmosJOC: Bool = false
    var cloudSourceId: String? = nil
    var cloudFileId: String? = nil
    var cloudHash: String? = nil
    var cloudModifiedAt: Double? = nil

    var isCloudTrack: Bool {
        cloudSourceId != nil || CloudMediaURI.isCloudURI(filePath)
    }
    
    // Computed properties for Table sorting (Optionals are not Comparable in Swift)
    var sortArtist: String { artistName ?? "" }
    var sortAlbum: String { albumTitle ?? "" }
    var sortGenre: String { genre ?? "" }
    var sortFavorite: Int { isFavorite ? 1 : 0 }
    var sortDiscNumber: Int { discNumber ?? 0 }
    var sortTrackNumber: Int { trackNumber ?? 0 }
    var sortBitrate: Int { bitrate ?? 0 }
    var sortSize: Int64 { fileSize ?? 0 }
    var sortType: String { (filePath as NSString).pathExtension.uppercased() }
}

struct AlbumViewModel: Identifiable, Equatable {
    let id: Int64
    let title: String
    let artistName: String?
    let year: Int?
    let artworkCachePath: String?
    let trackCount: Int
    let isHiRes: Bool
    var hasDolby: Bool = false
    var isFavorite: Bool = false
    var genre: String? = nil
    var releaseDate: String? = nil
    var recordLabel: String? = nil
    var summary: String? = nil
    var metadataUpdatedAt: Double? = nil
}

struct ArtistViewModel: Identifiable, Equatable, Sendable {
    let id: Int64
    let name: String
    let artworkCachePath: String?
    let albumCount: Int
    let trackCount: Int
    var bio: String? = nil
    var artistType: String? = nil
    var origin: String? = nil
    var activeYears: String? = nil
    var genres: String? = nil
    var photoSource: String? = nil
    var metadataUpdatedAt: Double? = nil
}

// MARK: - Smart Playlist Models

enum SmartMatchMode: String, Codable, Equatable, Hashable, CaseIterable {
    case all
    case any

    var displayName: String {
        switch self {
        case .all: return "All"
        case .any: return "Any"
        }
    }
}

enum SmartRuleField: String, Codable, Equatable, Hashable, CaseIterable {
    case genre
    case artist
    case album
    case title
    case year
    case format
    case sampleRate
    case bitDepth
    case playCount
    case isFavorite
    case dateAddedDays
    case filePath

    var displayName: String {
        switch self {
        case .genre: return "Genre"
        case .artist: return "Artist"
        case .album: return "Album"
        case .title: return "Title"
        case .year: return "Year"
        case .format: return "Format"
        case .sampleRate: return "Sample Rate"
        case .bitDepth: return "Bit Depth"
        case .playCount: return "Play Count"
        case .isFavorite: return "Favorite"
        case .dateAddedDays: return "Date Added (Days Ago)"
        case .filePath: return "Folder / File Path"
        }
    }

    var isBoolean: Bool {
        self == .isFavorite
    }

    var isNumeric: Bool {
        switch self {
        case .year, .sampleRate, .bitDepth, .playCount, .dateAddedDays:
            return true
        default:
            return false
        }
    }

    var availableOperators: [SmartRuleOperator] {
        if isBoolean {
            return [.isTrue, .isFalse]
        } else if isNumeric {
            return [.atLeast, .atMost, .greaterThan, .lessThan, .equals, .notEquals]
        } else if self == .format {
            return [.equals, .notEquals, .contains]
        } else {
            return [.contains, .equals, .notEquals]
        }
    }

    var defaultOperator: SmartRuleOperator {
        availableOperators.first ?? .contains
    }
}

enum SmartRuleOperator: String, Codable, Equatable, Hashable, CaseIterable {
    case contains
    case equals
    case notEquals
    case greaterThan
    case lessThan
    case atLeast
    case atMost
    case isTrue
    case isFalse

    var displayName: String {
        switch self {
        case .contains: return "contains"
        case .equals: return "is"
        case .notEquals: return "is not"
        case .greaterThan: return ">"
        case .lessThan: return "<"
        case .atLeast: return ">="
        case .atMost: return "<="
        case .isTrue: return "is true"
        case .isFalse: return "is false"
        }
    }
}

enum SmartSortField: String, Codable, Equatable, Hashable, CaseIterable {
    case title
    case artist
    case album
    case dateAdded
    case playCount
    case sampleRate
    case year

    var displayName: String {
        switch self {
        case .title: return "Title"
        case .artist: return "Artist"
        case .album: return "Album"
        case .dateAdded: return "Date Added"
        case .playCount: return "Play Count"
        case .sampleRate: return "Sample Rate"
        case .year: return "Year"
        }
    }
}

struct SmartPlaylistRule: Identifiable, Codable, Equatable, Hashable {
    var id: UUID
    var field: SmartRuleField
    var op: SmartRuleOperator
    var value: String

    init(
        id: UUID = UUID(),
        field: SmartRuleField,
        op: SmartRuleOperator,
        value: String = ""
    ) {
        self.id = id
        self.field = field
        self.op = op
        self.value = value
    }

    enum CodingKeys: String, CodingKey {
        case id, field, op, value
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.field = try container.decode(SmartRuleField.self, forKey: .field)
        self.op = try container.decode(SmartRuleOperator.self, forKey: .op)
        self.value = try container.decodeIfPresent(String.self, forKey: .value) ?? ""
    }
}

struct SmartPlaylistDefinition: Codable, Equatable, Hashable {
    var matchMode: SmartMatchMode
    var rules: [SmartPlaylistRule]
    var sortBy: SmartSortField
    var sortAscending: Bool
    var limit: Int?

    init(
        matchMode: SmartMatchMode = .all,
        rules: [SmartPlaylistRule] = [],
        sortBy: SmartSortField = .title,
        sortAscending: Bool = true,
        limit: Int? = nil
    ) {
        self.matchMode = matchMode
        self.rules = rules
        self.sortBy = sortBy
        self.sortAscending = sortAscending
        self.limit = limit
    }

    enum CodingKeys: String, CodingKey {
        case matchMode, rules, sortBy, sortAscending, limit
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.matchMode = try container.decodeIfPresent(SmartMatchMode.self, forKey: .matchMode) ?? .all
        self.rules = try container.decodeIfPresent([SmartPlaylistRule].self, forKey: .rules) ?? []
        self.sortBy = try container.decodeIfPresent(SmartSortField.self, forKey: .sortBy) ?? .title
        self.sortAscending = try container.decodeIfPresent(Bool.self, forKey: .sortAscending) ?? true
        self.limit = try container.decodeIfPresent(Int.self, forKey: .limit)
    }
}

// MARK: - Granular Database Reset Options

struct ClearDatabaseOptions: Equatable, Sendable {
    // Library Index
    var clearLibraryIndex: Bool = false
    var clearCloudSources: Bool = false

    // User Data (preserved by default for diagnostics)
    var clearPlayCounts: Bool = false
    var clearFavorites: Bool = false
    var clearManualPlaylists: Bool = false
    var clearSmartPlaylists: Bool = false
    var clearOnlineAlbumMetadata: Bool = false
    var clearArtistMetadata: Bool = false

    // Media Caches
    var clearAlbumArtworkCache: Bool = false
    var clearArtistPhotoCache: Bool = false
    var clearCachedLyrics: Bool = false

    // Preferences
    var resetAudioAndSpatialPrefs: Bool = false
    var resetEQAndOutputLockPrefs: Bool = false

    var hasAnySelection: Bool {
        clearLibraryIndex
            || clearCloudSources
            || clearPlayCounts
            || clearFavorites
            || clearManualPlaylists
            || clearSmartPlaylists
            || clearOnlineAlbumMetadata
            || clearArtistMetadata
            || clearAlbumArtworkCache
            || clearArtistPhotoCache
            || clearCachedLyrics
            || resetAudioAndSpatialPrefs
            || resetEQAndOutputLockPrefs
    }

    static let diagnosticsPreserveUserData = ClearDatabaseOptions(
        clearOnlineAlbumMetadata: true,
        clearArtistMetadata: true,
        clearAlbumArtworkCache: true,
        clearArtistPhotoCache: true,
        clearCachedLyrics: true
    )

    static let artworkCacheOnly = ClearDatabaseOptions(
        clearAlbumArtworkCache: true,
        clearArtistPhotoCache: true
    )

    static let statsOnly = ClearDatabaseOptions(
        clearPlayCounts: true
    )

    static let fullWipe = ClearDatabaseOptions(
        clearLibraryIndex: true,
        clearCloudSources: true,
        clearPlayCounts: true,
        clearFavorites: true,
        clearManualPlaylists: true,
        clearSmartPlaylists: true,
        clearOnlineAlbumMetadata: true,
        clearArtistMetadata: true,
        clearAlbumArtworkCache: true,
        clearArtistPhotoCache: true,
        clearCachedLyrics: true,
        resetAudioAndSpatialPrefs: true,
        resetEQAndOutputLockPrefs: true
    )
}

private struct PreservedUserDataSnapshot: Codable {
    struct TrackState: Codable {
        var filePath: String
        var playCount: Int
        var lastPlayedAt: Double?
        var isFavorite: Bool
    }

    struct ManualPlaylistSnapshot: Codable {
        var name: String
        var createdAt: Date
        var trackFilePaths: [String]
    }

    struct SmartPlaylistSnapshot: Codable {
        var name: String
        var createdAt: Date
        var smartRulesJSON: String
    }

    var trackStates: [TrackState] = []
    var favoriteAlbumTitles: [String] = []
    var manualPlaylists: [ManualPlaylistSnapshot] = []
    var smartPlaylists: [SmartPlaylistSnapshot] = []

    var isEmpty: Bool {
        trackStates.isEmpty
            && favoriteAlbumTitles.isEmpty
            && manualPlaylists.isEmpty
            && smartPlaylists.isEmpty
    }
}

// MARK: - Playlist DTOs

struct PlaylistViewModel: Identifiable, Hashable {
    let id: Int64
    let name: String
    let createdAt: Date
    let trackCount: Int
    let totalDuration: Double
    let firstArtworkCachePath: String?
    let isSmart: Bool
    let smartDefinition: SmartPlaylistDefinition?

    init(
        id: Int64,
        name: String,
        createdAt: Date,
        trackCount: Int,
        totalDuration: Double,
        firstArtworkCachePath: String?,
        isSmart: Bool = false,
        smartDefinition: SmartPlaylistDefinition? = nil
    ) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.trackCount = trackCount
        self.totalDuration = totalDuration
        self.firstArtworkCachePath = firstArtworkCachePath
        self.isSmart = isSmart
        self.smartDefinition = smartDefinition
    }
}

// MARK: - Database Setup

enum AppDatabase {

    private static let sharedLock = NSLock()
    private static var _sharedPool: DatabasePool?

    /// Shared DatabasePool instance registered when the app initializes its library DB.
    static var shared: DatabasePool {
        sharedLock.lock()
        if let existing = _sharedPool {
            sharedLock.unlock()
            return existing
        }
        sharedLock.unlock()

        let pool = try! makeDatabasePool()
        sharedLock.lock()
        if let existing = _sharedPool {
            sharedLock.unlock()
            return existing
        }
        _sharedPool = pool
        sharedLock.unlock()
        return pool
    }

    static func makeDatabasePool() throws -> DatabasePool {
        let fm    = FileManager.default
        let appSupport = try fm.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ).appendingPathComponent("ytsplayer", isDirectory: true)

        try fm.createDirectory(at: appSupport, withIntermediateDirectories: true)

        var config = Configuration()
        config.qos = .userInitiated
        config.prepareDatabase { db in
            // WAL mode: readers never block writers, writers never block readers
            try db.execute(sql: "PRAGMA journal_mode = WAL")
            try db.execute(sql: "PRAGMA synchronous  = NORMAL")
            try db.execute(sql: "PRAGMA foreign_keys = ON")
        }

        let dbPath = appSupport.appendingPathComponent("library.db").path
        let pool   = try DatabasePool(path: dbPath, configuration: config)
        try migrator.migrate(pool)
        sharedLock.lock()
        if _sharedPool == nil {
            _sharedPool = pool
        }
        sharedLock.unlock()
        return pool
    }

    // MARK: - Schema Migrations

    static func migrate(_ pool: DatabasePool) throws {
        try migrator.migrate(pool)
    }

    private static var migrator: DatabaseMigrator {
        var m = DatabaseMigrator()

        m.registerMigration("v1_schema") { db in
            try db.create(table: "artists") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("name", .text).notNull().unique(onConflict: .ignore)
            }
            try db.create(table: "albums") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("title", .text).notNull()
                t.column("artistId", .integer).references("artists", onDelete: .cascade)
                t.column("albumArtist", .text)
                t.column("year", .integer)
                t.column("artworkCachePath", .text)
                t.uniqueKey(["title", "artistId", "year"], onConflict: .ignore)
            }
            try db.create(table: "tracks") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("filePath", .text).notNull().unique(onConflict: .replace)
                t.column("title", .text).notNull()
                t.column("albumId", .integer).references("albums", onDelete: .cascade)
                t.column("artistId", .integer).references("artists", onDelete: .cascade)
                t.column("trackNumber", .integer)
                t.column("discNumber", .integer)
                t.column("duration", .double).notNull()
                t.column("sampleRate", .integer).notNull()
                t.column("bitDepth", .integer).notNull()
                t.column("channels", .integer).notNull()
            }
        }
        


        m.registerMigration("v1_fts_setup") { db in
            // FTS5 virtual table for sub-millisecond full-text search
            try db.execute(sql: """
                CREATE VIRTUAL TABLE tracks_fts USING fts5(
                    title,
                    content='tracks',
                    content_rowid='id',
                    tokenize='unicode61'
                );
                CREATE TRIGGER tracks_ai AFTER INSERT ON tracks BEGIN
                    INSERT INTO tracks_fts(rowid, title) VALUES (new.id, new.title);
                END;
                CREATE TRIGGER tracks_au AFTER UPDATE ON tracks BEGIN
                    INSERT INTO tracks_fts(tracks_fts, rowid, title) VALUES ('delete', old.id, old.title);
                    INSERT INTO tracks_fts(rowid, title) VALUES (new.id, new.title);
                END;
                CREATE TRIGGER tracks_ad AFTER DELETE ON tracks BEGIN
                    INSERT INTO tracks_fts(tracks_fts, rowid, title) VALUES ('delete', old.id, old.title);
                END;
            """)
        }

        m.registerMigration("v2") { db in
            try db.alter(table: "tracks") { t in
                t.add(column: "lyrics", .text)
            }
        }
        
        m.registerMigration("v3") { db in
            try db.alter(table: "tracks") { t in
                t.add(column: "fileSize", .integer)
                t.add(column: "bitrate", .integer)
            }
        }
        
        m.registerMigration("v4_play_metrics") { db in
            try db.alter(table: "tracks") { t in
                t.add(column: "playCount", .integer).notNull().defaults(to: 0)
                t.add(column: "lastPlayedAt", .double)
            }
        }

        m.registerMigration("v5_playlists") { db in
            try db.create(table: "playlists") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("name", .text).notNull()
                t.column("createdAt", .datetime).notNull().defaults(to: Date())
            }
            try db.create(table: "playlist_tracks") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("playlistId", .integer).notNull().references("playlists", onDelete: .cascade)
                t.column("trackId", .integer).notNull().references("tracks", onDelete: .cascade)
                t.column("orderIndex", .integer).notNull()
                t.column("addedAt", .datetime).notNull().defaults(to: Date())
            }
        }

        m.registerMigration("v6_favorites") { db in
            try db.alter(table: "tracks") { t in
                t.add(column: "isFavorite", .boolean).notNull().defaults(to: false)
            }
        }

        m.registerMigration("v7_indexes") { db in
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_tracks_albumId ON tracks(albumId)")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_tracks_artistId ON tracks(artistId)")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_albums_artistId ON albums(artistId)")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_tracks_isFavorite ON tracks(isFavorite)")
        }
        m.registerMigration("v8_extra_metadata") { db in
            try db.alter(table: "tracks") { t in
                t.add(column: "genre", .text)
                t.add(column: "composer", .text)
                t.add(column: "comment", .text)
                t.add(column: "publisher", .text)
                t.add(column: "isrc", .text)
                t.add(column: "bpm", .integer)
            }
        }

        m.registerMigration("v9_smart_playlists") { db in
            try db.alter(table: "playlists") { t in
                t.add(column: "isSmart", .integer).notNull().defaults(to: 0)
                t.add(column: "smartRulesJSON", .text)
            }
            try db.alter(table: "tracks") { t in
                t.add(column: "addedAt", .double)
            }
            try db.execute(sql: """
                UPDATE tracks SET addedAt = CAST(strftime('%s', 'now') AS REAL) WHERE addedAt IS NULL;
                DROP TRIGGER IF EXISTS tracks_au;
                CREATE TRIGGER tracks_au AFTER UPDATE OF title ON tracks BEGIN
                    INSERT INTO tracks_fts(tracks_fts, rowid, title) VALUES ('delete', old.id, old.title);
                    INSERT INTO tracks_fts(rowid, title) VALUES (new.id, new.title);
                END;
                CREATE TRIGGER IF NOT EXISTS tracks_set_added_at AFTER INSERT ON tracks WHEN new.addedAt IS NULL BEGIN
                    UPDATE tracks SET addedAt = CAST(strftime('%s', 'now') AS REAL) WHERE id = new.id;
                END;
            """)
        }

        m.registerMigration("v10_artist_enrichment") { db in
            try db.alter(table: "artists") { t in
                t.add(column: "photoCachePath", .text)
                t.add(column: "bio", .text)
                t.add(column: "artistType", .text)
                t.add(column: "origin", .text)
                t.add(column: "activeYears", .text)
                t.add(column: "genres", .text)
                t.add(column: "photoSource", .text)
                t.add(column: "metadataUpdatedAt", .double)
            }
        }

        m.registerMigration("v11_spatial_audio_metadata") { db in
            try db.alter(table: "tracks") { t in
                t.add(column: "codecName", .text)
                t.add(column: "channelLayout", .text)
                t.add(column: "isAtmosJOC", .boolean).notNull().defaults(to: false)
            }
        }

        m.registerMigration("v12_album_favorites_and_metadata") { db in
            try db.alter(table: "albums") { t in
                t.add(column: "isFavorite", .boolean).notNull().defaults(to: false)
                t.add(column: "genre", .text)
                t.add(column: "releaseDate", .text)
                t.add(column: "recordLabel", .text)
                t.add(column: "summary", .text)
                t.add(column: "metadataUpdatedAt", .double)
            }
        }

        m.registerMigration("v13_cloud_sources") { db in
            try db.create(table: "cloud_sources") { t in
                t.primaryKey("id", .text)
                t.column("provider", .text).notNull()
                t.column("accountId", .text)
                t.column("apiHost", .text).notNull()
                t.column("rootIdentifier", .text).notNull()
                t.column("displayName", .text).notNull()
                t.column("virtualRoot", .text).notNull()
                t.column("lastSyncedAt", .double)
            }
            try db.alter(table: "tracks") { t in
                t.add(column: "cloudSourceId", .text).references("cloud_sources", column: "id", onDelete: .cascade)
                t.add(column: "cloudFileId", .text)
                t.add(column: "cloudHash", .text)
                t.add(column: "cloudModifiedAt", .double)
            }
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_tracks_cloudSourceId ON tracks(cloudSourceId)")
        }

        return m
    }
}

// MARK: - Query Helpers

extension DatabasePool {

    /// Compatibility alias allowing callers expecting `dbQueue` to read/write on the pool directly.
    var dbQueue: DatabasePool { self }

    private func escapedFolderLikePattern(_ path: String) -> String {
        let prefix = path.hasSuffix("/") ? path : path + "/"
        return "\(escapeSQLLike(prefix))%"
    }

    func countAllTracks(filterPath: String? = nil) throws -> Int {
        try read { db in
            if let filterPath = filterPath {
                return try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM tracks WHERE filePath LIKE ? ESCAPE '\\'",
                    arguments: [escapedFolderLikePattern(filterPath)]
                ) ?? 0
            } else {
                return try TrackRecord.fetchCount(db)
            }
        }
    }

    func fetchTracksTotals(filterPath: String? = nil) throws -> (count: Int, duration: Double, size: Int64) {
        try read { db in
            var sql = """
                SELECT COUNT(*) AS totalCount,
                       COALESCE(SUM(duration), 0) AS totalDuration,
                       COALESCE(SUM(fileSize), 0) AS totalSize
                FROM tracks
            """
            var arguments: [DatabaseValueConvertible] = []
            if let filterPath = filterPath {
                sql += " WHERE filePath LIKE ? ESCAPE '\\'"
                arguments.append(escapedFolderLikePattern(filterPath))
            }
            let row = try Row.fetchOne(db, sql: sql, arguments: StatementArguments(arguments))
            let count: Int = row?["totalCount"] ?? 0
            let duration: Double = row?["totalDuration"] ?? 0.0
            let size: Int64 = row?["totalSize"] ?? 0
            return (count: count, duration: duration, size: size)
        }
    }

    // Fetch paginated tracks with their album and artist names
    func fetchTrackViewModelsPage(limit: Int, offset: Int, sortBy: String? = nil, ascending: Bool = true, filterPath: String? = nil) throws -> [TrackViewModel] {
        try read { db in
            var sql = """
                SELECT tracks.*, albums.title AS albumTitle, artists.name AS artistName, albums.artworkCachePath
                FROM tracks
                LEFT JOIN albums ON tracks.albumId = albums.id
                LEFT JOIN artists ON tracks.artistId = artists.id
            """
            
            var arguments: [DatabaseValueConvertible] = []
            
            if let path = filterPath {
                sql += " WHERE tracks.filePath LIKE ? ESCAPE '\\'"
                arguments.append(escapedFolderLikePattern(path))
            }
            
            if let field = sortBy {
                let order = ascending ? "ASC" : "DESC"
                if field == "sortArtist" {
                    sql += " ORDER BY artists.name COLLATE NOCASE \(order), albums.title COLLATE NOCASE ASC, tracks.discNumber ASC, tracks.trackNumber ASC"
                } else if field == "sortAlbum" {
                    sql += " ORDER BY albums.title COLLATE NOCASE \(order), tracks.discNumber ASC, tracks.trackNumber ASC"
                } else if field == "title" {
                    sql += " ORDER BY tracks.title COLLATE NOCASE \(order)"
                } else if field == "sortSize" {
                    sql += " ORDER BY tracks.fileSize \(order)"
                } else if field == "duration" {
                    sql += " ORDER BY tracks.duration \(order)"
                } else if field == "sampleRate" {
                    sql += " ORDER BY tracks.sampleRate \(order), tracks.bitDepth \(order), tracks.bitrate \(order), albums.title COLLATE NOCASE ASC, tracks.discNumber ASC, tracks.trackNumber ASC"
                } else if field == "sortType" {
                    // SQLite doesn't natively support easy substring from end for file extension in a simple way
                    // But we can approximate by sorting by filePath for now, or just fallback to generic
                    sql += " ORDER BY tracks.filePath \(order)"
                } else if field == "sortTrackNumber" {
                    sql += " ORDER BY COALESCE(tracks.discNumber, 0) \(order), COALESCE(tracks.trackNumber, 0) \(order), tracks.title COLLATE NOCASE ASC"
                } else if field == "playCount" {
                    sql += " ORDER BY COALESCE(tracks.playCount, 0) \(order), tracks.title COLLATE NOCASE ASC"
                } else if field == "sortFavorite" {
                    sql += " ORDER BY COALESCE(tracks.isFavorite, 0) \(order), tracks.title COLLATE NOCASE ASC"
                } else if field == "sortGenre" {
                    sql += " ORDER BY COALESCE(tracks.genre, '') COLLATE NOCASE \(order), tracks.title COLLATE NOCASE ASC"
                } else if field == "sortBitrate" {
                    sql += " ORDER BY COALESCE(tracks.bitrate, 0) \(order), tracks.title COLLATE NOCASE ASC"
                } else {
                    sql += " ORDER BY tracks.title COLLATE NOCASE \(order)"
                }
            } else {
                sql += " ORDER BY tracks.title COLLATE NOCASE ASC"
            }
            
            sql += " LIMIT ? OFFSET ?"
            arguments.append(limit)
            arguments.append(offset)
            
            let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(arguments))
            return mapTrackRows(rows)
        }
    }

    private static func albumOrderBySQL(sortBy: String?, ascending: Bool) -> String {
        let dir = ascending ? "ASC" : "DESC"
        let artistExpr = "COALESCE(NULLIF(MAX(albums.albumArtist), ''), MAX(artists.name))"
        let genreExpr = "COALESCE(NULLIF(MAX(albums.genre), ''), MAX(NULLIF(tracks.genre, '')))"
        let yearExpr = "MAX(albums.year)"
        switch sortBy {
        case "artist":
            return "\(artistExpr) COLLATE NOCASE \(dir), albums.title COLLATE NOCASE ASC"
        case "genre":
            return "CASE WHEN COALESCE(\(genreExpr), '') = '' THEN 1 ELSE 0 END ASC, \(genreExpr) COLLATE NOCASE \(dir), albums.title COLLATE NOCASE ASC"
        case "year":
            return "CASE WHEN \(yearExpr) IS NULL OR \(yearExpr) = 0 THEN 1 ELSE 0 END ASC, \(yearExpr) \(dir), albums.title COLLATE NOCASE ASC"
        case "recentlyAdded":
            return "MAX(albums.id) \(dir), albums.title COLLATE NOCASE ASC"
        case "mostListened":
            return "COALESCE(SUM(tracks.playCount), 0) \(dir), albums.title COLLATE NOCASE ASC"
        case "title", nil:
            return "albums.title COLLATE NOCASE \(dir), \(yearExpr) \(dir)"
        default:
            return "albums.title COLLATE NOCASE \(dir), \(yearExpr) \(dir)"
        }
    }

    private static func groupedAlbumQuerySQL(
        joinType: String = "INNER JOIN",
        whereClause: String? = nil,
        requireTracks: Bool = true,
        onlyFavorites: Bool = false,
        orderBy: String = "albums.title COLLATE NOCASE, MAX(albums.year)",
        limitClause: String? = nil
    ) -> String {
        var sql = """
            SELECT MIN(albums.id) AS id, albums.title,
                   COALESCE(NULLIF(MAX(albums.albumArtist), ''), MAX(artists.name)) AS artistName,
                   MAX(albums.year) AS year, MAX(albums.artworkCachePath) AS artworkCachePath,
                   COUNT(tracks.id) AS trackCount,
                   MAX(tracks.bitDepth) AS maxBitDepth,
                   MAX(CASE WHEN tracks.codecName IN ('AC-3', 'E-AC-3') OR tracks.isAtmosJOC = 1 OR tracks.channels > 2 THEN 1 ELSE 0 END) AS hasDolby,
                   COALESCE(SUM(tracks.playCount), 0) AS totalPlays,
                   MAX(COALESCE(albums.isFavorite, 0)) AS isFavorite,
                   COALESCE(NULLIF(MAX(albums.genre), ''), MAX(NULLIF(tracks.genre, ''))) AS resolvedGenre,
                   MAX(NULLIF(albums.releaseDate, '')) AS releaseDate,
                   MAX(NULLIF(albums.recordLabel, '')) AS recordLabel,
                   MAX(NULLIF(albums.summary, '')) AS summary,
                   MAX(albums.metadataUpdatedAt) AS metadataUpdatedAt
            FROM albums
            \(joinType) tracks ON tracks.albumId = albums.id
            LEFT JOIN artists ON artists.id = albums.artistId
            """
        if let whereClause {
            sql += "\nWHERE \(whereClause)"
        }
        sql += "\nGROUP BY albums.title COLLATE NOCASE"
        var havingClauses: [String] = []
        if requireTracks {
            havingClauses.append("COUNT(tracks.id) > 0")
        }
        if onlyFavorites {
            havingClauses.append("MAX(COALESCE(albums.isFavorite, 0)) = 1")
        }
        if !havingClauses.isEmpty {
            sql += "\nHAVING " + havingClauses.joined(separator: " AND ")
        }
        sql += "\nORDER BY \(orderBy)"
        if let limitClause {
            sql += "\n\(limitClause)"
        }
        return sql
    }

    private func mapAlbumRow(_ r: Row) -> AlbumViewModel {
        let maxBitDepth: Int = r["maxBitDepth"] ?? 0
        let hasDolbyInt: Int = r["hasDolby"] ?? 0
        let isFavoriteBool: Bool = (r["isFavorite"] as Bool?) ?? ((r["isFavorite"] as Int? ?? 0) != 0)
        return AlbumViewModel(
            id:                r["id"],
            title:             r["title"],
            artistName:        r["artistName"],
            year:              r["year"],
            artworkCachePath:  r["artworkCachePath"],
            trackCount:        r["trackCount"] ?? 0,
            isHiRes:           maxBitDepth >= 24,
            hasDolby:          hasDolbyInt > 0,
            isFavorite:        isFavoriteBool,
            genre:             r["resolvedGenre"] ?? r["genre"],
            releaseDate:       r["releaseDate"],
            recordLabel:       r["recordLabel"],
            summary:           r["summary"],
            metadataUpdatedAt: r["metadataUpdatedAt"]
        )
    }

    func fetchTotalAlbumsCount() throws -> Int {
        try read { db in
            try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM (
                    SELECT 1
                    FROM albums
                    INNER JOIN tracks ON tracks.albumId = albums.id
                    GROUP BY albums.title COLLATE NOCASE
                    HAVING COUNT(tracks.id) > 0
                )
            """) ?? 0
        }
    }

    // Fetch all albums with their artist names and track counts
    func fetchAlbumViewModels(
        sortBy: String? = nil,
        ascending: Bool = true,
        onlyFavorites: Bool = false
    ) throws -> [AlbumViewModel] {
        try read { db in
            let orderBy = Self.albumOrderBySQL(sortBy: sortBy, ascending: ascending)
            let rows = try Row.fetchAll(
                db,
                sql: Self.groupedAlbumQuerySQL(onlyFavorites: onlyFavorites, orderBy: orderBy)
            )
            return rows.map(mapAlbumRow)
        }
    }

    func fetchAlbumViewModelsPage(
        limit: Int,
        offset: Int,
        sortBy: String? = nil,
        ascending: Bool = true,
        onlyFavorites: Bool = false
    ) throws -> [AlbumViewModel] {
        guard limit > 0 else { return [] }
        let safeOffset = max(0, offset)
        return try read { db in
            let orderBy = Self.albumOrderBySQL(sortBy: sortBy, ascending: ascending)
            let rows = try Row.fetchAll(
                db,
                sql: Self.groupedAlbumQuerySQL(
                    onlyFavorites: onlyFavorites,
                    orderBy: orderBy,
                    limitClause: "LIMIT ? OFFSET ?"
                ),
                arguments: [limit, safeOffset]
            )
            return rows.map(mapAlbumRow)
        }
    }

    func toggleAlbumFavorite(forAlbumId id: Int64) throws -> Bool {
        try write { db in
            guard let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT title,
                           (SELECT MAX(COALESCE(a2.isFavorite, 0))
                            FROM albums a2
                            WHERE a2.title COLLATE NOCASE = albums.title) AS isFav
                    FROM albums
                    WHERE id = ?
                    """,
                arguments: [id]
            ) else {
                return false
            }
            let title: String = row["title"]
            let current = (row["isFav"] as Int? ?? 0) != 0
            let next = !current
            try db.execute(
                sql: "UPDATE albums SET isFavorite = ? WHERE title COLLATE NOCASE = ?",
                arguments: [next, title]
            )
            // Favoriting/unfavoriting an album also favorites/unfavorites all tracks inside it.
            try db.execute(
                sql: """
                    UPDATE tracks
                    SET isFavorite = ?
                    WHERE albumId IN (SELECT id FROM albums WHERE title COLLATE NOCASE = ?)
                    """,
                arguments: [next, title]
            )
            return next
        }
    }

    /// Renames/updates an album and updates year/genre on all tracks inside it.
    /// Returns the affected tracks (with updated album/genre/year fields) so the caller can write file tags off-thread.
    func renameOrUpdateAlbum(
        albumId: Int64,
        newTitle: String,
        newGenre: String?,
        newYear: Int?,
        newReleaseDate: String?,
        newRecordLabel: String?,
        newSummary: String?
    ) throws -> (updatedAlbumId: Int64, affectedTracks: [TrackViewModel]) {
        let trimmedTitle = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else { return (albumId, []) }
        let cleanGenre = nonEmptyTrimmed(newGenre)
        let cleanReleaseDate = nonEmptyTrimmed(newReleaseDate)
        let cleanRecordLabel = nonEmptyTrimmed(newRecordLabel)
        let cleanSummary = nonEmptyTrimmed(newSummary)
        let now = Date().timeIntervalSince1970

        return try write { db in
            guard let oldTitle = try String.fetchOne(
                db,
                sql: "SELECT title FROM albums WHERE id = ?",
                arguments: [albumId]
            ) else {
                return (albumId, [])
            }

            let matchingAlbumIds = try Int64.fetchAll(
                db,
                sql: "SELECT id FROM albums WHERE title COLLATE NOCASE = ?",
                arguments: [oldTitle]
            )
            guard !matchingAlbumIds.isEmpty else { return (albumId, []) }
            let placeholders = matchingAlbumIds.map { _ in "?" }.joined(separator: ",")

            var updateArgs: [DatabaseValueConvertible?] = [
                trimmedTitle, newYear, cleanGenre, cleanReleaseDate, cleanRecordLabel, cleanSummary, now
            ]
            updateArgs.append(contentsOf: matchingAlbumIds)
            try db.execute(
                sql: """
                    UPDATE albums
                    SET title = ?,
                        year = ?,
                        genre = ?,
                        releaseDate = ?,
                        recordLabel = ?,
                        summary = ?,
                        metadataUpdatedAt = ?
                    WHERE id IN (\(placeholders))
                    """,
                arguments: StatementArguments(updateArgs)
            )

            // Sync genre onto tracks inside the album when provided.
            if let cleanGenre {
                var genreArgs: [DatabaseValueConvertible?] = [cleanGenre]
                genreArgs.append(contentsOf: matchingAlbumIds)
                try db.execute(
                    sql: "UPDATE tracks SET genre = ? WHERE albumId IN (\(placeholders))",
                    arguments: StatementArguments(genreArgs)
                )
            }

            let sql = """
                SELECT tracks.*,
                       artists.name AS artistName,
                       albums.title AS albumTitle,
                       albums.artworkCachePath AS albumArtworkPath
                FROM tracks
                LEFT JOIN artists ON tracks.artistId = artists.id
                LEFT JOIN albums ON tracks.albumId = albums.id
                WHERE tracks.albumId IN (\(placeholders))
                ORDER BY tracks.discNumber ASC, tracks.trackNumber ASC, tracks.title COLLATE NOCASE ASC
                """
            let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(matchingAlbumIds))
            let affected = rows.map(self.mapTrackRow)
            return (albumId, affected)
        }
    }

    /// Renames an artist (merging into an existing artist with the same name when present)
    /// and returns all affected tracks so the caller can write updated file tags off-thread.
    func renameArtist(
        artistId: Int64,
        newName: String
    ) throws -> (updatedArtistId: Int64, affectedTracks: [TrackViewModel]) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (artistId, []) }

        return try write { db in
            guard let _ = try String.fetchOne(
                db,
                sql: "SELECT name FROM artists WHERE id = ?",
                arguments: [artistId]
            ) else {
                return (artistId, [])
            }

            let targetArtistId: Int64
            if let existingId = try Int64.fetchOne(
                db,
                sql: "SELECT id FROM artists WHERE name COLLATE NOCASE = ? AND id != ? LIMIT 1",
                arguments: [trimmed, artistId]
            ) {
                try db.execute(sql: "UPDATE tracks SET artistId = ? WHERE artistId = ?", arguments: [existingId, artistId])
                try db.execute(sql: "UPDATE albums SET artistId = ? WHERE artistId = ?", arguments: [existingId, artistId])
                try db.execute(sql: "DELETE FROM artists WHERE id = ?", arguments: [artistId])
                targetArtistId = existingId
            } else {
                try db.execute(sql: "UPDATE artists SET name = ? WHERE id = ?", arguments: [trimmed, artistId])
                targetArtistId = artistId
            }

            let sql = """
                SELECT tracks.*,
                       artists.name AS artistName,
                       albums.title AS albumTitle,
                       albums.artworkCachePath AS albumArtworkPath
                FROM tracks
                LEFT JOIN artists ON tracks.artistId = artists.id
                LEFT JOIN albums ON tracks.albumId = albums.id
                WHERE tracks.artistId = ?
                ORDER BY albums.title COLLATE NOCASE ASC, tracks.discNumber ASC, tracks.trackNumber ASC
                """
            let rows = try Row.fetchAll(db, sql: sql, arguments: [targetArtistId])
            let affected = rows.map(self.mapTrackRow)
            return (targetArtistId, affected)
        }
    }

    func updateAlbumMetadata(
        albumId: Int64,
        releaseDate: String?,
        recordLabel: String?,
        summary: String?,
        genre: String?
    ) throws {
        let now = Date().timeIntervalSince1970
        let cleanReleaseDate = nonEmptyTrimmed(releaseDate)
        let cleanRecordLabel = nonEmptyTrimmed(recordLabel)
        let cleanSummary = nonEmptyTrimmed(summary)
        let cleanGenre = nonEmptyTrimmed(genre)

        try write { db in
            guard let title = try String.fetchOne(
                db,
                sql: "SELECT title FROM albums WHERE id = ?",
                arguments: [albumId]
            ) else {
                return
            }
            try db.execute(
                sql: """
                    UPDATE albums
                    SET releaseDate = COALESCE(?, releaseDate),
                        recordLabel = COALESCE(?, recordLabel),
                        summary = COALESCE(?, summary),
                        genre = COALESCE(?, genre),
                        metadataUpdatedAt = ?
                    WHERE title COLLATE NOCASE = ?
                    """,
                arguments: [cleanReleaseDate, cleanRecordLabel, cleanSummary, cleanGenre, now, title]
            )
        }
    }

    func fetchAlbum(byId albumId: Int64) throws -> AlbumViewModel? {
        try read { db in
            let sql = Self.groupedAlbumQuerySQL(
                whereClause: "albums.title COLLATE NOCASE = (SELECT title FROM albums WHERE id = ?)",
                limitClause: "LIMIT 1"
            )
            let row = try Row.fetchOne(db, sql: sql, arguments: [albumId])
            return row.map(mapAlbumRow)
        }
    }

    func fetchAlbums(forArtistId artistId: Int64) throws -> [AlbumViewModel] {
        try read { db in
            let sql = Self.groupedAlbumQuerySQL(
                whereClause: """
                    albums.artistId = ? OR EXISTS (
                        SELECT 1 FROM tracks t
                        WHERE t.albumId = albums.id AND t.artistId = ?
                    )
                    """,
                orderBy: "year DESC, albums.title COLLATE NOCASE ASC"
            )
            let rows = try Row.fetchAll(db, sql: sql, arguments: [artistId, artistId])
            return rows.map(mapAlbumRow)
        }
    }
    
    // Fetch distinct file paths for building the folder tree very quickly
    func fetchDistinctFilePaths() throws -> [String] {
        try read { db in
            let sql = "SELECT DISTINCT filePath FROM tracks"
            let rows = try Row.fetchAll(db, sql: sql)
            return rows.compactMap { $0["filePath"] as? String }
        }
    }

    // Fetch all tracks for an album (including all sub-versions of a composite album)
    func fetchTracks(forAlbumId albumId: Int64) throws -> [TrackViewModel] {
        try read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT tracks.*, artists.name AS artistName,
                       albums.title AS albumTitle, albums.artworkCachePath
                FROM tracks
                LEFT JOIN artists ON artists.id = tracks.artistId
                LEFT JOIN albums  ON albums.id  = tracks.albumId
                WHERE tracks.albumId IN (
                    SELECT a.id FROM albums a
                    WHERE a.title COLLATE NOCASE = (SELECT title FROM albums WHERE id = ?)
                )
                ORDER BY tracks.discNumber, tracks.trackNumber, tracks.title COLLATE NOCASE
            """, arguments: [albumId])
            return mapTrackRows(rows)
        }
    }

    // Fetch all tracks for an artist, sorted by album year, then album title, then track number
    func fetchTracks(forArtistId artistId: Int64) throws -> [TrackViewModel] {
        try read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT tracks.*, artists.name AS artistName,
                       albums.title AS albumTitle, albums.artworkCachePath
                FROM tracks
                LEFT JOIN artists ON artists.id = tracks.artistId
                LEFT JOIN albums  ON albums.id  = tracks.albumId
                WHERE tracks.artistId = ?
                ORDER BY albums.year DESC, albums.title COLLATE NOCASE, tracks.discNumber, tracks.trackNumber
            """, arguments: [artistId])
            return mapTrackRows(rows)
        }
    }

    // Full-text search via FTS5 MATCH
    func searchTracks(query: String) throws -> [TrackViewModel] {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        // Escape FTS5 special characters and append wildcard
        let escaped = query.replacingOccurrences(of: "\"", with: "\"\"")
        let ftsQuery = "\"\(escaped)\"*"
        return try read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT tracks.*, artists.name AS artistName,
                       albums.title AS albumTitle, albums.artworkCachePath
                FROM tracks
                JOIN tracks_fts ON tracks.id = tracks_fts.rowid
                LEFT JOIN artists ON artists.id = tracks.artistId
                LEFT JOIN albums  ON albums.id  = tracks.albumId
                WHERE tracks_fts MATCH ?
                ORDER BY rank
                LIMIT 100
            """, arguments: [ftsQuery])
            return mapTrackRows(rows)
        }
    }
    
    // Search albums
    func searchAlbums(query: String) throws -> [AlbumViewModel] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return [] }
        return try read { db in
            let pattern = "%\(escapeSQLLike(trimmed))%"
            let sql = Self.groupedAlbumQuerySQL(
                joinType: "LEFT JOIN",
                whereClause: """
                    albums.title COLLATE NOCASE IN (
                        SELECT a.title
                        FROM albums a
                        LEFT JOIN artists ar ON ar.id = a.artistId
                        WHERE a.title LIKE ? ESCAPE '\\'
                           OR ar.name LIKE ? ESCAPE '\\'
                           OR a.albumArtist LIKE ? ESCAPE '\\'
                    )
                    """,
                requireTracks: false,
                orderBy: "albums.title COLLATE NOCASE ASC",
                limitClause: "LIMIT 50"
            )
            let rows = try Row.fetchAll(db, sql: sql, arguments: [pattern, pattern, pattern])
            return rows.map(mapAlbumRow)
        }
    }
    
    // Shared multi-tier artist artwork fallback:
    // 1) cached artist photo -> 2) owned album cover -> 3) track's album cover (for compilation/featured artists)
    private static var artistArtworkFallbackSQL: String {
        """
        COALESCE(
            NULLIF(artists.photoCachePath, ''),
            (SELECT a1.artworkCachePath FROM albums a1
             WHERE a1.artistId = artists.id AND a1.artworkCachePath IS NOT NULL AND a1.artworkCachePath != ''
             ORDER BY a1.year DESC, a1.id DESC LIMIT 1),
            (SELECT a2.artworkCachePath FROM tracks t
             JOIN albums a2 ON a2.id = t.albumId
             WHERE t.artistId = artists.id AND a2.artworkCachePath IS NOT NULL AND a2.artworkCachePath != ''
             ORDER BY a2.year DESC, t.id DESC LIMIT 1)
        ) AS artworkCachePath
        """
    }

    private static var artistSelectSQL: String {
        """
        artists.id,
        artists.name,
        \(artistArtworkFallbackSQL),
        (SELECT COUNT(DISTINCT albums.id)
         FROM albums
         LEFT JOIN tracks ON tracks.albumId = albums.id
         WHERE albums.artistId = artists.id OR tracks.artistId = artists.id) AS albumCount,
        (SELECT COUNT(DISTINCT tracks.id)
         FROM tracks
         LEFT JOIN albums ON tracks.albumId = albums.id
         WHERE tracks.artistId = artists.id OR albums.artistId = artists.id) AS trackCount,
        artists.bio,
        artists.artistType,
        artists.origin,
        artists.activeYears,
        artists.genres,
        artists.photoSource,
        artists.metadataUpdatedAt
        """
    }

    // Search artists
    func searchArtists(query: String) throws -> [ArtistViewModel] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return [] }
        return try read { db in
            let pattern = "%\(escapeSQLLike(trimmed))%"
            let rows = try Row.fetchAll(db, sql: """
                SELECT \(Self.artistSelectSQL)
                FROM artists
                WHERE artists.name LIKE ? ESCAPE '\\'
                ORDER BY artists.name COLLATE NOCASE
                LIMIT 50
            """, arguments: [pattern])
            
            return rows.map(mapArtistRow)
        }
    }

    // MARK: - New Queries (Home & Artists)
    
    func fetchRecentTracks(limit: Int = 10) throws -> [TrackViewModel] {
        try read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT tracks.*, artists.name AS artistName,
                       albums.title AS albumTitle, albums.artworkCachePath
                FROM tracks
                LEFT JOIN artists ON artists.id = tracks.artistId
                LEFT JOIN albums  ON albums.id  = tracks.albumId
                ORDER BY tracks.id DESC
                LIMIT ?
            """, arguments: [limit])
            
            return mapTrackRows(rows)
        }
    }
    
    func fetchMostPlayedTracks(limit: Int = 10) throws -> [TrackViewModel] {
        try read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT tracks.*, artists.name AS artistName,
                       albums.title AS albumTitle, albums.artworkCachePath
                FROM tracks
                LEFT JOIN artists ON artists.id = tracks.artistId
                LEFT JOIN albums  ON albums.id  = tracks.albumId
                WHERE tracks.playCount > 0
                ORDER BY tracks.playCount DESC, tracks.lastPlayedAt DESC
                LIMIT ?
            """, arguments: [limit])
            
            return mapTrackRows(rows)
        }
    }

    func fetchMostPlayedAlbums(limit: Int = 10) throws -> [AlbumViewModel] {
        try read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT albums.*, artists.name AS artistName, 
                       COUNT(tracks.id) AS trackCount,
                       SUM(tracks.playCount) AS totalPlays,
                       MAX(tracks.bitDepth) AS maxBitDepth,
                       MAX(CASE WHEN tracks.codecName IN ('AC-3', 'E-AC-3') OR tracks.isAtmosJOC = 1 OR tracks.channels > 2 THEN 1 ELSE 0 END) AS hasDolby,
                       COALESCE(NULLIF(MAX(albums.genre), ''), MAX(NULLIF(tracks.genre, ''))) AS resolvedGenre
                FROM albums
                LEFT JOIN artists ON artists.id = albums.artistId
                LEFT JOIN tracks  ON tracks.albumId = albums.id
                GROUP BY albums.id
                HAVING totalPlays > 0
                ORDER BY totalPlays DESC
                LIMIT ?
            """, arguments: [limit])
            return rows.map(mapAlbumRow)
        }
    }

    func fetchMostPlayedArtists(limit: Int = 10) throws -> [ArtistViewModel] {
        try read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT \(Self.artistSelectSQL),
                       SUM(tracks.playCount) AS totalPlays
                FROM artists
                INNER JOIN tracks ON tracks.artistId = artists.id
                GROUP BY artists.id
                HAVING totalPlays > 0
                ORDER BY totalPlays DESC
                LIMIT ?
            """, arguments: [limit])
            return rows.map(mapArtistRow)
        }
    }
    
    func fetchRecentAlbums(limit: Int = 15) throws -> [AlbumViewModel] {
        try read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT albums.id, albums.title, artists.name AS artistName,
                       albums.year, albums.artworkCachePath,
                       albums.isFavorite, albums.releaseDate, albums.recordLabel,
                       albums.summary, albums.metadataUpdatedAt,
                       COUNT(tracks.id) AS trackCount,
                       MAX(tracks.bitDepth) AS maxBitDepth,
                       MAX(CASE WHEN tracks.codecName IN ('AC-3', 'E-AC-3') OR tracks.isAtmosJOC = 1 OR tracks.channels > 2 THEN 1 ELSE 0 END) AS hasDolby,
                       COALESCE(NULLIF(MAX(albums.genre), ''), MAX(NULLIF(tracks.genre, ''))) AS resolvedGenre
                FROM albums
                LEFT JOIN artists ON artists.id = albums.artistId
                INNER JOIN tracks ON tracks.albumId = albums.id
                GROUP BY albums.id
                HAVING COUNT(tracks.id) > 0
                ORDER BY albums.id DESC
                LIMIT ?
            """, arguments: [limit])
            return rows.map(mapRecentAlbumRow)
        }
    }

    /// Returns albums ordered by most recent track playback timestamp (`lastPlayedAt DESC`).
    func fetchRecentlyPlayedAlbums(limit: Int = 15) throws -> [AlbumViewModel] {
        guard limit > 0 else { return [] }
        return try read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT albums.id, albums.title, artists.name AS artistName,
                       albums.year, albums.artworkCachePath,
                       albums.isFavorite, albums.releaseDate, albums.recordLabel,
                       albums.summary, albums.metadataUpdatedAt,
                       COUNT(tracks.id) AS trackCount,
                       MAX(tracks.bitDepth) AS maxBitDepth,
                       MAX(CASE WHEN tracks.codecName IN ('AC-3', 'E-AC-3') OR tracks.isAtmosJOC = 1 OR tracks.channels > 2 THEN 1 ELSE 0 END) AS hasDolby,
                       COALESCE(NULLIF(MAX(albums.genre), ''), MAX(NULLIF(tracks.genre, ''))) AS resolvedGenre,
                       MAX(tracks.lastPlayedAt) AS latestPlayedAt
                FROM albums
                LEFT JOIN artists ON artists.id = albums.artistId
                INNER JOIN tracks ON tracks.albumId = albums.id
                GROUP BY albums.id
                HAVING COUNT(tracks.id) > 0 AND latestPlayedAt IS NOT NULL
                ORDER BY latestPlayedAt DESC, MAX(tracks.playCount) DESC, albums.id DESC
                LIMIT ?
            """, arguments: [limit])
            return rows.map(mapRecentAlbumRow)
        }
    }

    private func mapRecentAlbumRow(_ row: Row) -> AlbumViewModel {
        mapAlbumRow(row)
    }
    
    func fetchTotalArtistsCount() throws -> Int {
        try read { db in
            try ArtistRecord.fetchCount(db)
        }
    }

    func fetchArtistsPage(limit: Int, offset: Int) throws -> [ArtistViewModel] {
        guard limit > 0 else { return [] }
        let safeOffset = max(0, offset)
        return try read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT \(Self.artistSelectSQL)
                FROM artists
                ORDER BY artists.name COLLATE NOCASE ASC
                LIMIT ? OFFSET ?
            """, arguments: [limit, safeOffset])
            return rows.map(mapArtistRow)
        }
    }

    func fetchArtistsWithArtwork() throws -> [ArtistViewModel] {
        try read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT \(Self.artistSelectSQL)
                FROM artists
                ORDER BY artists.name COLLATE NOCASE
            """)
            return rows.map(mapArtistRow)
        }
    }
    
    func fetchRecentArtists(limit: Int = 15) throws -> [ArtistViewModel] {
        try read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT \(Self.artistSelectSQL)
                FROM artists
                ORDER BY artists.id DESC
                LIMIT ?
            """, arguments: [limit])
            return rows.map(mapArtistRow)
        }
    }

    // MARK: - Artist Enrichment Helpers

    func fetchArtist(byId id: Int64) throws -> ArtistViewModel? {
        try read { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT \(Self.artistSelectSQL)
                FROM artists
                WHERE artists.id = ?
                LIMIT 1
            """, arguments: [id])
            return row.map(mapArtistRow)
        }
    }

    private static func firstTrackFilePathSQL(artistIdExpr: String) -> String {
        """
        SELECT t.filePath
        FROM tracks t
        LEFT JOIN albums a ON a.id = t.albumId
        WHERE (t.artistId = \(artistIdExpr) OR a.artistId = \(artistIdExpr))
          AND t.filePath IS NOT NULL AND t.filePath != ''
        ORDER BY CASE WHEN t.artistId = \(artistIdExpr) THEN 0 ELSE 1 END,
                 a.year DESC,
                 t.discNumber ASC,
                 t.trackNumber ASC,
                 t.id ASC
        LIMIT 1
        """
    }

    func firstTrackFilePath(forArtistId artistId: Int64) throws -> String? {
        try read { db in
            try String.fetchOne(
                db,
                sql: Self.firstTrackFilePathSQL(artistIdExpr: "?"),
                arguments: [artistId, artistId, artistId]
            )
        }
    }

    func fetchArtistsNeedingMetadataEnrichment(
        cooldownSeconds: TimeInterval,
        limit: Int
    ) throws -> [(id: Int64, name: String, hasPhoto: Bool, trackFilePath: String?)] {
        guard limit > 0 else { return [] }
        let cutoff = Date().timeIntervalSince1970 - cooldownSeconds

        return try read { db in
            var sql = """
                SELECT artists.id,
                       artists.name,
                       CASE WHEN NULLIF(artists.photoCachePath, '') IS NOT NULL THEN 1 ELSE 0 END AS hasPhoto,
                       (\(Self.firstTrackFilePathSQL(artistIdExpr: "artists.id"))) AS trackFilePath
                FROM artists
                WHERE TRIM(artists.name) != ''
                  AND LOWER(TRIM(artists.name)) NOT IN ('unknown artist', 'various artists', 'va', 'unknown')
            """
            var arguments: [DatabaseValueConvertible] = []

            if cooldownSeconds > 0 {
                sql += """
                  AND (artists.metadataUpdatedAt IS NULL OR artists.metadataUpdatedAt < ?)
                  AND (
                      (NULLIF(artists.photoCachePath, '') IS NULL AND COALESCE(artists.photoSource, '') != 'album_fallback')
                      OR NULLIF(artists.bio, '') IS NULL
                  )
                """
                arguments.append(cutoff)
            }

            sql += """
                ORDER BY
                    CASE
                        WHEN NULLIF(artists.photoCachePath, '') IS NULL AND NULLIF(artists.bio, '') IS NULL THEN 0
                        WHEN NULLIF(artists.photoCachePath, '') IS NULL OR NULLIF(artists.bio, '') IS NULL THEN 1
                        ELSE 2
                    END ASC,
                    CASE WHEN artists.metadataUpdatedAt IS NULL THEN 0 ELSE 1 END ASC,
                    COALESCE((SELECT SUM(t.playCount) FROM tracks t WHERE t.artistId = artists.id), 0) DESC,
                    (SELECT COUNT(*) FROM tracks t WHERE t.artistId = artists.id) DESC,
                    artists.id ASC
                LIMIT ?
            """
            arguments.append(limit)

            let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(arguments))
            return rows.map { row in
                let id: Int64 = row["id"]
                let name: String = row["name"]
                let hasPhotoInt: Int = row["hasPhoto"] ?? 0
                let trackFilePath: String? = row["trackFilePath"]
                return (id: id, name: name, hasPhoto: hasPhotoInt != 0, trackFilePath: trackFilePath)
            }
        }
    }

    func updateArtistMetadata(
        artistId: Int64,
        photoCachePath: String?,
        bio: String?,
        artistType: String?,
        origin: String?,
        activeYears: String?,
        genres: String?,
        photoSource: String?,
        updatedAt: Double,
        preserveExistingPhotoIfNil: Bool = true
    ) throws {
        try write { db in
            guard var record = try ArtistRecord.filter(Column("id") == artistId).fetchOne(db) else {
                return
            }

            let existingHasCustomPhoto = record.photoSource == "custom"
                && !(record.photoCachePath ?? "").isEmpty
            let incomingPhoto = nonEmptyTrimmed(photoCachePath)

            if existingHasCustomPhoto && photoSource != "custom" && preserveExistingPhotoIfNil {
                // Keep user's custom photo unless explicitly replaced with another custom photo.
            } else if let incomingPhoto {
                record.photoCachePath = incomingPhoto
                record.photoSource = nonEmptyTrimmed(photoSource) ?? record.photoSource
            } else if preserveExistingPhotoIfNil {
                if record.photoSource == nil {
                    record.photoSource = nonEmptyTrimmed(photoSource)
                }
            } else {
                record.photoCachePath = nil
                record.photoSource = nonEmptyTrimmed(photoSource)
            }

            if let bio = nonEmptyTrimmed(bio) {
                record.bio = bio
            }
            if let artistType = nonEmptyTrimmed(artistType) {
                record.artistType = artistType
            }
            if let origin = nonEmptyTrimmed(origin) {
                record.origin = origin
            }
            if let activeYears = nonEmptyTrimmed(activeYears) {
                record.activeYears = activeYears
            }
            if let genres = nonEmptyTrimmed(genres) {
                record.genres = genres
            }
            record.metadataUpdatedAt = updatedAt

            try record.update(db)
        }
    }

    func clearArtistPhotoOverride(artistId: Int64) throws {
        try write { db in
            try db.execute(
                sql: """
                    UPDATE artists
                    SET photoCachePath = NULL,
                        photoSource = 'album_fallback'
                    WHERE id = ?
                """,
                arguments: [artistId]
            )
        }
    }
    
    func fetchTrack(byPath path: String) throws -> TrackViewModel? {
        try read { db -> TrackViewModel? in
            let row = try Row.fetchOne(db, sql: """
                SELECT tracks.*, artists.name AS artistName,
                       albums.title AS albumTitle, albums.artworkCachePath
                FROM tracks
                LEFT JOIN artists ON artists.id = tracks.artistId
                LEFT JOIN albums  ON albums.id  = tracks.albumId
                WHERE tracks.filePath = ?
            """, arguments: [path])
            
            guard let r = row else { return nil }
            return mapTrackRow(r)
        }
    }
    
    func fetchTrack(byId id: Int64) throws -> TrackViewModel? {
        try read { db -> TrackViewModel? in
            let row = try Row.fetchOne(db, sql: """
                SELECT tracks.*, artists.name AS artistName,
                       albums.title AS albumTitle, albums.artworkCachePath
                FROM tracks
                LEFT JOIN artists ON artists.id = tracks.artistId
                LEFT JOIN albums  ON albums.id  = tracks.albumId
                WHERE tracks.id = ?
            """, arguments: [id])

            guard let r = row else { return nil }
            return mapTrackRow(r)
        }
    }
    
    func fetchTracksForAlbumSortMostPlayed() throws -> [AlbumViewModel] {
        try read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT albums.*, artists.name AS artistName, 
                       COUNT(tracks.id) AS trackCount,
                       SUM(tracks.playCount) AS totalPlays,
                       MAX(tracks.bitDepth) AS maxBitDepth,
                       MAX(CASE WHEN tracks.codecName IN ('AC-3', 'E-AC-3') OR tracks.isAtmosJOC = 1 OR tracks.channels > 2 THEN 1 ELSE 0 END) AS hasDolby,
                       COALESCE(NULLIF(MAX(albums.genre), ''), MAX(NULLIF(tracks.genre, ''))) AS resolvedGenre
                FROM albums
                LEFT JOIN artists ON artists.id = albums.artistId
                LEFT JOIN tracks  ON tracks.albumId = albums.id
                GROUP BY albums.id
                ORDER BY totalPlays DESC
            """)
            return rows.map(mapAlbumRow)
        }
    }
    
    func fetchQuickPicks(limit: Int = 15) throws -> [TrackViewModel] {
        return try read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT tracks.*, artists.name AS artistName,
                       albums.title AS albumTitle, albums.artworkCachePath
                FROM tracks
                LEFT JOIN artists ON artists.id = tracks.artistId
                LEFT JOIN albums  ON albums.id  = tracks.albumId
                ORDER BY RANDOM()
                LIMIT ?
            """, arguments: [limit])
            
            return mapTrackRows(rows)
        }
    }
    
    func fetchFirstTrackInFolder(path: String) throws -> TrackViewModel? {
        let pattern = escapedFolderLikePattern(path)
        return try read { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT tracks.*, artists.name AS artistName,
                       albums.title AS albumTitle, albums.artworkCachePath
                FROM tracks
                LEFT JOIN artists ON artists.id = tracks.artistId
                LEFT JOIN albums  ON albums.id  = tracks.albumId
                WHERE tracks.filePath LIKE ? ESCAPE '\\'
                LIMIT 1
            """, arguments: [pattern])
            
            guard let r = row else { return nil }
            return mapTrackRow(r)
        }
    }

    func fetchTracksRecursively(inFolder path: String) throws -> [TrackViewModel] {
        let normalized: String
        if CloudMediaURI.isCloudURI(path) || path == "ymcloud://pcloud" {
            var trimmed = path
            while trimmed.hasSuffix("/") { trimmed.removeLast() }
            normalized = trimmed
        } else {
            normalized = URL(fileURLWithPath: path).standardizedFileURL.path
        }
        let pattern = escapedFolderLikePattern(normalized)
        return try read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT tracks.*, artists.name AS artistName,
                       albums.title AS albumTitle, albums.artworkCachePath
                FROM tracks
                LEFT JOIN artists ON artists.id = tracks.artistId
                LEFT JOIN albums  ON albums.id  = tracks.albumId
                WHERE tracks.filePath LIKE ? ESCAPE '\\'
            """, arguments: [pattern])
            return mapTrackRows(rows).sorted {
                $0.filePath.localizedStandardCompare($1.filePath) == .orderedAscending
            }
        }
    }

    // MARK: - Cloud Sources & Virtual Hierarchy

    func upsertCloudSource(_ source: CloudSourceRecord) throws {
        try write { db in
            try db.execute(
                sql: """
                    INSERT INTO cloud_sources (
                        id, provider, accountId, apiHost, rootIdentifier, displayName, virtualRoot, lastSyncedAt
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET
                        provider = excluded.provider,
                        accountId = excluded.accountId,
                        apiHost = excluded.apiHost,
                        rootIdentifier = excluded.rootIdentifier,
                        displayName = excluded.displayName,
                        virtualRoot = excluded.virtualRoot,
                        lastSyncedAt = excluded.lastSyncedAt
                    """,
                arguments: [
                    source.id,
                    source.provider,
                    source.accountId,
                    source.apiHost,
                    source.rootIdentifier,
                    source.displayName,
                    source.virtualRoot,
                    source.lastSyncedAt
                ]
            )
        }
    }

    func fetchCloudSources() throws -> [CloudSourceRecord] {
        try read { db in
            try CloudSourceRecord
                .order(Column("displayName").collating(.nocase), Column("id"))
                .fetchAll(db)
        }
    }

    func fetchCloudSource(id: String) throws -> CloudSourceRecord? {
        try read { db in
            try CloudSourceRecord
                .filter(Column("id") == id)
                .fetchOne(db)
        }
    }

    func updateCloudSourceSyncTimestamp(id: String, syncedAt: Double) throws {
        try write { db in
            try db.execute(
                sql: "UPDATE cloud_sources SET lastSyncedAt = ? WHERE id = ?",
                arguments: [syncedAt, id]
            )
        }
    }

    func deleteCloudSource(id: String) throws {
        try write { db in
            try db.execute(
                sql: "DELETE FROM playlist_tracks WHERE trackId IN (SELECT id FROM tracks WHERE cloudSourceId = ?)",
                arguments: [id]
            )
            try db.execute(sql: "DELETE FROM tracks WHERE cloudSourceId = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM cloud_sources WHERE id = ?", arguments: [id])
            try cleanupOrphanedAlbumsAndArtists(in: db)
        }
    }

    func fetchCloudTrackIndex(
        forSourceId sourceId: String
    ) throws -> [String: (trackId: Int64, fileSize: Int64?, cloudHash: String?, cloudModifiedAt: Double?)] {
        try read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT id, cloudFileId, fileSize, cloudHash, cloudModifiedAt
                    FROM tracks
                    WHERE cloudSourceId = ? AND cloudFileId IS NOT NULL AND cloudFileId != ''
                    """,
                arguments: [sourceId]
            )
            var index: [String: (trackId: Int64, fileSize: Int64?, cloudHash: String?, cloudModifiedAt: Double?)] = [:]
            index.reserveCapacity(rows.count)
            for row in rows {
                guard let trackId = row["id"] as Int64?,
                      let cloudFileId = row["cloudFileId"] as String? else {
                    continue
                }
                index[cloudFileId] = (
                    trackId: trackId,
                    fileSize: row["fileSize"],
                    cloudHash: row["cloudHash"],
                    cloudModifiedAt: row["cloudModifiedAt"]
                )
            }
            return index
        }
    }

    func updateTrackCloudMetadata(
        trackId: Int64,
        fileSize: Int64?,
        cloudHash: String?,
        modifiedAt: Double?
    ) throws {
        try write { db in
            try db.execute(
                sql: """
                    UPDATE tracks
                    SET fileSize = COALESCE(?, fileSize),
                        cloudHash = ?,
                        cloudModifiedAt = ?
                    WHERE id = ?
                    """,
                arguments: [fileSize, cloudHash, modifiedAt, trackId]
            )
        }
    }

    func fetchCloudVirtualChildren(
        virtualPrefix: String
    ) throws -> [(name: String, isDirectory: Bool, fullVirtualPath: String, track: TrackViewModel?)] {
        var basePrefix = virtualPrefix
        while basePrefix.hasSuffix("/") {
            basePrefix.removeLast()
        }
        guard basePrefix == "ymcloud://pcloud" || CloudMediaURI.isCloudURI(basePrefix) else {
            return []
        }

        let childPrefix = basePrefix + "/"
        let pattern = "\(escapeSQLLike(childPrefix))%"

        return try read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT tracks.*, artists.name AS artistName,
                           albums.title AS albumTitle, albums.artworkCachePath
                    FROM tracks
                    LEFT JOIN artists ON artists.id = tracks.artistId
                    LEFT JOIN albums  ON albums.id  = tracks.albumId
                    WHERE tracks.filePath LIKE ? ESCAPE '\\'
                    """,
                arguments: [pattern]
            )

            var directoriesByName: [String: String] = [:]
            var fileEntries: [(name: String, isDirectory: Bool, fullVirtualPath: String, track: TrackViewModel?)] = []

            for row in rows {
                let track = mapTrackRow(row)
                guard track.filePath.hasPrefix(childPrefix) else { continue }
                let remainder = String(track.filePath.dropFirst(childPrefix.count))
                guard !remainder.isEmpty else { continue }

                if let slashIndex = remainder.firstIndex(of: "/") {
                    let dirName = String(remainder[..<slashIndex])
                    guard !dirName.isEmpty else { continue }
                    if directoriesByName[dirName] == nil {
                        directoriesByName[dirName] = "\(basePrefix)/\(dirName)"
                    }
                } else {
                    fileEntries.append((
                        name: remainder,
                        isDirectory: false,
                        fullVirtualPath: track.filePath,
                        track: track
                    ))
                }
            }

            var results: [(name: String, isDirectory: Bool, fullVirtualPath: String, track: TrackViewModel?)] = []
            results.reserveCapacity(directoriesByName.count + fileEntries.count)
            for (dirName, fullPath) in directoriesByName {
                results.append((name: dirName, isDirectory: true, fullVirtualPath: fullPath, track: nil))
            }
            results.append(contentsOf: fileEntries)

            results.sort { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory {
                    return lhs.isDirectory && !rhs.isDirectory
                }
                let cmp = lhs.name.localizedStandardCompare(rhs.name)
                if cmp != .orderedSame {
                    return cmp == .orderedAscending
                }
                return lhs.fullVirtualPath < rhs.fullVirtualPath
            }
            return results
        }
    }

    // MARK: - Play Metrics
    
    func incrementPlayCount(forTrackId trackId: Int64) throws {
        try write { db in
            try db.execute(sql: """
                UPDATE tracks 
                SET playCount = playCount + 1,
                    lastPlayedAt = ?
                WHERE id = ?
            """, arguments: [Date().timeIntervalSince1970, trackId])
        }
    }

    func fetchTotalPlayCount() throws -> Int {
        try read { db in
            try Int.fetchOne(db, sql: "SELECT COALESCE(SUM(playCount), 0) FROM tracks") ?? 0
        }
    }
    
    private func resolveOrInsertArtistId(named name: String, in db: Database) throws -> Int64 {
        if let existing = try ArtistRecord.filter(Column("name") == name).fetchOne(db), let id = existing.id {
            return id
        }
        var newArtist = ArtistRecord(name: name)
        try newArtist.insert(db)
        if db.lastInsertedRowID > 0 {
            return db.lastInsertedRowID
        }
        if let fetched = try ArtistRecord.filter(Column("name") == name).fetchOne(db)?.id {
            return fetched
        }
        throw DatabaseError(message: "Failed to resolve artist ID for \(name)")
    }

    private func cleanupOrphanedAlbumsAndArtists(in db: Database) throws {
        try db.execute(sql: """
            DELETE FROM albums
            WHERE NOT EXISTS (
                SELECT 1 FROM tracks WHERE tracks.albumId = albums.id
            )
        """)
        try db.execute(sql: """
            DELETE FROM artists
            WHERE NOT EXISTS (
                SELECT 1 FROM tracks WHERE tracks.artistId = artists.id
            )
            AND NOT EXISTS (
                SELECT 1 FROM albums WHERE albums.artistId = artists.id
            )
        """)
    }

    // Updates basic metadata in the database without needing a full rescan
    func updateTrackMetadata(trackId: Int64, title: String, artist: String, album: String, albumArtist: String, year: Int, trackNumber: Int, genre: String?, composer: String?, comment: String?, publisher: String?, isrc: String?, bpm: Int?, artworkCachePath: String?) throws {
        try write { db in
            guard let existingTrack = try TrackRecord.filter(Column("id") == trackId).fetchOne(db) else {
                return
            }

            let previousAlbumId = existingTrack.albumId
            let previousArtistId = existingTrack.artistId
            let previousAlbum = try previousAlbumId.flatMap {
                try AlbumRecord.filter(Column("id") == $0).fetchOne(db)
            }

            let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveTitle = trimmedTitle.isEmpty ? existingTrack.title : trimmedTitle

            let trimmedArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveArtist = trimmedArtist.isEmpty ? "Unknown Artist" : trimmedArtist

            let trimmedAlbum = album.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveAlbum = trimmedAlbum.isEmpty ? "Unknown Album" : trimmedAlbum

            let trimmedAlbumArtist = albumArtist.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveAlbumArtist = trimmedAlbumArtist.isEmpty ? effectiveArtist : trimmedAlbumArtist

            let resolvedYear: Int? = year > 0 ? year : nil
            let resolvedTrackNumber: Int? = trackNumber > 0 ? trackNumber : nil

            // 1. Ensure track & album artists exist
            let trackArtistId = try resolveOrInsertArtistId(named: effectiveArtist, in: db)
            let albumArtistId = (effectiveAlbumArtist == effectiveArtist)
                ? trackArtistId
                : try resolveOrInsertArtistId(named: effectiveAlbumArtist, in: db)

            // 2. Ensure target album exists without colliding on (title, artistId, year)
            let exactAlbum = try AlbumRecord.fetchOne(
                db,
                sql: "SELECT * FROM albums WHERE title = ? AND artistId IS ? AND year IS ? LIMIT 1",
                arguments: [effectiveAlbum, albumArtistId, resolvedYear]
            )
            let matchedAlbum: AlbumRecord?
            if let exactAlbum {
                matchedAlbum = exactAlbum
            } else {
                matchedAlbum = try AlbumRecord.fetchOne(
                    db,
                    sql: "SELECT * FROM albums WHERE title = ? AND artistId IS ? LIMIT 1",
                    arguments: [effectiveAlbum, albumArtistId]
                )
            }

            let targetAlbumId: Int64
            if let existingAlbum = matchedAlbum, let existingId = existingAlbum.id {
                targetAlbumId = existingId
                let effectiveArtwork = artworkCachePath ?? existingAlbum.artworkCachePath
                try db.execute(
                    sql: "UPDATE albums SET albumArtist = ?, year = ?, artworkCachePath = ? WHERE id = ?",
                    arguments: [effectiveAlbumArtist, resolvedYear, effectiveArtwork, targetAlbumId]
                )
            } else if let prevAlbumId = previousAlbumId,
                      let prevAlbum = previousAlbum,
                      (try Int.fetchOne(
                          db,
                          sql: "SELECT COUNT(*) FROM tracks WHERE albumId = ? AND id != ?",
                          arguments: [prevAlbumId, trackId]
                      ) ?? 0) == 0 {
                // Keep the existing album row ID stable when this is its only track,
                // so open AlbumDetailView panes still resolve fetchTracks(forAlbumId:) after edits.
                targetAlbumId = prevAlbumId
                let effectiveArtwork = artworkCachePath ?? prevAlbum.artworkCachePath
                try db.execute(
                    sql: "UPDATE albums SET title = ?, artistId = ?, albumArtist = ?, year = ?, artworkCachePath = ? WHERE id = ?",
                    arguments: [effectiveAlbum, albumArtistId, effectiveAlbumArtist, resolvedYear, effectiveArtwork, targetAlbumId]
                )
            } else {
                let carriedArtwork = artworkCachePath ?? previousAlbum?.artworkCachePath
                var newAlbum = AlbumRecord(
                    title: effectiveAlbum,
                    artistId: albumArtistId,
                    albumArtist: effectiveAlbumArtist,
                    year: resolvedYear,
                    artworkCachePath: carriedArtwork
                )
                try newAlbum.insert(db)
                if db.lastInsertedRowID > 0 {
                    targetAlbumId = db.lastInsertedRowID
                } else if let fetched = try Int64.fetchOne(
                    db,
                    sql: "SELECT id FROM albums WHERE title = ? AND artistId IS ? AND year IS ? LIMIT 1",
                    arguments: [effectiveAlbum, albumArtistId, resolvedYear]
                ) {
                    targetAlbumId = fetched
                } else {
                    throw DatabaseError(message: "Failed to resolve album ID for \(effectiveAlbum)")
                }
            }

            // 3. Update track (note: tracks table stores year on albums, not tracks)
            try db.execute(sql: """
                UPDATE tracks
                SET title = ?, artistId = ?, albumId = ?, trackNumber = ?,
                    genre = ?, composer = ?, comment = ?, publisher = ?, isrc = ?, bpm = ?
                WHERE id = ?
            """, arguments: [
                effectiveTitle, trackArtistId, targetAlbumId, resolvedTrackNumber,
                genre, composer, comment, publisher, isrc, bpm, trackId
            ])

            // 4. Prune any orphaned albums and artists created by this edit (including previousAlbumId / previousArtistId)
            _ = (previousAlbumId, previousArtistId)
            try cleanupOrphanedAlbumsAndArtists(in: db)
        }
    }

    // MARK: - Maintenance
    
    func deleteTracks(inFolder path: String) throws {
        let pattern = escapedFolderLikePattern(path)
        try write { db in
            try db.execute(sql: "DELETE FROM tracks WHERE filePath LIKE ? ESCAPE '\\'", arguments: [pattern])
            try cleanupOrphanedAlbumsAndArtists(in: db)
        }
    }
    
    func clearLibrary() throws {
        try write { db in
            try db.execute(sql: "DELETE FROM tracks")
            try db.execute(sql: "DELETE FROM albums")
            try db.execute(sql: "DELETE FROM artists")
            try db.execute(sql: "DELETE FROM cloud_sources")
        }
    }

    private func preservedUserDataSnapshotURL() -> URL {
        URL(fileURLWithPath: path)
            .deletingLastPathComponent()
            .appendingPathComponent("preserved_user_data.json")
    }

    func hasPreservedUserDataSnapshot() -> Bool {
        FileManager.default.fileExists(atPath: preservedUserDataSnapshotURL().path)
    }

    func clearDatabase(options: ClearDatabaseOptions) throws {
        let fm = FileManager.default
        let snapshotURL = preservedUserDataSnapshotURL()

        let preserveTracksState = !options.clearPlayCounts || !options.clearFavorites
        let preserveManual = !options.clearManualPlaylists
        let preserveSmart = !options.clearSmartPlaylists
        let shouldSnapshot = preserveTracksState || preserveManual || preserveSmart

        if options.clearLibraryIndex {
            if shouldSnapshot {
                var snapshot = (try? Data(contentsOf: snapshotURL))
                    .flatMap { try? JSONDecoder().decode(PreservedUserDataSnapshot.self, from: $0) }
                    ?? PreservedUserDataSnapshot()

                try read { db in
                    if preserveTracksState {
                        var byPath: [String: PreservedUserDataSnapshot.TrackState] = Dictionary(
                            uniqueKeysWithValues: snapshot.trackStates.map { ($0.filePath, $0) }
                        )
                        let rows = try Row.fetchAll(
                            db,
                            sql: """
                                SELECT filePath, playCount, lastPlayedAt, isFavorite
                                FROM tracks
                                WHERE playCount > 0 OR lastPlayedAt IS NOT NULL OR isFavorite = 1
                                """
                        )
                        for row in rows {
                            guard let filePath = row["filePath"] as String? else { continue }
                            let keepPlay = !options.clearPlayCounts
                            let keepFav = !options.clearFavorites
                            let playCount = keepPlay ? (row["playCount"] as Int? ?? 0) : 0
                            let lastPlayedAt = keepPlay ? (row["lastPlayedAt"] as Double?) : nil
                            let isFavorite = keepFav ? ((row["isFavorite"] as Bool?) ?? ((row["isFavorite"] as Int? ?? 0) != 0)) : false
                            guard playCount > 0 || lastPlayedAt != nil || isFavorite else { continue }
                            byPath[filePath] = PreservedUserDataSnapshot.TrackState(
                                filePath: filePath,
                                playCount: playCount,
                                lastPlayedAt: lastPlayedAt,
                                isFavorite: isFavorite
                            )
                        }
                        snapshot.trackStates = Array(byPath.values)
                    } else {
                        snapshot.trackStates.removeAll()
                    }

                    if !options.clearFavorites {
                        let favTitles = try String.fetchAll(
                            db,
                            sql: "SELECT DISTINCT title FROM albums WHERE isFavorite = 1"
                        )
                        var merged = Set(snapshot.favoriteAlbumTitles.map { $0.lowercased() })
                        for title in favTitles where merged.insert(title.lowercased()).inserted {
                            snapshot.favoriteAlbumTitles.append(title)
                        }
                    } else {
                        snapshot.favoriteAlbumTitles.removeAll()
                    }

                    if preserveManual {
                        let pRows = try Row.fetchAll(
                            db,
                            sql: "SELECT id, name, createdAt FROM playlists WHERE COALESCE(isSmart, 0) = 0 ORDER BY id ASC"
                        )
                        var manualByName: [String: PreservedUserDataSnapshot.ManualPlaylistSnapshot] = Dictionary(
                            uniqueKeysWithValues: snapshot.manualPlaylists.map { ($0.name.lowercased(), $0) }
                        )
                        for pRow in pRows {
                            guard let pid = pRow["id"] as Int64?,
                                  let name = pRow["name"] as String? else { continue }
                            let createdAt = (pRow["createdAt"] as Date?) ?? Date()
                            let paths = try String.fetchAll(
                                db,
                                sql: """
                                    SELECT t.filePath
                                    FROM playlist_tracks pt
                                    JOIN tracks t ON t.id = pt.trackId
                                    WHERE pt.playlistId = ?
                                    ORDER BY pt.orderIndex ASC
                                    """,
                                arguments: [pid]
                            )
                            if !paths.isEmpty || manualByName[name.lowercased()] == nil {
                                manualByName[name.lowercased()] = PreservedUserDataSnapshot.ManualPlaylistSnapshot(
                                    name: name,
                                    createdAt: createdAt,
                                    trackFilePaths: paths
                                )
                            }
                        }
                        snapshot.manualPlaylists = Array(manualByName.values)
                    } else {
                        snapshot.manualPlaylists.removeAll()
                    }

                    if preserveSmart {
                        let sRows = try Row.fetchAll(
                            db,
                            sql: "SELECT name, createdAt, smartRulesJSON FROM playlists WHERE isSmart = 1 ORDER BY id ASC"
                        )
                        var smartByName: [String: PreservedUserDataSnapshot.SmartPlaylistSnapshot] = Dictionary(
                            uniqueKeysWithValues: snapshot.smartPlaylists.map { ($0.name.lowercased(), $0) }
                        )
                        for sRow in sRows {
                            guard let name = sRow["name"] as String?,
                                  let json = sRow["smartRulesJSON"] as String? else { continue }
                            let createdAt = (sRow["createdAt"] as Date?) ?? Date()
                            smartByName[name.lowercased()] = PreservedUserDataSnapshot.SmartPlaylistSnapshot(
                                name: name,
                                createdAt: createdAt,
                                smartRulesJSON: json
                            )
                        }
                        snapshot.smartPlaylists = Array(smartByName.values)
                    } else {
                        snapshot.smartPlaylists.removeAll()
                    }
                }

                if !snapshot.isEmpty {
                    let parent = snapshotURL.deletingLastPathComponent()
                    try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                    let data = try JSONEncoder().encode(snapshot)
                    try data.write(to: snapshotURL, options: .atomic)
                } else if fm.fileExists(atPath: snapshotURL.path) {
                    try? fm.removeItem(at: snapshotURL)
                }
            } else if fm.fileExists(atPath: snapshotURL.path) {
                try? fm.removeItem(at: snapshotURL)
            }
        }

        try write { db in
            if options.clearLibraryIndex {
                try db.execute(sql: "DELETE FROM tracks")
                try db.execute(sql: "DELETE FROM albums")
                try db.execute(sql: "DELETE FROM artists")
                if options.clearManualPlaylists {
                    try db.execute(sql: "DELETE FROM playlists WHERE COALESCE(isSmart, 0) = 0")
                }
                if options.clearSmartPlaylists {
                    try db.execute(sql: "DELETE FROM playlists WHERE isSmart = 1")
                }
                if options.clearCloudSources || !shouldSnapshot {
                    try db.execute(sql: "DELETE FROM cloud_sources")
                } else {
                    try db.execute(sql: "UPDATE cloud_sources SET lastSyncedAt = NULL")
                }
            } else {
                if options.clearCloudSources {
                    try db.execute(
                        sql: "DELETE FROM playlist_tracks WHERE trackId IN (SELECT id FROM tracks WHERE cloudSourceId IS NOT NULL)"
                    )
                    try db.execute(sql: "DELETE FROM tracks WHERE cloudSourceId IS NOT NULL")
                    try db.execute(sql: "DELETE FROM cloud_sources")
                    try cleanupOrphanedAlbumsAndArtists(in: db)
                }
                if options.clearPlayCounts {
                    try db.execute(sql: "UPDATE tracks SET playCount = 0, lastPlayedAt = NULL")
                }
                if options.clearFavorites {
                    try db.execute(sql: "UPDATE tracks SET isFavorite = 0")
                    try db.execute(sql: "UPDATE albums SET isFavorite = 0")
                }
                if options.clearManualPlaylists {
                    try db.execute(sql: "DELETE FROM playlists WHERE COALESCE(isSmart, 0) = 0")
                }
                if options.clearSmartPlaylists {
                    try db.execute(sql: "DELETE FROM playlists WHERE isSmart = 1")
                }
                if options.clearOnlineAlbumMetadata {
                    try db.execute(sql: """
                        UPDATE albums
                        SET releaseDate = NULL,
                            recordLabel = NULL,
                            summary = NULL,
                            metadataUpdatedAt = NULL
                        """)
                }
                if options.clearArtistMetadata {
                    try db.execute(sql: """
                        UPDATE artists
                        SET bio = NULL,
                            artistType = NULL,
                            origin = NULL,
                            activeYears = NULL,
                            genres = NULL,
                            metadataUpdatedAt = NULL,
                            photoCachePath = CASE WHEN photoSource = 'custom' THEN NULL ELSE photoCachePath END,
                            photoSource = CASE WHEN photoSource = 'custom' THEN NULL ELSE photoSource END
                        """)
                }
                if options.clearAlbumArtworkCache {
                    try db.execute(sql: "UPDATE albums SET artworkCachePath = NULL")
                }
                if options.clearArtistPhotoCache {
                    try db.execute(sql: "UPDATE artists SET photoCachePath = NULL, photoSource = NULL")
                }
                if options.clearCachedLyrics {
                    try db.execute(sql: "UPDATE tracks SET lyrics = NULL")
                }
            }
        }
    }

    @discardableResult
    func restorePreservedUserDataSnapshotIfPresent() throws -> Bool {
        let fm = FileManager.default
        let snapshotURL = preservedUserDataSnapshotURL()
        guard fm.fileExists(atPath: snapshotURL.path) else {
            return false
        }

        let data = try Data(contentsOf: snapshotURL)
        var snapshot = try JSONDecoder().decode(PreservedUserDataSnapshot.self, from: data)
        var restoredAny = false

        try write { db in
            // 1. Track play history & favorites keyed by filePath
            var remainingTrackStates: [PreservedUserDataSnapshot.TrackState] = []
            for state in snapshot.trackStates {
                if let trackId = try Int64.fetchOne(
                    db,
                    sql: "SELECT id FROM tracks WHERE filePath = ?",
                    arguments: [state.filePath]
                ) {
                    try db.execute(
                        sql: """
                            UPDATE tracks
                            SET playCount = MAX(playCount, ?),
                                lastPlayedAt = COALESCE(lastPlayedAt, ?),
                                isFavorite = CASE WHEN ? = 1 THEN 1 ELSE isFavorite END
                            WHERE id = ?
                            """,
                        arguments: [state.playCount, state.lastPlayedAt, state.isFavorite ? 1 : 0, trackId]
                    )
                    restoredAny = true
                } else {
                    remainingTrackStates.append(state)
                }
            }
            snapshot.trackStates = remainingTrackStates

            // 2. Album favorites keyed by title COLLATE NOCASE
            var remainingAlbumFavs: [String] = []
            for title in snapshot.favoriteAlbumTitles {
                let exists = (try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM albums WHERE title COLLATE NOCASE = ?",
                    arguments: [title]
                ) ?? 0) > 0
                if exists {
                    try db.execute(
                        sql: "UPDATE albums SET isFavorite = 1 WHERE title COLLATE NOCASE = ?",
                        arguments: [title]
                    )
                    restoredAny = true
                } else {
                    remainingAlbumFavs.append(title)
                }
            }
            snapshot.favoriteAlbumTitles = remainingAlbumFavs

            // 3. Manual playlists keyed by name + track filePaths
            var remainingManual: [PreservedUserDataSnapshot.ManualPlaylistSnapshot] = []
            for playlist in snapshot.manualPlaylists {
                let playlistId: Int64
                if let existingId = try Int64.fetchOne(
                    db,
                    sql: "SELECT id FROM playlists WHERE name = ? AND COALESCE(isSmart, 0) = 0 LIMIT 1",
                    arguments: [playlist.name]
                ) {
                    playlistId = existingId
                } else {
                    try db.execute(
                        sql: "INSERT INTO playlists (name, createdAt, isSmart) VALUES (?, ?, 0)",
                        arguments: [playlist.name, playlist.createdAt]
                    )
                    playlistId = db.lastInsertedRowID
                    restoredAny = true
                }

                var nextOrder = (try Int.fetchOne(
                    db,
                    sql: "SELECT MAX(orderIndex) FROM playlist_tracks WHERE playlistId = ?",
                    arguments: [playlistId]
                ) ?? -1) + 1

                var missingPaths: [String] = []
                for path in playlist.trackFilePaths {
                    if let trackId = try Int64.fetchOne(
                        db,
                        sql: "SELECT id FROM tracks WHERE filePath = ?",
                        arguments: [path]
                    ) {
                        let alreadyIn = (try Int.fetchOne(
                            db,
                            sql: "SELECT 1 FROM playlist_tracks WHERE playlistId = ? AND trackId = ?",
                            arguments: [playlistId, trackId]
                        )) != nil
                        if !alreadyIn {
                            try db.execute(
                                sql: "INSERT INTO playlist_tracks (playlistId, trackId, orderIndex, addedAt) VALUES (?, ?, ?, ?)",
                                arguments: [playlistId, trackId, nextOrder, Date()]
                            )
                            nextOrder += 1
                            restoredAny = true
                        }
                    } else {
                        missingPaths.append(path)
                    }
                }
                if !missingPaths.isEmpty {
                    remainingManual.append(
                        PreservedUserDataSnapshot.ManualPlaylistSnapshot(
                            name: playlist.name,
                            createdAt: playlist.createdAt,
                            trackFilePaths: missingPaths
                        )
                    )
                }
            }
            snapshot.manualPlaylists = remainingManual

            // 4. Smart playlists keyed by name + smartRulesJSON
            for smart in snapshot.smartPlaylists {
                let exists = (try Int.fetchOne(
                    db,
                    sql: "SELECT 1 FROM playlists WHERE name = ? AND isSmart = 1 LIMIT 1",
                    arguments: [smart.name]
                )) != nil
                if !exists {
                    try db.execute(
                        sql: "INSERT INTO playlists (name, createdAt, isSmart, smartRulesJSON) VALUES (?, ?, 1, ?)",
                        arguments: [smart.name, smart.createdAt, smart.smartRulesJSON]
                    )
                    restoredAny = true
                }
            }
            snapshot.smartPlaylists.removeAll()
        }

        if snapshot.isEmpty {
            try? fm.removeItem(at: snapshotURL)
        } else {
            let encoded = try JSONEncoder().encode(snapshot)
            try encoded.write(to: snapshotURL, options: .atomic)
        }
        return restoredAny
    }
}

// MARK: - Playlist Queries & Mutations

extension DatabasePool {
    func createPlaylist(name: String) throws -> Int64 {
        try write { db in
            try db.execute(sql: "INSERT INTO playlists (name, createdAt) VALUES (?, ?)", arguments: [name, Date()])
            return db.lastInsertedRowID
        }
    }
    
    func renamePlaylist(id: Int64, newName: String) throws {
        try write { db in
            try db.execute(sql: "UPDATE playlists SET name = ? WHERE id = ?", arguments: [newName, id])
        }
    }
    
    func deletePlaylist(id: Int64) throws {
        try write { db in
            try db.execute(sql: "DELETE FROM playlists WHERE id = ?", arguments: [id])
        }
    }
    
    func fetchPlaylists() throws -> [PlaylistViewModel] {
        try read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT p.id, p.name, p.createdAt, p.isSmart, p.smartRulesJSON,
                       COUNT(pt.id) AS trackCount,
                       COALESCE(SUM(t.duration), 0) AS totalDuration,
                       (SELECT a.artworkCachePath FROM playlist_tracks pt2
                        JOIN tracks t2 ON pt2.trackId = t2.id
                        JOIN albums a ON t2.albumId = a.id
                        WHERE pt2.playlistId = p.id AND a.artworkCachePath IS NOT NULL
                        ORDER BY pt2.orderIndex ASC LIMIT 1) AS firstArtworkCachePath
                FROM playlists p
                LEFT JOIN playlist_tracks pt ON p.id = pt.playlistId
                LEFT JOIN tracks t ON pt.trackId = t.id
                GROUP BY p.id
                ORDER BY p.createdAt DESC
            """)
            
            let decoder = JSONDecoder()
            return try rows.map { r in
                let isSmart = (r["isSmart"] as Int? ?? 0) != 0
                let jsonString = r["smartRulesJSON"] as String?
                let definition: SmartPlaylistDefinition? = if isSmart, let jsonData = jsonString?.data(using: .utf8) {
                    try? decoder.decode(SmartPlaylistDefinition.self, from: jsonData)
                } else {
                    nil
                }

                if isSmart, let definition {
                    let matched = try evaluateSmartPlaylist(definition, in: db)
                    let totalDuration = matched.reduce(0.0) { $0 + $1.duration }
                    let firstArt = matched.first(where: { $0.albumArtworkPath != nil })?.albumArtworkPath
                    return PlaylistViewModel(
                        id: r["id"],
                        name: r["name"],
                        createdAt: r["createdAt"],
                        trackCount: matched.count,
                        totalDuration: totalDuration,
                        firstArtworkCachePath: firstArt,
                        isSmart: true,
                        smartDefinition: definition
                    )
                }

                return PlaylistViewModel(
                    id: r["id"],
                    name: r["name"],
                    createdAt: r["createdAt"],
                    trackCount: r["trackCount"],
                    totalDuration: r["totalDuration"],
                    firstArtworkCachePath: r["firstArtworkCachePath"],
                    isSmart: isSmart,
                    smartDefinition: definition
                )
            }
        }
    }
    
    func fetchTracksForPlaylist(playlistId: Int64) throws -> [TrackViewModel] {
        try read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT tracks.*, artists.name AS artistName,
                       albums.title AS albumTitle, albums.artworkCachePath,
                       playlist_tracks.id AS playlistTrackId
                FROM playlist_tracks
                JOIN tracks ON playlist_tracks.trackId = tracks.id
                LEFT JOIN artists ON artists.id = tracks.artistId
                LEFT JOIN albums  ON albums.id  = tracks.albumId
                WHERE playlist_tracks.playlistId = ?
                ORDER BY playlist_tracks.orderIndex ASC
            """, arguments: [playlistId])
            
            return mapTrackRows(rows)
        }
    }
    
    func addTracksToPlaylist(playlistId: Int64, trackIds: [Int64]) throws {
        try write { db in
            // Get max order index
            let maxIndexRow = try Row.fetchOne(db, sql: "SELECT MAX(orderIndex) AS maxIdx FROM playlist_tracks WHERE playlistId = ?", arguments: [playlistId])
            var nextIndex = (maxIndexRow?["maxIdx"] as Int? ?? -1) + 1
            
            for trackId in trackIds {
                // Duplicate track protection
                let exists = try Int.fetchOne(db, sql: "SELECT 1 FROM playlist_tracks WHERE playlistId = ? AND trackId = ?", arguments: [playlistId, trackId]) != nil
                if !exists {
                    try db.execute(sql: """
                        INSERT INTO playlist_tracks (playlistId, trackId, orderIndex, addedAt)
                        VALUES (?, ?, ?, ?)
                    """, arguments: [playlistId, trackId, nextIndex, Date()])
                    nextIndex += 1
                }
            }
        }
    }
    
    func removeTrackFromPlaylist(playlistId: Int64, trackId: Int64) throws {
        try write { db in
            try db.execute(sql: "DELETE FROM playlist_tracks WHERE playlistId = ? AND trackId = ?", arguments: [playlistId, trackId])
        }
    }
    
    // MARK: - Smart Playlists & Favorites
    
    func toggleFavorite(forTrackId id: Int64) throws -> Bool {
        try write { db in
            let row = try Row.fetchOne(db, sql: "SELECT isFavorite FROM tracks WHERE id = ?", arguments: [id])
            let current = row?["isFavorite"] as Bool? ?? false
            let next = !current
            try db.execute(sql: "UPDATE tracks SET isFavorite = ? WHERE id = ?", arguments: [next, id])
            return next
        }
    }
    
    func fetchFavorites() throws -> [TrackViewModel] {
        try read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT tracks.*, artists.name AS artistName,
                       albums.title AS albumTitle, albums.artworkCachePath
                FROM tracks
                LEFT JOIN artists ON artists.id = tracks.artistId
                LEFT JOIN albums  ON albums.id  = tracks.albumId
                WHERE tracks.isFavorite = 1
                ORDER BY tracks.title COLLATE NOCASE
            """)
            return mapTrackRows(rows)
        }
    }
    
    func fetchTop50() throws -> [TrackViewModel] {
        try read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT tracks.*, artists.name AS artistName,
                       albums.title AS albumTitle, albums.artworkCachePath
                FROM tracks
                LEFT JOIN artists ON artists.id = tracks.artistId
                LEFT JOIN albums  ON albums.id  = tracks.albumId
                WHERE tracks.playCount > 0
                ORDER BY tracks.playCount DESC, tracks.lastPlayedAt DESC
                LIMIT 50
            """)
            return mapTrackRows(rows)
        }
    }
    
    func fetchHiRes() throws -> [TrackViewModel] {
        try read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT tracks.*, artists.name AS artistName,
                       albums.title AS albumTitle, albums.artworkCachePath
                FROM tracks
                LEFT JOIN artists ON artists.id = tracks.artistId
                LEFT JOIN albums  ON albums.id  = tracks.albumId
                WHERE tracks.bitDepth >= 24
                ORDER BY tracks.title COLLATE NOCASE
            """)
            return mapTrackRows(rows)
        }
    }

    // MARK: - Custom Rule-Based Smart Playlists

    func createSmartPlaylist(name: String, definition: SmartPlaylistDefinition) throws -> Int64 {
        let data = try JSONEncoder().encode(definition)
        let json = String(data: data, encoding: .utf8) ?? "{}"
        return try write { db in
            try db.execute(
                sql: "INSERT INTO playlists (name, createdAt, isSmart, smartRulesJSON) VALUES (?, ?, 1, ?)",
                arguments: [name, Date(), json]
            )
            return db.lastInsertedRowID
        }
    }

    func updateSmartPlaylist(id: Int64, name: String, definition: SmartPlaylistDefinition) throws {
        let data = try JSONEncoder().encode(definition)
        let json = String(data: data, encoding: .utf8) ?? "{}"
        try write { db in
            try db.execute(
                sql: "UPDATE playlists SET name = ?, isSmart = 1, smartRulesJSON = ? WHERE id = ?",
                arguments: [name, json, id]
            )
        }
    }

    func previewSmartPlaylistCount(definition: SmartPlaylistDefinition) throws -> Int {
        try read { db in
            let built = buildSmartPlaylistQuery(definition, selectClause: "SELECT tracks.id")
            let countSQL = "SELECT COUNT(*) FROM (\(built.sql))"
            return try Int.fetchOne(db, sql: countSQL, arguments: StatementArguments(built.arguments)) ?? 0
        }
    }

    func evaluateSmartPlaylist(_ definition: SmartPlaylistDefinition) throws -> [TrackViewModel] {
        try read { db in
            try evaluateSmartPlaylist(definition, in: db)
        }
    }

    func fetchTracks(forSmartPlaylistId id: Int64) throws -> [TrackViewModel] {
        try read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT isSmart, smartRulesJSON FROM playlists WHERE id = ?",
                arguments: [id]
            ) else {
                return []
            }
            let isSmart = (row["isSmart"] as Int? ?? 0) != 0
            guard isSmart,
                  let json = row["smartRulesJSON"] as String?,
                  let data = json.data(using: .utf8),
                  let definition = try? JSONDecoder().decode(SmartPlaylistDefinition.self, from: data) else {
                return []
            }
            return try evaluateSmartPlaylist(definition, in: db)
        }
    }

    func fetchTracks(forPlaylistId id: Int64) throws -> [TrackViewModel] {
        switch id {
        case -1: return try fetchFavorites()
        case -2: return try fetchTop50()
        case -3: return try fetchHiRes()
        default:
            let isSmart: Bool = try read { db in
                (try Int.fetchOne(db, sql: "SELECT isSmart FROM playlists WHERE id = ?", arguments: [id]) ?? 0) != 0
            }
            if isSmart {
                return try fetchTracks(forSmartPlaylistId: id)
            }
            return try fetchTracksForPlaylist(playlistId: id)
        }
    }

    private func evaluateSmartPlaylist(_ definition: SmartPlaylistDefinition, in db: Database) throws -> [TrackViewModel] {
        let built = buildSmartPlaylistQuery(
            definition,
            selectClause: """
                SELECT tracks.*, artists.name AS artistName,
                       albums.title AS albumTitle, albums.artworkCachePath
                """
        )
        let rows = try Row.fetchAll(db, sql: built.sql, arguments: StatementArguments(built.arguments))
        return mapTrackRows(rows)
    }

    private func buildSmartPlaylistQuery(
        _ definition: SmartPlaylistDefinition,
        selectClause: String
    ) -> (sql: String, arguments: [DatabaseValueConvertible]) {
        var sql = """
            \(selectClause)
            FROM tracks
            LEFT JOIN artists ON artists.id = tracks.artistId
            LEFT JOIN albums  ON albums.id  = tracks.albumId
        """
        var arguments: [DatabaseValueConvertible] = []

        var clauses: [String] = []
        for rule in definition.rules {
            if let builtRule = buildSmartRuleClause(rule) {
                clauses.append(builtRule.clause)
                arguments.append(contentsOf: builtRule.arguments)
            }
        }

        if !clauses.isEmpty {
            let joiner = definition.matchMode == .all ? " AND " : " OR "
            sql += " WHERE (" + clauses.joined(separator: joiner) + ")"
        }

        let order = definition.sortAscending ? "ASC" : "DESC"
        switch definition.sortBy {
        case .title:
            sql += " ORDER BY tracks.title COLLATE NOCASE \(order)"
        case .artist:
            sql += " ORDER BY artists.name COLLATE NOCASE \(order), albums.title COLLATE NOCASE ASC, tracks.discNumber ASC, tracks.trackNumber ASC"
        case .album:
            sql += " ORDER BY albums.title COLLATE NOCASE \(order), tracks.discNumber ASC, tracks.trackNumber ASC"
        case .dateAdded:
            sql += " ORDER BY COALESCE(tracks.addedAt, 0) \(order), tracks.id \(order)"
        case .playCount:
            sql += " ORDER BY tracks.playCount \(order), tracks.lastPlayedAt \(order), tracks.title COLLATE NOCASE ASC"
        case .sampleRate:
            sql += " ORDER BY tracks.sampleRate \(order), tracks.bitDepth \(order), tracks.title COLLATE NOCASE ASC"
        case .year:
            sql += " ORDER BY COALESCE(albums.year, 0) \(order), albums.title COLLATE NOCASE ASC, tracks.discNumber ASC, tracks.trackNumber ASC"
        }

        if let limit = definition.limit, limit > 0 {
            sql += " LIMIT ?"
            arguments.append(limit)
        }

        return (sql: sql, arguments: arguments)
    }

    private func buildSmartRuleClause(_ rule: SmartPlaylistRule) -> (clause: String, arguments: [DatabaseValueConvertible])? {
        let trimmed = rule.value.trimmingCharacters(in: .whitespacesAndNewlines)

        switch rule.field {
        case .isFavorite:
            switch rule.op {
            case .isTrue:
                return ("tracks.isFavorite = 1", [])
            case .isFalse:
                return ("COALESCE(tracks.isFavorite, 0) = 0", [])
            case .equals:
                let truthy = ["true", "1", "yes"].contains(trimmed.lowercased())
                return (truthy ? "tracks.isFavorite = 1" : "COALESCE(tracks.isFavorite, 0) = 0", [])
            case .notEquals:
                let truthy = ["true", "1", "yes"].contains(trimmed.lowercased())
                return (truthy ? "COALESCE(tracks.isFavorite, 0) = 0" : "tracks.isFavorite = 1", [])
            default:
                return nil
            }

        case .format:
            let ext = trimmed.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard !ext.isEmpty else { return nil }
            let escapedExt = escapeSQLLike(ext)
            switch rule.op {
            case .equals:
                return ("LOWER(tracks.filePath) LIKE ? ESCAPE '\\'", ["%.\(escapedExt)"])
            case .notEquals:
                return ("LOWER(tracks.filePath) NOT LIKE ? ESCAPE '\\'", ["%.\(escapedExt)"])
            case .contains:
                return ("LOWER(tracks.filePath) LIKE ? ESCAPE '\\'", ["%.\(escapedExt)%"])
            default:
                return nil
            }

        case .genre, .artist, .album, .title, .filePath:
            let columnExpr: String
            switch rule.field {
            case .genre: columnExpr = "COALESCE(tracks.genre, '')"
            case .artist: columnExpr = "COALESCE(artists.name, '')"
            case .album: columnExpr = "COALESCE(albums.title, '')"
            case .title: columnExpr = "COALESCE(tracks.title, '')"
            case .filePath: columnExpr = "COALESCE(tracks.filePath, '')"
            default: return nil
            }

            switch rule.op {
            case .contains:
                return ("LOWER(\(columnExpr)) LIKE ? ESCAPE '\\'", ["%\(escapeSQLLike(trimmed.lowercased()))%"])
            case .equals:
                return ("LOWER(\(columnExpr)) = LOWER(?)", [trimmed])
            case .notEquals:
                return ("LOWER(\(columnExpr)) != LOWER(?)", [trimmed])
            default:
                return nil
            }

        case .year, .sampleRate, .bitDepth, .playCount, .dateAddedDays:
            guard let numericValue = Double(trimmed) else { return nil }

            let columnExpr: String
            switch rule.field {
            case .year: columnExpr = "albums.year"
            case .sampleRate: columnExpr = "tracks.sampleRate"
            case .bitDepth: columnExpr = "tracks.bitDepth"
            case .playCount: columnExpr = "tracks.playCount"
            case .dateAddedDays:
                columnExpr = "((CAST(strftime('%s', 'now') AS REAL) - COALESCE(tracks.addedAt, CAST(strftime('%s', 'now') AS REAL))) / 86400.0)"
            default:
                return nil
            }

            if rule.field == .year && rule.op == .notEquals {
                return ("(albums.year IS NULL OR albums.year != ?)", [numericValue])
            }

            let sqlOp: String
            switch rule.op {
            case .equals: sqlOp = "="
            case .notEquals: sqlOp = "!="
            case .greaterThan: sqlOp = ">"
            case .lessThan: sqlOp = "<"
            case .atLeast: sqlOp = ">="
            case .atMost: sqlOp = "<="
            default: return nil
            }
            return ("\(columnExpr) \(sqlOp) ?", [numericValue])
        }
    }

    private func escapeSQLLike(_ input: String) -> String {
        input
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }
    

    private func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private func mapArtistRow(_ r: Row) -> ArtistViewModel {
        ArtistViewModel(
            id:                r["id"],
            name:              r["name"],
            artworkCachePath:  r["artworkCachePath"],
            albumCount:        r["albumCount"] ?? 0,
            trackCount:        r["trackCount"] ?? 0,
            bio:               r["bio"],
            artistType:        r["artistType"],
            origin:            r["origin"],
            activeYears:       r["activeYears"],
            genres:            r["genres"],
            photoSource:       r["photoSource"],
            metadataUpdatedAt: r["metadataUpdatedAt"]
        )
    }

    private func mapTrackRow(_ r: Row) -> TrackViewModel {
        return TrackViewModel(
            id:               r["id"],
            filePath:         r["filePath"],
            title:            r["title"],
            trackNumber:      r["trackNumber"],
            discNumber:       r["discNumber"],
            duration:         r["duration"],
            sampleRate:       r["sampleRate"],
            bitDepth:         r["bitDepth"],
            artistName:       r["artistName"],
            albumTitle:       r["albumTitle"],
            albumArtworkPath: r["artworkCachePath"],
            lyrics:           r["lyrics"],
            fileSize:         r["fileSize"],
            bitrate:          r["bitrate"],
            channels:         r["channels"],
            playCount:        r["playCount"] ?? 0,
            isFavorite:       r["isFavorite"] ?? false,
            genre:            r["genre"],
            composer:         r["composer"],
            comment:          r["comment"],
            publisher:        r["publisher"],
            isrc:             r["isrc"],
            bpm:              r["bpm"],
            codecName:        r["codecName"],
            channelLayout:    r["channelLayout"],
            isAtmosJOC:       r["isAtmosJOC"] ?? false,
            cloudSourceId:    r["cloudSourceId"],
            cloudFileId:      r["cloudFileId"],
            cloudHash:        r["cloudHash"],
            cloudModifiedAt:  r["cloudModifiedAt"]
        )
    }

    private func mapTrackRows(_ rows: [Row]) -> [TrackViewModel] {
        return rows.map(mapTrackRow)
    }
}
