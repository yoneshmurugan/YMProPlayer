// LibraryViewModel.swift
// ytsplayer

import Foundation
import SwiftUI
import GRDB
import Combine
import CryptoKit

extension Notification.Name {
    static let libraryDidUpdate = Notification.Name("ytsplayer.libraryDidUpdate")
    static let artistMetadataDidUpdate = Notification.Name("artistMetadataDidUpdate")
}

struct LibraryWatcherChange {
    let url: URL
    let flags: FSEventStreamEventFlags
}

struct LibraryWatcherEvent {
    let changes: [LibraryWatcherChange]
    let needsFullRescan: Bool
}

@MainActor
final class LibraryViewModel: ObservableObject {
    // MARK: - Tracks Page Persistent State
    @AppStorage("TracksSortField") var tracksSortField: String = "title"
    @AppStorage("TracksSortAscending") var tracksSortAscending: Bool = true
    @AppStorage("isFSEventsEnabled") var isFSEventsEnabled: Bool = true {
        didSet { updateWatcherStatus() }
    }
    

    @Published var tracksSelectedRootFolder: URL? = nil
    @Published var tracksExpandedFolders: Set<URL> = []
    @Published var tracksFolderSearchQuery = ""
    @Published var cachedTracks: [TrackViewModel]? = nil
    @Published var cachedTrackOffset: Int = 0
    @Published var cachedHasMoreTracks: Bool = true
    @Published var cachedFolderPaths: [String]? = nil
    @Published var albums: [AlbumViewModel] = []
    @Published var artists: [ArtistViewModel] = []
    @Published var quickPicks: [TrackViewModel] = []
    @Published var mostPlayedTracks: [TrackViewModel] = []
    @Published var mostPlayedAlbums: [AlbumViewModel] = []
    @Published var mostPlayedArtists: [ArtistViewModel] = []
    @Published var recentAlbums: [AlbumViewModel] = []
    @Published var recentArtists: [ArtistViewModel] = []
    @Published var isLoading: Bool          = true
    @Published var scanProgress: Double     = 0.0
    @Published var isScanning: Bool         = false
    @Published var isScanPaused: Bool       = false
    @Published var scanPauseReason: String? = nil
    @Published var isCloudSafeScanActive: Bool = false
    @Published var scanningFolderPath: String? = nil
    @Published var totalTrackCount: Int     = 0
    @Published var totalTrackDuration: Double = 0
    @Published var totalTrackSize: Int64    = 0
    @Published var libraryFolders: [URL]    = [] {
        didSet { updateWatcherStatus() }
    }
    @Published var cloudSources: [CloudSourceRecord] = []
    @Published var syncingCloudSourceId: String? = nil
    @Published var cloudErrorMessage: String? = nil

    let scanner: LibraryScanner
    private let db: DatabasePool
    private var scannerCancellables = Set<AnyCancellable>()
    private var pendingFSEventsPaths: Set<String> = []
    private var needsFullRescan: Bool = false
    private var retryCountsByPath: [String: Int] = [:]
    private var unstableRetryTask: Task<Void, Never>?
    private var refreshArtistsTask: Task<Void, Never>?
    private var refreshAlbumsTask: Task<Void, Never>?
    private var retainedExternalScopedURLs: [URL] = []

    private static let albumSortOrderDefaultsKey = "albumSortOrder"
    private static let albumSortAscendingDefaultsKey = "albumSortAscending"
    private static let albumsOnlyFavoritesDefaultsKey = "albumsOnlyFavorites"

    init(db: DatabasePool) {
        self.db      = db
        self.scanner = LibraryScanner(db: db)
        let savedSortRaw = UserDefaults.standard.string(forKey: Self.albumSortOrderDefaultsKey)
        self.sortOrder = savedSortRaw.flatMap(AlbumSortOrder.init(rawValue:)) ?? .title
        if UserDefaults.standard.object(forKey: Self.albumSortAscendingDefaultsKey) != nil {
            self.albumSortAscending = UserDefaults.standard.bool(forKey: Self.albumSortAscendingDefaultsKey)
        } else {
            self.albumSortAscending = true
        }
        self.albumsOnlyFavorites = UserDefaults.standard.bool(forKey: Self.albumsOnlyFavoritesDefaultsKey)
        loadFoldersFromUserDefaults()
        loadCloudSources()
        loadAlbums()
        observeScanner()
        observeWatcher()
        observeLibraryDidUpdate()
    }
    
    private func updateWatcherStatus() {
        if isFSEventsEnabled {
            LibraryWatcher.shared.startWatching(folders: libraryFolders)
        } else {
            LibraryWatcher.shared.stopWatching()
        }
    }
    
    private func observeWatcher() {
        LibraryWatcher.shared.folderDidChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] event in
                self?.handleWatcherEvent(event)
            }
            .store(in: &scannerCancellables)
    }

    private func handleWatcherEvent(_ event: LibraryWatcherEvent) {
        guard !libraryFolders.isEmpty, !scanner.isPaused else { return }

        if isScanning || scanner.isScanning {
            if event.needsFullRescan {
                needsFullRescan = true
            }
            for change in event.changes {
                pendingFSEventsPaths.insert(change.url.path)
            }
            return
        }

        if event.needsFullRescan {
            retryCountsByPath.removeAll()
            startScan()
        } else if !event.changes.isEmpty {
            let urls = event.changes.map { $0.url }
            for url in urls {
                retryCountsByPath[url.path] = nil
            }
            startIncrementalScan(urls: urls)
        }
    }

    private func startIncrementalScan(urls: [URL]) {
        guard !libraryFolders.isEmpty else { return }
        scanner.startIncrementalScan(urls: urls, folders: libraryFolders) { [weak self] unstableURLs in
            self?.scheduleUnstableRetry(for: unstableURLs)
        }
    }

    private func scheduleUnstableRetry(for unstableURLs: [URL]) {
        var retryTargets: [URL] = []
        for url in unstableURLs {
            let count = retryCountsByPath[url.path, default: 0]
            if count < 3 {
                retryCountsByPath[url.path] = count + 1
                retryTargets.append(url)
            } else {
                retryCountsByPath[url.path] = nil
            }
        }
        guard !retryTargets.isEmpty else { return }

        unstableRetryTask?.cancel()
        unstableRetryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled, let self = self else { return }
            if self.isScanning || self.scanner.isScanning {
                for url in retryTargets {
                    self.pendingFSEventsPaths.insert(url.path)
                }
            } else {
                self.startIncrementalScan(urls: retryTargets)
            }
        }
    }

    private func flushPendingFSEventsIfNeeded() {
        guard !isScanning && !scanner.isScanning, !libraryFolders.isEmpty else { return }
        let shouldFullRescan = needsFullRescan
        let paths = Array(pendingFSEventsPaths)
        needsFullRescan = false
        pendingFSEventsPaths.removeAll()

        if shouldFullRescan {
            startScan()
        } else if !paths.isEmpty {
            let urls = paths.map { URL(fileURLWithPath: $0) }
            startIncrementalScan(urls: urls)
        }
    }

    enum AlbumSortOrder: String, CaseIterable {
        case title = "Title"
        case artist = "Artist"
        case genre = "Genre"
        case year = "Year"
        case recentlyAdded = "Recently Added"
        case mostListened = "Most Listened"

        var sqlField: String {
            switch self {
            case .title: return "title"
            case .artist: return "artist"
            case .genre: return "genre"
            case .year: return "year"
            case .recentlyAdded: return "recentlyAdded"
            case .mostListened: return "mostListened"
            }
        }
    }
    typealias SortOrder = AlbumSortOrder

    @Published var sortOrder: AlbumSortOrder = .title {
        didSet {
            guard oldValue != sortOrder else { return }
            UserDefaults.standard.set(sortOrder.rawValue, forKey: Self.albumSortOrderDefaultsKey)
            refreshAlbums()
        }
    }
    @Published var albumSortAscending: Bool = true {
        didSet {
            guard oldValue != albumSortAscending else { return }
            UserDefaults.standard.set(albumSortAscending, forKey: Self.albumSortAscendingDefaultsKey)
            refreshAlbums()
        }
    }
    @Published var albumsOnlyFavorites: Bool = false {
        didSet {
            guard oldValue != albumsOnlyFavorites else { return }
            UserDefaults.standard.set(albumsOnlyFavorites, forKey: Self.albumsOnlyFavoritesDefaultsKey)
            refreshAlbums()
        }
    }

    func refreshAlbums() {
        refreshAlbumsTask?.cancel()
        let currentSort = sortOrder
        let ascending = albumSortAscending
        let onlyFavorites = albumsOnlyFavorites
        refreshAlbumsTask = Task { [weak self] in
            guard let self else { return }
            let db = self.db
            let loaded = await Task.detached(priority: .userInitiated) {
                (try? db.fetchAlbumViewModels(
                    sortBy: currentSort.sqlField,
                    ascending: ascending,
                    onlyFavorites: onlyFavorites
                )) ?? []
            }.value
            guard !Task.isCancelled else { return }
            self.albums = loaded
        }
    }

    @discardableResult
    func toggleAlbumFavorite(_ album: AlbumViewModel) -> Bool {
        guard let next = try? db.toggleAlbumFavorite(forAlbumId: album.id) else {
            return album.isFavorite
        }

        let matches: (AlbumViewModel) -> Bool = {
            $0.id == album.id || $0.title.caseInsensitiveCompare(album.title) == .orderedSame
        }

        if albumsOnlyFavorites && !next {
            albums.removeAll(where: matches)
        } else {
            for idx in albums.indices where matches(albums[idx]) {
                albums[idx].isFavorite = next
            }
        }
        for idx in mostPlayedAlbums.indices where matches(mostPlayedAlbums[idx]) {
            mostPlayedAlbums[idx].isFavorite = next
        }
        for idx in recentAlbums.indices where matches(recentAlbums[idx]) {
            recentAlbums[idx].isFavorite = next
        }

        NotificationCenter.default.post(
            name: .albumMetadataDidUpdate,
            object: nil,
            userInfo: ["albumId": album.id]
        )
        NotificationCenter.default.post(name: .libraryDidUpdate, object: nil)
        return next
    }

    func enrichAlbumMetadata(_ album: AlbumViewModel) async -> AlbumViewModel? {
        guard let fetched = await ArtistMetadataService.shared.fetchAlbumDetails(
            title: album.title,
            artist: album.artistName ?? "",
            year: album.year
        ) else {
            return nil
        }

        do {
            try db.updateAlbumMetadata(
                albumId: album.id,
                releaseDate: fetched.releaseDate,
                recordLabel: fetched.recordLabel,
                summary: fetched.summary,
                genre: fetched.genre
            )
        } catch {
            return nil
        }

        let updated = (try? db.fetchAlbum(byId: album.id)) ?? {
            var copy = album
            copy.releaseDate = fetched.releaseDate ?? copy.releaseDate
            copy.recordLabel = fetched.recordLabel ?? copy.recordLabel
            copy.summary = fetched.summary ?? copy.summary
            copy.genre = fetched.genre ?? copy.genre
            copy.metadataUpdatedAt = Date().timeIntervalSince1970
            return copy
        }()

        let matches: (AlbumViewModel) -> Bool = {
            $0.id == album.id || $0.title.caseInsensitiveCompare(album.title) == .orderedSame
        }
        for idx in albums.indices where matches(albums[idx]) {
            albums[idx] = updated
        }
        for idx in mostPlayedAlbums.indices where matches(mostPlayedAlbums[idx]) {
            mostPlayedAlbums[idx].releaseDate = updated.releaseDate
            mostPlayedAlbums[idx].recordLabel = updated.recordLabel
            mostPlayedAlbums[idx].summary = updated.summary
            mostPlayedAlbums[idx].genre = updated.genre
            mostPlayedAlbums[idx].metadataUpdatedAt = updated.metadataUpdatedAt
        }
        for idx in recentAlbums.indices where matches(recentAlbums[idx]) {
            recentAlbums[idx].releaseDate = updated.releaseDate
            recentAlbums[idx].recordLabel = updated.recordLabel
            recentAlbums[idx].summary = updated.summary
            recentAlbums[idx].genre = updated.genre
            recentAlbums[idx].metadataUpdatedAt = updated.metadataUpdatedAt
        }

        NotificationCenter.default.post(
            name: .albumMetadataDidUpdate,
            object: nil,
            userInfo: ["albumId": album.id]
        )
        return updated
    }

    func loadAlbums() {
        Task {
            isLoading = true
            let currentSort = sortOrder
            let ascending = albumSortAscending
            let onlyFavorites = albumsOnlyFavorites
            let result = await Task.detached(priority: .userInitiated) { [db] () -> (albums: [AlbumViewModel], artists: [ArtistViewModel], quickPicks: [TrackViewModel], mostPlayedTracks: [TrackViewModel], mostPlayedAlbums: [AlbumViewModel], mostPlayedArtists: [ArtistViewModel], recentAlbums: [AlbumViewModel], recentArtists: [ArtistViewModel], totals: (count: Int, duration: Double, size: Int64)) in
                let loaded = (try? db.fetchAlbumViewModels(
                    sortBy: currentSort.sqlField,
                    ascending: ascending,
                    onlyFavorites: onlyFavorites
                )) ?? []
                
                let artists = (try? db.fetchArtistsWithArtwork()) ?? []
                let quickPicks = (try? db.fetchQuickPicks(limit: 15)) ?? []
                let mostPlayedTracks = (try? db.fetchMostPlayedTracks(limit: 10)) ?? []
                let mostPlayedAlbums = (try? db.fetchMostPlayedAlbums(limit: 15)) ?? []
                let mostPlayedArtists = (try? db.fetchMostPlayedArtists(limit: 15)) ?? []
                let recentAlbums = (try? db.fetchRecentAlbums(limit: 15)) ?? []
                let recentArtists = (try? db.fetchRecentArtists(limit: 15)) ?? []
                let totals = (try? db.fetchTracksTotals()) ?? (count: 0, duration: 0.0, size: Int64(0))
                
                return (loaded, artists, quickPicks, mostPlayedTracks, mostPlayedAlbums, mostPlayedArtists, recentAlbums, recentArtists, totals)
            }.value
            
            DispatchQueue.main.async {
                self.albums = result.albums
                self.artists = result.artists
                self.quickPicks = result.quickPicks
                self.mostPlayedTracks = result.mostPlayedTracks
                self.mostPlayedAlbums = result.mostPlayedAlbums
                self.mostPlayedArtists = result.mostPlayedArtists
                self.recentAlbums = result.recentAlbums
                self.recentArtists = result.recentArtists
                self.totalTrackCount = result.totals.count
                self.totalTrackDuration = result.totals.duration
                self.totalTrackSize = result.totals.size
                self.isLoading = false
                self.triggerArtistMetadataEnrichmentIfEnabled()
            }
        }
    }

    private func triggerArtistMetadataEnrichmentIfEnabled() {
        guard !isScanning && !scanner.isScanning else { return }
        let autoFetchEnabled = UserDefaults.standard.object(forKey: ArtistMetadataService.autoFetchDefaultsKey) as? Bool ?? true
        guard autoFetchEnabled else { return }

        let db = self.db
        Task {
            await ArtistMetadataService.shared.enrichMissingArtistsInBackground(db: db)
        }
    }

    func refreshArtists() {
        refreshArtistsTask?.cancel()
        refreshArtistsTask = Task { [weak self] in
            guard let self else { return }
            let db = self.db
            let result = await Task.detached(priority: .userInitiated) { () -> (artists: [ArtistViewModel], mostPlayedArtists: [ArtistViewModel], recentArtists: [ArtistViewModel]) in
                let artists = (try? db.fetchArtistsWithArtwork()) ?? []
                let mostPlayedArtists = (try? db.fetchMostPlayedArtists(limit: 15)) ?? []
                let recentArtists = (try? db.fetchRecentArtists(limit: 15)) ?? []
                return (artists, mostPlayedArtists, recentArtists)
            }.value
            guard !Task.isCancelled else { return }
            self.artists = result.artists
            self.mostPlayedArtists = result.mostPlayedArtists
            self.recentArtists = result.recentArtists
        }
    }

    func refreshTracksTotals() {
        Task {
            let totals = await Task.detached(priority: .userInitiated) { [db] in
                (try? db.fetchTracksTotals()) ?? (count: 0, duration: 0.0, size: Int64(0))
            }.value
            await MainActor.run {
                self.totalTrackCount = totals.count
                self.totalTrackDuration = totals.duration
                self.totalTrackSize = totals.size
            }
        }
    }

    private func observeLibraryDidUpdate() {
        NotificationCenter.default.publisher(for: .libraryDidUpdate)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshTracksTotals()
                self?.refreshArtists()
                self?.loadCloudSources()
            }
            .store(in: &scannerCancellables)

        NotificationCenter.default.publisher(for: .artistMetadataDidUpdate)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshArtists()
            }
            .store(in: &scannerCancellables)
    }
    
    func refreshMostPlayed() {
        Task {
            let result = await Task.detached(priority: .userInitiated) { [db] () -> (tracks: [TrackViewModel], albums: [AlbumViewModel], artists: [ArtistViewModel]) in
                let tracks = (try? db.fetchMostPlayedTracks(limit: 10)) ?? []
                let albums = (try? db.fetchMostPlayedAlbums(limit: 15)) ?? []
                let artists = (try? db.fetchMostPlayedArtists(limit: 15)) ?? []
                return (tracks, albums, artists)
            }.value
            
            DispatchQueue.main.async {
                self.mostPlayedTracks = result.tracks
                self.mostPlayedAlbums = result.albums
                self.mostPlayedArtists = result.artists
            }
        }
    }
    
    func refreshQuickPicks() {
        Task {
            let picks = await Task.detached(priority: .userInitiated) { [db] in
                (try? db.fetchQuickPicks(limit: 15)) ?? []
            }.value
            DispatchQueue.main.async {
                self.quickPicks = picks
            }
        }
    }

    func addFolder(url: URL) {
        if !libraryFolders.contains(url) {
            libraryFolders.append(url)
            saveFoldersToUserDefaults()
        }
    }
    
    func removeFolder(url: URL) {
        libraryFolders.removeAll { $0 == url }
        saveFoldersToUserDefaults()
        
        Task {
            try? await Task.detached(priority: .userInitiated) { [db] in
                try db.deleteTracks(inFolder: url.path)
            }.value
            self.cachedTracks = nil
            self.cachedTrackOffset = 0
            self.cachedHasMoreTracks = true
            self.cachedFolderPaths = nil
            self.loadAlbums()
            NotificationCenter.default.post(name: .libraryDidUpdate, object: nil)
        }
    }

    // MARK: - Cloud Sources (Direct pCloud API)

    func loadCloudSources() {
        cloudSources = (try? db.fetchCloudSources()) ?? []
    }

    @discardableResult
    func addCloudOAuthFolder(
        credentials: PCloudAccountCredentials,
        folderId: String,
        folderName: String
    ) async throws -> CloudSourceRecord {
        let trimmedFolderId = folderId.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedFolderId = trimmedFolderId.isEmpty ? "0" : trimmedFolderId
        let trimmedName = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = trimmedName.isEmpty
            ? (normalizedFolderId == "0" ? "pCloud" : "pCloud Folder \(normalizedFolderId)")
            : trimmedName

        let existingMatch = ((try? db.fetchCloudSources()) ?? cloudSources).first {
            $0.providerKind == .pcloudOAuth
                && $0.accountId == credentials.userId
                && $0.rootIdentifier == normalizedFolderId
        }
        let sourceId = existingMatch?.id ?? Self.makeCloudSourceId(
            prefix: "pcloud-oauth",
            components: [credentials.userId, normalizedFolderId]
        )

        if (try? PCloudTokenStore.shared.loadCredentials(userId: credentials.userId)) == nil {
            try? PCloudTokenStore.shared.saveCredentials(credentials)
        }

        let source = CloudSourceRecord(
            id: sourceId,
            provider: CloudProviderKind.pcloudOAuth.rawValue,
            accountId: credentials.userId,
            apiHost: credentials.apiHost,
            rootIdentifier: normalizedFolderId,
            displayName: displayName,
            virtualRoot: CloudMediaURI.virtualRoot(sourceId: sourceId),
            lastSyncedAt: existingMatch?.lastSyncedAt
        )

        cloudErrorMessage = nil
        try db.upsertCloudSource(source)
        loadCloudSources()

        syncingCloudSourceId = source.id
        defer {
            if syncingCloudSourceId == source.id {
                syncingCloudSourceId = nil
            }
        }

        do {
            _ = try await scanner.syncCloudSource(source)
            loadCloudSources()
            return (try? db.fetchCloudSource(id: source.id)) ?? source
        } catch {
            if !(error is CancellationError) {
                cloudErrorMessage = error.localizedDescription
            }
            loadCloudSources()
            throw error
        }
    }

    @discardableResult
    func addCloudPublicLink(_ rawInput: String) async throws -> CloudSourceRecord {
        cloudErrorMessage = nil
        do {
            let target = try PCloudPubLinkTarget.parse(rawInput)
            let resolved = try await PCloudAPIClient.shared.showPubLink(target: target)

            let existingMatch = ((try? db.fetchCloudSources()) ?? cloudSources).first {
                $0.providerKind == .pcloudPubLink
                    && $0.rootIdentifier == resolved.code
            }
            let sourceId = existingMatch?.id ?? Self.makeCloudSourceId(
                prefix: "pcloud-pub",
                components: [resolved.code]
            )
            let trimmedRootName = resolved.rootName.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = trimmedRootName.isEmpty ? "pCloud Share (\(resolved.code))" : trimmedRootName

            let source = CloudSourceRecord(
                id: sourceId,
                provider: CloudProviderKind.pcloudPubLink.rawValue,
                accountId: nil,
                apiHost: resolved.apiHost,
                rootIdentifier: resolved.code,
                displayName: displayName,
                virtualRoot: CloudMediaURI.virtualRoot(sourceId: sourceId),
                lastSyncedAt: existingMatch?.lastSyncedAt
            )

            try db.upsertCloudSource(source)
            loadCloudSources()

            syncingCloudSourceId = source.id
            defer {
                if syncingCloudSourceId == source.id {
                    syncingCloudSourceId = nil
                }
            }

            _ = try await scanner.syncCloudSource(
                source,
                prefetchedEntries: resolved.entries,
                resolvedAPIHost: resolved.apiHost
            )
            loadCloudSources()
            return (try? db.fetchCloudSource(id: source.id)) ?? source
        } catch {
            if !(error is CancellationError) {
                cloudErrorMessage = error.localizedDescription
            }
            loadCloudSources()
            throw error
        }
    }

    func syncCloudSource(id: String) async {
        guard !isScanning, !scanner.isScanning, syncingCloudSourceId == nil else { return }
        guard let source = try? db.fetchCloudSource(id: id) else {
            cloudErrorMessage = "Cloud source not found."
            return
        }

        cloudErrorMessage = nil
        syncingCloudSourceId = id
        defer {
            if syncingCloudSourceId == id {
                syncingCloudSourceId = nil
            }
        }

        do {
            _ = try await scanner.syncCloudSource(source)
            loadCloudSources()
        } catch is CancellationError {
            loadCloudSources()
        } catch {
            cloudErrorMessage = error.localizedDescription
        }
    }

    func syncAllCloudSources() async {
        guard !isScanning, !scanner.isScanning, syncingCloudSourceId == nil else { return }
        loadCloudSources()
        guard !cloudSources.isEmpty else { return }

        cloudErrorMessage = nil
        syncingCloudSourceId = "__all__"
        defer {
            if syncingCloudSourceId == "__all__" {
                syncingCloudSourceId = nil
            }
        }

        do {
            _ = try await scanner.syncAllCloudSources()
            loadCloudSources()
        } catch is CancellationError {
            loadCloudSources()
        } catch {
            cloudErrorMessage = error.localizedDescription
            loadCloudSources()
        }
    }

    func removeCloudSource(id: String) {
        removeCloudSources(ids: [id])
    }

    func disconnectPCloudAccount(userId: String) {
        let trimmedUserId = userId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUserId.isEmpty else { return }

        do {
            try PCloudTokenStore.shared.deleteCredentials(userId: trimmedUserId)
        } catch {
            cloudErrorMessage = error.localizedDescription
        }

        let remainingCredentials = (try? PCloudTokenStore.shared.listAllCredentials()) ?? []
        let allSources = (try? db.fetchCloudSources()) ?? cloudSources
        let matchingIds = allSources
            .filter { source in
                guard source.providerKind == .pcloudOAuth else { return false }
                if source.accountId == trimmedUserId {
                    return true
                }
                return (source.accountId?.isEmpty ?? true) && remainingCredentials.isEmpty
            }
            .map(\.id)

        if !matchingIds.isEmpty {
            removeCloudSources(ids: matchingIds)
        } else {
            loadCloudSources()
        }
    }

    private func removeCloudSources(ids: [String]) {
        guard !ids.isEmpty else { return }
        let idSet = Set(ids)

        if let activeSyncId = syncingCloudSourceId, idSet.contains(activeSyncId) || activeSyncId == "__all__" {
            scanner.cancelScan()
            syncingCloudSourceId = nil
        }

        var cacheEntriesToClean: [(sourceId: String, fileId: String, filePath: String)] = []
        for sourceId in ids {
            let entries = fetchCloudCacheTargets(forSourceId: sourceId)
            for entry in entries {
                let cacheKey = "\(sourceId)_\(entry.fileId)"
                CloudAudioCacheManager.shared.cancelPrefetch(cacheKey: cacheKey)
                CloudAudioCacheManager.shared.unpinKeys([cacheKey])
                cacheEntriesToClean.append((sourceId: sourceId, fileId: entry.fileId, filePath: entry.filePath))
            }
        }

        cloudSources.removeAll { idSet.contains($0.id) }
        cloudErrorMessage = nil

        for sourceId in ids {
            do {
                try db.deleteCloudSource(id: sourceId)
            } catch {
                cloudErrorMessage = error.localizedDescription
            }
        }

        cachedTracks = nil
        cachedTrackOffset = 0
        cachedHasMoreTracks = true
        cachedFolderPaths = nil
        loadCloudSources()
        loadAlbums()
        NotificationCenter.default.post(name: .libraryDidUpdate, object: nil)

        if !cacheEntriesToClean.isEmpty {
            Task.detached(priority: .utility) {
                let fm = FileManager.default
                for item in cacheEntriesToClean {
                    let cacheKey = "\(item.sourceId)_\(item.fileId)"
                    let ext = (item.filePath as NSString).pathExtension
                    let fileURL = CloudAudioCacheManager.shared.cachedFileURL(
                        forCacheKey: cacheKey,
                        fileExtension: ext
                    )
                    if fm.fileExists(atPath: fileURL.path) {
                        try? fm.removeItem(at: fileURL)
                    }
                }
            }
        }
    }

    private func fetchCloudCacheTargets(forSourceId sourceId: String) -> [(fileId: String, filePath: String)] {
        (try? db.read { dbConn in
            let rows = try Row.fetchAll(
                dbConn,
                sql: """
                    SELECT cloudFileId, filePath
                    FROM tracks
                    WHERE cloudSourceId = ? AND cloudFileId IS NOT NULL AND cloudFileId != ''
                    """,
                arguments: [sourceId]
            )
            return rows.compactMap { row in
                guard let fileId = row["cloudFileId"] as String?,
                      let filePath = row["filePath"] as String? else {
                    return nil
                }
                return (fileId: fileId, filePath: filePath)
            }
        }) ?? []
    }

    private static func makeCloudSourceId(prefix: String, components: [String]) -> String {
        let joined = components.joined(separator: ":")
        let digest = SHA256.hash(data: Data(joined.utf8))
            .prefix(8)
            .map { String(format: "%02x", $0) }
            .joined()
        let readable = components
            .map { segment in
                String(segment.unicodeScalars.filter {
                    ($0.value >= 48 && $0.value <= 57)
                        || ($0.value >= 65 && $0.value <= 90)
                        || ($0.value >= 97 && $0.value <= 122)
                        || $0 == "_"
                        || $0 == "-"
                })
            }
            .filter { !$0.isEmpty }
            .joined(separator: "-")
        if readable.isEmpty || readable.count > 40 {
            return "\(prefix)-\(digest)"
        }
        return "\(prefix)-\(readable)-\(digest)"
    }
    
    func startScan() {
        guard !libraryFolders.isEmpty, !isScanning, !scanner.isScanning else { return }
        scanningFolderPath = nil
        scanner.startScan(folders: libraryFolders)
    }

    func startScan(folder: URL) {
        guard !isScanning, !scanner.isScanning else { return }
        scanningFolderPath = folder.standardizedFileURL.path
        scanner.startScan(folders: [folder])
    }

    func pauseScan() {
        scanner.pauseScan()
    }

    func resumeScan() {
        scanner.resumeScan()
    }

    func cancelScan() {
        scanner.cancelScan()
        scanningFolderPath = nil
    }

    func hasPreservedUserDataSnapshot() -> Bool {
        db.hasPreservedUserDataSnapshot()
    }

    func clearDatabase(options: ClearDatabaseOptions) {
        guard options.hasAnySelection else { return }
        if options.clearLibraryIndex {
            unstableRetryTask?.cancel()
            pendingFSEventsPaths.removeAll()
            needsFullRescan = false
            retryCountsByPath.removeAll()
            scanningFolderPath = nil
        }

        Task {
            await scanner.clearDatabase(options: options)

            await MainActor.run {
                if options.clearCloudSources {
                    cloudErrorMessage = nil
                    syncingCloudSourceId = nil
                }
                loadCloudSources()

                if options.clearLibraryIndex {
                    cachedTracks = nil
                    cachedTrackOffset = 0
                    cachedHasMoreTracks = true
                    cachedFolderPaths = nil
                    albums.removeAll()
                    artists.removeAll()
                    quickPicks.removeAll()
                    mostPlayedTracks.removeAll()
                    mostPlayedAlbums.removeAll()
                    mostPlayedArtists.removeAll()
                    recentAlbums.removeAll()
                    recentArtists.removeAll()
                    totalTrackCount = 0
                    totalTrackDuration = 0
                    totalTrackSize = 0
                } else {
                    cachedTracks = nil
                    loadAlbums()
                }

                NotificationCenter.default.post(name: .libraryDidUpdate, object: nil)
                if options.clearArtistMetadata || options.clearArtistPhotoCache {
                    NotificationCenter.default.post(name: .artistMetadataDidUpdate, object: nil)
                }
                if options.clearOnlineAlbumMetadata || options.clearFavorites || options.clearAlbumArtworkCache {
                    NotificationCenter.default.post(name: .albumMetadataDidUpdate, object: nil)
                }
            }
        }
    }
    
    func loadFoldersFromUserDefaults() {
        if let bookmarks = UserDefaults.standard.dictionary(forKey: "libraryBookmarks") as? [String: Data] {
            var loadedFolders: [URL] = []
            for (_, bookmarkData) in bookmarks {
                var isStale = false
                do {
                    let url = try URL(resolvingBookmarkData: bookmarkData, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &isStale)
                    if url.startAccessingSecurityScopedResource() {
                        loadedFolders.append(url)
                    } else {
                        // Fallback just in case
                        loadedFolders.append(url)
                    }
                } catch {
                    print("Failed to resolve bookmark: \(error)")
                }
            }
            if loadedFolders.map(\.path) != libraryFolders.map(\.path) {
                libraryFolders = loadedFolders
            }
        } else if let paths = UserDefaults.standard.stringArray(forKey: "libraryRootPaths") {
            // Legacy load
            let loadedFolders = paths.map { URL(fileURLWithPath: $0) }
            if loadedFolders.map(\.path) != libraryFolders.map(\.path) {
                libraryFolders = loadedFolders
            }
            saveFoldersToUserDefaults()
        }

        retainedExternalScopedURLs = LibraryScanner.restoreExternalSecurityBookmarks()
    }
    
    private func saveFoldersToUserDefaults() {
        var bookmarks: [String: Data] = [:]
        for url in libraryFolders {
            do {
                let data = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
                bookmarks[url.path] = data
            } catch {
                print("Failed to create bookmark for \(url.path): \(error)")
            }
        }
        UserDefaults.standard.set(bookmarks, forKey: "libraryBookmarks")
        
        // Also save simple paths for legacy/display purposes
        let paths = libraryFolders.map { $0.path }
        UserDefaults.standard.set(paths, forKey: "libraryRootPaths")
    }

    func fetchTracks(for album: AlbumViewModel) -> [TrackViewModel] {
        return (try? db.fetchTracks(forAlbumId: album.id)) ?? []
    }
    
    func fetchTracksPage(limit: Int, offset: Int, sortBy field: String? = nil, ascending: Bool = true, filterPath: String? = nil) -> [TrackViewModel] {
        return (try? db.fetchTrackViewModelsPage(limit: limit, offset: offset, sortBy: field, ascending: ascending, filterPath: filterPath)) ?? []
    }
    
    func countTotalTracks(filterPath: String? = nil) -> Int {
        return (try? db.countAllTracks(filterPath: filterPath)) ?? 0
    }
    
    func fetchDistinctFilePaths() -> [String] {
        return (try? db.fetchDistinctFilePaths()) ?? []
    }
    func fetchTracks(for artist: ArtistViewModel) -> [TrackViewModel] {
        (try? db.fetchTracks(forArtistId: artist.id)) ?? []
    }

    func fetchArtist(byId id: Int64) -> ArtistViewModel? {
        try? db.fetchArtist(byId: id)
    }
    
    func fetchTrack(byPath path: String) -> TrackViewModel? {
        try? db.fetchTrack(byPath: path)
    }
    
    func fetchFirstTrackInFolder(path: String) -> TrackViewModel? {
        try? db.fetchFirstTrackInFolder(path: path)
    }

    func fetchTracksRecursively(inFolder path: String) -> [TrackViewModel] {
        (try? db.fetchTracksRecursively(inFolder: path)) ?? []
    }

    func collectTracksForFolderAction(folderURL: URL) async -> [TrackViewModel] {
        if CloudMediaURI.isCloudURI(folderURL.absoluteString) || folderURL.absoluteString == "ymcloud://pcloud" {
            let virtualFolder = folderURL.absoluteString
            return await Task.detached(priority: .userInitiated) { [db] in
                (try? db.fetchTracksRecursively(inFolder: virtualFolder)) ?? []
            }.value
        }

        let standardizedFolder = folderURL.standardizedFileURL
        let resolvedFolder = standardizedFolder.resolvingSymlinksInPath().standardizedFileURL

        let dbTracks: [TrackViewModel] = await Task.detached(priority: .userInitiated) { [db] in
            let primary = (try? db.fetchTracksRecursively(inFolder: standardizedFolder.path)) ?? []
            if !primary.isEmpty || resolvedFolder.path == standardizedFolder.path {
                return primary
            }
            return (try? db.fetchTracksRecursively(inFolder: resolvedFolder.path)) ?? []
        }.value

        let diskURLs = await Task.detached(priority: .userInitiated) {
            LibraryScanner.expandAudioURLs(from: [standardizedFolder])
        }.value

        if diskURLs.isEmpty {
            return dbTracks
        }

        var indexedPaths = Set<String>()
        indexedPaths.reserveCapacity(dbTracks.count * 2)
        for track in dbTracks {
            let trackURL = URL(fileURLWithPath: track.filePath).standardizedFileURL
            indexedPaths.insert(trackURL.path)
            indexedPaths.insert(trackURL.resolvingSymlinksInPath().standardizedFileURL.path)
        }

        let missingURLs = diskURLs.filter { diskURL in
            let std = diskURL.standardizedFileURL.path
            let res = diskURL.resolvingSymlinksInPath().standardizedFileURL.path
            return !indexedPaths.contains(std) && !indexedPaths.contains(res)
        }

        if missingURLs.isEmpty {
            return dbTracks
        }

        let extractionTarget = dbTracks.isEmpty ? [standardizedFolder] : missingURLs
        let extracted = await LibraryScanner.shared.extractTracks(from: extractionTarget)
        if !extracted.scopedURLs.isEmpty {
            var retainedPaths = Set(retainedExternalScopedURLs.map { $0.standardizedFileURL.path })
            for scoped in extracted.scopedURLs {
                if retainedPaths.insert(scoped.standardizedFileURL.path).inserted {
                    retainedExternalScopedURLs.append(scoped)
                }
            }
        }

        var merged = dbTracks
        var seenPaths = indexedPaths
        for track in extracted.tracks {
            let trackURL = URL(fileURLWithPath: track.filePath).standardizedFileURL
            let std = trackURL.path
            let res = trackURL.resolvingSymlinksInPath().standardizedFileURL.path
            if !seenPaths.contains(std) && !seenPaths.contains(res) {
                seenPaths.insert(std)
                seenPaths.insert(res)
                merged.append(track)
            }
        }

        merged.sort { $0.filePath.localizedStandardCompare($1.filePath) == .orderedAscending }
        return merged
    }

    func clearLibraryAndCache() {
        unstableRetryTask?.cancel()
        pendingFSEventsPaths.removeAll()
        needsFullRescan = false
        retryCountsByPath.removeAll()

        Task {
            await scanner.clearLibraryAndCache()
            
            await MainActor.run {
                libraryFolders.removeAll()
                cloudSources.removeAll()
                cloudErrorMessage = nil
                syncingCloudSourceId = nil
                UserDefaults.standard.removeObject(forKey: "libraryRootPaths")
                UserDefaults.standard.removeObject(forKey: "libraryBookmarks")
                cachedTracks = nil
                cachedTrackOffset = 0
                cachedHasMoreTracks = true
                cachedFolderPaths = nil
                albums.removeAll()
                artists.removeAll()
                quickPicks.removeAll()
                mostPlayedTracks.removeAll()
                mostPlayedAlbums.removeAll()
                mostPlayedArtists.removeAll()
                recentAlbums.removeAll()
                recentArtists.removeAll()
                totalTrackCount = 0
                totalTrackDuration = 0
                totalTrackSize = 0
                NotificationCenter.default.post(name: .libraryDidUpdate, object: nil)
            }
        }
    }

    private func observeScanner() {
        scanner.$isScanning
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] scanning in
                guard let self = self else { return }
                self.isScanning = scanning
                if !scanning {
                    self.scanningFolderPath = nil
                    self.cachedTracks = nil
                    self.cachedTrackOffset = 0
                    self.cachedHasMoreTracks = true
                    self.cachedFolderPaths = nil
                    self.loadAlbums()
                    NotificationCenter.default.post(name: .libraryDidUpdate, object: nil)
                    if !self.scanner.isPaused {
                        self.flushPendingFSEventsIfNeeded()
                    }
                }
            }
            .store(in: &scannerCancellables)

        scanner.$isPaused
            .receive(on: DispatchQueue.main)
            .assign(to: &$isScanPaused)

        scanner.$pauseReason
            .receive(on: DispatchQueue.main)
            .assign(to: &$scanPauseReason)

        scanner.$isCloudSafeActive
            .receive(on: DispatchQueue.main)
            .assign(to: &$isCloudSafeScanActive)

        scanner.$progress
            .receive(on: DispatchQueue.main)
            .assign(to: &$scanProgress)
    }
}

// MARK: -

enum SearchFilter: String, CaseIterable {
    case all = "All"
    case artist = "Artist"
    case album = "Album"
    case playlist = "Playlist"
    case songs = "Songs"
}

@MainActor
final class SearchViewModel: ObservableObject {
    @Published var query: String             = ""
    @Published var results: [TrackViewModel] = []
    @Published var albumResults: [AlbumViewModel] = []
    @Published var artistResults: [ArtistViewModel] = []
    @Published var playlistResults: [PlaylistViewModel] = []
    
    @Published var isSearching: Bool         = false
    @Published var selectedFilter: SearchFilter = .all {
        didSet {
            performSearch(query)
        }
    }
    
    var hasNoResults: Bool {
        results.isEmpty && albumResults.isEmpty && artistResults.isEmpty && playlistResults.isEmpty && !query.isEmpty && !isSearching
    }

    private let db: DatabasePool
    private var cancellables = Set<AnyCancellable>()
    private var artistRefreshTask: Task<Void, Never>?

    init(db: DatabasePool) {
        self.db = db

        $query
            .debounce(for: .milliseconds(150), scheduler: DispatchQueue.main)
            .removeDuplicates()
            .sink { [weak self] q in
                self?.performSearch(q)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .artistMetadataDidUpdate)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshArtistResults()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .libraryDidUpdate)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let trimmed = self.query.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty {
                    self.performSearch(self.query)
                }
            }
            .store(in: &cancellables)
    }

    private func refreshArtistResults() {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty,
              selectedFilter == .all || selectedFilter == .artist else {
            return
        }
        artistRefreshTask?.cancel()
        artistRefreshTask = Task { [weak self] in
            guard let self else { return }
            let db = self.db
            let updated = await Task.detached(priority: .userInitiated) {
                (try? db.searchArtists(query: trimmed)) ?? []
            }.value
            guard !Task.isCancelled,
                  self.query.trimmingCharacters(in: .whitespaces) == trimmed else {
                return
            }
            self.artistResults = updated
        }
    }

    private func performSearch(_ q: String) {
        let trimmed = q.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            results = []
            albumResults = []
            artistResults = []
            playlistResults = []
            return
        }
        isSearching = true
        Task {
            let filter = selectedFilter
            let result = await Task.detached(priority: .userInitiated) { [db] () -> (tracks: [TrackViewModel], albums: [AlbumViewModel], artists: [ArtistViewModel], playlists: [PlaylistViewModel]) in
                var tResults: [TrackViewModel] = []
                var alResults: [AlbumViewModel] = []
                var arResults: [ArtistViewModel] = []
                var pResults: [PlaylistViewModel] = []
                
                if filter == .all || filter == .songs {
                    tResults = (try? db.searchTracks(query: trimmed)) ?? []
                }
                if filter == .all || filter == .album {
                    alResults = (try? db.searchAlbums(query: trimmed)) ?? []
                }
                if filter == .all || filter == .artist {
                    arResults = (try? db.searchArtists(query: trimmed)) ?? []
                }
                if filter == .all || filter == .playlist {
                    // Playlists are managed separately in PlaylistManager, so we leave it empty here 
                    // and let the main thread handle it or we fetch it if we passed a reference.
                    // For now, let's keep it simple.
                }
                return (tResults, alResults, arResults, pResults)
            }.value
            
            // Re-fetch playlists on main thread as they are stored in AppEnvironment
            var pResults: [PlaylistViewModel] = []
            if selectedFilter == .all || selectedFilter == .playlist {
                let allPlaylists = AppEnvironment.shared.playlistManager.playlists
                pResults = allPlaylists.filter { $0.name.localizedCaseInsensitiveContains(trimmed) }
            }
            
            self.results = result.tracks
            self.albumResults = result.albums
            self.artistResults = result.artists
            self.playlistResults = pResults
            self.isSearching = false
        }
    }
}
class LibraryWatcher {
    static let shared = LibraryWatcher()

    private let queue = DispatchQueue(label: "com.ytsplayer.fsevents", qos: .utility)
    private var streamRef: FSEventStreamRef?
    private var isWatching: Bool = false
    private var watchedPaths: [String] = []

    /// Publisher that emits whenever relevant changes are detected in watched folders.
    let folderDidChange = PassthroughSubject<LibraryWatcherEvent, Never>()

    // Accessed exclusively on `queue`
    private var debounceWorkItem: DispatchWorkItem?
    private var pendingFlagsByPath: [String: FSEventStreamEventFlags] = [:]
    private var pendingNeedsFullRescan: Bool = false

    private init() {}

    static func watchablePaths(
        from folders: [URL],
        remoteDetector: (URL) -> Bool = { LibraryScanner.isRemoteOrCloudVolume($0) },
        reachabilityChecker: (URL) -> Bool = { (try? $0.checkResourceIsReachable()) == true }
    ) -> [String] {
        folders.compactMap { url -> String? in
            // Skip non-local / FUSE / cloud volumes (e.g. pCloud Drive, SMB, WebDAV) so FSEvents
            // mount/unmount or virtual-cache churn never floods or auto-hammers cloud mounts.
            if remoteDetector(url) {
                print("[LibraryWatcher] Skipping FSEvents watch on non-local/cloud mount: \(url.path)")
                return nil
            }
            // Safety check for unreachable volumes: FSEvents can crash or stall if unreachable
            guard reachabilityChecker(url) else {
                print("[LibraryWatcher] Skipping unreachable folder: \(url.path)")
                return nil
            }
            return url.path
        }
    }

    func startWatching(folders: [URL]) {
        let pathsToWatch = Self.watchablePaths(from: folders)

        queue.async { [weak self] in
            guard let self = self else { return }
            if self.isWatching && self.watchedPaths == pathsToWatch {
                return
            }

            self.stopWatchingOnQueue()
            guard !pathsToWatch.isEmpty else { return }

            let pathsArray = pathsToWatch.map { $0 as CFString } as CFArray
            var context = FSEventStreamContext(
                version: 0,
                info: Unmanaged.passUnretained(self).toOpaque(),
                retain: nil,
                release: nil,
                copyDescription: nil
            )

            let callback: FSEventStreamCallback = { (_, clientCallBackInfo, numEvents, eventPaths, eventFlags, _) in
                guard let clientInfo = clientCallBackInfo else { return }
                let watcher = Unmanaged<LibraryWatcher>.fromOpaque(clientInfo).takeUnretainedValue()
                guard let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] else { return }

                let count = min(numEvents, paths.count)
                var events: [(String, FSEventStreamEventFlags)] = []
                events.reserveCapacity(count)
                for index in 0..<count {
                    events.append((paths[index], eventFlags[index]))
                }
                watcher.handleRawEvents(events)
            }

            let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents)
            guard let stream = FSEventStreamCreate(
                kCFAllocatorDefault,
                callback,
                &context,
                pathsArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                1.0,
                flags
            ) else {
                print("[LibraryWatcher] Failed to create FSEventStream.")
                return
            }

            FSEventStreamSetDispatchQueue(stream, self.queue)
            if FSEventStreamStart(stream) {
                self.streamRef = stream
                self.watchedPaths = pathsToWatch
                self.isWatching = true
                print("[LibraryWatcher] Started watching \(pathsToWatch.count) folders.")
            } else {
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
                print("[LibraryWatcher] Failed to start FSEventStream.")
            }
        }
    }

    func stopWatching() {
        queue.async { [weak self] in
            self?.stopWatchingOnQueue()
        }
    }

    private func stopWatchingOnQueue() {
        dispatchPrecondition(condition: .onQueue(queue))
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        pendingFlagsByPath.removeAll()
        pendingNeedsFullRescan = false
        watchedPaths = []

        if let streamRef = streamRef {
            FSEventStreamStop(streamRef)
            FSEventStreamInvalidate(streamRef)
            FSEventStreamRelease(streamRef)
            self.streamRef = nil
            isWatching = false
            print("[LibraryWatcher] Stopped watching folders.")
        } else {
            isWatching = false
        }
    }

    private func handleRawEvents(_ events: [(String, FSEventStreamEventFlags)]) {
        dispatchPrecondition(condition: .onQueue(queue))

        let rescanMask = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs |
            kFSEventStreamEventFlagUserDropped |
            kFSEventStreamEventFlagKernelDropped |
            kFSEventStreamEventFlagRootChanged |
            kFSEventStreamEventFlagMount |
            kFSEventStreamEventFlagUnmount
        )
        let historyDoneFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone)
        let dirFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)

        var sawRelevantChange = false

        for (path, flags) in events {
            if (flags & historyDoneFlag) != 0 {
                continue
            }

            let url = URL(fileURLWithPath: path)

            if (flags & rescanMask) != 0 {
                // Ignore mount/unmount/root-changed rescan storms originating from cloud/remote drives.
                let isMountOrUnmount = (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount)) != 0
                if isMountOrUnmount || LibraryScanner.isRemoteOrCloudVolume(url) {
                    continue
                }
                pendingNeedsFullRescan = true
                sawRelevantChange = true
                continue
            }

            let lastComponent = url.lastPathComponent
            if lastComponent.hasPrefix(".") {
                continue
            }

            let isDir = (flags & dirFlag) != 0
            let ext = url.pathExtension.lowercased()
            if isDir || supportedAudioExtensions.contains(ext) || ext == "lrc" || ext.isEmpty {
                pendingFlagsByPath[path, default: 0] |= flags
                sawRelevantChange = true
            }
        }

        if sawRelevantChange {
            scheduleDebouncedEmit()
        }
    }

    private func scheduleDebouncedEmit() {
        dispatchPrecondition(condition: .onQueue(queue))
        debounceWorkItem?.cancel()

        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            let changes = self.pendingFlagsByPath.map { (path, flags) in
                LibraryWatcherChange(url: URL(fileURLWithPath: path), flags: flags)
            }
            let fullRescan = self.pendingNeedsFullRescan

            self.pendingFlagsByPath.removeAll()
            self.pendingNeedsFullRescan = false
            self.debounceWorkItem = nil

            guard fullRescan || !changes.isEmpty else { return }
            let event = LibraryWatcherEvent(changes: changes, needsFullRescan: fullRescan)
            DispatchQueue.main.async {
                self.folderDidChange.send(event)
            }
        }

        debounceWorkItem = workItem
        queue.asyncAfter(deadline: .now() + 1.5, execute: workItem)
    }
}
