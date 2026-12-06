// ArtistDetailView.swift
// ytsplayer

import SwiftUI

struct ArtistDetailView: View {
    let artist: ArtistViewModel
    let initialTracks: [TrackViewModel]
    @State private var refreshedOverride: (artistId: Int64, tracks: [TrackViewModel])? = nil
    let playbackVM: PlaybackViewModel
    var onClose: (() -> Void)? = nil

    @EnvironmentObject var themeManager: ThemeManager

    private var tracks: [TrackViewModel] {
        if let refreshedOverride, refreshedOverride.artistId == artist.id {
            return refreshedOverride.tracks
        }
        return initialTracks
    }

    init(artist: ArtistViewModel, tracks: [TrackViewModel], playbackVM: PlaybackViewModel, onClose: (() -> Void)? = nil) {
        self.artist = artist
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
                    if let path = artist.artworkCachePath,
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
                        artworkView
                            .frame(width: 130, height: 130)
                            .clipShape(Circle())
                            .shadow(color: .black.opacity(0.35), radius: 14)

                        VStack(alignment: .leading, spacing: 6) {
                            Text(artist.name)
                                .font(.system(size: 24, weight: .bold, design: .rounded))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                                .minimumScaleFactor(0.8)

                            Text("\(artist.albumCount) Album\(artist.albumCount == 1 ? "" : "s") • \(tracks.count) Track\(tracks.count == 1 ? "" : "s")")
                                .font(.system(size: 13, design: .rounded))
                                .foregroundStyle(.secondary)

                            HStack(spacing: 10) {
                                Button(action: playAll) {
                                    Label("Play All", systemImage: "play.fill")
                                        .font(.system(size: 13, weight: .semibold))
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 7)
                                        .background(themeManager.accentColor.color)
                                        .foregroundStyle(.white)
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                                .disabled(tracks.isEmpty)

                                Button(action: shuffleAll) {
                                    Label("Shuffle", systemImage: "shuffle")
                                        .font(.system(size: 13, weight: .semibold))
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 7)
                                        .background(themeManager.accentColor.color.opacity(0.16))
                                        .foregroundStyle(themeManager.accentColor.color)
                                        .clipShape(Capsule())
                                        .overlay(
                                            Capsule()
                                                .stroke(themeManager.accentColor.color.opacity(0.35), lineWidth: 1)
                                        )
                                }
                                .buttonStyle(.plain)
                                .disabled(tracks.isEmpty)
                            }
                            .padding(.top, 4)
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

            // ── Track List (grouped by album) ──────────────────────────────
            List {
                ForEach(albumSections) { section in
                    Section {
                        ForEach(section.items, id: \.track.id) { item in
                            AlbumTrackRow(
                                track: item.track,
                                isPlaying: playbackVM.currentTrack?.id == item.track.id && playbackVM.isPlaying,
                                onPlayNext: { playbackVM.playNext(item.track) },
                                onEnqueue: { playbackVM.enqueue(item.track) },
                                allTracks: tracks,
                                index: item.index
                            )
                            .listRowBackground(
                                playbackVM.currentTrack?.id == item.track.id
                                    ? themeManager.accentColor.color.opacity(0.12)
                                    : Color.clear
                            )
                            .onTapGesture {
                                playbackVM.play(track: item.track, queue: tracks, startIndex: item.index)
                            }
                        }
                    } header: {
                        Text(section.title)
                            .font(.system(size: 13, weight: .bold, design: .rounded))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                }
            }
            .listStyle(.plain)
        }
        .frame(minWidth: 300, minHeight: 400)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .liquidGlassBackground(cornerRadius: 24)
        .onChange(of: artist.id) { _ in
            refreshedOverride = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryDidUpdate)) { _ in
            let currentArtistId = artist.id
            if let refreshed = try? AppDatabase.shared.fetchTracks(forArtistId: currentArtistId) {
                refreshedOverride = (artistId: currentArtistId, tracks: refreshed)
            }
        }
    }

    private struct AlbumSection: Identifiable {
        let id: String
        let title: String
        let items: [(index: Int, track: TrackViewModel)]
    }

    private var albumSections: [AlbumSection] {
        var sections: [AlbumSection] = []
        for (index, track) in tracks.enumerated() {
            let title = track.albumTitle ?? "Unknown Album"
            if let last = sections.last, last.title == title {
                sections[sections.count - 1] = AlbumSection(
                    id: last.id,
                    title: last.title,
                    items: last.items + [(index: index, track: track)]
                )
            } else {
                sections.append(
                    AlbumSection(
                        id: "\(sections.count)-\(title)",
                        title: title,
                        items: [(index: index, track: track)]
                    )
                )
            }
        }
        return sections
    }

    @ViewBuilder
    private var artworkView: some View {
        if let path = artist.artworkCachePath,
           let cacheDir = ImageDownsampler.artworkCacheDirectory() {
            CachedAsyncImage(url: cacheDir.appendingPathComponent(path)) {
                fallbackCircle
            }
            .scaledToFill()
        } else {
            fallbackCircle
        }
    }

    private var fallbackCircle: some View {
        Circle()
            .fill(
                LinearGradient(
                    colors: [
                        themeManager.accentColor.color.opacity(0.65),
                        themeManager.accentColor.color.opacity(0.35)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .overlay(
                Text(String(artist.name.prefix(1)).uppercased())
                    .font(.system(size: 48, weight: .bold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.9))
            )
    }

    private func playAll() {
        guard let first = tracks.first else { return }
        playbackVM.play(track: first, queue: tracks, startIndex: 0)
    }

    private func shuffleAll() {
        guard !tracks.isEmpty else { return }
        playbackVM.playShuffled(tracks: tracks)
    }
}
