// LibraryView.swift
// ytsplayer

import SwiftUI
import GRDB

// MARK: - Shared Finder Reveal Helpers

enum LibraryFinderHelper {
    static func firstTrackPath(forAlbumId albumId: Int64) -> String? {
        try? AppDatabase.shared.read { db in
            try String.fetchOne(db, sql: """
                SELECT tracks.filePath
                FROM tracks
                WHERE tracks.albumId IN (
                    SELECT a.id FROM albums a
                    WHERE a.title COLLATE NOCASE = (SELECT title FROM albums WHERE id = ?)
                )
                ORDER BY CASE WHEN tracks.albumId = ? THEN 0 ELSE 1 END,
                         tracks.discNumber, tracks.trackNumber, tracks.title COLLATE NOCASE
                LIMIT 1
            """, arguments: [albumId, albumId])
        }
    }

    static func firstTrackPath(forArtistId artistId: Int64) -> String? {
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
    }

    static func firstTrackPath(forPlaylistId playlistId: Int64) -> String? {
        switch playlistId {
        case -1:
            return try? AppDatabase.shared.read { db in
                try String.fetchOne(db, sql: """
                    SELECT filePath FROM tracks
                    WHERE isFavorite = 1
                    ORDER BY title COLLATE NOCASE
                    LIMIT 1
                """)
            }
        case -2:
            return try? AppDatabase.shared.read { db in
                try String.fetchOne(db, sql: """
                    SELECT filePath FROM tracks
                    WHERE playCount > 0
                    ORDER BY playCount DESC, lastPlayedAt DESC
                    LIMIT 1
                """)
            }
        case -3:
            return try? AppDatabase.shared.read { db in
                try String.fetchOne(db, sql: """
                    SELECT filePath FROM tracks
                    WHERE bitDepth >= 24
                    ORDER BY title COLLATE NOCASE
                    LIMIT 1
                """)
            }
        default:
            let isSmart = (try? AppDatabase.shared.read { db in
                (try Int.fetchOne(db, sql: "SELECT isSmart FROM playlists WHERE id = ?", arguments: [playlistId]) ?? 0) != 0
            }) ?? false
            if isSmart {
                return (try? AppDatabase.shared.fetchTracks(forSmartPlaylistId: playlistId))?.first?.filePath
            }
            return try? AppDatabase.shared.read { db in
                try String.fetchOne(db, sql: """
                    SELECT tracks.filePath
                    FROM playlist_tracks
                    JOIN tracks ON playlist_tracks.trackId = tracks.id
                    WHERE playlist_tracks.playlistId = ?
                    ORDER BY playlist_tracks.orderIndex ASC
                    LIMIT 1
                """, arguments: [playlistId])
            }
        }
    }

    static func firstArtist(forAlbumId albumId: Int64) -> ArtistViewModel? {
        let artistId: Int64? = try? AppDatabase.shared.read { db in
            if let id = try Int64.fetchOne(db, sql: "SELECT artistId FROM albums WHERE id = ?", arguments: [albumId]) {
                return id
            }
            return try Int64.fetchOne(db, sql: """
                SELECT tracks.artistId
                FROM tracks
                WHERE tracks.albumId = ? AND tracks.artistId IS NOT NULL
                LIMIT 1
            """, arguments: [albumId])
        }
        guard let artistId else { return nil }
        return try? AppDatabase.shared.fetchArtist(byId: artistId)
    }

    static func trackPaths(forTrackIds trackIds: [Int64]) -> [String] {
        guard !trackIds.isEmpty else { return [] }
        let placeholders = Array(repeating: "?", count: trackIds.count).joined(separator: ", ")
        return (try? AppDatabase.shared.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT filePath FROM tracks WHERE id IN (\(placeholders))",
                arguments: StatementArguments(trackIds)
            )
        }) ?? []
    }

    @MainActor
    static func revealFirstTrack(forAlbumId albumId: Int64) {
        if let path = firstTrackPath(forAlbumId: albumId) {
            PlaybackViewModel.showInFinder(path: path)
        }
    }

    @MainActor
    static func revealFirstTrack(forArtistId artistId: Int64) {
        if let path = firstTrackPath(forArtistId: artistId) {
            PlaybackViewModel.showInFinder(path: path)
        }
    }

    @MainActor
    static func revealFirstTrack(forPlaylistId playlistId: Int64) {
        Task.detached(priority: .userInitiated) {
            guard let path = firstTrackPath(forPlaylistId: playlistId) else { return }
            await MainActor.run {
                PlaybackViewModel.showInFinder(path: path)
            }
        }
    }
}

struct LibraryView: View {
    @ObservedObject var libraryVM: LibraryViewModel
    let playbackVM: PlaybackViewModel
    @EnvironmentObject var heroState: HeroState
    @State private var showFolderPicker = false
    @AppStorage("albumsIsGridView") private var isGridView = true
    var onSearchTapped: (() -> Void)? = nil
    
    @EnvironmentObject var playlistManager: PlaylistManager
    @Environment(\.openWindow) var openWindow

    private let columns = [GridItem(.adaptive(minimum: 170, maximum: 220), spacing: 16)]

    var body: some View {
        VStack(spacing: 0) {

            // ── Custom Toolbar ───────────────────────────────────────────
            HStack {
                // View Toggles (Grid / Dice)
                HStack(spacing: 0) {
                    Button(action: { withAnimation { isGridView = true } }) {
                        Image(systemName: "square.grid.2x2")
                            .font(.system(size: 14))
                            .frame(width: 32, height: 26)
                            .background(isGridView ? Color.primary.opacity(0.15) : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    
                    Button(action: { withAnimation { isGridView = false } }) {
                        Image(systemName: "list.bullet")
                            .font(.system(size: 14))
                            .frame(width: 32, height: 26)
                            .background(!isGridView ? Color.primary.opacity(0.15) : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                }
                .padding(4)
                .background(Color.primary.opacity(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .foregroundStyle(.primary.opacity(0.8))
                
                Spacer()
                
                Text("\(libraryVM.albums.count) albums")
                    .font(.system(size: 12))
                    .foregroundStyle(.primary.opacity(0.4))
                    .padding(.trailing, 8)
                
                HStack(spacing: 24) {
                    // Sort Dropdown
                    Menu {
                        ForEach(LibraryViewModel.SortOrder.allCases, id: \.self) { order in
                            Button(action: { libraryVM.sortOrder = order }) {
                                if libraryVM.sortOrder == order {
                                    Label(order.rawValue, systemImage: "checkmark")
                                } else {
                                    Text(order.rawValue)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(libraryVM.sortOrder.rawValue)
                                .font(.system(size: 13, weight: .medium))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .bold))
                        }
                        .foregroundStyle(.primary.opacity(0.9))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    
                    // Search Icon
                    if let onSearchTapped = onSearchTapped {
                        Button(action: onSearchTapped) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 16))
                                .foregroundStyle(.primary.opacity(0.7))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 24)
            .padding(.bottom, 12)

            // ── Scan Progress Bar ──────────────────────────────────────────
            if libraryVM.isScanning {
                VStack(spacing: 4) {
                    ProgressView(value: libraryVM.scanProgress)
                        .progressViewStyle(.linear)
                        .tint(
                            LinearGradient(
                                colors: [.purple, .blue],
                                startPoint: .leading, endPoint: .trailing
                            )
                        )
                    Text("Scanning \(libraryVM.scanner.scannedCount) / \(libraryVM.scanner.totalCount) tracks…")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }

            if libraryVM.albums.isEmpty && !libraryVM.isScanning {
                // ── Empty State ────────────────────────────────────────────
                emptyState
            } else {
                // ── Album Grid or List ─────────────────────────────────────
                ScrollView {
                    if isGridView {
                        LazyVGrid(columns: columns, spacing: 16) {
                            ForEach(libraryVM.albums) { album in
                                AlbumCard(
                                    album: album,
                                    isSelected: heroState.selectedAlbum?.id == album.id
                                )
                                .equatable()
                                .onTapGesture {
                                    withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) {
                                        heroState.selectedAlbum = album
                                    }
                                }
                                .contextMenu {
                                    AlbumContextMenu(
                                        album: album,
                                        libraryVM: libraryVM,
                                        playbackVM: playbackVM
                                    )
                                }
                            }
                        }
                        .padding(16)
                    } else {
                        LazyVStack(spacing: 12) {
                            ForEach(libraryVM.albums) { album in
                                AlbumListRow(
                                    album: album,
                                    isSelected: heroState.selectedAlbum?.id == album.id
                                )
                                .equatable()
                                .onTapGesture {
                                    withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) {
                                        heroState.selectedAlbum = album
                                    }
                                }
                                .contextMenu {
                                    AlbumContextMenu(
                                        album: album,
                                        libraryVM: libraryVM,
                                        playbackVM: playbackVM
                                    )
                                }
                            }
                        }
                        .padding(16)
                    }
                }
            }
        }
        .onChange(of: libraryVM.sortOrder) { _ in
            libraryVM.loadAlbums()
        }
        .fileImporter(
            isPresented: $showFolderPicker,
            allowedContentTypes: [.folder]
        ) { result in
            if case .success(let url) = result {
                _ = url.startAccessingSecurityScopedResource()
                libraryVM.addFolder(url: url)
                libraryVM.startScan()
            }
        }
    }
    
    private var emptyState: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "music.note.house")
                .font(.system(size: 64))
                .foregroundStyle(
                    LinearGradient(
                        colors: [.purple.opacity(0.6), .blue.opacity(0.6)],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    )
                )
            Text("No Music Library")
                .font(.system(size: 22, weight: .semibold))
            Text("Click the folder icon in the toolbar to select\nyour FLAC music directory.")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Select Music Folder") { showFolderPicker = true }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .tint(.purple)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Album Card

struct AlbumCard: View, Equatable {
    let album: AlbumViewModel
    let isSelected: Bool
    
    static func == (lhs: AlbumCard, rhs: AlbumCard) -> Bool {
        lhs.album.id == rhs.album.id && lhs.isSelected == rhs.isSelected
    }

    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Artwork
            artworkImage
                .frame(maxWidth: .infinity)
                .aspectRatio(1, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(alignment: .topTrailing) {
                    AlbumCornerFormatBadges(
                        isHiRes: album.isHiRes,
                        hasDolby: album.hasDolby,
                        badgeHeight: 17
                    )
                    .padding(10)
                }
                .overlay {
                    if isHovered {
                        Circle()
                            .fill(Color.black.opacity(0.62))
                            .frame(width: 48, height: 48)
                            .overlay(
                                Image(systemName: "play.fill")
                                    .font(.system(size: 20))
                                    .foregroundColor(.white)
                                    .padding(.leading, 3) // Center play icon visually
                            )
                            .transition(.opacity.combined(with: .scale(scale: 0.8)))
                    }
                }
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.black)
                        .shadow(
                            color: .black.opacity(isHovered ? 0.55 : 0.25),
                            radius: isHovered ? 12 : 5,
                            y: isHovered ? 6 : 2
                        )
                )
                .scaleEffect(isHovered ? 1.02 : 1.0)
                .animation(.spring(response: 0.35, dampingFraction: 0.65), value: isHovered)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(
                            LinearGradient(
                                colors: [.purple.opacity(isSelected ? 0.8 : 0), .blue.opacity(isSelected ? 0.8 : 0)],
                                startPoint: .topLeading, endPoint: .bottomTrailing
                            ),
                            lineWidth: isSelected ? 3 : 0
                        )
                )

            // Text
            VStack(alignment: .leading, spacing: 3) {
                Text(album.title)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let artist = album.artistName {
                    Text(artist)
                        .font(.system(size: 11, design: .rounded))
                        .foregroundStyle(.primary.opacity(0.7))
                        .lineLimit(1)
                }
                if let year = album.year {
                    Text(String(year))
                        .font(.system(size: 10, design: .rounded))
                        .foregroundStyle(.primary.opacity(0.5))
                }
            }
            .padding(.horizontal, 4)
        }
        .onHover { isHovered = $0 }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var artworkImage: some View {
        if let path = album.artworkCachePath,
           let cacheDir = ImageDownsampler.artworkCacheDirectory() {
            let url = cacheDir.appendingPathComponent(path)
            CachedAsyncImage(url: url) {
                placeholderArt
            }
            .scaledToFill()
            .clipped()
        } else {
            placeholderArt
        }
    }

    private var placeholderArt: some View {
        Rectangle()
            .fill(
                LinearGradient(
                    colors: [
                        Color(hue: Double(album.id % 10) / 10.0, saturation: 0.45, brightness: 0.25),
                        Color(hue: Double((album.id + 3) % 10) / 10.0, saturation: 0.35, brightness: 0.18)
                    ],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
            )
            .overlay(
                Image(systemName: "music.note")
                    .font(.system(size: 36))
                    .foregroundStyle(.primary.opacity(0.2))
            )
    }
}

// MARK: - Shared Apple Music–Style Track Context Menu

struct TrackAppleContextMenuItems: View {
    let track: TrackViewModel
    let playbackVM: PlaybackViewModel
    var onPlayNext: (() -> Void)? = nil
    var onEnqueue: (() -> Void)? = nil
    var onToggleFavorite: (() -> Void)? = nil
    var playlistTrackIds: [Int64]? = nil
    var finderPaths: [String]? = nil

    @EnvironmentObject var playlistManager: PlaylistManager
    @Environment(\.openWindow) var openWindow

    var body: some View {
        let targetIds = playlistTrackIds ?? [track.id]
        let targetPaths = finderPaths ?? [track.filePath]
        let editablePlaylists = playlistManager.playlists.filter { !$0.isSmart }

        Button {
            if let onPlayNext {
                onPlayNext()
            } else {
                playbackVM.playNext(track)
            }
        } label: {
            Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward")
        }

        Button {
            if let onEnqueue {
                onEnqueue()
            } else {
                playbackVM.enqueue(track)
            }
        } label: {
            Label("Add to Queue", systemImage: "text.append")
        }

        Menu {
            Button {
                if let id = playlistManager.createPlaylist(name: "New Playlist") {
                    playlistManager.addTracks(to: id, trackIds: targetIds)
                    openWindow(id: "PlaylistEditor", value: id)
                }
            } label: {
                Label("New Playlist…", systemImage: "plus")
            }
            Divider()
            if editablePlaylists.isEmpty {
                Button("No Playlists") {}
                    .disabled(true)
            } else {
                ForEach(editablePlaylists) { playlist in
                    Button(playlist.name) {
                        playlistManager.addTracks(to: playlist.id, trackIds: targetIds)
                    }
                }
            }
        } label: {
            Label("Add to Playlist", systemImage: "text.badge.plus")
        }

        Divider()

        Button {
            if let onToggleFavorite {
                onToggleFavorite()
            } else {
                playbackVM.toggleFavorite(for: track)
            }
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
            Label("Go to Artist", systemImage: "person")
        }

        Divider()

        Button {
            playbackVM.copyTrackInfo(track)
        } label: {
            Label("Copy Info", systemImage: "doc.on.doc")
        }

        Button {
            if targetPaths.count == 1, let single = targetPaths.first {
                PlaybackViewModel.showInFinder(path: single)
            } else if !targetPaths.isEmpty {
                PlaybackViewModel.showInFinder(paths: targetPaths)
            }
        } label: {
            Label("Show in Finder", systemImage: "folder")
        }
    }
}

// MARK: - Album Context Menu

struct AlbumContextMenu: View {
    let album: AlbumViewModel
    @ObservedObject var libraryVM: LibraryViewModel
    let playbackVM: PlaybackViewModel
    
    @EnvironmentObject var playlistManager: PlaylistManager
    @Environment(\.openWindow) var openWindow
    
    var body: some View {
        let editablePlaylists = playlistManager.playlists.filter { !$0.isSmart }
        Button {
            let tracks = libraryVM.fetchTracks(for: album)
            if let first = tracks.first {
                playbackVM.play(track: first, queue: tracks, startIndex: 0, context: .album(albumId: album.id))
            }
        } label: {
            Label("Play", systemImage: "play.fill")
        }
        Button {
            let tracks = libraryVM.fetchTracks(for: album)
            playbackVM.playShuffled(tracks: tracks)
        } label: {
            Label("Shuffle Play", systemImage: "shuffle")
        }
        Divider()
        Button {
            let tracks = libraryVM.fetchTracks(for: album)
            for track in tracks.reversed() {
                playbackVM.playNext(track)
            }
        } label: {
            Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward")
        }
        Button {
            let tracks = libraryVM.fetchTracks(for: album)
            for track in tracks {
                playbackVM.enqueue(track)
            }
        } label: {
            Label("Add to Queue", systemImage: "text.append")
        }
        Divider()
        Menu {
            Button {
                if let id = playlistManager.createPlaylist(name: "New Playlist") {
                    let tracks = libraryVM.fetchTracks(for: album)
                    playlistManager.addTracks(to: id, trackIds: tracks.map { $0.id })
                    openWindow(id: "PlaylistEditor", value: id)
                }
            } label: {
                Label("New Playlist…", systemImage: "plus")
            }
            Divider()
            if editablePlaylists.isEmpty {
                Button("No Playlists") {}
                    .disabled(true)
            } else {
                ForEach(editablePlaylists) { playlist in
                    Button(playlist.name) {
                        let tracks = libraryVM.fetchTracks(for: album)
                        playlistManager.addTracks(to: playlist.id, trackIds: tracks.map { $0.id })
                    }
                }
            }
        } label: {
            Label("Add to Playlist", systemImage: "text.badge.plus")
        }
        Divider()
        Button {
            if let artist = LibraryFinderHelper.firstArtist(forAlbumId: album.id) {
                playbackVM.navigateToArtist(artist)
            } else if let first = libraryVM.fetchTracks(for: album).first {
                playbackVM.navigateToArtist(for: first)
            }
        } label: {
            Label("Go to Artist", systemImage: "person")
        }
        Button {
            LibraryFinderHelper.revealFirstTrack(forAlbumId: album.id)
        } label: {
            Label("Show in Finder", systemImage: "folder")
        }
    }
}

// MARK: - Album List Row

struct AlbumListRow: View, Equatable {
    let album: AlbumViewModel
    let isSelected: Bool
    
    static func == (lhs: AlbumListRow, rhs: AlbumListRow) -> Bool {
        lhs.album.id == rhs.album.id && lhs.isSelected == rhs.isSelected
    }

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 16) {
            // Artwork
            artworkImage
                .frame(width: 60, height: 60)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    if isHovered {
                        Circle()
                            .fill(.ultraThinMaterial)
                            .frame(width: 32, height: 32)
                            .overlay(
                                Image(systemName: "play.fill")
                                    .font(.system(size: 14))
                                    .foregroundColor(.white)
                                    .padding(.leading, 2)
                            )
                            .transition(.opacity.combined(with: .scale(scale: 0.8)))
                    }
                }
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.black)
                        .shadow(color: .black.opacity(isHovered ? 0.5 : 0.3), radius: isHovered ? 6 : 4, y: isHovered ? 4 : 2)
                )
                .scaleEffect(isHovered ? 1.04 : 1.0)
                .animation(.spring(response: 0.35, dampingFraction: 0.65), value: isHovered)

            // Info
            VStack(alignment: .leading, spacing: 4) {
                Text(album.title)
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                
                HStack(spacing: 8) {
                    if let artist = album.artistName {
                        Text(artist)
                            .font(.system(size: 13, design: .rounded))
                            .foregroundStyle(.primary.opacity(0.7))
                            .lineLimit(1)
                    }
                    if let year = album.year {
                        Text("•")
                            .foregroundStyle(.primary.opacity(0.4))
                        Text(String(year))
                            .font(.system(size: 13, design: .rounded))
                            .foregroundStyle(.primary.opacity(0.5))
                    }
                }
            }

            Spacer()

            // Format Badges (Dolby, Hi-Res, or both)
            AlbumCornerFormatBadges(
                isHiRes: album.isHiRes,
                hasDolby: album.hasDolby,
                badgeHeight: 16
            )
            .opacity(0.92)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(isHovered ? 0.08 : (isSelected ? 0.05 : 0.02)))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [.purple.opacity(isSelected ? 0.8 : 0), .blue.opacity(isSelected ? 0.8 : 0)],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    ),
                    lineWidth: isSelected ? 2 : 0
                )
        )
        .onHover { isHovered = $0 }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var artworkImage: some View {
        if let path = album.artworkCachePath,
           let cacheDir = ImageDownsampler.artworkCacheDirectory() {
            let url = cacheDir.appendingPathComponent(path)
            CachedAsyncImage(url: url) {
                placeholderArt
            }
            .scaledToFill()
            .clipped()
        } else {
            placeholderArt
        }
    }

    private var placeholderArt: some View {
        Rectangle()
            .fill(
                LinearGradient(
                    colors: [
                        Color(hue: Double(album.id % 10) / 10.0, saturation: 0.45, brightness: 0.25),
                        Color(hue: Double((album.id + 3) % 10) / 10.0, saturation: 0.35, brightness: 0.18)
                    ],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
            )
            .overlay(
                Image(systemName: "music.note")
                    .font(.system(size: 20))
                    .foregroundStyle(.primary.opacity(0.2))
            )
    }
}
