import SwiftUI
import GRDB
import UniformTypeIdentifiers

struct PlaylistEditorView: View {
    let playlistId: Int64
    let db: DatabasePool
    @EnvironmentObject var playlistManager: PlaylistManager
    @EnvironmentObject var playbackVM: PlaybackViewModel
    @EnvironmentObject private var themeManager: ThemeManager

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow

    @State private var playlistName: String = ""
    @State private var originalPlaylistName: String = ""
    @State private var tracks: [TrackViewModel] = []
    @State private var displayedTracks: [TrackViewModel] = []
    @State private var featuredArtists: [ArtistViewModel] = []
    @State private var isHoveringDropZone = false
    @State private var showSavedCheckmark = false
    @State private var showDeleteConfirmation = false
    @State private var draggedItem: TrackViewModel?
    @State private var searchQuery: String = ""
    @State private var showEditRulesSheet = false

    private var currentPlaylist: PlaylistViewModel? {
        playlistManager.playlists.first(where: { $0.id == playlistId })
    }

    private var isBuiltInSmart: Bool { playlistId < 0 }
    private var isCustomSmart: Bool { currentPlaylist?.isSmart == true }
    private var isSmartPlaylist: Bool { isBuiltInSmart || isCustomSmart }
    private var canModifyTracks: Bool { playlistId >= 0 && !isSmartPlaylist }

    private var accentColor: Color { themeManager.accentColor.color }

    private var totalDurationText: String {
        let count = displayedTracks.count
        let songLabel = count == 1 ? "song" : "songs"
        let totalSeconds = Int(displayedTracks.reduce(0) { $0 + $1.duration })
        let hours = totalSeconds / 3600
        let minutes = max(0, (totalSeconds % 3600) / 60)
        if hours > 0 {
            let hrLabel = hours == 1 ? "hour" : "hours"
            let minLabel = minutes == 1 ? "minute" : "minutes"
            return "\(count) \(songLabel), \(hours) \(hrLabel) \(minutes) \(minLabel)"
        }
        let minLabel = minutes == 1 ? "minute" : "minutes"
        return "\(count) \(songLabel), \(minutes) \(minLabel)"
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 0) {
                playlistHeader

                // Columnar Track Table
                playlistTableHeader

                LazyVStack(spacing: 0) {
                    ForEach(Array(displayedTracks.enumerated()), id: \.element.id) { index, track in
                        PlaylistColumnRowView(
                            track: track,
                            isPlaying: playbackVM.currentTrack?.id == track.id,
                            accentColor: accentColor,
                            canReorder: searchQuery.isEmpty && canModifyTracks,
                            canRemove: canModifyTracks,
                            onPlay: {
                                playbackVM.play(track: track, queue: displayedTracks, startIndex: index)
                            },
                            onToggleFavorite: {
                                playbackVM.toggleFavorite(for: track)
                            },
                            onArtistTap: {
                                playbackVM.navigateToArtist(for: track)
                            },
                            onAlbumTap: {
                                playbackVM.navigateToAlbum(for: track)
                            },
                            onRemove: {
                                removeTrack(track)
                            },
                            onDragStarted: canModifyTracks ? {
                                self.draggedItem = track
                                return NSItemProvider(object: track.id.description as NSString)
                            } : nil,
                            playbackVM: playbackVM
                        )
                        .onDrop(
                            of: [.plainText],
                            delegate: PlaylistDropDelegate(
                                item: track,
                                items: $tracks,
                                canReorder: canModifyTracks,
                                draggedItem: $draggedItem,
                                isSearchActive: !searchQuery.isEmpty
                            )
                        )
                    }
                }
                .padding(.horizontal, 24)

                if tracks.isEmpty {
                    emptyStateView
                } else {
                    Text(totalDurationText)
                        .font(.system(size: 12.5, weight: .regular))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 28)
                        .padding(.top, 18)
                        .padding(.bottom, 22)
                }

                // Bottom Featured Artists strip
                if !featuredArtists.isEmpty {
                    Rectangle()
                        .fill(Color.primary.opacity(0.08))
                        .frame(height: 0.75)
                        .padding(.horizontal, 24)

                    featuredArtistsSection
                        .padding(.top, 22)
                }

                // Clearance for floating Now Playing pill
                Color.clear.frame(height: 112)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 540, minHeight: 560)
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(accentColor, lineWidth: isHoveringDropZone ? 2.5 : 0)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(accentColor.opacity(isHoveringDropZone ? 0.08 : 0))
                )
                .padding(8)
                .allowsHitTesting(false)
        )
        .onDrop(
            of: [UTType.ytsplayerTrack, UTType.fileURL],
            delegate: PlaylistUnifiedDropDelegate(
                allowsDrops: canModifyTracks,
                isHoveringDropZone: $isHoveringDropZone,
                onTrackDrop: { payloads in
                    _ = handleDrop(items: payloads)
                },
                onExternalFileDrop: { urls in
                    await handleExternalFileDrop(urls: urls)
                }
            )
        )
        .onAppear {
            loadPlaylist()
        }
        .onChange(of: playlistManager.playlists) { _, _ in
            loadPlaylist()
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryDidUpdate)) { _ in
            loadPlaylist()
        }
        .onChange(of: tracks) { _, _ in
            updateDisplayedTracks()
            loadFeaturedArtists()
        }
        .onChange(of: searchQuery) { _, _ in
            updateDisplayedTracks()
        }
        .sheet(isPresented: $showEditRulesSheet) {
            if let pl = currentPlaylist, pl.isSmart {
                SmartPlaylistEditorSheet(existingPlaylist: pl) { _ in
                    loadPlaylist()
                }
                .environmentObject(playlistManager)
            }
        }
        .confirmationDialog("Delete Playlist", isPresented: $showDeleteConfirmation, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                playlistManager.deletePlaylist(id: playlistId)
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Are you sure you want to delete '\(originalPlaylistName)'? This cannot be undone.")
        }
    }

    // MARK: - Header

    private var playlistHeader: some View {
        HStack(alignment: .bottom, spacing: 22) {
            Group {
                if let firstTrack = tracks.first,
                   let path = firstTrack.albumArtworkPath,
                   let cacheDir = ImageDownsampler.artworkCacheDirectory() {
                    let url = cacheDir.appendingPathComponent(path)
                    CachedAsyncImage(url: url) {
                        fallbackIcon()
                    }
                    .scaledToFill()
                } else {
                    fallbackIcon(for: playlistId == -1 ? "star.fill" : "music.note.list")
                }
            }
            .frame(width: 156, height: 156)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(Color.primary.opacity(0.10), lineWidth: 0.75)
            )
            .shadow(color: .black.opacity(colorScheme == .light ? 0.16 : 0.42), radius: 18, y: 10)
            .contextMenu {
                if let firstPath = tracks.first?.filePath {
                    Button {
                        PlaybackViewModel.showInFinder(path: firstPath)
                    } label: {
                        Label("Show in Finder", systemImage: "folder")
                    }
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                Text(isSmartPlaylist ? "SMART PLAYLIST" : "PLAYLIST")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(accentColor)
                    .kerning(1.1)

                HStack(spacing: 8) {
                    TextField("Playlist Name", text: $playlistName, onCommit: savePlaylistName)
                        .font(.system(size: 28, weight: .bold, design: .rounded))
                        .textFieldStyle(.plain)
                        .disabled(isBuiltInSmart)

                    if !isBuiltInSmart {
                        let canSave = playlistName != originalPlaylistName && !playlistName.trimmingCharacters(in: .whitespaces).isEmpty
                        if canSave || showSavedCheckmark {
                            Button(action: savePlaylistName) {
                                HStack(spacing: 4) {
                                    if showSavedCheckmark {
                                        Image(systemName: "checkmark")
                                    }
                                    Text(showSavedCheckmark ? "Saved" : "Save")
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .tint(showSavedCheckmark ? .green : accentColor)
                            .disabled(!canSave && !showSavedCheckmark)
                        }

                        Button(action: { showDeleteConfirmation = true }) {
                            Image(systemName: "trash")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 28, height: 28)
                                .background(Color.primary.opacity(0.08), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .help("Delete Playlist")
                    }
                }

                HStack(spacing: 10) {
                    Button {
                        playbackVM.playShuffled(tracks: displayedTracks)
                    } label: {
                        Image(systemName: "shuffle")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 34, height: 34)
                            .background(Color.primary.opacity(0.11), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(displayedTracks.isEmpty)
                    .opacity(displayedTracks.isEmpty ? 0.45 : 1.0)
                    .help("Shuffle Play")

                    Button {
                        if let first = displayedTracks.first {
                            playbackVM.play(track: first, queue: displayedTracks, startIndex: 0, context: .allTracks)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 12, weight: .bold))
                            Text("Play")
                                .font(.system(size: 13, weight: .semibold, design: .rounded))
                        }
                        .foregroundStyle(colorScheme == .light ? Color.white : Color(red: 0.08, green: 0.06, blue: 0.14))
                        .padding(.horizontal, 20)
                        .frame(height: 34)
                        .background(colorScheme == .light ? accentColor : Color.white, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(displayedTracks.isEmpty)
                    .opacity(displayedTracks.isEmpty ? 0.45 : 1.0)

                    if isCustomSmart {
                        Button { showEditRulesSheet = true } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "slider.horizontal.3")
                                    .font(.system(size: 12, weight: .semibold))
                                Text("Edit Rules…")
                                    .font(.system(size: 12.5, weight: .medium))
                            }
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 12)
                            .frame(height: 34)
                            .background(Color.primary.opacity(0.09), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        let exportTitle = playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Playlist" : playlistName
                        PlaylistExportImportUI.exportPlaylist(name: exportTitle, playlistId: playlistId, preloadedTracks: tracks)
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.primary.opacity(0.85))
                            .frame(width: 34, height: 34)
                            .background(Color.primary.opacity(0.09), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Export Playlist…")

                    Spacer(minLength: 10)

                    // Internal Search
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        TextField("Find in Playlist", text: $searchQuery)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12.5))
                            .frame(width: 148)

                        if !searchQuery.isEmpty {
                            Button(action: { searchQuery = "" }) {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.primary.opacity(0.08), in: Capsule())
                    .overlay(Capsule().stroke(Color.primary.opacity(0.09), lineWidth: 0.75))
                }
            }
        }
        .padding(.horizontal, 28)
        .padding(.top, 26)
        .padding(.bottom, 24)
    }

    // MARK: - Table Column Headers

    private var playlistTableHeader: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                let colWidth = max(1, geo.size.width - 28 - 60 - 34) // star + time + menu
                HStack(spacing: 0) {
                    Spacer().frame(width: 28)

                    Text("Song")
                        .frame(width: colWidth * 0.44, alignment: .leading)
                        .padding(.leading, 6)

                    columnDivider

                    Text("Artist")
                        .frame(width: colWidth * 0.24, alignment: .leading)
                        .padding(.leading, 10)

                    columnDivider

                    Text("Album")
                        .frame(width: colWidth * 0.32, alignment: .leading)
                        .padding(.leading, 10)

                    columnDivider

                    Text("Time")
                        .frame(width: 58, alignment: .trailing)
                        .padding(.trailing, 8)

                    Spacer().frame(width: 32)
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary.opacity(0.85))
                .frame(maxHeight: .infinity)
            }
            .frame(height: 28)
            .padding(.horizontal, 24)

            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(height: 0.75)
                .padding(.horizontal, 24)
        }
    }

    private var columnDivider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.08))
            .frame(width: 0.75, height: 14)
    }

    private var emptyStateView: some View {
        VStack(spacing: 12) {
            Image(systemName: isSmartPlaylist ? "sparkles" : "square.and.arrow.down")
                .font(.system(size: 36, weight: .light))
            Text(isSmartPlaylist ? "No tracks match the current rules" : "Drag and drop songs here")
                .font(.system(size: 15, weight: .medium))
        }
        .foregroundStyle(isHoveringDropZone ? accentColor : .secondary)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 80)
    }

    // MARK: - Featured Artists Strip

    private var featuredArtistsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 4) {
                Text("Featured Artists")
                    .font(.system(size: 18, weight: .bold, design: .rounded))
                    .foregroundStyle(.primary)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 28)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 18) {
                    ForEach(featuredArtists) { artist in
                        PlaylistFeaturedArtistCard(artist: artist, accent: accentColor) {
                            playbackVM.navigateToArtist(artist)
                        }
                    }
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 4)
            }
        }
    }

    // MARK: - Data Loading & Actions

    private func loadPlaylist() {
        if playlistId == -1 {
            playlistName = "Favorites"
            tracks = (try? db.fetchFavorites()) ?? []
            return
        } else if playlistId == -2 {
            playlistName = "Top 50 Heavy Rotation"
            tracks = (try? db.fetchTop50()) ?? []
            return
        } else if playlistId == -3 {
            playlistName = "Hi-Res Audio"
            tracks = (try? db.fetchHiRes()) ?? []
            return
        }

        guard let pl = playlistManager.playlists.first(where: { $0.id == playlistId }) else { return }

        if playlistName.isEmpty || (playlistName == originalPlaylistName && originalPlaylistName != pl.name) {
            playlistName = pl.name
            originalPlaylistName = pl.name
        } else if originalPlaylistName.isEmpty {
            originalPlaylistName = pl.name
        }

        tracks = (try? db.fetchTracks(forPlaylistId: playlistId)) ?? []
    }

    private func updateDisplayedTracks() {
        let query = searchQuery
        let all = tracks
        Task.detached {
            let result: [TrackViewModel]
            if query.isEmpty {
                result = all
            } else {
                result = all.filter { track in
                    track.title.localizedCaseInsensitiveContains(query) ||
                    (track.artistName?.localizedCaseInsensitiveContains(query) ?? false) ||
                    (track.albumTitle?.localizedCaseInsensitiveContains(query) ?? false)
                }
            }
            await MainActor.run {
                if self.searchQuery == query {
                    self.displayedTracks = result
                }
            }
        }
    }

    private func loadFeaturedArtists() {
        let snapshot = tracks
        let database = db
        Task.detached(priority: .utility) {
            var counts: [String: Int] = [:]
            for t in snapshot {
                guard let name = t.artistName?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty else { continue }
                counts[name.lowercased(), default: 0] += 1
            }
            guard !counts.isEmpty else {
                await MainActor.run { self.featuredArtists = [] }
                return
            }

            let allArtists = (try? database.fetchArtistsWithArtwork()) ?? []
            let matched = allArtists
                .filter { counts[$0.name.lowercased()] != nil }
                .sorted { lhs, rhs in
                    let lc = counts[lhs.name.lowercased()] ?? 0
                    let rc = counts[rhs.name.lowercased()] ?? 0
                    if lc != rc { return lc > rc }
                    return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
                }
            let limited = Array(matched.prefix(16))
            await MainActor.run {
                self.featuredArtists = limited
            }
        }
    }

    private func handleDrop(items: [TrackDropPayload]) -> Bool {
        guard canModifyTracks else { return false }
        let allTrackIds = items.flatMap { $0.trackIds }
        guard !allTrackIds.isEmpty else { return false }

        do {
            try db.addTracksToPlaylist(playlistId: playlistId, trackIds: allTrackIds)
            playlistManager.refreshPlaylists()
            loadPlaylist()
            return true
        } catch {
            print("Failed to add tracks to playlist: \(error)")
            return false
        }
    }

    @MainActor
    private func handleExternalFileDrop(urls: [URL]) async {
        guard canModifyTracks, !urls.isEmpty else { return }
        do {
            _ = try await LibraryScanner.shared.importExternalURLsForPlaylist(urls, intoPlaylistId: playlistId)
            playlistManager.refreshPlaylists()
            loadPlaylist()
        } catch {
            print("Failed to import dropped files to playlist: \(error)")
        }
    }

    private func removeTrack(_ track: TrackViewModel) {
        do {
            try db.removeTrackFromPlaylist(playlistId: playlistId, trackId: track.id)
            playlistManager.refreshPlaylists()
            loadPlaylist()
        } catch {
            print("Failed to remove track: \(error)")
        }
    }

    private func savePlaylistName() {
        guard playlistId >= 0, playlistName != originalPlaylistName, !playlistName.trimmingCharacters(in: .whitespaces).isEmpty else { return }

        playlistManager.renamePlaylist(id: playlistId, newName: playlistName)
        originalPlaylistName = playlistName

        withAnimation {
            showSavedCheckmark = true
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            withAnimation {
                showSavedCheckmark = false
            }
        }
    }

    private func fallbackIcon(for name: String = "music.note.list") -> some View {
        ZStack {
            LinearGradient(
                colors: [accentColor.opacity(0.60), accentColor.opacity(0.18)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: name)
                .font(.system(size: 54))
                .foregroundStyle(colorScheme == .light ? Color.white : accentColor)
                .shadow(color: accentColor.opacity(0.4), radius: 10, y: 4)
        }
    }
}

// MARK: - Columnar Playlist Row

private struct PlaylistColumnRowView: View {
    let track: TrackViewModel
    let isPlaying: Bool
    let accentColor: Color
    let canReorder: Bool
    let canRemove: Bool
    let onPlay: () -> Void
    let onToggleFavorite: () -> Void
    let onArtistTap: () -> Void
    let onAlbumTap: () -> Void
    let onRemove: () -> Void
    let onDragStarted: (() -> NSItemProvider)?
    let playbackVM: PlaybackViewModel

    @State private var isHovered = false
    @State private var isArtistHovered = false
    @State private var isAlbumHovered = false

    private var durationString: String {
        let total = max(0, Int(track.duration.rounded(.down)))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                let colWidth = max(1, geo.size.width - 28 - 60 - 34)
                HStack(spacing: 0) {
                    // Favorite Star Gutter
                    Button(action: onToggleFavorite) {
                        Image(systemName: track.isFavorite ? "star.fill" : "star")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(
                                track.isFavorite
                                    ? Color(red: 0.96, green: 0.78, blue: 0.22)
                                    : Color.secondary.opacity(isHovered ? 0.55 : 0.0)
                            )
                            .frame(width: 28, height: 48)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .help(track.isFavorite ? "Unfavorite" : "Favorite")

                    // Song Column (Artwork + Title + inline Dolby icon)
                    HStack(spacing: 11) {
                        if canReorder && isHovered, let onDragStarted {
                            Image(systemName: "line.3.horizontal")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.tertiary)
                                .onDrag(onDragStarted)
                        }

                        ZStack {
                            if let path = track.albumArtworkPath,
                               let cacheDir = ImageDownsampler.artworkCacheDirectory() {
                                CachedAsyncImage(url: cacheDir.appendingPathComponent(path)) {
                                    thumbPlaceholder
                                }
                                .scaledToFill()
                            } else {
                                thumbPlaceholder
                            }

                            if isPlaying {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color.black.opacity(0.42))
                                Image(systemName: "waveform")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundStyle(.white)
                            }
                        }
                        .frame(width: 36, height: 36)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(Color.primary.opacity(0.08), lineWidth: 0.6)
                        )

                        HStack(spacing: 6) {
                            Text(track.title)
                                .font(.system(size: 13, weight: isPlaying ? .semibold : .regular))
                                .foregroundStyle(isPlaying ? accentColor : Color.primary)
                                .lineLimit(1)
                                .truncationMode(.tail)

                            if MultichannelBadgeHelper.isMultichannel(track) {
                                DolbyInlineIcon(height: 7.5, color: .secondary.opacity(0.8))
                            }
                        }
                        Spacer(minLength: 8)
                    }
                    .frame(width: colWidth * 0.44, alignment: .leading)
                    .padding(.leading, 6)

                    // Artist Column
                    Button(action: onArtistTap) {
                        Text(track.artistName ?? "Unknown Artist")
                            .font(.system(size: 12.5))
                            .foregroundStyle(isArtistHovered ? Color.primary : Color.secondary)
                            .underline(isArtistHovered)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .onHover { isArtistHovered = $0 }
                    .frame(width: colWidth * 0.24, alignment: .leading)
                    .padding(.leading, 10)

                    // Album Column
                    Button(action: onAlbumTap) {
                        Text(track.albumTitle ?? "Unknown Album")
                            .font(.system(size: 12.5))
                            .foregroundStyle(isAlbumHovered ? Color.primary : Color.secondary)
                            .underline(isAlbumHovered)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .onHover { isAlbumHovered = $0 }
                    .frame(width: colWidth * 0.32, alignment: .leading)
                    .padding(.leading, 10)

                    // Time Column
                    Text(durationString)
                        .font(.system(size: 12, weight: .regular, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 58, alignment: .trailing)
                        .padding(.trailing, 8)

                    // Trailing ••• Action Menu
                    Menu {
                        TrackAppleContextMenuItems(track: track, playbackVM: playbackVM)
                        if canRemove {
                            Divider()
                            Button("Remove from Playlist", role: .destructive, action: onRemove)
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(isHovered ? Color.primary : Color.secondary.opacity(0.65))
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .frame(width: 32, alignment: .center)
                }
                .frame(maxHeight: .infinity)
            }
            .frame(height: 50)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        isPlaying
                            ? accentColor.opacity(0.11)
                            : (isHovered ? Color.primary.opacity(0.055) : Color.clear)
                    )
            )
            .contentShape(Rectangle())
            .onTapGesture(perform: onPlay)
            .onHover { isHovered = $0 }
            .contextMenu {
                TrackAppleContextMenuItems(track: track, playbackVM: playbackVM)
                if canRemove {
                    Divider()
                    Button("Remove from Playlist", role: .destructive, action: onRemove)
                }
            }

            Rectangle()
                .fill(Color.primary.opacity(0.055))
                .frame(height: 0.5)
                .padding(.leading, 72)
        }
    }

    private var thumbPlaceholder: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(Color.primary.opacity(0.08))
            .overlay(
                Image(systemName: "music.note")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary.opacity(0.55))
            )
    }
}

// MARK: - Featured Artist Card

private struct PlaylistFeaturedArtistCard: View {
    let artist: ArtistViewModel
    let accent: Color
    let onTap: () -> Void

    @State private var isHovered = false

    private var initialLetter: String {
        String(artist.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)).uppercased()
    }

    var body: some View {
        Button(action: onTap) {
            VStack(spacing: 9) {
                Group {
                    if let path = artist.artworkCachePath,
                       let cacheDir = ImageDownsampler.artworkCacheDirectory() {
                        CachedAsyncImage(url: cacheDir.appendingPathComponent(path)) {
                            avatarFallback
                        }
                        .scaledToFill()
                    } else {
                        avatarFallback
                    }
                }
                .frame(width: 112, height: 112)
                .clipShape(Circle())
                .overlay(
                    Circle()
                        .stroke(Color.primary.opacity(isHovered ? 0.28 : 0.10), lineWidth: 1)
                )
                .scaleEffect(isHovered ? 1.035 : 1.0)
                .animation(.easeOut(duration: 0.16), value: isHovered)

                Text(artist.name)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(isHovered ? Color.primary : Color.primary.opacity(0.85))
                    .lineLimit(1)
                    .frame(width: 118)
            }
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { isHovered = $0 }
    }

    private var avatarFallback: some View {
        Circle()
            .fill(
                LinearGradient(
                    colors: [accent.opacity(0.45), accent.opacity(0.18)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .overlay(
                Text(initialLetter.isEmpty ? "?" : initialLetter)
                    .font(.system(size: 36, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.9))
            )
    }
}

// MARK: - Drag & Drop Delegates

struct PlaylistDropDelegate: DropDelegate {
    let item: TrackViewModel
    @Binding var items: [TrackViewModel]
    let canReorder: Bool
    @Binding var draggedItem: TrackViewModel?
    let isSearchActive: Bool

    func validateDrop(info: DropInfo) -> Bool {
        !info.hasItemsConforming(to: [UTType.fileURL, UTType.ytsplayerTrack]) &&
        draggedItem != nil &&
        !isSearchActive &&
        canReorder
    }

    func dropEntered(info: DropInfo) {
        guard !isSearchActive,
              canReorder,
              let draggedItem,
              draggedItem.id != item.id,
              let from = items.firstIndex(where: { $0.id == draggedItem.id }),
              let to = items.firstIndex(where: { $0.id == item.id }) else { return }

        if from != to {
            withAnimation(.default) {
                let toOffset = to > from ? to + 1 : to
                items.move(fromOffsets: IndexSet(integer: from), toOffset: toOffset)
            }
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard canReorder else { return DropProposal(operation: .forbidden) }
        return DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        self.draggedItem = nil
        return canReorder
    }
}

private struct PlaylistUnifiedDropDelegate: DropDelegate {
    let allowsDrops: Bool
    @Binding var isHoveringDropZone: Bool
    let onTrackDrop: @MainActor ([TrackDropPayload]) -> Void
    let onExternalFileDrop: @MainActor ([URL]) async -> Void

    func validateDrop(info: DropInfo) -> Bool {
        guard allowsDrops else { return false }
        return info.hasItemsConforming(to: [UTType.ytsplayerTrack, UTType.fileURL])
    }

    func dropEntered(info: DropInfo) {
        if allowsDrops {
            isHoveringDropZone = true
        }
    }

    func dropExited(info: DropInfo) {
        isHoveringDropZone = false
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard allowsDrops else { return DropProposal(operation: .forbidden) }
        return DropProposal(operation: .copy)
    }

    func performDrop(info: DropInfo) -> Bool {
        isHoveringDropZone = false
        guard allowsDrops else { return false }

        let trackProviders = info.itemProviders(for: [UTType.ytsplayerTrack])
        let fileProviders = info.itemProviders(for: [UTType.fileURL])
        guard !trackProviders.isEmpty || !fileProviders.isEmpty else { return false }

        Task { @MainActor in
            if !trackProviders.isEmpty {
                let payloads = await ExternalDropHelper.extractTrackPayloads(from: trackProviders)
                if !payloads.isEmpty {
                    onTrackDrop(payloads)
                }
            }
            if !fileProviders.isEmpty {
                let urls = await ExternalDropHelper.extractFileURLs(from: fileProviders)
                if !urls.isEmpty {
                    await onExternalFileDrop(urls)
                }
            }
        }
        return true
    }
}
