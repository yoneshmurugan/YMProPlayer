// AlbumDetailView.swift
// ytsplayer

import SwiftUI

struct AlbumDetailView: View {
    let album: AlbumViewModel
    let initialTracks: [TrackViewModel]
    @State private var refreshedOverride: (albumId: Int64, tracks: [TrackViewModel])? = nil
    let playbackVM: PlaybackViewModel
    var onClose: (() -> Void)? = nil
    
    @Environment(\.heroNamespace) private var heroNamespace
    @EnvironmentObject var themeManager: ThemeManager

    private var tracks: [TrackViewModel] {
        if let refreshedOverride, refreshedOverride.albumId == album.id {
            return refreshedOverride.tracks
        }
        return initialTracks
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
                                        album: album,
                                        tracks: tracks,
                                        playbackVM: playbackVM
                                    )
                                }
                            
                            AlbumCornerFormatBadges(
                                isHiRes: album.isHiRes,
                                hasDolby: album.hasDolby,
                                badgeHeight: 24
                            )
                            .padding(8)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text(album.title)
                                .font(.system(size: 24, weight: .bold, design: .rounded))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                                .minimumScaleFactor(0.8)
                        if let artist = album.artistName {
                            Text(artist)
                                .font(.system(size: 15, design: .rounded))
                                .foregroundStyle(.primary.opacity(0.75))
                        }
                        HStack(spacing: 10) {
                            if let year = album.year {
                                Text(String(year))
                                    .font(.system(size: 12))
                                    .foregroundStyle(.primary.opacity(0.55))
                            }
                            Text("\(album.trackCount) tracks")
                                .font(.system(size: 12))
                                .foregroundStyle(.primary.opacity(0.55))
                        }

                        // Play all button
                        Button(action: playAll) {
                            Label("Play All", systemImage: "play.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: true)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 7)
                                .background(Color.primary.opacity(0.15))
                                .clipShape(Capsule())
                                .overlay(Capsule().stroke(Color.primary.opacity(0.3), lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .foregroundStyle(.primary)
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

            // ── Track List ─────────────────────────────────────────────────
            List(Array(tracks.enumerated()), id: \.element.id) { index, track in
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
                    playbackVM.play(track: track, queue: tracks, startIndex: index, context: .album(albumId: album.id))
                }
            }
            .listStyle(.plain)
        }
        .frame(minWidth: 360, idealWidth: 420, maxWidth: 480, minHeight: 400)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .liquidGlassBackground(cornerRadius: 24)
        .onChange(of: album.id) { _ in
            refreshedOverride = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryDidUpdate)) { _ in
            let currentAlbumId = album.id
            if let refreshed = try? AppDatabase.shared.fetchTracks(forAlbumId: currentAlbumId) {
                refreshedOverride = (albumId: currentAlbumId, tracks: refreshed)
            }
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
            if let artist = LibraryFinderHelper.firstArtist(forAlbumId: album.id) {
                playbackVM.navigateToArtist(artist)
            } else if let first = tracks.first {
                playbackVM.navigateToArtist(for: first)
            }
        } label: {
            Label("Go to Artist", systemImage: "person")
        }
        Button {
            if let path = tracks.first?.filePath ?? LibraryFinderHelper.firstTrackPath(forAlbumId: album.id) {
                PlaybackViewModel.showInFinder(path: path)
            }
        } label: {
            Label("Show in Finder", systemImage: "folder")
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
