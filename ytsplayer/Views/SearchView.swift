// SearchView.swift
// ytsplayer

import SwiftUI

struct SearchView: View {
    @ObservedObject var searchVM: SearchViewModel
    @ObservedObject var libraryVM: LibraryViewModel
    let playbackVM: PlaybackViewModel
    var onSelectPlaylist: ((Int64) -> Void)? = nil

    @EnvironmentObject var heroState: HeroState
    @EnvironmentObject var themeManager: ThemeManager
    @EnvironmentObject var playlistManager: PlaylistManager
    @Environment(\.openWindow) var openWindow
    @FocusState private var isSearchFieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            // Search field
            HStack {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search tracks…", text: $searchVM.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .focused($isSearchFieldFocused)
                if !searchVM.query.isEmpty {
                    Button(action: { searchVM.query = "" }) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                if searchVM.isSearching {
                    ProgressView().controlSize(.small)
                }
            }
            .padding(10)
            .background(.thinMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .padding(.horizontal, 20)
            .padding(.top, 24)

            // Filter Pills
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(SearchFilter.allCases, id: \.self) { filter in
                        Button(action: {
                            searchVM.selectedFilter = filter
                        }) {
                            Text(filter.rawValue)
                                .font(.system(size: 13, weight: .medium))
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                                .background(searchVM.selectedFilter == filter ? themeManager.accentColor.color : Color.primary.opacity(0.1))
                                .foregroundStyle(searchVM.selectedFilter == filter ? .white : .primary)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }

            Divider()

            if searchVM.hasNoResults {
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: "music.note.list")
                        .font(.system(size: 40))
                        .foregroundStyle(.tertiary)
                    Text("No results for '\(searchVM.query)'")
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            } else {
                List {
                    if !searchVM.artistResults.isEmpty && (searchVM.selectedFilter == .all || searchVM.selectedFilter == .artist) {
                        Section(header: Text("Artists").font(.system(size: 14, weight: .bold)).foregroundStyle(.primary)) {
                            ForEach(searchVM.artistResults) { artist in
                                HStack(spacing: 12) {
                                    artistThumbnail(for: artist)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(artist.name)
                                            .font(.system(size: 13, weight: .medium))
                                            .lineLimit(1)
                                        Text("\(artist.albumCount) album\(artist.albumCount == 1 ? "" : "s")")
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) {
                                        heroState.selectedArtist = artist
                                    }
                                }
                                .contextMenu {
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
                                    Button {
                                        LibraryFinderHelper.revealFirstTrack(forArtistId: artist.id)
                                    } label: {
                                        Label("Show in Finder", systemImage: "folder")
                                    }
                                }
                            }
                        }
                    }

                    if !searchVM.albumResults.isEmpty && (searchVM.selectedFilter == .all || searchVM.selectedFilter == .album) {
                        Section(header: Text("Albums").font(.system(size: 14, weight: .bold)).foregroundStyle(.primary)) {
                            ForEach(searchVM.albumResults) { album in
                                HStack(spacing: 12) {
                                    albumThumbnail(for: album)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(album.title)
                                            .font(.system(size: 13, weight: .medium))
                                            .lineLimit(1)
                                        Text(albumSubtitle(for: album))
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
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
                    }

                    if !searchVM.playlistResults.isEmpty && (searchVM.selectedFilter == .all || searchVM.selectedFilter == .playlist) {
                        Section(header: Text("Playlists").font(.system(size: 14, weight: .bold)).foregroundStyle(.primary)) {
                            ForEach(searchVM.playlistResults) { playlist in
                                HStack(spacing: 12) {
                                    playlistThumbnail(for: playlist)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(playlist.name)
                                            .font(.system(size: 13, weight: .medium))
                                            .lineLimit(1)
                                        Text("\(playlist.trackCount) track\(playlist.trackCount == 1 ? "" : "s")")
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    onSelectPlaylist?(playlist.id)
                                }
                                .contextMenu {
                                    Button("Play") {
                                        let tracks = playlistManager.fetchTracks(forPlaylistId: playlist.id)
                                        if let first = tracks.first {
                                            playbackVM.play(track: first, queue: tracks, startIndex: 0, context: .allTracks)
                                        }
                                    }
                                    Button("Shuffle Play") {
                                        let tracks = playlistManager.fetchTracks(forPlaylistId: playlist.id)
                                        playbackVM.playShuffled(tracks: tracks)
                                    }
                                    Divider()
                                    Button {
                                        LibraryFinderHelper.revealFirstTrack(forPlaylistId: playlist.id)
                                    } label: {
                                        Label("Show in Finder", systemImage: "folder")
                                    }
                                }
                            }
                        }
                    }

                    if !searchVM.results.isEmpty && (searchVM.selectedFilter == .all || searchVM.selectedFilter == .songs) {
                        Section(header: Text("Songs").font(.system(size: 14, weight: .bold)).foregroundStyle(.primary)) {
                            ForEach(Array(searchVM.results.enumerated()), id: \.element.id) { index, track in
                                SearchSongRow(
                                    track: track,
                                    playbackVM: playbackVM,
                                    accentColor: themeManager.accentColor.color,
                                    durationString: formatDuration(track.duration)
                                )
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    playbackVM.play(
                                        track: track,
                                        queue: searchVM.results,
                                        startIndex: index
                                    )
                                }
                                .contextMenu {
                                    Button("Play Next") {
                                        playbackVM.playNext(track)
                                    }
                                    Button("Add to Queue") {
                                        playbackVM.enqueue(track)
                                    }
                                    Divider()
                                    Menu("Add to Playlist") {
                                        Button("New Playlist...") {
                                            if let id = playlistManager.createPlaylist(name: "New Playlist") {
                                                playlistManager.addTracks(to: id, trackIds: [track.id])
                                                openWindow(id: "PlaylistEditor", value: id)
                                            }
                                        }
                                        let manualPlaylists = playlistManager.playlists.filter { !$0.isSmart }
                                        if !manualPlaylists.isEmpty {
                                            Divider()
                                            ForEach(manualPlaylists) { playlist in
                                                Button(playlist.name) {
                                                    playlistManager.addTracks(to: playlist.id, trackIds: [track.id])
                                                    openWindow(id: "PlaylistEditor", value: playlist.id)
                                                }
                                            }
                                        }
                                    }
                                    Divider()
                                    Button {
                                        PlaybackViewModel.showInFinder(path: track.filePath)
                                    } label: {
                                        Label("Show in Finder", systemImage: "folder")
                                    }
                                }
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
        .onAppear {
            DispatchQueue.main.async {
                isSearchFieldFocused = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .openSearch)) { _ in
            DispatchQueue.main.async {
                isSearchFieldFocused = true
            }
        }
    }

    // MARK: - Thumbnails & Formatting

    @ViewBuilder
    private func artistThumbnail(for artist: ArtistViewModel) -> some View {
        Group {
            if let path = artist.artworkCachePath,
               let cacheDir = ImageDownsampler.artworkCacheDirectory() {
                CachedAsyncImage(url: cacheDir.appendingPathComponent(path)) {
                    artistFallbackCircle(for: artist)
                }
                .scaledToFill()
            } else {
                artistFallbackCircle(for: artist)
            }
        }
        .frame(width: 40, height: 40)
        .clipShape(Circle())
    }

    private func artistFallbackCircle(for artist: ArtistViewModel) -> some View {
        Circle()
            .fill(
                LinearGradient(
                    colors: [themeManager.accentColor.color.opacity(0.65), .indigo.opacity(0.75)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .overlay(
                Text(String(artist.name.prefix(1)).uppercased())
                    .font(.system(size: 16, weight: .bold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.92))
            )
    }

    @ViewBuilder
    private func albumThumbnail(for album: AlbumViewModel) -> some View {
        Group {
            if let path = album.artworkCachePath,
               let cacheDir = ImageDownsampler.artworkCacheDirectory() {
                CachedAsyncImage(url: cacheDir.appendingPathComponent(path)) {
                    albumFallback(for: album)
                }
                .scaledToFill()
            } else {
                albumFallback(for: album)
            }
        }
        .frame(width: 40, height: 40)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func albumFallback(for album: AlbumViewModel) -> some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(
                LinearGradient(
                    colors: [
                        Color(hue: Double(album.id % 10) / 10.0, saturation: 0.45, brightness: 0.35),
                        Color(hue: Double((album.id + 3) % 10) / 10.0, saturation: 0.35, brightness: 0.22)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .overlay(
                Image(systemName: "square.stack.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(.white.opacity(0.75))
            )
    }

    private func albumSubtitle(for album: AlbumViewModel) -> String {
        var parts: [String] = [album.artistName ?? "Unknown"]
        if let year = album.year {
            parts.append(String(year))
        }
        parts.append("\(album.trackCount) track\(album.trackCount == 1 ? "" : "s")")
        return parts.joined(separator: " • ")
    }

    @ViewBuilder
    private func playlistThumbnail(for playlist: PlaylistViewModel) -> some View {
        Group {
            if let path = playlist.firstArtworkCachePath,
               let cacheDir = ImageDownsampler.artworkCacheDirectory() {
                CachedAsyncImage(url: cacheDir.appendingPathComponent(path)) {
                    playlistFallback(for: playlist)
                }
                .scaledToFill()
            } else {
                playlistFallback(for: playlist)
            }
        }
        .frame(width: 40, height: 40)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func playlistFallback(for playlist: PlaylistViewModel) -> some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color.primary.opacity(0.08))
            .overlay(
                Image(systemName: playlist.isSmart ? "wand.and.stars" : "music.note.list")
                    .font(.system(size: 16))
                    .foregroundStyle(themeManager.accentColor.color)
            )
    }

    private func formatDuration(_ sec: Double) -> String {
        let t = Int(sec)
        return String(format: "%d:%02d", t / 60, t % 60)
    }
}

// MARK: - Search Song Row

private struct SearchSongRow: View {
    let track: TrackViewModel
    @ObservedObject var playbackVM: PlaybackViewModel
    let accentColor: Color
    let durationString: String

    private var isActive: Bool {
        playbackVM.currentTrack?.id == track.id
    }

    private var isHiRes: Bool {
        track.bitDepth >= 24 || track.sampleRate >= 96000
    }

    private var formatExtension: String {
        (track.filePath as NSString).pathExtension.uppercased()
    }

    var body: some View {
        HStack(spacing: 12) {
            songThumbnail

            VStack(alignment: .leading, spacing: 3) {
                Text(track.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isActive ? accentColor : .primary)
                    .lineLimit(1)
                HStack(spacing: 4) {
                    if let artist = track.artistName {
                        Text(artist)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    if let album = track.albumTitle {
                        Text("·")
                            .foregroundStyle(.tertiary)
                        Text(album)
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                }
                .lineLimit(1)
            }

            Spacer()

            HStack(spacing: 5) {
                let isMultichannel = MultichannelBadgeHelper.isMultichannel(track)
                if isMultichannel {
                    DolbyInlineIcon(
                        height: 7.5,
                        color: isActive ? accentColor : .primary.opacity(0.68)
                    )
                }
                if isHiRes {
                    miniBadge("Hi-Res", color: Color(red: 0.9, green: 0.75, blue: 0.2))
                }
                if !isMultichannel && !formatExtension.isEmpty {
                    miniBadge(formatExtension, color: .secondary)
                }
            }

            Text(durationString)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(minWidth: 36, alignment: .trailing)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var songThumbnail: some View {
        Group {
            if let path = track.albumArtworkPath,
               let cacheDir = ImageDownsampler.artworkCacheDirectory() {
                CachedAsyncImage(url: cacheDir.appendingPathComponent(path)) {
                    songFallback
                }
                .scaledToFill()
            } else {
                songFallback
            }
        }
        .frame(width: 36, height: 36)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private var songFallback: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(Color.primary.opacity(0.08))
            .overlay(
                Image(systemName: "music.note")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            )
    }

    private func miniBadge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 8.5, weight: .semibold, design: .rounded))
            .textCase(.uppercase)
            .tracking(0.4)
            .lineLimit(1)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .foregroundStyle(color.opacity(0.9))
            .background(Capsule().stroke(color.opacity(0.3), lineWidth: 0.8))
    }
}
