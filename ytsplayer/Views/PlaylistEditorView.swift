import SwiftUI
import GRDB
import UniformTypeIdentifiers

struct PlaylistEditorView: View {
    let playlistId: Int64
    let db: DatabasePool
    @EnvironmentObject var playlistManager: PlaylistManager
    @EnvironmentObject var playbackVM: PlaybackViewModel
    
    @Environment(\.dismiss) var dismiss
    @Environment(\.openWindow) var openWindow
    
    @State private var playlistName: String = ""
    @State private var originalPlaylistName: String = ""
    @State private var tracks: [TrackViewModel] = []
    @State private var isHoveringDropZone = false
    @State private var showSavedCheckmark = false
    @State private var showDeleteConfirmation = false
    @State private var draggedItem: TrackViewModel?
    @State private var searchQuery: String = ""
    @State private var displayedTracks: [TrackViewModel] = []
    @State private var showEditRulesSheet = false

    private var currentPlaylist: PlaylistViewModel? {
        playlistManager.playlists.first(where: { $0.id == playlistId })
    }

    private var isBuiltInSmart: Bool {
        playlistId < 0
    }

    private var isCustomSmart: Bool {
        currentPlaylist?.isSmart == true
    }

    private var isSmartPlaylist: Bool {
        isBuiltInSmart || isCustomSmart
    }

    private var canModifyTracks: Bool {
        playlistId >= 0 && !isSmartPlaylist
    }
    
    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 20) {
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
                        fallbackIcon()
                    }
                }
                .frame(width: 140, height: 140)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .shadow(color: .black.opacity(0.4), radius: 16, y: 8)
                .contextMenu {
                    if let firstPath = tracks.first?.filePath {
                        Button {
                            PlaybackViewModel.showInFinder(path: firstPath)
                        } label: {
                            Label("Show in Finder", systemImage: "folder")
                        }
                    }
                }
                
                VStack(alignment: .leading, spacing: 12) {
                    Text(isSmartPlaylist ? "SMART PLAYLIST" : "PLAYLIST")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.purple)
                        .kerning(1.2)
                    
                    HStack {
                        TextField("Playlist Name", text: $playlistName, onCommit: savePlaylistName)
                        .font(.system(size: 28, weight: .bold))
                        .padding(.vertical, 4)
                        .textFieldStyle(.plain)
                        .disabled(isBuiltInSmart)
                        
                        if !isBuiltInSmart {
                            Button(action: savePlaylistName) {
                                HStack {
                                    if showSavedCheckmark {
                                        Image(systemName: "checkmark")
                                    }
                                    Text(showSavedCheckmark ? "Saved" : "Save")
                                }
                                .animation(.default, value: showSavedCheckmark)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(showSavedCheckmark ? .green : .accentColor)
                            .disabled(playlistName == originalPlaylistName || playlistName.trimmingCharacters(in: .whitespaces).isEmpty)
                            .grayscale(playlistName == originalPlaylistName || playlistName.trimmingCharacters(in: .whitespaces).isEmpty ? 1.0 : 0.0)
                            .padding(.leading, 8)
                            
                            Button(action: { showDeleteConfirmation = true }) {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.red.opacity(0.8))
                            .padding(.leading, 4)
                        }
                    }
                    
                    HStack(spacing: 12) {
                        Button(action: {
                            if let first = tracks.first {
                                playbackVM.play(track: first, queue: tracks, startIndex: 0, context: .allTracks)
                            }
                        }) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 18, weight: .bold))
                                .foregroundColor(.primary)
                                .frame(width: 44, height: 44)
                                .background(Circle().fill(Color.purple))
                                .shadow(color: .purple.opacity(0.5), radius: 8, y: 4)
                        }
                        .buttonStyle(.plain)
                        .disabled(tracks.isEmpty)
                        .opacity(tracks.isEmpty ? 0.5 : 1.0)

                        Button(action: {
                            playbackVM.playShuffled(tracks: tracks)
                        }) {
                            HStack(spacing: 6) {
                                Image(systemName: "shuffle")
                                    .font(.system(size: 14, weight: .bold))
                                Text("Shuffle")
                                    .font(.system(size: 13, weight: .semibold))
                            }
                            .foregroundColor(.primary)
                            .padding(.horizontal, 14)
                            .frame(height: 44)
                            .background(Capsule().fill(Color.primary.opacity(0.14)))
                        }
                        .buttonStyle(.plain)
                        .disabled(tracks.isEmpty)
                        .opacity(tracks.isEmpty ? 0.5 : 1.0)
                        .help("Shuffle Play")

                        if isCustomSmart {
                            Button(action: { showEditRulesSheet = true }) {
                                HStack(spacing: 6) {
                                    Image(systemName: "slider.horizontal.3")
                                        .font(.system(size: 13, weight: .semibold))
                                    Text("Edit Rules…")
                                        .font(.system(size: 13, weight: .semibold))
                                }
                                .foregroundColor(.primary)
                                .padding(.horizontal, 14)
                                .frame(height: 36)
                                .background(Capsule().fill(Color.indigo.opacity(0.65)))
                            }
                            .buttonStyle(.plain)
                        }

                        Button(action: {
                            let exportTitle = playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Playlist" : playlistName
                            PlaylistExportImportUI.exportPlaylist(name: exportTitle, playlistId: playlistId, preloadedTracks: tracks)
                        }) {
                            HStack(spacing: 6) {
                                Image(systemName: "square.and.arrow.up")
                                    .font(.system(size: 13, weight: .semibold))
                                Text("Export Playlist…")
                                    .font(.system(size: 13, weight: .semibold))
                            }
                            .foregroundColor(.primary)
                            .padding(.horizontal, 14)
                            .frame(height: 36)
                            .background(Capsule().fill(Color.primary.opacity(0.12)))
                        }
                        .buttonStyle(.plain)
                        
                        let totalDuration = tracks.reduce(0) { $0 + $1.duration }
                        Text("\(tracks.count) tracks • \(formatTotalDuration(totalDuration))")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            
                        Spacer()
                        
                        // Internal Search
                        HStack {
                            Image(systemName: "magnifyingglass")
                                .foregroundColor(.secondary)
                            TextField("Search playlist...", text: $searchQuery)
                                .textFieldStyle(.plain)
                                .font(.system(size: 13))
                                .frame(width: 150)
                            
                            if !searchQuery.isEmpty {
                                Button(action: { searchQuery = "" }) {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundColor(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.primary.opacity(0.1))
                        .cornerRadius(6)
                    }
                }
                Spacer()
            }
            .padding(32)
            .background(Color(nsColor: .windowBackgroundColor))
            
            Divider()
            
            // Tracks List with Drop Destination
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(0..<displayedTracks.count, id: \.self) { index in
                        let track = displayedTracks[index]
                        trackRowView(for: index, track: track)
                    }
                }
                .padding(.vertical, 8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .overlay(
                Group {
                    if tracks.isEmpty {
                        VStack(spacing: 12) {
                            Image(systemName: isSmartPlaylist ? "sparkles" : "square.and.arrow.down")
                                .font(.system(size: 40))
                            Text(isSmartPlaylist ? "No tracks match the current rules" : "Drag and drop songs here")
                                .font(.title3)
                        }
                        .foregroundColor(isHoveringDropZone ? .accentColor : .secondary)
                    }
                }
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: isHoveringDropZone ? 2.5 : 0)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.accentColor.opacity(isHoveringDropZone ? 0.08 : 0))
                    )
                    .padding(6)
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
        }
        .frame(minWidth: 500, minHeight: 600)
        .onAppear {
            loadPlaylist()
        }
        .onChange(of: playlistManager.playlists) { _ in
            // Refresh if playlist was deleted or changed externally
            loadPlaylist()
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryDidUpdate)) { _ in
            loadPlaylist()
        }
        .onChange(of: tracks) { _ in
            updateDisplayedTracks()
        }
        .onChange(of: searchQuery) { _ in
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
        
        // Only update if it's different and user is not actively editing a dirty name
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
    
    @ViewBuilder
    private func trackRowView(for index: Int, track: TrackViewModel) -> some View {
        TrackRow(
            index: index + 1, 
            track: track, 
            isPlaying: playbackVM.currentTrack?.id == track.id,
            onPlayNext: { playbackVM.playNext(track) },
            onEnqueue: { playbackVM.enqueue(track) },
            showDragHandle: searchQuery.isEmpty && canModifyTracks,
            enableExportDrag: false,
            onDragStarted: canModifyTracks ? {
                self.draggedItem = track
                return NSItemProvider(object: track.id.description as NSString)
            } : nil
        )
        .equatable()
        .onTapGesture {
            playbackVM.play(track: track, queue: displayedTracks, startIndex: index)
        }
        .onDrop(of: [.plainText], delegate: PlaylistDropDelegate(item: track, items: $tracks, canReorder: canModifyTracks, draggedItem: $draggedItem, isSearchActive: !searchQuery.isEmpty))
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
                let editablePlaylists = playlistManager.playlists.filter { !$0.isSmart }
                if !editablePlaylists.isEmpty {
                    Divider()
                    ForEach(editablePlaylists) { playlist in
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
            if canModifyTracks {
                Divider()
                Button("Remove from Playlist", role: .destructive) {
                    removeTrack(track)
                }
            }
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
            LinearGradient(colors: [.purple.opacity(0.6), .purple.opacity(0.2)], startPoint: .topLeading, endPoint: .bottomTrailing)
            Image(systemName: name)
                .font(.system(size: 48))
                .foregroundColor(.purple)
                .shadow(color: .purple.opacity(0.5), radius: 10, y: 5)
        }
    }
    
    private func formatTotalDuration(_ duration: Double) -> String {
        let totalSeconds = Int(duration)
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return "\(minutes)m"
    }
}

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
