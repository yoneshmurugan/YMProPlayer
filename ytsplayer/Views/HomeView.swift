// HomeView.swift
// ytsplayer

import SwiftUI
import AppKit
import GRDB

struct HomeView: View {
    @ObservedObject var libraryVM: LibraryViewModel
    let playbackVM: PlaybackViewModel

    var onSearchTapped: () -> Void
    var onProfileTapped: () -> Void
    var onNavigateToTab: ((AppTab) -> Void)? = nil

    // For navigating directly to album/artist from home
    @EnvironmentObject var heroState: HeroState
    @EnvironmentObject var playlistManager: PlaylistManager
    @EnvironmentObject var themeManager: ThemeManager
    @Environment(\.openWindow) var openWindow

    @State private var displayedQuickPicks: [TrackViewModel]
    @State private var reloadRotation: Double = 0
    @State private var isReloadingQuickPicks: Bool = false
    @State private var hasRequestedInitialLoad: Bool = false
    @State private var quickPicksRefreshTask: Task<Void, Never>?

    init(
        libraryVM: LibraryViewModel,
        playbackVM: PlaybackViewModel,
        onSearchTapped: @escaping () -> Void,
        onProfileTapped: @escaping () -> Void,
        onNavigateToTab: ((AppTab) -> Void)? = nil
    ) {
        self.libraryVM = libraryVM
        self.playbackVM = playbackVM
        self.onSearchTapped = onSearchTapped
        self.onProfileTapped = onProfileTapped
        self.onNavigateToTab = onNavigateToTab
        _displayedQuickPicks = State(initialValue: playbackVM.listenNowQuickPicksCache?.tracks ?? libraryVM.quickPicks)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 32) {
                // Header
                HStack {
                    Text("Listen Now")
                        .font(.system(size: 34, weight: .bold))
                        .foregroundStyle(.primary)

                    Spacer()

                    Button(action: onSearchTapped) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 20))
                            .foregroundStyle(.primary)
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .padding(.trailing, 16)
                }
                .padding(.horizontal, 20)
                .padding(.top, 24)

                if displayedQuickPicks.isEmpty && libraryVM.mostPlayedAlbums.isEmpty && libraryVM.mostPlayedArtists.isEmpty {
                    VStack(spacing: 16) {
                        Image(systemName: "music.note.house")
                            .font(.system(size: 64))
                            .foregroundStyle(themeManager.accentColor.color.opacity(0.8))
                        Text("No Music Library")
                            .font(.title2.bold())
                            .foregroundStyle(.primary)
                        Text("Open Settings -> Library, click + in Hierarchy,\nor drag and drop audio files or folders here.")
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.primary.opacity(0.6))
                            .font(.system(size: 14))

                        Button(action: onProfileTapped) {
                            Text("Select Music Folder")
                                .font(.system(size: 14, weight: .semibold))
                                .padding(.horizontal, 24)
                                .padding(.vertical, 10)
                                .background(themeManager.accentColor.color)
                                .foregroundStyle(.white)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        .padding(.top, 8)
                    }
                    .frame(maxWidth: .infinity, minHeight: 400)
                } else {
                    // 0. Continue Listening Hero Card
                    ContinueListeningHeroCard(
                        playbackVM: playbackVM,
                        libraryVM: libraryVM,
                        quickPicks: displayedQuickPicks
                    )
                    .padding(.horizontal, 20)

                    // 1. Quick Picks (3-row horizontal grid)
                    if !displayedQuickPicks.isEmpty {
                        VStack(alignment: .leading, spacing: 16) {
                            quickPicksHeader

                            HoverCarouselContainer(
                                itemIDs: displayedQuickPicks.map(\.id),
                                step: 3,
                                height: 200
                            ) {
                                LazyHGrid(rows: Array(repeating: GridItem(.fixed(60), spacing: 8), count: 3), spacing: 16) {
                                    ForEach(Array(displayedQuickPicks.enumerated()), id: \.element.id) { index, track in
                                        RecentTrackCell(
                                            track: track,
                                            playbackVM: playbackVM,
                                            onPlayNext: { playbackVM.playNext(track) },
                                            onEnqueue: { playbackVM.enqueue(track) }
                                        )
                                        .equatable()
                                        .frame(width: 320, height: 60)
                                        .id(track.id)
                                        .onTapGesture {
                                            playbackVM.play(track: track, queue: displayedQuickPicks, startIndex: index, context: .quickPicks)
                                        }
                                    }
                                }
                                .padding(.horizontal, 20)
                            }
                        }
                    }

                    // 2. Most Listened Albums
                    if !libraryVM.mostPlayedAlbums.isEmpty {
                        albumCarouselSection(
                            title: "Most Listened Albums",
                            albums: libraryVM.mostPlayedAlbums
                        )
                    }

                    // 3. Most Listened Artists
                    if !libraryVM.mostPlayedArtists.isEmpty {
                        artistCarouselSection(
                            title: "Most Listened Artists",
                            artists: libraryVM.mostPlayedArtists
                        )
                    }

                    // 4. Heavy Rotation (Songs)
                    if !libraryVM.mostPlayedTracks.isEmpty {
                        VStack(alignment: .leading, spacing: 16) {
                            sectionHeader(title: "Heavy Rotation") {
                                onNavigateToTab?(.tracks)
                            }

                            LazyVGrid(
                                columns: [GridItem(.flexible(), spacing: 16), GridItem(.flexible(), spacing: 16)],
                                spacing: 8
                            ) {
                                ForEach(0..<libraryVM.mostPlayedTracks.count, id: \.self) { index in
                                    let track = libraryVM.mostPlayedTracks[index]
                                    RecentTrackCell(
                                        track: track,
                                        playbackVM: playbackVM,
                                        onPlayNext: { playbackVM.playNext(track) },
                                        onEnqueue: { playbackVM.enqueue(track) }
                                    )
                                    .equatable()
                                    .frame(height: 60)
                                    .onTapGesture {
                                        playbackVM.play(track: track, queue: libraryVM.mostPlayedTracks, startIndex: index)
                                    }
                                }
                            }
                            .padding(.horizontal, 20)
                        }
                    }

                    // 5. Recently Added Albums
                    if !libraryVM.recentAlbums.isEmpty {
                        albumCarouselSection(
                            title: "Recently Added Albums",
                            albums: libraryVM.recentAlbums
                        )
                    }

                    // 6. Recently Added Artists
                    if !libraryVM.recentArtists.isEmpty {
                        artistCarouselSection(
                            title: "Recently Added Artists",
                            artists: libraryVM.recentArtists
                        )
                    }

                } // Close else block

                Spacer(minLength: 40)
            }
        }
        .onAppear {
            if let cache = playbackVM.listenNowQuickPicksCache, !cache.tracks.isEmpty,
               displayedQuickPicks.map(\.id) != cache.tracks.map(\.id) {
                displayedQuickPicks = cache.tracks
            }
            syncQuickPicksFromCache(forceReload: false)
            if libraryVM.mostPlayedAlbums.isEmpty && !libraryVM.isLoading && !hasRequestedInitialLoad {
                hasRequestedInitialLoad = true
                libraryVM.loadAlbums() // Loads everything
            }
        }
        .onDisappear {
            quickPicksRefreshTask?.cancel()
            quickPicksRefreshTask = nil
            isReloadingQuickPicks = false
        }
        .onChange(of: libraryVM.quickPicks) { _, newPicks in
            // Only adopt libraryVM.quickPicks when no Listen Now cache exists yet (initial launch)
            // or when library becomes empty; otherwise preserve the static cached Quick Picks.
            if playbackVM.listenNowQuickPicksCache == nil && !newPicks.isEmpty && displayedQuickPicks.isEmpty {
                let deduped = HomeViewQuickPicksHelper.deduplicate(newPicks)
                if libraryVM.totalTrackCount > 0 {
                    playbackVM.listenNowQuickPicksCache = ListenNowQuickPicksCache(
                        tracks: deduped,
                        totalTrackCount: libraryVM.totalTrackCount
                    )
                }
                displayedQuickPicks = deduped
            } else if newPicks.isEmpty && !displayedQuickPicks.isEmpty {
                syncQuickPicksFromCache(forceReload: false)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryDidUpdate)) { _ in
            syncQuickPicksFromCache(forceReload: false)
        }
    }

    private var quickPicksHeader: some View {
        HStack(spacing: 10) {
            SectionHeaderChevronButton(
                title: "Quick Picks",
                accentColor: themeManager.accentColor.color
            ) {
                onNavigateToTab?(.tracks)
            }

            Spacer()

            Button {
                reloadQuickPicks()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11.5, weight: .semibold))
                    .rotationEffect(.degrees(reloadRotation))
                    .frame(width: 24, height: 24)
                    .foregroundStyle(themeManager.accentColor.color)
                    .background(Circle().fill(themeManager.accentColor.color.opacity(0.12)))
                    .overlay(Circle().strokeBorder(themeManager.accentColor.color.opacity(0.28), lineWidth: 0.75))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .disabled(isReloadingQuickPicks)
            .help("Get new Quick Picks")
            .accessibilityLabel("Reload Quick Picks")
        }
        .padding(.horizontal, 20)
    }

    private func reloadQuickPicks() {
        guard !isReloadingQuickPicks else { return }
        withAnimation(.easeInOut(duration: 0.5)) {
            reloadRotation += 360
        }
        syncQuickPicksFromCache(forceReload: true)
    }

    private func syncQuickPicksFromCache(forceReload: Bool) {
        if forceReload {
            isReloadingQuickPicks = true
        }
        quickPicksRefreshTask?.cancel()

        let cachedSnapshot = playbackVM.listenNowQuickPicksCache
        let fallbackPicks = libraryVM.quickPicks
        let fallbackTotalCount = libraryVM.totalTrackCount
        let currentOrder = displayedQuickPicks.map(\.id)
        let excludingIds = Set(currentOrder.isEmpty ? (cachedSnapshot?.tracks.map(\.id) ?? []) : currentOrder)

        quickPicksRefreshTask = Task {
            let outcome = await Task.detached(priority: .userInitiated) { () -> HomeViewQuickPicksHelper.Outcome in
                let db = AppDatabase.shared
                let dbCount = (try? db.countAllTracks()) ?? 0
                guard dbCount > 0 else { return .cleared }

                if !forceReload,
                   let cache = cachedSnapshot,
                   !cache.tracks.isEmpty,
                   cache.totalTrackCount == dbCount {
                    if let validated = HomeViewQuickPicksHelper.validateAndRefreshFavorites(cached: cache.tracks, in: db) {
                        return .reuse(tracks: validated.tracks, totalTrackCount: dbCount, changed: validated.changed)
                    }
                }

                if !forceReload,
                   cachedSnapshot == nil,
                   !fallbackPicks.isEmpty,
                   fallbackTotalCount == dbCount {
                    let deduped = HomeViewQuickPicksHelper.deduplicate(fallbackPicks)
                    if let validated = HomeViewQuickPicksHelper.validateAndRefreshFavorites(cached: deduped, in: db) {
                        return .fetched(tracks: validated.tracks, totalTrackCount: dbCount, animate: false)
                    }
                }

                let picked = HomeViewQuickPicksHelper.fetchFresh(
                    from: db,
                    dbCount: dbCount,
                    excluding: forceReload ? excludingIds : [],
                    previousOrder: currentOrder
                )
                return .fetched(tracks: picked, totalTrackCount: dbCount, animate: forceReload)
            }.value

            guard !Task.isCancelled else { return }

            switch outcome {
            case .cleared:
                playbackVM.listenNowQuickPicksCache = nil
                if !displayedQuickPicks.isEmpty {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        displayedQuickPicks = []
                    }
                }
            case .reuse(let tracks, let totalTrackCount, let changed):
                if changed || playbackVM.listenNowQuickPicksCache?.totalTrackCount != totalTrackCount {
                    playbackVM.listenNowQuickPicksCache = ListenNowQuickPicksCache(
                        tracks: tracks,
                        totalTrackCount: totalTrackCount
                    )
                }
                if changed || displayedQuickPicks.map(\.id) != tracks.map(\.id) {
                    displayedQuickPicks = tracks
                }
            case .fetched(let tracks, let totalTrackCount, let animate):
                playbackVM.listenNowQuickPicksCache = ListenNowQuickPicksCache(
                    tracks: tracks,
                    totalTrackCount: totalTrackCount
                )
                if animate {
                    withAnimation(.easeInOut(duration: 0.24)) {
                        displayedQuickPicks = tracks
                    }
                } else {
                    displayedQuickPicks = tracks
                }
            }

            if forceReload {
                isReloadingQuickPicks = false
            }
        }
    }

    private func albumCarouselSection(title: String, albums: [AlbumViewModel]) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            sectionHeader(title: title) {
                onNavigateToTab?(.albums)
            }

            HoverCarouselContainer(
                itemIDs: albums.map(\.id),
                step: 2,
                height: 256
            ) {
                LazyHStack(alignment: .top, spacing: 20) {
                    ForEach(albums) { album in
                        AlbumCard(
                            album: album,
                            isSelected: heroState.selectedAlbum?.id == album.id
                        )
                        .frame(width: 180)
                        .id(album.id)
                        .onTapGesture {
                            withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) {
                                heroState.selectedAlbum = album
                            }
                        }
                        .contextMenu {
                            AlbumContextMenuHome(
                                album: album,
                                libraryVM: libraryVM,
                                playbackVM: playbackVM
                            )
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 6)
            }
        }
    }

    private func artistCarouselSection(title: String, artists: [ArtistViewModel]) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            sectionHeader(title: title) {
                onNavigateToTab?(.artists)
            }

            HoverCarouselContainer(
                itemIDs: artists.map(\.id),
                step: 3,
                height: 204
            ) {
                LazyHStack(alignment: .top, spacing: 24) {
                    ForEach(artists) { artist in
                        ArtistCard(
                            artist: artist,
                            isSelected: heroState.selectedArtist?.id == artist.id,
                            accentColor: themeManager.accentColor.color,
                            onPlayAll: {
                                let tracks = libraryVM.fetchTracks(for: artist)
                                if let first = tracks.first {
                                    playbackVM.play(track: first, queue: tracks, startIndex: 0)
                                }
                            }
                        )
                        .frame(width: 140)
                        .id(artist.id)
                        .onTapGesture {
                            withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) {
                                heroState.selectedArtist = artist
                            }
                        }
                        .contextMenu {
                            ArtistContextMenuHome(
                                artist: artist,
                                libraryVM: libraryVM,
                                playbackVM: playbackVM
                            )
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 6)
            }
        }
    }

    private func sectionHeader(title: String, action: (() -> Void)? = nil) -> some View {
        HStack {
            if let action = action {
                SectionHeaderChevronButton(
                    title: title,
                    accentColor: themeManager.accentColor.color,
                    action: action
                )
            } else {
                Text(title)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.primary)
            }
            Spacer()
        }
        .padding(.horizontal, 20)
    }

}

private struct SectionHeaderChevronButton: View {
    let title: String
    let accentColor: Color
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.primary.opacity(isHovered ? 0.82 : 1.0))
                Image(systemName: "chevron.right")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(isHovered ? accentColor : .primary.opacity(0.45))
                    .offset(x: isHovered ? 2 : 0)
            }
            .contentShape(Rectangle())
            .animation(.easeOut(duration: 0.14), value: isHovered)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { isHovered = $0 }
        .help("See all \(title)")
    }
}

// MARK: - HomeView Quick Picks & Finder Helpers

private enum HomeViewQuickPicksHelper {
    enum Outcome {
        case cleared
        case reuse(tracks: [TrackViewModel], totalTrackCount: Int, changed: Bool)
        case fetched(tracks: [TrackViewModel], totalTrackCount: Int, animate: Bool)
    }

    static func deduplicate(_ tracks: [TrackViewModel]) -> [TrackViewModel] {
        var seen = Set<Int64>()
        seen.reserveCapacity(tracks.count)
        return tracks.filter { seen.insert($0.id).inserted }
    }

    static func validateAndRefreshFavorites(
        cached: [TrackViewModel],
        in db: DatabasePool
    ) -> (tracks: [TrackViewModel], changed: Bool)? {
        let deduped = deduplicate(cached)
        let ids = deduped.map(\.id)
        guard !ids.isEmpty else { return nil }

        let favoritesById: [Int64: Bool]? = try? db.read { db in
            let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT id, isFavorite FROM tracks WHERE id IN (\(placeholders))",
                arguments: StatementArguments(ids)
            )
            var map: [Int64: Bool] = [:]
            map.reserveCapacity(rows.count)
            for row in rows {
                if let id: Int64 = row["id"] {
                    let isFav: Bool = row["isFavorite"] ?? false
                    map[id] = isFav
                }
            }
            return map
        }

        guard let favoritesById, favoritesById.count == deduped.count else {
            return nil
        }

        var changed = deduped.count != cached.count
        var updated = deduped
        for index in updated.indices {
            let id = updated[index].id
            if let latestFav = favoritesById[id], updated[index].isFavorite != latestFav {
                updated[index].isFavorite = latestFav
                changed = true
            }
        }
        return (updated, changed)
    }

    static func fetchFresh(
        from db: DatabasePool,
        dbCount: Int,
        excluding: Set<Int64>,
        previousOrder: [Int64],
        targetCount: Int = 15
    ) -> [TrackViewModel] {
        let desiredCount = min(targetCount, dbCount)
        let poolLimit = min(dbCount, max(targetCount * 3, 45))
        let pool = deduplicate((try? db.fetchQuickPicks(limit: poolLimit)) ?? [])
        guard !pool.isEmpty else { return [] }

        var chosen: [TrackViewModel]
        if excluding.isEmpty {
            chosen = Array(pool.prefix(desiredCount))
        } else {
            let preferred = pool.filter { !excluding.contains($0.id) }
            let fallback = pool.filter { excluding.contains($0.id) }
            chosen = Array((preferred + fallback).prefix(desiredCount))
        }

        if chosen.count > 1 && chosen.map(\.id) == previousOrder {
            chosen.shuffle()
        }
        return chosen
    }
}

private enum HomeViewFinderResolver {
    static func showFirstTrackInFinder(forAlbumId albumId: Int64) {
        Task {
            let path = await Task.detached(priority: .userInitiated) { () -> String? in
                try? AppDatabase.shared.read { db in
                    try String.fetchOne(db, sql: """
                        SELECT tracks.filePath
                        FROM tracks
                        WHERE tracks.albumId IN (
                            SELECT a.id FROM albums a
                            WHERE a.title COLLATE NOCASE = (SELECT title FROM albums WHERE id = ?)
                        )
                        ORDER BY tracks.discNumber, tracks.trackNumber, tracks.title COLLATE NOCASE
                        LIMIT 1
                    """, arguments: [albumId])
                }
            }.value
            if let path, !path.isEmpty {
                await MainActor.run {
                    PlaybackViewModel.showInFinder(path: path)
                }
            }
        }
    }

    static func showFirstTrackInFinder(forArtistId artistId: Int64) {
        Task {
            let path = await Task.detached(priority: .userInitiated) { () -> String? in
                try? AppDatabase.shared.read { db in
                    try String.fetchOne(db, sql: """
                        SELECT tracks.filePath
                        FROM tracks
                        LEFT JOIN albums ON albums.id = tracks.albumId
                        WHERE tracks.artistId = ?
                        ORDER BY albums.year DESC, albums.title COLLATE NOCASE, tracks.discNumber, tracks.trackNumber
                        LIMIT 1
                    """, arguments: [artistId])
                }
            }.value
            if let path, !path.isEmpty {
                await MainActor.run {
                    PlaybackViewModel.showInFinder(path: path)
                }
            }
        }
    }

    static func navigateToArtist(for album: AlbumViewModel, playbackVM: PlaybackViewModel) {
        let albumId = album.id
        let artistName = album.artistName?.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            let artist = await Task.detached(priority: .userInitiated) { () -> ArtistViewModel? in
                let db = AppDatabase.shared
                let artistId: Int64? = try? db.read { db in
                    if let id = try Int64.fetchOne(db, sql: """
                        SELECT tracks.artistId
                        FROM tracks
                        WHERE tracks.albumId IN (
                            SELECT a.id FROM albums a
                            WHERE a.title COLLATE NOCASE = (SELECT title FROM albums WHERE id = ?)
                        )
                        AND tracks.artistId IS NOT NULL
                        LIMIT 1
                    """, arguments: [albumId]) {
                        return id
                    }
                    if let artistName, !artistName.isEmpty {
                        return try Int64.fetchOne(db, sql: """
                            SELECT id FROM artists
                            WHERE name COLLATE NOCASE = ?
                            LIMIT 1
                        """, arguments: [artistName])
                    }
                    return nil
                }
                guard let artistId else { return nil }
                return try? db.fetchArtist(byId: artistId)
            }.value
            if let artist {
                await MainActor.run {
                    playbackVM.navigateToArtist(artist)
                }
            }
        }
    }
}

// MARK: - Continue Listening Hero Card

private struct ContinueListeningHeroCard: View {
    @ObservedObject var playbackVM: PlaybackViewModel
    @ObservedObject var libraryVM: LibraryViewModel
    let quickPicks: [TrackViewModel]

    @EnvironmentObject var heroState: HeroState
    @EnvironmentObject var themeManager: ThemeManager

    private var activeTrack: TrackViewModel? {
        playbackVM.currentTrack
    }

    private var fallbackAlbum: AlbumViewModel? {
        libraryVM.mostPlayedAlbums.first ?? libraryVM.recentAlbums.first
    }

    private var artworkPath: String? {
        activeTrack?.albumArtworkPath ?? fallbackAlbum?.artworkCachePath
    }

    var body: some View {
        if activeTrack != nil || fallbackAlbum != nil {
            HStack(spacing: 16) {
                artworkView
                    .frame(width: 96, height: 96)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.black)
                            .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
                    )
                    .contentShape(Rectangle())
                    .onTapGesture { openFallbackAlbumIfIdle() }

                VStack(alignment: .leading, spacing: 6) {
                    Text(eyebrowText)
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .tracking(0.8)
                        .foregroundStyle(themeManager.accentColor.color)

                    Text(titleText)
                        .font(.system(size: 18, weight: .bold, design: .rounded))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Text(subtitleText)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    HStack(spacing: 6) {
                        formatBadges
                    }
                    .padding(.top, 2)
                }
                .contentShape(Rectangle())
                .onTapGesture { openFallbackAlbumIfIdle() }

                Spacer(minLength: 12)

                HStack(spacing: 10) {
                    Button(action: primaryAction) {
                        Label(primaryButtonTitle, systemImage: primaryButtonIcon)
                            .font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(themeManager.accentColor.color, in: Capsule())
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .focusable(false)

                    Button(action: shuffleAction) {
                        Label("Shuffle", systemImage: "shuffle")
                            .font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Color.primary.opacity(0.08), in: Capsule())
                            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.15), lineWidth: 1))
                            .foregroundStyle(.primary)
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                }
            }
            .padding(16)
            .background {
                HeroBlurredBackdrop(
                    artworkPath: artworkPath,
                    accentColor: themeManager.accentColor.color
                )
                .equatable()
            }
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
            )
            .contextMenu {
                if let track = activeTrack {
                    Button {
                        playbackVM.playNext(track)
                    } label: {
                        Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward")
                    }
                    Button {
                        playbackVM.enqueue(track)
                    } label: {
                        Label("Add to Queue", systemImage: "text.append")
                    }
                    AddToPlaylistMenu { [track.id] }
                    Divider()
                    Button {
                        playbackVM.toggleFavorite(for: track)
                    } label: {
                        Label(
                            track.isFavorite ? "Undo Favorite" : "Favorite",
                            systemImage: track.isFavorite ? "heart.slash" : "heart"
                        )
                    }
                    Button {
                        playbackVM.openGetInfo(for: track)
                    } label: {
                        Label("Get Info", systemImage: "info.circle")
                    }
                    Button {
                        playbackVM.navigateToAlbum(for: track)
                    } label: {
                        Label("Go to Album", systemImage: "square.stack")
                    }
                    Button {
                        playbackVM.navigateToArtist(for: track)
                    } label: {
                        Label("Go to Artist", systemImage: "music.mic")
                    }
                    Divider()
                    Button {
                        playbackVM.copyTrackInfo(track)
                    } label: {
                        Label("Copy Info", systemImage: "doc.on.doc")
                    }
                    Button {
                        PlaybackViewModel.showInFinder(path: track.filePath)
                    } label: {
                        Label("Show in Finder", systemImage: "folder")
                    }
                } else if let album = fallbackAlbum {
                    AlbumContextMenuHome(
                        album: album,
                        libraryVM: libraryVM,
                        playbackVM: playbackVM
                    )
                }
            }
        }
    }

    private var eyebrowText: String {
        if activeTrack != nil {
            return playbackVM.isPlaying ? "NOW PLAYING" : "CONTINUE LISTENING"
        }
        return libraryVM.mostPlayedAlbums.first != nil ? "MOST LISTENED" : "RECENTLY ADDED"
    }

    private var titleText: String {
        activeTrack?.title ?? fallbackAlbum?.title ?? ""
    }

    private var subtitleText: String {
        if let track = activeTrack {
            let parts = [track.artistName, track.albumTitle].compactMap { $0 }.filter { !$0.isEmpty }
            return parts.isEmpty ? "Unknown Artist" : parts.joined(separator: " • ")
        }
        if let album = fallbackAlbum {
            let parts = [album.artistName, album.year.map(String.init)].compactMap { $0 }.filter { !$0.isEmpty }
            return parts.isEmpty ? "Unknown Artist" : parts.joined(separator: " • ")
        }
        return ""
    }

    private var primaryButtonTitle: String {
        if activeTrack != nil {
            return playbackVM.isPlaying ? "Pause" : "Resume"
        }
        return "Play"
    }

    private var primaryButtonIcon: String {
        if activeTrack != nil {
            return playbackVM.isPlaying ? "pause.fill" : "play.fill"
        }
        return "play.fill"
    }

    @ViewBuilder
    private var formatBadges: some View {
        if let track = activeTrack {
            let ext = (track.filePath as NSString).pathExtension.uppercased()
            if MultichannelBadgeHelper.isMultichannel(track) {
                DolbyDoubleDLogo()
                    .fill(Color.primary.opacity(0.88))
                    .frame(width: 20, height: 9.5)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3.5)
                    .background(Capsule().fill(Color.primary.opacity(0.08)))
                    .overlay(Capsule().stroke(Color.primary.opacity(0.18), lineWidth: 0.5))
                if track.isAtmosJOC {
                    heroBadge("Atmos", accent: MultichannelBadgeHelper.atmosGold)
                }
                if !ext.isEmpty {
                    heroBadge(ext)
                }
            } else {
                let sr = playbackVM.currentSampleRate > 0 ? playbackVM.currentSampleRate : track.sampleRate
                let bd = playbackVM.currentBitDepth > 0 ? playbackVM.currentBitDepth : track.bitDepth
                let isHiRes = bd >= 24 || sr >= 96000

                if isHiRes {
                    heroBadge("Hi-Res", accent: Color(red: 0.9, green: 0.75, blue: 0.2))
                }
                if !ext.isEmpty {
                    heroBadge(ext)
                }
                if sr > 0 && bd > 0 {
                    heroBadge("\(bd)-bit · \(sr / 1000)kHz")
                } else if sr > 0 {
                    heroBadge("\(sr / 1000)kHz")
                }
            }
        } else if let album = fallbackAlbum {
            if album.hasDolby {
                DolbyMarkChip(height: 16)
            }
            if album.isHiRes {
                heroBadge("Hi-Res", accent: Color(red: 0.9, green: 0.75, blue: 0.2))
            }
            heroBadge("\(album.trackCount) track\(album.trackCount == 1 ? "" : "s")")
        }
    }

    private func heroBadge(_ text: String, accent: Color = .primary) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .semibold, design: .rounded))
            .textCase(.uppercase)
            .tracking(0.5)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .foregroundStyle(accent.opacity(0.9))
            .background(Capsule().stroke(accent.opacity(0.3), lineWidth: 1))
    }

    @ViewBuilder
    private var artworkView: some View {
        if let path = artworkPath,
           let cacheDir = ImageDownsampler.artworkCacheDirectory() {
            CachedAsyncImage(url: cacheDir.appendingPathComponent(path)) {
                artworkPlaceholder
            }
            .scaledToFill()
        } else {
            artworkPlaceholder
        }
    }

    private var artworkPlaceholder: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(
                LinearGradient(
                    colors: [themeManager.accentColor.color.opacity(0.35), Color.primary.opacity(0.08)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .overlay(
                Image(systemName: "music.note")
                    .font(.system(size: 28))
                    .foregroundStyle(.primary.opacity(0.45))
            )
    }

    private func openFallbackAlbumIfIdle() {
        guard activeTrack == nil, let album = fallbackAlbum else { return }
        withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) {
            heroState.selectedAlbum = album
        }
    }

    private func primaryAction() {
        if activeTrack != nil {
            playbackVM.togglePlayPause()
        } else if let album = fallbackAlbum {
            let tracks = libraryVM.fetchTracks(for: album)
            if let first = tracks.first {
                playbackVM.play(track: first, queue: tracks, startIndex: 0, context: .album(albumId: album.id))
            }
        }
    }

    private func shuffleAction() {
        if let track = activeTrack {
            let pool = playbackVM.queue.count > 1
                ? playbackVM.queue.map { $0.track }
                : (!quickPicks.isEmpty ? quickPicks : libraryVM.mostPlayedTracks)
            playbackVM.playShuffled(tracks: pool.isEmpty ? [track] : pool)
        } else if let album = fallbackAlbum {
            let tracks = libraryVM.fetchTracks(for: album)
            playbackVM.playShuffled(tracks: tracks)
        }
    }
}

// MARK: - Hero Blurred Backdrop

private struct HeroBlurredBackdrop: View, Equatable {
    let artworkPath: String?
    let accentColor: Color

    var body: some View {
        ZStack {
            if let path = artworkPath,
               let cacheDir = ImageDownsampler.artworkCacheDirectory() {
                Color.clear
                    .overlay {
                        CachedAsyncImage(url: cacheDir.appendingPathComponent(path)) {
                            Color.clear
                        }
                        .scaledToFill()
                    }
                    .clipped()
                    .blur(radius: 36)
                    .opacity(0.32)
            }
            LinearGradient(
                colors: [
                    accentColor.opacity(0.2),
                    Color.primary.opacity(0.05)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
        .background(Color(NSColor.controlBackgroundColor).opacity(0.35))
        .drawingGroup()
    }
}

// MARK: - Vertical Scroll Forwarding Host

/// NSHostingView subclass that opts into AppKit vertical scroll forwarding so
/// nested horizontal carousels pass vertical trackpad gestures up to Listen Now.
private final class VerticalScrollForwardingHostingView<Content: View>: NSHostingView<Content> {
    override func wantsForwardedScrollEvents(for axis: NSEvent.GestureAxis) -> Bool {
        axis == .vertical
    }
}

private struct VerticalScrollForwardingBox<Content: View>: NSViewRepresentable {
    let height: CGFloat
    let content: Content

    init(height: CGFloat, @ViewBuilder content: () -> Content) {
        self.height = height
        self.content = content()
    }

    func makeNSView(context: Context) -> VerticalScrollForwardingHostingView<Content> {
        let view = VerticalScrollForwardingHostingView(rootView: content)
        view.sizingOptions = []
        return view
    }

    func updateNSView(_ nsView: VerticalScrollForwardingHostingView<Content>, context: Context) {
        nsView.rootView = content
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: VerticalScrollForwardingHostingView<Content>, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? nsView.fittingSize.width, height: height)
    }
}

// MARK: - Open Playlist Editor Environment Bridge

private struct OpenPlaylistEditorKey: EnvironmentKey {
    static let defaultValue: ((Int64) -> Void)? = nil
}

private extension EnvironmentValues {
    var openPlaylistEditor: ((Int64) -> Void)? {
        get { self[OpenPlaylistEditorKey.self] }
        set { self[OpenPlaylistEditorKey.self] = newValue }
    }
}

// MARK: - Hover Carousel Container

private struct HoverCarouselContainer<ID: Hashable, Content: View>: View {
    let itemIDs: [ID]
    let step: Int
    let height: CGFloat
    @ViewBuilder let content: () -> Content

    @EnvironmentObject private var heroState: HeroState
    @EnvironmentObject private var playlistManager: PlaylistManager
    @EnvironmentObject private var themeManager: ThemeManager
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VerticalScrollForwardingBox(height: height) {
            CarouselBodyView(itemIDs: itemIDs, step: step, content: content)
                .environmentObject(heroState)
                .environmentObject(playlistManager)
                .environmentObject(themeManager)
                .environment(\.openPlaylistEditor) { id in
                    openWindow(id: "PlaylistEditor", value: id)
                }
        }
        .frame(height: height)
    }
}

private struct CarouselBodyView<ID: Hashable, Content: View>: View {
    let itemIDs: [ID]
    let step: Int
    @ViewBuilder let content: () -> Content

    @State private var isHovered = false
    @State private var currentIndex = 0

    var body: some View {
        ScrollViewReader { proxy in
            ZStack {
                ScrollView(.horizontal, showsIndicators: false) {
                    content()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if itemIDs.count > 1 {
                    HStack {
                        chevronButton(systemName: "chevron.left") {
                            let prev = max(0, currentIndex - step)
                            currentIndex = prev
                            withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
                                proxy.scrollTo(itemIDs[prev], anchor: .leading)
                            }
                        }

                        Spacer()

                        chevronButton(systemName: "chevron.right") {
                            let clamped = min(currentIndex, itemIDs.count - 1)
                            let next = min(itemIDs.count - 1, clamped + step)
                            currentIndex = next
                            withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
                                proxy.scrollTo(itemIDs[next], anchor: .leading)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .opacity(isHovered ? 1 : 0)
                    .allowsHitTesting(isHovered)
                    .animation(.easeInOut(duration: 0.12), value: isHovered)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onHover { hovering in
                isHovered = hovering
            }
            .onChange(of: itemIDs.count) { _, newCount in
                if newCount == 0 {
                    currentIndex = 0
                } else if currentIndex >= newCount {
                    currentIndex = newCount - 1
                }
            }
        }
    }

    private func chevronButton(systemName: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(Color.black.opacity(0.72), in: Circle())
                .overlay(Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .focusable(false)
    }
}

// MARK: - Album Context Menu Home

struct AlbumContextMenuHome: View {
    let album: AlbumViewModel
    @ObservedObject var libraryVM: LibraryViewModel
    let playbackVM: PlaybackViewModel

    @EnvironmentObject var playlistManager: PlaylistManager
    @Environment(\.openWindow) var openWindow

    var body: some View {
        Button("Play") {
            let tracks = libraryVM.fetchTracks(for: album)
            if let first = tracks.first {
                playbackVM.play(track: first, queue: tracks, startIndex: 0, context: .album(albumId: album.id))
            }
        }
        Button("Shuffle Play") {
            let tracks = libraryVM.fetchTracks(for: album)
            playbackVM.playShuffled(tracks: tracks)
        }
        Divider()
        Button("Play Next") {
            let tracks = libraryVM.fetchTracks(for: album)
            for track in tracks.reversed() {
                playbackVM.playNext(track)
            }
        }
        Button("Add to Queue") {
            let tracks = libraryVM.fetchTracks(for: album)
            for track in tracks {
                playbackVM.enqueue(track)
            }
        }
        Divider()
        AddToPlaylistMenu {
            libraryVM.fetchTracks(for: album).map(\.id)
        }
        Divider()
        Button {
            _ = libraryVM.toggleAlbumFavorite(album)
        } label: {
            Label(
                album.isFavorite ? "Undo Favorite Album" : "Favorite Album",
                systemImage: album.isFavorite ? "heart.slash" : "heart"
            )
        }
        Button {
            HomeViewFinderResolver.navigateToArtist(for: album, playbackVM: playbackVM)
        } label: {
            Label("Go to Artist", systemImage: "music.mic")
        }
        Divider()
        Button {
            HomeViewFinderResolver.showFirstTrackInFinder(forAlbumId: album.id)
        } label: {
            Label("Show in Finder", systemImage: "folder")
        }
    }
}

private struct ArtistContextMenuHome: View {
    let artist: ArtistViewModel
    @ObservedObject var libraryVM: LibraryViewModel
    let playbackVM: PlaybackViewModel

    var body: some View {
        Button("Play All") {
            let tracks = libraryVM.fetchTracks(for: artist)
            if let first = tracks.first {
                playbackVM.play(track: first, queue: tracks, startIndex: 0)
            }
        }
        Button("Shuffle Play") {
            let tracks = libraryVM.fetchTracks(for: artist)
            playbackVM.playShuffled(tracks: tracks)
        }
        Divider()
        Button("Play Next") {
            let tracks = libraryVM.fetchTracks(for: artist)
            for track in tracks.reversed() {
                playbackVM.playNext(track)
            }
        }
        Button("Add to Queue") {
            let tracks = libraryVM.fetchTracks(for: artist)
            for track in tracks {
                playbackVM.enqueue(track)
            }
        }
        Divider()
        Button("Refresh Photo & Bio") {
            let artistId = artist.id
            Task {
                _ = await ArtistMetadataService.shared.enrichArtistIfNeeded(artistId: artistId, force: true)
            }
        }
        Button("Use Song Album Art") {
            let artistId = artist.id
            Task {
                try? await ArtistMetadataService.shared.revertToSongAlbumArt(forArtistId: artistId)
            }
        }
        Divider()
        Button {
            HomeViewFinderResolver.showFirstTrackInFinder(forArtistId: artist.id)
        } label: {
            Label("Show in Finder", systemImage: "folder")
        }
    }
}

private struct AddToPlaylistMenu: View {
    let trackIdsProvider: () -> [Int64]

    @EnvironmentObject var playlistManager: PlaylistManager
    @Environment(\.openWindow) var openWindow
    @Environment(\.openPlaylistEditor) var openPlaylistEditor

    private func openEditor(for playlistId: Int64) {
        if let openPlaylistEditor {
            openPlaylistEditor(playlistId)
        } else {
            openWindow(id: "PlaylistEditor", value: playlistId)
        }
    }

    var body: some View {
        Menu("Add to Playlist") {
            Button("New Playlist...") {
                if let id = playlistManager.createPlaylist(name: "New Playlist") {
                    playlistManager.addTracks(to: id, trackIds: trackIdsProvider())
                    openEditor(for: id)
                }
            }
            let manualPlaylists = playlistManager.playlists.filter { !$0.isSmart }
            if !manualPlaylists.isEmpty {
                Divider()
                ForEach(manualPlaylists) { playlist in
                    Button(playlist.name) {
                        playlistManager.addTracks(to: playlist.id, trackIds: trackIdsProvider())
                        openEditor(for: playlist.id)
                    }
                }
            }
        }
    }
}

struct RecentTrackCell: View, Equatable {
    let track: TrackViewModel
    var playbackVM: PlaybackViewModel? = nil
    var onPlayNext: (() -> Void)? = nil
    var onEnqueue: (() -> Void)? = nil

    static func == (lhs: RecentTrackCell, rhs: RecentTrackCell) -> Bool {
        lhs.track.id == rhs.track.id &&
        lhs.track.filePath == rhs.track.filePath &&
        lhs.track.title == rhs.track.title &&
        lhs.track.artistName == rhs.track.artistName &&
        lhs.track.albumArtworkPath == rhs.track.albumArtworkPath &&
        lhs.track.isFavorite == rhs.track.isFavorite &&
        lhs.track.channels == rhs.track.channels &&
        lhs.track.codecName == rhs.track.codecName &&
        lhs.track.isAtmosJOC == rhs.track.isAtmosJOC
    }

    @State private var isHovered = false
    @State private var isFavoriteLocal: Bool

    @EnvironmentObject var playlistManager: PlaylistManager
    @Environment(\.openWindow) var openWindow
    @Environment(\.openPlaylistEditor) var openPlaylistEditor

    init(
        track: TrackViewModel,
        playbackVM: PlaybackViewModel? = nil,
        onPlayNext: (() -> Void)? = nil,
        onEnqueue: (() -> Void)? = nil
    ) {
        self.track = track
        self.playbackVM = playbackVM
        self.onPlayNext = onPlayNext
        self.onEnqueue = onEnqueue
        _isFavoriteLocal = State(initialValue: track.isFavorite)
    }

    var body: some View {
        HStack(spacing: 12) {
            // Artwork
            Group {
                if let path = track.albumArtworkPath,
                   let cacheDir = ImageDownsampler.artworkCacheDirectory() {
                    let url = cacheDir.appendingPathComponent(path)
                    CachedAsyncImage(url: url) {
                        Color.primary.opacity(0.1)
                    }
                    .scaledToFill()
                } else {
                    Color.primary.opacity(0.1)
                }
            }
            .frame(width: 48, height: 48)
            .clipShape(RoundedRectangle(cornerRadius: 6))

            // Text
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Text(track.title)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if MultichannelBadgeHelper.isMultichannel(track) {
                        DolbyInlineIcon(height: 8, color: .primary.opacity(0.65))
                    }
                }
                Text(track.artistName ?? "Unknown Artist")
                    .font(.system(size: 12))
                    .foregroundStyle(.primary.opacity(0.5))
                    .lineLimit(1)
            }

            Spacer()

            Button(action: presentTrackMenu) {
                Image(systemName: "ellipsis")
                    .foregroundStyle(.primary.opacity(0.6))
                    .rotationEffect(.degrees(90))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .opacity(isHovered ? 1 : 0)
            .allowsHitTesting(isHovered)
        }
        .padding(6)
        .background(isHovered ? Color.primary.opacity(0.1) : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .onHover { h in isHovered = h }
        .onChange(of: track.isFavorite) { _, newValue in
            isFavoriteLocal = newValue
        }
        .draggable(TrackDropPayload(trackIds: [track.id]))
        .contextMenu {
            trackMenuItems
        }
    }

    private func handleToggleFavorite() {
        if let playbackVM {
            var current = track
            current.isFavorite = isFavoriteLocal
            playbackVM.toggleFavorite(for: current)
            isFavoriteLocal.toggle()
        } else if let isFav = try? playlistManager.toggleFavorite(forTrackId: track.id) {
            isFavoriteLocal = isFav
            NotificationCenter.default.post(name: .libraryDidUpdate, object: nil)
        }
    }

    /// Builds and displays the contextual track NSMenu only on explicit click so scrolling
    /// over track rows never allocates AppKit NSPopUpButton controls mid-frame.
    private func presentTrackMenu() {
        let menu = NSMenu()
        let playNextItem = ClosureMenuItem(title: "Play Next") {
            onPlayNext?()
        }
        playNextItem.image = NSImage(systemSymbolName: "text.line.first.and.arrowtriangle.forward", accessibilityDescription: "Play Next")
        menu.addItem(playNextItem)

        let addToQueueItem = ClosureMenuItem(title: "Add to Queue") {
            onEnqueue?()
        }
        addToQueueItem.image = NSImage(systemSymbolName: "text.append", accessibilityDescription: "Add to Queue")
        menu.addItem(addToQueueItem)

        let openEditor: (Int64) -> Void = { playlistId in
            if let openPlaylistEditor {
                openPlaylistEditor(playlistId)
            } else {
                openWindow(id: "PlaylistEditor", value: playlistId)
            }
        }

        let playlistSubmenu = NSMenu()
        playlistSubmenu.addItem(ClosureMenuItem(title: "New Playlist...") {
            if let id = playlistManager.createPlaylist(name: "New Playlist") {
                playlistManager.addTracks(to: id, trackIds: [track.id])
                openEditor(id)
            }
        })
        let manualPlaylists = playlistManager.playlists.filter { !$0.isSmart }
        if !manualPlaylists.isEmpty {
            playlistSubmenu.addItem(.separator())
            for playlist in manualPlaylists {
                playlistSubmenu.addItem(ClosureMenuItem(title: playlist.name) {
                    playlistManager.addTracks(to: playlist.id, trackIds: [track.id])
                    openEditor(playlist.id)
                })
            }
        }
        let addToPlaylistItem = NSMenuItem(title: "Add to Playlist", action: nil, keyEquivalent: "")
        addToPlaylistItem.image = NSImage(systemSymbolName: "text.badge.plus", accessibilityDescription: "Add to Playlist")
        addToPlaylistItem.submenu = playlistSubmenu
        menu.addItem(addToPlaylistItem)

        menu.addItem(.separator())

        let favTitle = isFavoriteLocal ? "Undo Favorite" : "Favorite"
        let favItem = ClosureMenuItem(title: favTitle) {
            handleToggleFavorite()
        }
        favItem.image = NSImage(
            systemSymbolName: isFavoriteLocal ? "heart.slash" : "heart",
            accessibilityDescription: favTitle
        )
        menu.addItem(favItem)

        if let playbackVM {
            let getInfoItem = ClosureMenuItem(title: "Get Info") {
                playbackVM.openGetInfo(for: track)
            }
            getInfoItem.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: "Get Info")
            menu.addItem(getInfoItem)

            let goToAlbumItem = ClosureMenuItem(title: "Go to Album") {
                playbackVM.navigateToAlbum(for: track)
            }
            goToAlbumItem.image = NSImage(systemSymbolName: "square.stack", accessibilityDescription: "Go to Album")
            menu.addItem(goToAlbumItem)

            let goToArtistItem = ClosureMenuItem(title: "Go to Artist") {
                playbackVM.navigateToArtist(for: track)
            }
            goToArtistItem.image = NSImage(systemSymbolName: "music.mic", accessibilityDescription: "Go to Artist")
            menu.addItem(goToArtistItem)

            menu.addItem(.separator())

            let copyInfoItem = ClosureMenuItem(title: "Copy Info") {
                playbackVM.copyTrackInfo(track)
            }
            copyInfoItem.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "Copy Info")
            menu.addItem(copyInfoItem)
        } else {
            menu.addItem(.separator())
        }

        let showInFinderItem = ClosureMenuItem(title: "Show in Finder") {
            PlaybackViewModel.showInFinder(path: track.filePath)
        }
        showInFinderItem.image = NSImage(systemSymbolName: "folder", accessibilityDescription: "Show in Finder")
        menu.addItem(showInFinderItem)

        if let event = NSApp.currentEvent,
           let window = event.window,
           let targetView = window.contentView?.hitTest(event.locationInWindow) {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: targetView.bounds.height), in: targetView)
        } else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }

    @ViewBuilder
    private var trackMenuItems: some View {
        Button {
            onPlayNext?()
        } label: {
            Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward")
        }
        Button {
            onEnqueue?()
        } label: {
            Label("Add to Queue", systemImage: "text.append")
        }
        AddToPlaylistMenu { [track.id] }
        Divider()
        Button {
            handleToggleFavorite()
        } label: {
            Label(
                isFavoriteLocal ? "Undo Favorite" : "Favorite",
                systemImage: isFavoriteLocal ? "heart.slash" : "heart"
            )
        }
        if let playbackVM {
            Button {
                playbackVM.openGetInfo(for: track)
            } label: {
                Label("Get Info", systemImage: "info.circle")
            }
            Button {
                playbackVM.navigateToAlbum(for: track)
            } label: {
                Label("Go to Album", systemImage: "square.stack")
            }
            Button {
                playbackVM.navigateToArtist(for: track)
            } label: {
                Label("Go to Artist", systemImage: "music.mic")
            }
            Divider()
            Button {
                playbackVM.copyTrackInfo(track)
            } label: {
                Label("Copy Info", systemImage: "doc.on.doc")
            }
        } else {
            Divider()
        }
        Button {
            PlaybackViewModel.showInFinder(path: track.filePath)
        } label: {
            Label("Show in Finder", systemImage: "folder")
        }
    }
}

private final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        self.target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func invoke() {
        handler()
    }
}
