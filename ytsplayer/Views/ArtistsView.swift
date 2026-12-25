// ArtistsView.swift
// ytsplayer

import SwiftUI

struct ArtistsView: View {
    @ObservedObject var libraryVM: LibraryViewModel
    let playbackVM: PlaybackViewModel
    var onSearchTapped: (() -> Void)? = nil

    @EnvironmentObject var heroState: HeroState
    @EnvironmentObject var themeManager: ThemeManager

    @AppStorage("artistsIsGridView") private var isGridView = true

    private let columns = [GridItem(.adaptive(minimum: 140, maximum: 180), spacing: 20)]

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text("Library")
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(.primary.opacity(0.5))
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.3))
                Text("Artists")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.primary)
                Spacer()

                // View Toggles (Grid / List)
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
                .padding(.trailing, 16)

                if let onSearchTapped = onSearchTapped {
                    Button(action: onSearchTapped) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(Color.primary.opacity(0.8))
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .padding(.trailing, 16)
                }

                Text("\(libraryVM.artists.count) artists")
                    .font(.system(size: 12))
                    .foregroundStyle(.primary.opacity(0.4))
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider().background(Color.primary.opacity(0.1))

            ScrollView {
                if isGridView {
                    LazyVGrid(columns: columns, spacing: 24) {
                        ForEach(libraryVM.artists) { artist in
                            ArtistCard(
                                artist: artist,
                                isSelected: heroState.selectedArtist?.id == artist.id,
                                accentColor: themeManager.accentColor.color,
                                onPlayAll: { playAllTracks(for: artist) }
                            )
                            .equatable()
                            .onTapGesture {
                                withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) {
                                    heroState.selectedArtist = artist
                                }
                            }
                            .contextMenu {
                                ArtistContextMenu(
                                    artist: artist,
                                    libraryVM: libraryVM,
                                    playbackVM: playbackVM
                                )
                            }
                        }
                    }
                    .padding(20)
                } else {
                    LazyVStack(spacing: 12) {
                        ForEach(libraryVM.artists) { artist in
                            ArtistListRow(
                                artist: artist,
                                isSelected: heroState.selectedArtist?.id == artist.id,
                                accentColor: themeManager.accentColor.color
                            )
                            .onTapGesture {
                                withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) {
                                    heroState.selectedArtist = artist
                                }
                            }
                            .contextMenu {
                                ArtistContextMenu(
                                    artist: artist,
                                    libraryVM: libraryVM,
                                    playbackVM: playbackVM
                                )
                            }
                        }
                    }
                    .padding(20)
                }
            }
        }
    }

    private func playAllTracks(for artist: ArtistViewModel) {
        let tracks = libraryVM.fetchTracks(for: artist)
        if let first = tracks.first {
            playbackVM.play(track: first, queue: tracks, startIndex: 0)
        }
    }
}

struct ArtistContextMenu: View {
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
            LibraryFinderHelper.revealFirstTrack(forArtistId: artist.id)
        } label: {
            Label("Show in Finder", systemImage: "folder")
        }
    }
}

struct ArtistListRow: View {
    let artist: ArtistViewModel
    var isSelected: Bool = false
    var accentColor: Color = .purple
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 16) {
            // Tiny Circular Thumbnail
            Group {
                if let path = artist.artworkCachePath,
                   let cacheDir = ImageDownsampler.artworkCacheDirectory() {
                    let url = cacheDir.appendingPathComponent(path)
                    CachedAsyncImage(url: url) {
                        fallbackCircle
                    }
                    .scaledToFill()
                } else {
                    fallbackCircle
                }
            }
            .frame(width: 48, height: 48)
            .clipShape(Circle())
            .overlay(
                Circle()
                    .stroke(accentColor.opacity(isSelected ? 0.9 : 0), lineWidth: isSelected ? 2 : 0)
            )

            // Details
            VStack(alignment: .leading, spacing: 4) {
                Text(artist.name)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(isSelected ? accentColor : .primary)
                Text("\(artist.albumCount) Album\(artist.albumCount == 1 ? "" : "s") • \(artist.trackCount) Song\(artist.trackCount == 1 ? "" : "s")")
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(.secondary)
            }

            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(isSelected ? accentColor.opacity(0.12) : (isHovered ? Color.primary.opacity(0.05) : Color.clear))
        )
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.1)) {
                isHovered = hovering
            }
        }
        .contentShape(Rectangle())
    }

    private var fallbackCircle: some View {
        Circle()
            .fill(
                LinearGradient(
                    colors: [accentColor.opacity(0.65), accentColor.opacity(0.35)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .overlay(
                Text(String(artist.name.prefix(1)).uppercased())
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white.opacity(0.9))
            )
    }
}

struct ArtistCard: View, Equatable {
    let artist: ArtistViewModel
    var isSelected: Bool = false
    var accentColor: Color = .purple
    var onPlayAll: (() -> Void)? = nil

    static func == (lhs: ArtistCard, rhs: ArtistCard) -> Bool {
        lhs.artist == rhs.artist &&
        lhs.isSelected == rhs.isSelected &&
        lhs.accentColor == rhs.accentColor
    }

    @State private var isHovered = false

    var body: some View {
        VStack(spacing: 12) {
            Group {
                if let path = artist.artworkCachePath,
                   let cacheDir = ImageDownsampler.artworkCacheDirectory() {
                    let url = cacheDir.appendingPathComponent(path)
                    CachedAsyncImage(url: url) {
                        fallbackCircle
                    }
                    .scaledToFill()
                } else {
                    fallbackCircle
                }
            }
            .frame(width: 130, height: 130)
            .clipShape(Circle())
            .overlay {
                if isHovered {
                    Button(action: { onPlayAll?() }) {
                        Circle()
                            .fill(Color.black.opacity(0.62))
                            .frame(width: 48, height: 48)
                            .overlay(
                                Image(systemName: "play.fill")
                                    .font(.system(size: 20))
                                    .foregroundStyle(.white)
                                    .padding(.leading, 3)
                            )
                            .overlay(
                                Circle()
                                    .stroke(Color.white.opacity(0.2), lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .transition(.opacity.combined(with: .scale(scale: 0.85)))
                }
            }
            .overlay(
                Circle()
                    .stroke(
                        accentColor.opacity(isSelected ? 0.9 : 0),
                        lineWidth: isSelected ? 3 : 0
                    )
            )
            .background(
                Circle()
                    .fill(Color.black)
                    .shadow(
                        color: .black.opacity(isHovered ? 0.4 : 0.2),
                        radius: isHovered ? 12 : 5,
                        y: isHovered ? 6 : 3
                    )
            )
            .scaleEffect(isHovered ? 1.03 : 1.0)
            .animation(.spring(response: 0.35, dampingFraction: 0.65), value: isHovered)

            Text(artist.name)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(isSelected ? accentColor : .primary)
                .lineLimit(1)

            Text("\(artist.albumCount) Album\(artist.albumCount == 1 ? "" : "s") • \(artist.trackCount) Song\(artist.trackCount == 1 ? "" : "s")")
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(.primary.opacity(0.5))
        }
        .onHover { isHovered = $0 }
        .contentShape(Rectangle())
    }

    private var fallbackCircle: some View {
        Circle()
            .fill(
                LinearGradient(
                    colors: [accentColor.opacity(0.65), accentColor.opacity(0.35)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .overlay(
                Text(String(artist.name.prefix(1)).uppercased())
                    .font(.system(size: 40, weight: .bold))
                    .foregroundStyle(.white.opacity(0.9))
            )
    }
}
