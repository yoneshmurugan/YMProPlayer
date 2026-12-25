// NowPlayingInspectorView.swift
// ytsplayer

import SwiftUI
import UniformTypeIdentifiers

struct NowPlayingInspectorView: View {
    @ObservedObject var vm: PlaybackViewModel
    @EnvironmentObject private var playlistManager: PlaylistManager
    var onArtworkTap: (() -> Void)? = nil

    @State private var draggedItem: QueueItem?
    @State private var isContainerDropTargeted = false
    @State private var isRowDropTargeted = false

    @State private var cachedParsedLyrics: [LyricsOverlayView.LyricLine] = []
    @State private var loadedLyricsTrackPath: String? = nil
    @State private var isLoadingLyrics = false
    @State private var lyricsErrorMessage: String? = nil
    @State private var lyricsFetchTask: Task<Void, Never>? = nil

    private var isExternalDropTargeted: Bool {
        isContainerDropTargeted || isRowDropTargeted
    }

    private var artworkURL: URL? {
        guard let path = vm.currentTrack?.albumArtworkPath else { return nil }
        let cacheDir = ImageDownsampler.artworkCacheDirectory()
        return cacheDir?.appendingPathComponent(path)
    }

    var body: some View {
        VStack(spacing: vm.inspectorTab == .lyrics ? 12 : 16) {
            if let track = vm.currentTrack {
                if vm.inspectorTab == .lyrics {
                    compactTrackHeader(track)
                } else {
                    expandedTrackHeader(track)
                }

                // Audio Specs Badge (including Dolby file extension)
                audioQualityPill(for: track)

                // Sleek Apple Music-style Queue / Lyrics switcher
                inspectorTabSwitcher

                Divider().background(Color.primary.opacity(0.1))

                if vm.inspectorTab == .lyrics {
                    lyricsSection(for: track)
                } else {
                    queueSection
                }
            } else {
                VStack(spacing: 16) {
                    Image(systemName: vm.inspectorTab == .lyrics ? "quote.bubble" : "music.note")
                        .font(.system(size: 48))
                        .foregroundStyle(.secondary.opacity(0.5))
                    Text("Not Playing")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding([.horizontal, .bottom], 20)
        .padding(.top, vm.inspectorTab == .lyrics ? 20 : 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .clipped()
        .contentShape(Rectangle())
        .background(
            Color.clear
                .ignoresSafeArea(.container, edges: .top)
                .overlay {
                    ZStack {
                        if let url = artworkURL, vm.currentTrack != nil {
                            CachedAsyncImage(url: url) {
                                Color.clear
                            }
                            .scaledToFill()
                            .blur(radius: 60, opaque: true)
                            .saturation(1.5)
                            .opacity(0.8)
                        } else {
                            fallbackArtwork
                                .blur(radius: 60, opaque: true)
                        }

                        Rectangle()
                            .fill(.ultraThinMaterial)
                    }
                }
                .clipped()
                .allowsHitTesting(false)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.accentColor, lineWidth: isExternalDropTargeted ? 2.5 : 0)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.accentColor.opacity(isExternalDropTargeted ? 0.1 : 0))
                )
                .padding(4)
                .allowsHitTesting(false)
        )
        .onDrop(of: [UTType.fileURL], isTargeted: $isContainerDropTargeted) { providers in
            ExternalDropHelper.handleExternalAudioDrop(providers: providers, playbackVM: vm)
        }
        .onAppear {
            if vm.inspectorTab == .lyrics {
                loadLyricsForCurrentTrack()
            }
        }
        .onChange(of: vm.inspectorTab) { _, tab in
            if tab == .lyrics {
                loadLyricsForCurrentTrack()
            }
        }
        .onChange(of: vm.currentTrack?.filePath) { _, _ in
            lyricsFetchTask?.cancel()
            lyricsFetchTask = nil
            isLoadingLyrics = false
            lyricsErrorMessage = nil
            loadedLyricsTrackPath = nil
            if vm.inspectorTab == .lyrics {
                loadLyricsForCurrentTrack()
            } else {
                cachedParsedLyrics = []
            }
        }
        .onChange(of: vm.currentTrack?.lyrics) { _, newLyrics in
            guard vm.inspectorTab == .lyrics else { return }
            if let newLyrics, !newLyrics.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                cachedParsedLyrics = LyricsOverlayView.parseLyrics(newLyrics)
                lyricsErrorMessage = nil
            } else {
                cachedParsedLyrics = []
                lyricsErrorMessage = nil
            }
            loadedLyricsTrackPath = vm.currentTrack?.filePath
        }
        .onDisappear {
            lyricsFetchTask?.cancel()
            lyricsFetchTask = nil
        }
    }

    // MARK: - Track Headers

    private func expandedTrackHeader(_ track: TrackViewModel) -> some View {
        VStack(spacing: 14) {
            // Large Artwork
            Button(action: { onArtworkTap?() }) {
                ZStack {
                    if let url = artworkURL {
                        CachedAsyncImage(url: url) {
                            fallbackArtwork
                        }
                        .scaledToFit()
                    } else {
                        fallbackArtwork
                    }
                }
                .frame(maxWidth: .infinity)
                .aspectRatio(1, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .shadow(color: .black.opacity(0.3), radius: 15, y: 10)
            }
            .buttonStyle(.plain)
            .focusable(false)
            .contextMenu {
                inspectorTrackMenuItems(for: track, includeQueueActions: false, onRemove: nil)
            }

            // Track Info
            VStack(spacing: 6) {
                Text(track.title)
                    .font(.system(size: 19, weight: .bold, design: .rounded))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .lineLimit(3)

                InspectorLinkText(
                    text: track.artistName ?? "Unknown Artist",
                    font: .system(size: 15, weight: .medium, design: .rounded),
                    baseColor: .secondary,
                    alignment: .center,
                    lineLimit: 2
                ) {
                    vm.navigateToArtist(for: track)
                }

                if let album = track.albumTitle, !album.isEmpty {
                    InspectorLinkText(
                        text: album,
                        font: .system(size: 13, weight: .regular, design: .rounded),
                        baseColor: .secondary.opacity(0.8),
                        alignment: .center,
                        lineLimit: 2
                    ) {
                        vm.navigateToAlbum(for: track)
                    }
                }
            }
            .padding(.horizontal, 4)
            .contentShape(Rectangle())
            .contextMenu {
                inspectorTrackMenuItems(for: track, includeQueueActions: false, onRemove: nil)
            }
        }
    }

    private func compactTrackHeader(_ track: TrackViewModel) -> some View {
        HStack(spacing: 12) {
            Button(action: { onArtworkTap?() }) {
                ZStack {
                    if let url = artworkURL {
                        CachedAsyncImage(url: url) {
                            fallbackArtwork
                        }
                        .scaledToFill()
                    } else {
                        fallbackArtwork
                    }
                }
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .shadow(color: .black.opacity(0.25), radius: 6, y: 3)
            }
            .buttonStyle(.plain)
            .focusable(false)

            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                InspectorLinkText(
                    text: track.artistName ?? "Unknown Artist",
                    font: .system(size: 12, weight: .medium, design: .rounded),
                    baseColor: .secondary,
                    alignment: .leading,
                    lineLimit: 1
                ) {
                    vm.navigateToArtist(for: track)
                }

                if let album = track.albumTitle, !album.isEmpty {
                    InspectorLinkText(
                        text: album,
                        font: .system(size: 11, design: .rounded),
                        baseColor: .secondary.opacity(0.75),
                        alignment: .leading,
                        lineLimit: 1
                    ) {
                        vm.navigateToAlbum(for: track)
                    }
                }
            }

            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .contextMenu {
            inspectorTrackMenuItems(for: track, includeQueueActions: false, onRemove: nil)
        }
    }

    // MARK: - Audio Quality Pill

    private func audioQualityPill(for track: TrackViewModel) -> some View {
        HStack(spacing: 6) {
            if MultichannelBadgeHelper.isMultichannel(track) {
                let ext = (track.filePath as NSString).pathExtension.uppercased()
                let labelColor: Color = track.isAtmosJOC
                    ? MultichannelBadgeHelper.atmosGold
                    : MultichannelBadgeHelper.dolbyIndigo

                DolbyDoubleDLogo()
                    .fill(labelColor.opacity(0.95))
                    .frame(width: 20, height: 9)

                if track.isAtmosJOC {
                    Text("Atmos")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(labelColor)
                        .lineLimit(1)
                } else if let codec = MultichannelBadgeHelper.codecBadgeText(for: track.codecName), codec == "DD+" {
                    Text(codec)
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(labelColor)
                        .lineLimit(1)
                } else if let layout = MultichannelBadgeHelper.channelBadgeText(for: track) {
                    Text(layout)
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(labelColor)
                        .lineLimit(1)
                } else if let codec = MultichannelBadgeHelper.codecBadgeText(for: track.codecName) {
                    Text(codec)
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(labelColor)
                        .lineLimit(1)
                }

                if !ext.isEmpty {
                    Text("•")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Text(ext)
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                let activeRate = vm.currentSampleRate > 0 ? vm.currentSampleRate : track.sampleRate
                if activeRate > 0 {
                    Text("•")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Text(formatSampleRate(activeRate))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } else {
                let bitDepth = vm.currentBitDepth > 0 ? vm.currentBitDepth : track.bitDepth
                let sampleRate = vm.currentSampleRate > 0 ? vm.currentSampleRate : track.sampleRate

                if bitDepth >= 24 {
                    Image(systemName: "hifispeaker.fill")
                        .foregroundStyle(.purple)
                    Text("Hi-Res Lossless")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.purple)
                        .lineLimit(1)
                } else {
                    Image(systemName: "hifispeaker")
                        .foregroundStyle(.secondary)
                    Text("Lossless")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if bitDepth > 0 && sampleRate > 0 {
                    Text("•")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)

                    Text("\(bitDepth)-bit / \(formatSampleRate(sampleRate))")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 12)
        .background(.ultraThinMaterial)
        .clipShape(Capsule())
    }

    private func formatSampleRate(_ rate: Int) -> String {
        let kHz = rate / 1000
        let rem = rate % 1000
        return rem == 0 ? "\(kHz)kHz" : "\(kHz).\(rem / 100)kHz"
    }

    // MARK: - Compact Tab Switcher

    private var inspectorTabSwitcher: some View {
        HStack(spacing: 4) {
            tabPill(title: "Up Next", systemImage: "list.bullet", tab: .queue)
            tabPill(title: "Lyrics", systemImage: "quote.bubble", tab: .lyrics)
        }
        .padding(3)
        .background(Color.primary.opacity(0.07), in: Capsule())
        .overlay(Capsule().stroke(Color.primary.opacity(0.08), lineWidth: 0.75))
    }

    private func tabPill(title: String, systemImage: String, tab: InspectorPanelTab) -> some View {
        let isSelected = vm.inspectorTab == tab
        return Button {
            withAnimation(.easeInOut(duration: 0.18)) {
                vm.inspectorTab = tab
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
            }
            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
            .background(
                Capsule()
                    .fill(isSelected ? Color.primary.opacity(0.14) : Color.clear)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    // MARK: - Lyrics Section

    private func lyricsSection(for track: TrackViewModel) -> some View {
        Group {
            if isLoadingLyrics {
                VStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.regular)
                    Text("Searching for lyrics…")
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if cachedParsedLyrics.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "quote.bubble")
                        .font(.system(size: 32, weight: .light))
                        .foregroundStyle(.secondary.opacity(0.55))
                        .padding(.bottom, 2)

                    Text("No Lyrics Available")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(.primary)

                    Text("There aren't any lyrics available for this song.")
                        .font(.system(size: 12, design: .rounded))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 12)

                    if let lyricsErrorMessage {
                        Text(lyricsErrorMessage)
                            .font(.system(size: 11, design: .rounded))
                            .foregroundStyle(.secondary.opacity(0.8))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 8)
                    }

                    Button {
                        fetchLyricsOnline(for: track)
                    } label: {
                        Label("Fetch Online", systemImage: "arrow.down.circle")
                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .padding(.top, 6)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                SyncedLyricsScrollView(
                    progressState: vm.progressState,
                    parsedLines: cachedParsedLyrics,
                    duration: track.duration,
                    isCompact: true
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func loadLyricsForCurrentTrack() {
        guard let track = vm.currentTrack else {
            cachedParsedLyrics = []
            loadedLyricsTrackPath = nil
            return
        }
        if loadedLyricsTrackPath == track.filePath && !cachedParsedLyrics.isEmpty {
            return
        }
        let localLyrics = LyricsOverlayView.resolveLocalLyrics(for: track, database: AppEnvironment.shared.db)
        cachedParsedLyrics = LyricsOverlayView.parseLyrics(localLyrics)
        loadedLyricsTrackPath = track.filePath
        lyricsErrorMessage = nil
    }

    private func fetchLyricsOnline(for track: TrackViewModel) {
        lyricsFetchTask?.cancel()
        let requestedTrackId = track.id
        let requestedTrackPath = track.filePath
        isLoadingLyrics = true
        lyricsErrorMessage = nil

        lyricsFetchTask = Task { @MainActor in
            do {
                let fetched = try await LyricsOverlayView.fetchLyrics(for: track, database: AppEnvironment.shared.db)
                guard !Task.isCancelled, vm.currentTrack?.filePath == requestedTrackPath else { return }
                cachedParsedLyrics = LyricsOverlayView.parseLyrics(fetched)
                loadedLyricsTrackPath = requestedTrackPath
                if vm.currentTrack?.id == requestedTrackId {
                    vm.currentTrack?.lyrics = fetched
                }
                isLoadingLyrics = false
            } catch {
                guard !Task.isCancelled, vm.currentTrack?.filePath == requestedTrackPath else { return }
                isLoadingLyrics = false
                lyricsErrorMessage = "No matching lyrics were found online."
            }
        }
    }

    // MARK: - Queue Section

    private var queueSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Up Next")
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .foregroundStyle(.primary)
                Spacer()
                Button("Clear Queue") {
                    vm.clearQueue()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(vm.queue.isEmpty ? Color.secondary.opacity(0.4) : Color.secondary)
                .disabled(vm.queue.isEmpty)
            }
            .padding(.horizontal, 4)

            if vm.queue.isEmpty {
                Text("Queue is empty")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
            } else {
                ScrollView(showsIndicators: false) {
                    LazyVStack(spacing: 8) {
                        let startIndex = vm.queueIndex + 1
                        if startIndex < vm.queue.count {
                            ForEach(Array(vm.queue[startIndex...].enumerated()), id: \.element.id) { index, queueItem in
                                let upcomingTrack = queueItem.track
                                InspectorQueueRow(
                                    track: upcomingTrack,
                                    index: index + 1,
                                    playbackVM: vm,
                                    playlistManager: playlistManager,
                                    onSelect: {
                                        vm.play(track: upcomingTrack, queue: vm.queue.map { $0.track }, startIndex: startIndex + index, context: vm.currentContext)
                                    },
                                    onRemove: {
                                        vm.removeFromQueue(itemId: queueItem.id)
                                    },
                                    onDragStarted: {
                                        self.draggedItem = queueItem
                                        return NSItemProvider(object: queueItem.id.uuidString as NSString)
                                    }
                                )
                                .onDrop(
                                    of: [UTType.plainText, UTType.fileURL],
                                    delegate: QueueDropDelegate(
                                        item: queueItem,
                                        items: vm.queue,
                                        playbackVM: vm,
                                        draggedItem: $draggedItem,
                                        isExternalDropTargeted: $isRowDropTargeted
                                    )
                                )
                            }
                        } else {
                            Text("End of Queue")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.vertical, 16)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - Helpers

    @ViewBuilder
    private func inspectorTrackMenuItems(
        for track: TrackViewModel,
        includeQueueActions: Bool,
        onRemove: (() -> Void)?
    ) -> some View {
        InspectorTrackContextMenuItems(
            track: track,
            playbackVM: vm,
            playlistManager: playlistManager,
            includeQueueActions: includeQueueActions,
            onRemove: onRemove
        )
    }

    private var fallbackArtwork: some View {
        ZStack {
            LinearGradient(
                colors: [Color.purple.opacity(0.4), Color.blue.opacity(0.3)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: "music.quarternote.3")
                .font(.system(size: vm.inspectorTab == .lyrics ? 22 : 64))
                .foregroundStyle(.primary.opacity(0.5))
        }
    }
}

private struct InspectorLinkText: View {
    let text: String
    let font: Font
    let baseColor: Color
    let alignment: TextAlignment
    let lineLimit: Int
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(text)
                .font(font)
                .foregroundStyle(isHovered ? Color.accentColor : baseColor)
                .underline(isHovered)
                .multilineTextAlignment(alignment)
                .lineLimit(lineLimit)
                .fixedSize(horizontal: false, vertical: alignment == .center)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering in
            isHovered = hovering
        }
        .help("Open \(text)")
    }
}

private struct InspectorTrackContextMenuItems: View {
    let track: TrackViewModel
    let playbackVM: PlaybackViewModel
    @ObservedObject var playlistManager: PlaylistManager
    let includeQueueActions: Bool
    let onRemove: (() -> Void)?

    private var editablePlaylists: [PlaylistViewModel] {
        playlistManager.playlists.filter { !$0.isSmart }
    }

    var body: some View {
        if includeQueueActions {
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
        }

        Menu {
            if editablePlaylists.isEmpty {
                Button("No Playlists") {}
                    .disabled(true)
            } else {
                ForEach(editablePlaylists) { playlist in
                    Button(playlist.name) {
                        playlistManager.addTracks(to: playlist.id, trackIds: [track.id])
                    }
                }
            }
        } label: {
            Label("Add to Playlist", systemImage: "text.badge.plus")
        }
        .disabled(track.id <= 0)

        Divider()

        Button {
            playbackVM.toggleFavorite(for: track)
        } label: {
            Label(
                track.isFavorite ? "Undo Favorite" : "Favorite",
                systemImage: track.isFavorite ? "heart.slash" : "heart"
            )
        }
        .disabled(track.id <= 0)

        Button {
            playbackVM.openGetInfo(for: track)
        } label: {
            Label("Get Info", systemImage: "info.circle")
        }

        Button {
            playbackVM.navigateToAlbum(for: track)
        } label: {
            Label("Go to Album", systemImage: "rectangle.stack")
        }
        .disabled((track.albumTitle?.isEmpty ?? true) && track.id <= 0)

        Button {
            playbackVM.navigateToArtist(for: track)
        } label: {
            Label("Go to Artist", systemImage: "music.mic")
        }
        .disabled((track.artistName?.isEmpty ?? true) && track.id <= 0)

        Divider()

        Button {
            playbackVM.copyTrackInfo(track)
        } label: {
            Label("Copy Info", systemImage: "doc.on.doc")
        }

        if !track.filePath.isEmpty {
            Button {
                PlaybackViewModel.showInFinder(path: track.filePath)
            } label: {
                Label("Show in Finder", systemImage: "folder")
            }
        }

        if let onRemove {
            Divider()
            Button("Remove from Queue", role: .destructive, action: onRemove)
        }
    }
}

struct InspectorQueueRow: View {
    let track: TrackViewModel
    let index: Int
    let playbackVM: PlaybackViewModel
    @ObservedObject var playlistManager: PlaylistManager
    var onSelect: () -> Void = {}
    var onRemove: (() -> Void)? = nil
    var onDragStarted: (() -> NSItemProvider)? = nil
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                Text("\(index)")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary.opacity(0.5))
                    .frame(width: 20, alignment: .trailing)

                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if let artist = track.artistName {
                        Text(artist)
                            .font(.system(size: 11, design: .rounded))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer()

                Text(formatTime(track.duration))
                    .font(.system(size: 11, design: .rounded))
                    .foregroundStyle(.secondary.opacity(0.7))
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onSelect)

            if let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(isHovered ? 1.0 : 0.0)
                .help("Remove from Queue")
            }

            Image(systemName: "line.3.horizontal")
                .font(.system(size: 14))
                .foregroundColor(.secondary.opacity(0.5))
                .padding(.leading, 2)
                .contentShape(Rectangle())
                .onDrag {
                    onDragStarted?() ?? NSItemProvider()
                }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isHovered ? Color.primary.opacity(0.08) : Color.clear)
        )
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.1)) {
                isHovered = hovering
            }
        }
        .contextMenu {
            InspectorTrackContextMenuItems(
                track: track,
                playbackVM: playbackVM,
                playlistManager: playlistManager,
                includeQueueActions: true,
                onRemove: onRemove
            )
        }
    }

    private func formatTime(_ time: Double) -> String {
        let m = Int(time) / 60
        let s = Int(time) % 60
        return String(format: "%d:%02d", m, s)
    }
}
