// AlbumDetailView.swift
// ytsplayer

import SwiftUI

struct AlbumDetailView: View {
    let album: AlbumViewModel
    let initialTracks: [TrackViewModel]
    @State private var refreshedOverride: (albumId: Int64, tracks: [TrackViewModel])? = nil
    @State private var refreshedAlbum: AlbumViewModel? = nil
    @State private var isFetchingInfo = false
    @State private var fetchInfoMessage: String? = nil
    @State private var showEditAlbumSheet = false
    let playbackVM: PlaybackViewModel
    var onClose: (() -> Void)? = nil
    
    @Environment(\.heroNamespace) private var heroNamespace
    @EnvironmentObject var themeManager: ThemeManager

    private var displayAlbum: AlbumViewModel {
        if let refreshedAlbum, refreshedAlbum.id == album.id {
            return refreshedAlbum
        }
        return album
    }

    private var tracks: [TrackViewModel] {
        if let refreshedOverride, refreshedOverride.albumId == album.id {
            return refreshedOverride.tracks
        }
        return initialTracks
    }

    private var hasAlbumMetadata: Bool {
        cleaned(displayAlbum.releaseDate) != nil ||
        cleaned(displayAlbum.genre) != nil ||
        cleaned(displayAlbum.recordLabel) != nil ||
        cleaned(displayAlbum.summary) != nil
    }

    init(album: AlbumViewModel, tracks: [TrackViewModel], playbackVM: PlaybackViewModel, onClose: (() -> Void)? = nil) {
        self.album = album
        self.initialTracks = tracks
        self.playbackVM = playbackVM
        self.onClose = onClose
    }

    var body: some View {
        VStack(spacing: 0) {

            // ── Header ─────────────────────────────────────────────────────
            ZStack(alignment: .topTrailing) {
                ZStack(alignment: .bottomLeading) {
                    // Blurred artwork background
                    if let path = album.artworkCachePath,
                       let cacheDir = ImageDownsampler.artworkCacheDirectory() {
                        GeometryReader { geo in
                            CachedAsyncImage(url: cacheDir.appendingPathComponent(path)) { Color.clear }
                                .scaledToFill()
                                .frame(width: geo.size.width, height: geo.size.height)
                                .clipped()
                        }
                        .frame(height: 220)
                        .blur(radius: 40)
                        .overlay(.ultraThinMaterial)
                    } else {
                        LinearGradient(
                            colors: [
                                themeManager.accentColor.color.opacity(0.35),
                                themeManager.accentColor.color.opacity(0.08)
                            ],
                            startPoint: .top, endPoint: .bottom
                        )
                        .frame(height: 220)
                    }

                    HStack(alignment: .bottom, spacing: 20) {
                        // Album art
                        ZStack(alignment: .bottomTrailing) {
                            artworkView
                                .frame(width: 130, height: 130)
                                .clipped()
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .shadow(color: .black.opacity(0.5), radius: 16)
                                .contextMenu {
                                    AlbumDetailContextMenu(
                                        album: displayAlbum,
                                        tracks: tracks,
                                        playbackVM: playbackVM,
                                        onToggleFavorite: toggleFavoriteAlbum,
                                        onFetchInfo: fetchAlbumInfo
                                    )
                                }
                            
                            AlbumCornerFormatBadges(
                                isHiRes: displayAlbum.isHiRes,
                                hasDolby: displayAlbum.hasDolby,
                                badgeHeight: 24
                            )
                            .padding(8)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text(displayAlbum.title)
                                .font(.system(size: 24, weight: .bold, design: .rounded))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                                .minimumScaleFactor(0.8)
                        if let artist = displayAlbum.artistName {
                            Text(artist)
                                .font(.system(size: 15, design: .rounded))
                                .foregroundStyle(.primary.opacity(0.75))
                        }
                        HStack(spacing: 10) {
                            if let year = displayAlbum.year {
                                Text(String(year))
                                    .font(.system(size: 12))
                                    .foregroundStyle(.primary.opacity(0.55))
                            }
                            Text("\(displayAlbum.trackCount) tracks")
                                .font(.system(size: 12))
                                .foregroundStyle(.primary.opacity(0.55))
                        }

                        // Action Controls: Play All, Shuffle, Repeat, Favorite
                        HStack(spacing: 8) {
                            Button(action: playAll) {
                                Label("Play All", systemImage: "play.fill")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: true)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 6.5)
                                    .background(themeManager.accentColor.color)
                                    .foregroundStyle(.white)
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .fixedSize()
                            .disabled(tracks.isEmpty)

                            Button(action: shuffleAll) {
                                Image(systemName: "shuffle")
                                    .font(.system(size: 12, weight: .semibold))
                                    .frame(width: 30, height: 30)
                                    .background(Color.primary.opacity(0.12), in: Circle())
                                    .overlay(Circle().stroke(Color.primary.opacity(0.22), lineWidth: 0.75))
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.primary)
                            .help("Shuffle Play")
                            .disabled(tracks.isEmpty)

                            AlbumDetailRepeatButton(playbackVM: playbackVM, accentColor: themeManager.accentColor.color)

                            Button(action: toggleFavoriteAlbum) {
                                Image(systemName: displayAlbum.isFavorite ? "heart.fill" : "heart")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(displayAlbum.isFavorite ? Color.pink : .primary)
                                    .frame(width: 30, height: 30)
                                    .background(Color.primary.opacity(0.12), in: Circle())
                                    .overlay(Circle().stroke(Color.primary.opacity(0.22), lineWidth: 0.75))
                            }
                            .buttonStyle(.plain)
                            .help(displayAlbum.isFavorite ? "Undo Favorite Album" : "Favorite Album")

                            Button(action: { showEditAlbumSheet = true }) {
                                Image(systemName: "pencil")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.primary)
                                    .frame(width: 30, height: 30)
                                    .background(Color.primary.opacity(0.12), in: Circle())
                                    .overlay(Circle().stroke(Color.primary.opacity(0.22), lineWidth: 0.75))
                            }
                            .buttonStyle(.plain)
                            .help("Edit Album Info & Track Metadata")
                        }
                    }
                    Spacer()
                }
                .padding(20)
                }
                
                // Close button
                Button(action: { onClose?() }) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.primary.opacity(0.85))
                        .frame(width: 28, height: 28)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(
                            Circle()
                                .stroke(Color.primary.opacity(0.16), lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .padding(20)
            }
            .frame(height: 220)
            .clipShape(
                UnevenRoundedRectangle(
                    topLeadingRadius: 24,
                    bottomLeadingRadius: 0,
                    bottomTrailingRadius: 0,
                    topTrailingRadius: 24,
                    style: .continuous
                )
            )

            // ── Track List & Metadata Footer ───────────────────────────────
            List {
                ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                    AlbumTrackRow(
                        track: track,
                        isPlaying: playbackVM.currentTrack?.id == track.id && playbackVM.isPlaying,
                        playbackVM: playbackVM,
                        onPlayNext: { playbackVM.playNext(track) },
                        onEnqueue: { playbackVM.enqueue(track) },
                        allTracks: tracks,
                        index: index
                    )
                    .listRowBackground(
                        playbackVM.currentTrack?.id == track.id
                            ? themeManager.accentColor.color.opacity(0.12)
                            : Color.clear
                    )
                    .onTapGesture {
                        playbackVM.play(track: track, queue: tracks, startIndex: index, context: .album(albumId: displayAlbum.id))
                    }
                }

                albumMetadataFooter
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 20, trailing: 16))
            }
            .listStyle(.plain)
        }
        .frame(minWidth: 360, idealWidth: 420, maxWidth: 480, minHeight: 400)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .liquidGlassBackground(cornerRadius: 24)
        .onChange(of: album.id) { _ in
            refreshedOverride = nil
            refreshedAlbum = nil
            fetchInfoMessage = nil
            isFetchingInfo = false
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryDidUpdate)) { _ in
            let currentAlbumId = album.id
            if let refreshed = try? AppDatabase.shared.fetchTracks(forAlbumId: currentAlbumId) {
                refreshedOverride = (albumId: currentAlbumId, tracks: refreshed)
            }
            if let latestAlbum = try? AppDatabase.shared.fetchAlbum(byId: currentAlbumId) {
                refreshedAlbum = latestAlbum
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .albumMetadataDidUpdate)) { notification in
            let currentAlbumId = album.id
            if let updatedId = notification.userInfo?["albumId"] as? Int64, updatedId != currentAlbumId {
                return
            }
            if let latestAlbum = try? AppDatabase.shared.fetchAlbum(byId: currentAlbumId) {
                refreshedAlbum = latestAlbum
            }
        }
        .sheet(isPresented: $showEditAlbumSheet) {
            let summary = cloudSyncSummary(for: tracks)
            AlbumMetadataEditSheet(
                album: displayAlbum,
                hasOAuthCloudFLAC: summary.hasOAuthFLAC,
                hasPubLinkCloud: summary.hasPubLink
            ) { title, genre, year, releaseDate, recordLabel, summaryText, syncToPCloud in
                await saveEditedAlbum(
                    title: title,
                    genre: genre,
                    year: year,
                    releaseDate: releaseDate,
                    recordLabel: recordLabel,
                    summary: summaryText,
                    syncToPCloud: syncToPCloud
                )
            }
        }
    }

    @ViewBuilder
    private var albumMetadataFooter: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("About Album")
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundStyle(.primary.opacity(0.85))
                Spacer()
                if isFetchingInfo {
                    ProgressView()
                        .controlSize(.small)
                }
                Button(action: { showEditAlbumSheet = true }) {
                    Label("Edit", systemImage: "pencil")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                        .overlay(Capsule().stroke(Color.primary.opacity(0.14), lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary.opacity(0.85))
                .help("Edit Album Details")

                Button(action: fetchAlbumInfo) {
                    Label(
                        displayAlbum.metadataUpdatedAt == nil ? "Fetch Info" : "Refresh",
                        systemImage: displayAlbum.metadataUpdatedAt == nil ? "arrow.down.circle" : "arrow.clockwise"
                    )
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.08), in: Capsule())
                    .overlay(Capsule().stroke(Color.primary.opacity(0.14), lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary.opacity(0.85))
                .disabled(isFetchingInfo)
            }

            if let fetchInfoMessage {
                Text(fetchInfoMessage)
                    .font(.system(size: 11, design: .rounded))
                    .foregroundStyle(.secondary)
            }

            if hasAlbumMetadata {
                VStack(alignment: .leading, spacing: 6) {
                    if let summary = cleaned(displayAlbum.summary) {
                        Text(summary)
                            .font(.system(size: 12, design: .rounded))
                            .foregroundStyle(.secondary)
                            .lineSpacing(2.5)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        if let releaseDate = cleaned(displayAlbum.releaseDate) {
                            metadataRow(label: "Release Date", value: releaseDate)
                        }
                        if let genre = cleaned(displayAlbum.genre) {
                            metadataRow(label: "Genre", value: genre)
                        }
                        if let recordLabel = cleaned(displayAlbum.recordLabel) {
                            metadataRow(label: "Label", value: recordLabel)
                        }
                    }
                    .padding(.top, cleaned(displayAlbum.summary) != nil ? 4 : 0)
                }
            } else if !isFetchingInfo && fetchInfoMessage == nil {
                Text("Fetch online release date, genre, label, and album summary.")
                    .font(.system(size: 11, design: .rounded))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func metadataRow(label: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)
                .frame(width: 78, alignment: .leading)
            Text(value)
                .font(.system(size: 11, design: .rounded))
                .foregroundStyle(.primary.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    private func cleaned(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private func shuffleAll() {
        guard !tracks.isEmpty else { return }
        playbackVM.playShuffled(tracks: tracks)
    }

    private func toggleFavoriteAlbum() {
        let targetId = displayAlbum.id
        if let newState = try? AppDatabase.shared.toggleAlbumFavorite(forAlbumId: targetId) {
            var updated = displayAlbum
            updated.isFavorite = newState
            refreshedAlbum = updated
            if let refreshed = try? AppDatabase.shared.fetchTracks(forAlbumId: targetId) {
                refreshedOverride = (albumId: targetId, tracks: refreshed)
            }
            NotificationCenter.default.post(name: .libraryDidUpdate, object: nil)
        }
    }

    private func cloudSyncSummary(for tracks: [TrackViewModel]) -> (hasOAuthFLAC: Bool, hasPubLink: Bool) {
        var hasOAuthFLAC = false
        var hasPubLink = false
        var kindCache: [String: CloudProviderKind?] = [:]
        for track in tracks where track.isCloudTrack {
            let ext = (track.filePath as NSString).pathExtension.lowercased()
            if ext == "flac" && playbackVM.canSyncTagsToPCloud(for: track) {
                hasOAuthFLAC = true
            }
            if let sourceId = track.cloudSourceId ?? CloudMediaURI.parse(track.filePath)?.sourceId,
               !sourceId.isEmpty {
                let kind: CloudProviderKind?
                if let cached = kindCache[sourceId] {
                    kind = cached
                } else {
                    let fetched = (try? AppDatabase.shared.fetchCloudSource(id: sourceId))?.providerKind
                    kindCache[sourceId] = fetched
                    kind = fetched
                }
                if kind == .pcloudPubLink {
                    hasPubLink = true
                }
            }
        }
        return (hasOAuthFLAC, hasPubLink)
    }

    @MainActor
    private func saveEditedAlbum(
        title: String,
        genre: String?,
        year: Int?,
        releaseDate: String?,
        recordLabel: String?,
        summary: String?,
        syncToPCloud: Bool
    ) async {
        let targetId = displayAlbum.id
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return }
        guard let result = try? AppDatabase.shared.renameOrUpdateAlbum(
            albumId: targetId,
            newTitle: cleanTitle,
            newGenre: genre,
            newYear: year,
            newReleaseDate: releaseDate,
            newRecordLabel: recordLabel,
            newSummary: summary
        ) else { return }

        let effectiveGenre = genre?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveYear = UInt32(max(0, year ?? 0))

        // Write updated album/genre/year tags to local FLAC files on disk off the main thread.
        // Skip ymcloud:// paths since they are virtual URIs, not POSIX file paths.
        let localFLACTracks = result.affectedTracks.filter {
            !$0.isCloudTrack &&
            !CloudMediaURI.isCloudURI($0.filePath) &&
            ($0.filePath as NSString).pathExtension.lowercased() == "flac"
        }
        await Task.detached(priority: .utility) {
            for track in localFLACTracks {
                _ = Self.writeAlbumTrackFLACTags(
                    toPath: track.filePath,
                    track: track,
                    albumTitle: cleanTitle,
                    genre: effectiveGenre,
                    year: effectiveYear
                )
            }
        }.value

        if let latestAlbum = try? AppDatabase.shared.fetchAlbum(byId: result.updatedAlbumId) {
            refreshedAlbum = latestAlbum
        }
        if let latestTracks = try? AppDatabase.shared.fetchTracks(forAlbumId: result.updatedAlbumId) {
            refreshedOverride = (albumId: album.id, tracks: latestTracks)
        }
        NotificationCenter.default.post(
            name: .albumMetadataDidUpdate,
            object: nil,
            userInfo: ["albumId": result.updatedAlbumId]
        )
        NotificationCenter.default.post(name: .libraryDidUpdate, object: nil)

        if syncToPCloud {
            let oauthCloudFLACTracks = result.affectedTracks.filter {
                ($0.isCloudTrack || CloudMediaURI.isCloudURI($0.filePath)) &&
                ($0.filePath as NSString).pathExtension.lowercased() == "flac" &&
                playbackVM.canSyncTagsToPCloud(for: $0)
            }
            if !oauthCloudFLACTracks.isEmpty {
                let vm = playbackVM
                Task(priority: .utility) {
                    for track in oauthCloudFLACTracks {
                        do {
                            try await vm.syncTrackTagsToPCloud(track: track) { tempPath in
                                Self.writeAlbumTrackFLACTags(
                                    toPath: tempPath,
                                    track: track,
                                    albumTitle: cleanTitle,
                                    genre: effectiveGenre,
                                    year: effectiveYear
                                )
                            }
                        } catch {
                            await MainActor.run {
                                vm.errorMessage = "pCloud tag sync failed for \(track.title): \(error.localizedDescription)"
                            }
                        }
                    }
                }
            }
        }
    }

    private nonisolated static func writeAlbumTrackFLACTags(
        toPath filePath: String,
        track: TrackViewModel,
        albumTitle: String,
        genre: String?,
        year: UInt32
    ) -> Bool {
        UpdateFLACMetadata(
            filePath,
            track.title.isEmpty ? nil : track.title,
            (track.artistName?.isEmpty == false) ? track.artistName : nil,
            albumTitle,
            nil,
            year,
            UInt32(max(0, track.trackNumber ?? 0)),
            UInt32(max(0, track.discNumber ?? 0)),
            (genre?.isEmpty == false) ? genre : nil,
            (track.composer?.isEmpty == false) ? track.composer : nil,
            (track.comment?.isEmpty == false) ? track.comment : nil,
            (track.publisher?.isEmpty == false) ? track.publisher : nil,
            (track.isrc?.isEmpty == false) ? track.isrc : nil,
            UInt32(max(0, track.bpm ?? 0))
        )
    }

    @MainActor
    private func fetchAlbumInfo() {
        guard !isFetchingInfo else { return }
        let targetAlbum = displayAlbum
        let targetId = targetAlbum.id
        isFetchingInfo = true
        fetchInfoMessage = nil
        Task { @MainActor in
            defer { isFetchingInfo = false }
            guard let metadata = await ArtistMetadataService.shared.fetchAlbumDetails(
                title: targetAlbum.title,
                artist: targetAlbum.artistName ?? "",
                year: targetAlbum.year
            ) else {
                if album.id == targetId {
                    fetchInfoMessage = "No online details found (offline or unavailable)."
                }
                return
            }
            try? AppDatabase.shared.updateAlbumMetadata(
                albumId: targetId,
                releaseDate: metadata.releaseDate,
                recordLabel: metadata.recordLabel,
                summary: metadata.summary,
                genre: metadata.genre
            )
            if album.id == targetId {
                if let latest = try? AppDatabase.shared.fetchAlbum(byId: targetId) {
                    refreshedAlbum = latest
                }
                fetchInfoMessage = nil
            }
            NotificationCenter.default.post(
                name: .albumMetadataDidUpdate,
                object: nil,
                userInfo: ["albumId": targetId]
            )
        }
    }

    @ViewBuilder
    private var artworkView: some View {
        if let path = album.artworkCachePath,
           let cacheDir = ImageDownsampler.artworkCacheDirectory() {
            CachedAsyncImage(url: cacheDir.appendingPathComponent(path)) { placeholderArt }
            .scaledToFill()
        } else {
            placeholderArt
        }
    }

    private var placeholderArt: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(
                LinearGradient(
                    colors: [
                        themeManager.accentColor.color.opacity(0.45),
                        themeManager.accentColor.color.opacity(0.2)
                    ],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
            )
            .overlay(
                Image(systemName: "music.note")
                    .font(.system(size: 40))
                    .foregroundStyle(.primary.opacity(0.3))
            )
    }

    private func playAll() {
        guard !tracks.isEmpty else { return }
        playbackVM.play(track: tracks[0], queue: tracks, startIndex: 0)
    }
}

// MARK: - Album Detail Context Menu

struct AlbumDetailContextMenu: View {
    let album: AlbumViewModel
    let tracks: [TrackViewModel]
    let playbackVM: PlaybackViewModel
    var onToggleFavorite: (() -> Void)? = nil
    var onFetchInfo: (() -> Void)? = nil
    
    @EnvironmentObject var playlistManager: PlaylistManager
    @Environment(\.openWindow) var openWindow
    
    var body: some View {
        let editablePlaylists = playlistManager.playlists.filter { !$0.isSmart }
        Button {
            if let first = tracks.first {
                playbackVM.play(track: first, queue: tracks, startIndex: 0, context: .album(albumId: album.id))
            }
        } label: {
            Label("Play", systemImage: "play.fill")
        }
        Button {
            playbackVM.playShuffled(tracks: tracks)
        } label: {
            Label("Shuffle Play", systemImage: "shuffle")
        }
        Divider()
        Button {
            for track in tracks.reversed() {
                playbackVM.playNext(track)
            }
        } label: {
            Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward")
        }
        Button {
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
                        playlistManager.addTracks(to: playlist.id, trackIds: tracks.map { $0.id })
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
            } else if (try? AppDatabase.shared.toggleAlbumFavorite(forAlbumId: album.id)) != nil {
                NotificationCenter.default.post(name: .libraryDidUpdate, object: nil)
            }
        } label: {
            Label(
                album.isFavorite ? "Undo Favorite Album" : "Favorite Album",
                systemImage: album.isFavorite ? "heart.slash" : "heart"
            )
        }
        if let onFetchInfo {
            Button(action: onFetchInfo) {
                Label("Fetch Album Info", systemImage: "info.circle")
            }
        }
        Button {
            if let artist = LibraryFinderHelper.firstArtist(forAlbumId: album.id) {
                playbackVM.navigateToArtist(artist)
            } else if let first = tracks.first {
                playbackVM.navigateToArtist(for: first)
            }
        } label: {
            Label("Go to Artist", systemImage: "person")
        }
        let allCloudTracks = !tracks.isEmpty && tracks.allSatisfy(\.isCloudTrack)
        if allCloudTracks, let firstCloud = tracks.first {
            Button {
                playbackVM.openInPCloudWeb(for: firstCloud)
            } label: {
                Label("Open Folder in pCloud Web", systemImage: "safari")
            }
            if let cachedURL = playbackVM.cachedCloudAudioURL(for: firstCloud) {
                Button {
                    PlaybackViewModel.showInFinder(path: cachedURL.path)
                } label: {
                    Label("Reveal Cached Audio in Finder", systemImage: "folder")
                }
            }
            Button {
                playbackVM.copyCloudURI(for: firstCloud)
            } label: {
                Label("Copy Cloud URI", systemImage: "doc.on.doc")
            }
        } else if let firstLocal = tracks.first(where: { !$0.isCloudTrack }) {
            Button {
                PlaybackViewModel.showInFinder(path: firstLocal.filePath)
            } label: {
                Label("Show in Finder", systemImage: "folder")
            }
        } else if tracks.isEmpty,
                  let path = LibraryFinderHelper.firstTrackPath(forAlbumId: album.id),
                  !CloudMediaURI.isCloudURI(path) {
            Button {
                PlaybackViewModel.showInFinder(path: path)
            } label: {
                Label("Show in Finder", systemImage: "folder")
            }
        }
    }
}

// MARK: - Track Row

struct AlbumTrackRow: View {
    let track: TrackViewModel
    let isPlaying: Bool
    let playbackVM: PlaybackViewModel
    
    var onPlayNext: (() -> Void)? = nil
    var onEnqueue: (() -> Void)? = nil
    let allTracks: [TrackViewModel]
    let index: Int
    
    @State private var isFavoriteLocal = false
    @State private var isHovered = false
    @EnvironmentObject var playlistManager: PlaylistManager
    @EnvironmentObject var themeManager: ThemeManager
    @Environment(\.openWindow) var openWindow

    var body: some View {
        HStack(spacing: 12) {
            // Track number / playing indicator
            ZStack {
                if isPlaying {
                    Image(systemName: "waveform")
                        .font(.system(size: 11))
                        .foregroundStyle(themeManager.accentColor.color)
                } else {
                    Text(track.trackNumber.map { String($0) } ?? "–")
                        .font(.system(size: 12, design: .rounded))
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(width: 24, alignment: .center)

            Text(track.title)
                .font(.system(size: 13, design: .rounded))
                .foregroundStyle(isPlaying ? themeManager.accentColor.color : .primary)
                .lineLimit(1)

            Spacer()

            HStack(spacing: 6) {
                // Hi-Res Badge
                if track.bitDepth >= 24 {
                    Text("Hi-Res")
                        .font(.system(size: 8, weight: .bold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.15))
                        .foregroundStyle(.orange)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }

                let isMultichannel = MultichannelBadgeHelper.isMultichannel(track)

                // Dolby indicator (sleek Double-D only; hide extension badge for multichannel tracks)
                if isMultichannel {
                    DolbyInlineIcon(
                        height: 8,
                        color: isPlaying ? themeManager.accentColor.color : .primary.opacity(0.68)
                    )
                }

                // File Type Badge (non-Dolby tracks)
                if !isMultichannel {
                    let ext = (track.filePath as NSString).pathExtension.uppercased()
                    Text(ext.isEmpty ? "AUDIO" : ext)
                        .font(.system(size: 8, weight: .bold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.gray.opacity(0.2))
                        .foregroundStyle(.secondary)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }

                // Sample rate badge
                Text("\(track.sampleRate / 1000)kHz·\(track.bitDepth)bit")
                    .font(.system(size: 9, weight: .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(badgeColor(for: track).opacity(0.15))
                    .foregroundStyle(badgeColor(for: track))
                    .clipShape(RoundedRectangle(cornerRadius: 4))

                // Favorite Button
                Button(action: {
                    if let _ = try? playlistManager.toggleFavorite(forTrackId: track.id) {
                        isFavoriteLocal.toggle()
                    }
                }) {
                    Image(systemName: isFavoriteLocal ? "heart.fill" : "heart")
                        .foregroundColor(isFavoriteLocal ? .red : .primary.opacity(isHovered ? 0.4 : 0))
                }
                .buttonStyle(.plain)
                .frame(width: 24)

                Text(formatDuration(track.duration))
                    .font(.system(size: 12, design: .rounded))
                    .foregroundStyle(.secondary)
                    .frame(width: 40, alignment: .trailing)
            }
        }
        .padding(.vertical, 4)
        .background(isHovered ? Color.primary.opacity(0.05) : Color.clear)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onAppear {
            isFavoriteLocal = track.isFavorite
        }
        .onChange(of: track.isFavorite) { newValue in
            isFavoriteLocal = newValue
        }
        .contextMenu {
            TrackAppleContextMenuItems(
                track: track,
                playbackVM: playbackVM,
                onPlayNext: onPlayNext,
                onEnqueue: onEnqueue,
                onToggleFavorite: {
                    playbackVM.toggleFavorite(for: track)
                    isFavoriteLocal.toggle()
                }
            )
        }
    }

    private func formatDuration(_ seconds: Double) -> String {
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func badgeColor(for track: TrackViewModel) -> Color {
        if track.sampleRate >= 96000 {
            return Color(red: 0.8, green: 0.6, blue: 0.0)
        } else if track.sampleRate > 48000 || track.bitDepth > 16 {
            return .yellow
        }
        return .blue
    }
}

private struct AlbumDetailRepeatButton: View {
    @ObservedObject var playbackVM: PlaybackViewModel
    let accentColor: Color

    private var isActive: Bool {
        playbackVM.repeatMode != .off
    }

    var body: some View {
        Button {
            playbackVM.cycleRepeatMode()
        } label: {
            Image(systemName: playbackVM.repeatMode.systemImage)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isActive ? accentColor : .primary)
                .frame(width: 30, height: 30)
                .background(Color.primary.opacity(0.12), in: Circle())
                .overlay(Circle().stroke(isActive ? accentColor.opacity(0.45) : Color.primary.opacity(0.22), lineWidth: 0.75))
        }
        .buttonStyle(.plain)
        .help(playbackVM.repeatMode.helpText)
    }
}

private struct AlbumMetadataEditSheet: View {
    let album: AlbumViewModel
    let hasOAuthCloudFLAC: Bool
    let hasPubLinkCloud: Bool
    let onSave: (String, String?, Int?, String?, String?, String?, Bool) async -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var genre: String
    @State private var yearText: String
    @State private var releaseDate: String
    @State private var recordLabel: String
    @State private var summary: String
    @State private var syncToPCloud = false
    @State private var isSaving = false

    init(
        album: AlbumViewModel,
        hasOAuthCloudFLAC: Bool = false,
        hasPubLinkCloud: Bool = false,
        onSave: @escaping (String, String?, Int?, String?, String?, String?, Bool) async -> Void
    ) {
        self.album = album
        self.hasOAuthCloudFLAC = hasOAuthCloudFLAC
        self.hasPubLinkCloud = hasPubLinkCloud
        self.onSave = onSave
        self._title = State(initialValue: album.title)
        self._genre = State(initialValue: album.genre ?? "")
        self._yearText = State(initialValue: album.year.map(String.init) ?? "")
        self._releaseDate = State(initialValue: album.releaseDate ?? "")
        self._recordLabel = State(initialValue: album.recordLabel ?? "")
        self._summary = State(initialValue: album.summary ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit Album Info")
                .font(.system(size: 16, weight: .bold, design: .rounded))

            Text("Updates album details and writes Title/Genre/Year tags to FLAC tracks inside this album.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)

            Form {
                TextField("Album Title", text: $title)
                TextField("Genre", text: $genre)
                TextField("Year", text: $yearText)
                TextField("Release Date", text: $releaseDate)
                TextField("Record Label", text: $recordLabel)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Summary")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    TextEditor(text: $summary)
                        .font(.system(size: 12))
                        .frame(minHeight: 80)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.14), lineWidth: 1))
                }

                if hasOAuthCloudFLAC || hasPubLinkCloud {
                    Section("pCloud Sync") {
                        if hasOAuthCloudFLAC {
                            Toggle("Also update source files in pCloud (re-upload)", isOn: $syncToPCloud)
                        }
                        if hasPubLinkCloud {
                            Label("Share Link tracks are read-only on pCloud — saved locally", systemImage: "info.circle")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    guard !isSaving else { return }
                    isSaving = true
                    let parsedYear = Int(yearText.trimmingCharacters(in: .whitespacesAndNewlines))
                    let shouldSyncToPCloud = syncToPCloud
                    Task { @MainActor in
                        await onSave(
                            title,
                            genre.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : genre,
                            parsedYear,
                            releaseDate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : releaseDate,
                            recordLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : recordLabel,
                            summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : summary,
                            shouldSyncToPCloud
                        )
                        isSaving = false
                        dismiss()
                    }
                } label: {
                    if isSaving {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Save")
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSaving)
            }
        }
        .padding(20)
        .frame(width: 440, height: (hasOAuthCloudFLAC || hasPubLinkCloud) ? 545 : 480)
    }
}
