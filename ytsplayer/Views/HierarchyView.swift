// HierarchyView.swift
// ytsplayer

import SwiftUI
import AppKit

struct HierarchyItem: Identifiable, Equatable {
    let id: String
    let url: URL
    let name: String
    let isDirectory: Bool
    let artworkPath: String?
    let trackId: Int64?
    var track: TrackViewModel? = nil
}

struct HierarchyView: View {
    @ObservedObject var libraryVM: LibraryViewModel
    let playbackVM: PlaybackViewModel
    var onSearchTapped: (() -> Void)? = nil
    
    @State private var currentPath: URL?
    @State private var history: [URL?] = []
    @State private var items: [HierarchyItem] = []
    @State private var isScanning = false
    @State private var selectedItemIds: Set<String> = []
    @State private var folderLoadTask: Task<Void, Never>? = nil
    @State private var showFolderPicker = false
    @State private var columnLevels: [[HierarchyItem]] = []
    @State private var columnSelectedItem: [HierarchyItem] = []
    @State private var previewItem: HierarchyItem? = nil
    
    @AppStorage("isHierarchyGridView") private var isGridView = true
    
    private let gridColumns = [GridItem(.adaptive(minimum: 185, maximum: 235), spacing: 18)]
    
    var body: some View {
        let segments = breadcrumbSegments
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 10) {
                // Back button + Full clickable breadcrumb path
                HStack(spacing: 6) {
                    if !history.isEmpty {
                        Button(action: goBack) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.primary.opacity(0.8))
                                .padding(6)
                                .background(Color.primary.opacity(0.1))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .padding(.trailing, 2)
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            Button(action: {
                                navigateToBreadcrumb(nil)
                            }) {
                                Text("Hierarchy")
                                    .font(.system(size: 15, weight: currentPath == nil ? .bold : .regular))
                                    .foregroundStyle(currentPath == nil ? Color.primary : Color.primary.opacity(0.55))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .buttonStyle(.plain)

                            ForEach(Array(segments.enumerated()), id: \.offset) { idx, segmentURL in
                                let isLast = idx == segments.count - 1
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.primary.opacity(0.32))

                                Button(action: {
                                    guard !isLast else { return }
                                    navigateToBreadcrumb(segmentURL)
                                }) {
                                    Text(segmentURL.lastPathComponent)
                                        .font(.system(size: 15, weight: isLast ? .bold : .regular))
                                        .foregroundStyle(isLast ? Color.primary : Color.primary.opacity(0.6))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                                .buttonStyle(.plain)
                                .disabled(isLast)
                                .help(segmentURL.path)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if let current = currentPath {
                    Button {
                        shuffleFolder(current, libraryVM: libraryVM, playbackVM: playbackVM)
                    } label: {
                        Label("Shuffle", systemImage: "shuffle")
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.primary.opacity(0.08), in: Capsule())
                            .overlay(Capsule().stroke(Color.primary.opacity(0.14), lineWidth: 0.75))
                            .foregroundStyle(.primary.opacity(0.9))
                    }
                    .buttonStyle(.plain)
                    .help("Shuffle all tracks in \(current.lastPathComponent)")
                }

                if let onSearchTapped = onSearchTapped {
                    Button(action: onSearchTapped) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(Color.primary.opacity(0.8))
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .padding(.horizontal, 2)
                }

                Button(action: { showFolderPicker = true }) {
                    Image(systemName: "plus")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(Color.primary.opacity(0.8))
                        .frame(width: 28, height: 26)
                        .background(Color.primary.opacity(0.05))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .focusable(false)
                .help("Add Folder…")
                .accessibilityLabel("Add Folder…")
                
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
                .padding(4)
                .background(Color.primary.opacity(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .foregroundStyle(.primary.opacity(0.8))
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .background(Color.primary.opacity(0.15))
            
            Divider().background(Color.primary.opacity(0.1))
            
            if isScanning {
                VStack {
                    Spacer()
                    ProgressView("Scanning Directory...")
                        .tint(.purple)
                    Spacer()
                }
            } else if items.isEmpty {
                VStack(spacing: 16) {
                    Spacer()
                    Image(systemName: currentPath == nil ? "folder.badge.plus" : "folder.badge.minus")
                        .font(.system(size: 50))
                        .foregroundStyle(.primary.opacity(0.2))
                    Text(currentPath == nil ? "No music folders added" : "Folder is empty")
                        .foregroundStyle(.secondary)
                    if currentPath == nil {
                        Button("Add Folder…") {
                            showFolderPicker = true
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.purple)
                    }
                    Spacer()
                }
            } else {
                if !selectedItemIds.isEmpty {
                    HStack {
                        Text("\(selectedItemIds.count) selected")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.purple)
                        Spacer()
                        Button("Clear Selection") {
                            selectedItemIds.removeAll()
                        }
                        .font(.system(size: 12))
                        .buttonStyle(.plain)
                        .foregroundStyle(.primary.opacity(0.6))
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 8)
                    .background(Color.purple.opacity(0.1))
                }
                
                if isGridView {
                    ScrollView {
                        LazyVGrid(columns: gridColumns, spacing: 22) {
                            ForEach(items) { item in
                                HierarchyGridItem(
                                    item: item,
                                    isSelected: selectedItemIds.contains(item.id),
                                    selectedItemIds: selectedItemIds,
                                    allItems: items,
                                    libraryVM: libraryVM,
                                    playbackVM: playbackVM,
                                    onToggleSelection: {
                                        if selectedItemIds.contains(item.id) {
                                            selectedItemIds.remove(item.id)
                                        } else {
                                            selectedItemIds.insert(item.id)
                                        }
                                    }
                                )
                                .equatable()
                                .onTapGesture {
                                    handleTap(on: item)
                                }
                            }
                        }
                        .padding(24)
                    }
                } else {
                    finderColumnsView
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            if currentPath == nil {
                scanCurrentFolder()
            }
        }
        .onChange(of: libraryVM.libraryFolders) { _ in
            if currentPath == nil {
                scanCurrentFolder()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryDidUpdate)) { _ in
            scanCurrentFolder(showSpinner: false)
        }
        .fileImporter(
            isPresented: $showFolderPicker,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result {
                for url in urls {
                    _ = url.startAccessingSecurityScopedResource()
                    libraryVM.addFolder(url: url)
                }
                libraryVM.startScan()
            }
        }
    }
    
    // MARK: - Navigation

    private var breadcrumbSegments: [URL] {
        guard let currentPath else { return [] }
        let current = currentPath.standardizedFileURL
        let currentComponents = current.pathComponents

        let matchingRoot = libraryVM.libraryFolders
            .map(\.standardizedFileURL)
            .filter { root in
                let rootComponents = root.pathComponents
                return currentComponents.count >= rootComponents.count &&
                    Array(currentComponents.prefix(rootComponents.count)) == rootComponents
            }
            .max { $0.pathComponents.count < $1.pathComponents.count }

        if let root = matchingRoot {
            var segments: [URL] = [root]
            var cursor = root
            for component in currentComponents.dropFirst(root.pathComponents.count) {
                cursor = cursor.appendingPathComponent(component)
                segments.append(cursor)
            }
            return segments
        }

        // Fallback for folders outside configured library roots: history + currentPath.
        var fallback: [URL] = []
        var seenPaths = Set<String>()
        for url in history.compactMap({ $0?.standardizedFileURL }) + [current] {
            if seenPaths.insert(url.path).inserted {
                fallback.append(url)
            }
        }
        return fallback
    }

    private func navigateToBreadcrumb(_ targetURL: URL?) {
        selectedItemIds.removeAll()
        guard let targetURL else {
            history.removeAll()
            currentPath = nil
            scanCurrentFolder()
            return
        }

        let targetStandardized = targetURL.standardizedFileURL
        let segments = breadcrumbSegments
        if let idx = segments.firstIndex(where: { $0.standardizedFileURL.path == targetStandardized.path }) {
            history = [nil] + segments.prefix(idx).map { Optional($0) }
        } else {
            history = [nil]
        }
        currentPath = targetStandardized
        scanCurrentFolder()
    }
    
    private func handleTap(on item: HierarchyItem) {
        if !selectedItemIds.isEmpty {
            if selectedItemIds.contains(item.id) {
                selectedItemIds.remove(item.id)
            } else {
                selectedItemIds.insert(item.id)
            }
            return
        }
        
        if item.isDirectory {
            history.append(currentPath)
            currentPath = item.url
            scanCurrentFolder()
        } else {
            playTrack(at: item.url)
        }
    }
    
    private func goBack() {
        guard !history.isEmpty else { return }
        currentPath = history.removeLast()
        scanCurrentFolder()
    }
    
    private func scanCurrentFolder(showSpinner: Bool = true) {
        folderLoadTask?.cancel()
        guard let url = currentPath else {
            // Root level: show all configured library folders (resolving a song cover inside each)
            isScanning = false
            let initialRootItems = libraryVM.libraryFolders.map { folderURL in
                HierarchyItem(
                    id: folderURL.path,
                    url: folderURL,
                    name: folderURL.lastPathComponent,
                    isDirectory: true,
                    artworkPath: nil,
                    trackId: nil
                )
            }
            items = initialRootItems
            if columnLevels.isEmpty {
                columnLevels = [initialRootItems]
            } else {
                columnLevels[0] = initialRootItems
            }
            folderLoadTask = Task.detached(priority: .userInitiated) {
                var enriched = initialRootItems
                for idx in enriched.indices {
                    if Task.isCancelled { return }
                    let path = enriched[idx].url.path
                    if let firstTrack = await libraryVM.fetchFirstTrackInFolder(path: path),
                       let art = firstTrack.albumArtworkPath {
                        let old = enriched[idx]
                        enriched[idx] = HierarchyItem(
                            id: old.id,
                            url: old.url,
                            name: old.name,
                            isDirectory: true,
                            artworkPath: art,
                            trackId: firstTrack.id,
                            track: firstTrack
                        )
                    }
                }
                if Task.isCancelled { return }
                await MainActor.run {
                    guard !Task.isCancelled, self.currentPath == nil else { return }
                    self.items = enriched
                    if self.columnLevels.isEmpty {
                        self.columnLevels = [enriched]
                    } else {
                        self.columnLevels[0] = enriched
                    }
                }
            }
            return
        }
        
        if showSpinner {
            isScanning = true
        }
        folderLoadTask = Task.detached(priority: .userInitiated) {
            var newItems: [HierarchyItem] = []
            
            let fm = FileManager.default
            
            // Try to access security scoped resource if this is a bookmark
            let accessing = url.startAccessingSecurityScopedResource()
            defer {
                if accessing {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            
            if let urls = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
                for fileURL in urls {
                    if Task.isCancelled { return }
                    let isDir = (try? fileURL.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
                    
                    if isDir || supportedAudioExtensions.contains(fileURL.pathExtension.lowercased()) {
                        var artworkPath: String? = nil
                        var trackId: Int64? = nil
                        var resolvedTrack: TrackViewModel? = nil
                        
                        if isDir {
                            // Find first track in this directory to use its artwork
                            if let track = await libraryVM.fetchFirstTrackInFolder(path: fileURL.path) {
                                artworkPath = track.albumArtworkPath
                            }
                        } else {
                            if let track = await libraryVM.fetchTrack(byPath: fileURL.path) {
                                artworkPath = track.albumArtworkPath
                                trackId = track.id
                                resolvedTrack = track
                            }
                        }
                        
                        newItems.append(HierarchyItem(
                            id: fileURL.path,
                            url: fileURL,
                            name: isDir ? fileURL.lastPathComponent : fileURL.deletingPathExtension().lastPathComponent,
                            isDirectory: isDir,
                            artworkPath: artworkPath,
                            trackId: trackId,
                            track: resolvedTrack
                        ))
                    }
                }
            }
            
            if Task.isCancelled { return }

            // Sort: Folders first, then alphabetically
            newItems.sort { a, b in
                if a.isDirectory == b.isDirectory {
                    return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
                }
                return a.isDirectory && !b.isDirectory
            }
            
            await MainActor.run {
                guard !Task.isCancelled, self.currentPath == url else { return }
                self.items = newItems
                self.isScanning = false
            }
        }
    }
    
    // MARK: - Finder-Style Column Browser (List View)

    private var finderColumnsView: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            HStack(spacing: 0) {
                let effectiveLevels = columnLevels.isEmpty ? [items] : columnLevels
                ForEach(Array(effectiveLevels.enumerated()), id: \.offset) { colIndex, colItems in
                    ScrollView(.vertical) {
                        LazyVStack(spacing: 2) {
                            ForEach(colItems) { item in
                                let isColSelected = columnSelectedItem.indices.contains(colIndex) && columnSelectedItem[colIndex].id == item.id
                                HierarchyListItem(
                                    item: item,
                                    isSelected: isColSelected || selectedItemIds.contains(item.id),
                                    selectedItemIds: selectedItemIds,
                                    allItems: colItems,
                                    libraryVM: libraryVM,
                                    playbackVM: playbackVM,
                                    onToggleSelection: {
                                        if selectedItemIds.contains(item.id) {
                                            selectedItemIds.remove(item.id)
                                        } else {
                                            selectedItemIds.insert(item.id)
                                        }
                                    }
                                )
                                .equatable()
                                .onTapGesture {
                                    handleColumnSelect(item, atColumn: colIndex)
                                }
                                .simultaneousGesture(TapGesture(count: 2).onEnded {
                                    if !item.isDirectory {
                                        playTrack(at: item.url)
                                    }
                                })
                            }
                        }
                        .padding(.vertical, 8)
                    }
                    .frame(width: 260)
                    .frame(maxHeight: .infinity)

                    Divider()
                        .background(Color.primary.opacity(0.10))
                }

                if let preview = previewItem, !preview.isDirectory {
                    finderPreviewColumn(for: preview)
                        .frame(width: 270)
                        .frame(maxHeight: .infinity)
                }
            }
            .frame(maxHeight: .infinity, alignment: .leading)
        }
    }

    private func handleColumnSelect(_ item: HierarchyItem, atColumn colIndex: Int) {
        if columnSelectedItem.count > colIndex {
            columnSelectedItem = Array(columnSelectedItem.prefix(colIndex))
        }
        columnSelectedItem.append(item)
        if columnLevels.count > colIndex + 1 {
            columnLevels = Array(columnLevels.prefix(colIndex + 1))
        }
        if item.isDirectory {
            previewItem = nil
            Task.detached(priority: .userInitiated) {
                let children = await self.loadDirectoryItems(at: item.url)
                await MainActor.run {
                    if self.columnSelectedItem.indices.contains(colIndex),
                       self.columnSelectedItem[colIndex].id == item.id {
                        if self.columnLevels.count > colIndex + 1 {
                            self.columnLevels[colIndex + 1] = children
                        } else {
                            self.columnLevels.append(children)
                        }
                    }
                }
            }
        } else {
            previewItem = item
        }
    }

    private func loadDirectoryItems(at url: URL) async -> [HierarchyItem] {
        var newItems: [HierarchyItem] = []
        let fm = FileManager.default
        let accessing = url.startAccessingSecurityScopedResource()
        defer {
            if accessing { url.stopAccessingSecurityScopedResource() }
        }
        if let urls = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            for fileURL in urls {
                let isDir = (try? fileURL.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
                if isDir || supportedAudioExtensions.contains(fileURL.pathExtension.lowercased()) {
                    var artworkPath: String? = nil
                    var trackId: Int64? = nil
                    var resolvedTrack: TrackViewModel? = nil
                    if isDir {
                        if let track = await libraryVM.fetchFirstTrackInFolder(path: fileURL.path) {
                            artworkPath = track.albumArtworkPath
                        }
                    } else if let track = await libraryVM.fetchTrack(byPath: fileURL.path) {
                        artworkPath = track.albumArtworkPath
                        trackId = track.id
                        resolvedTrack = track
                    }
                    newItems.append(HierarchyItem(
                        id: fileURL.path,
                        url: fileURL,
                        name: isDir ? fileURL.lastPathComponent : fileURL.deletingPathExtension().lastPathComponent,
                        isDirectory: isDir,
                        artworkPath: artworkPath,
                        trackId: trackId,
                        track: resolvedTrack
                    ))
                }
            }
        }
        newItems.sort { a, b in
            if a.isDirectory == b.isDirectory {
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
            return a.isDirectory && !b.isDirectory
        }
        return newItems
    }

    private func finderPreviewColumn(for item: HierarchyItem) -> some View {
        VStack(spacing: 14) {
            Group {
                if let path = item.artworkPath,
                   let cacheDir = ImageDownsampler.artworkCacheDirectory() {
                    CachedAsyncImage(url: cacheDir.appendingPathComponent(path)) {
                        RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.08))
                            .overlay(Image(systemName: "music.note").font(.system(size: 38)).foregroundStyle(.secondary))
                    }
                    .scaledToFill()
                } else {
                    RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.08))
                        .overlay(Image(systemName: "music.note").font(.system(size: 38)).foregroundStyle(.secondary))
                }
            }
            .frame(width: 170, height: 170)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .shadow(color: .black.opacity(0.22), radius: 10, y: 4)

            VStack(spacing: 4) {
                Text(item.track?.title ?? item.name)
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                if let artist = item.track?.artistName, !artist.isEmpty {
                    Text(artist)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let album = item.track?.albumTitle, !album.isEmpty {
                    Text(album)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary.opacity(0.8))
                        .lineLimit(1)
                }
            }

            if let track = item.track {
                HStack(spacing: 6) {
                    Text(URL(fileURLWithPath: track.filePath).pathExtension.uppercased())
                    if track.sampleRate > 0 {
                        Text("·")
                        Text(String(format: "%.1f kHz", Double(track.sampleRate) / 1000.0))
                    }
                    if track.bitDepth > 0 {
                        Text("·")
                        Text("\(track.bitDepth)-bit")
                    }
                }
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                Button {
                    playTrack(at: item.url)
                } label: {
                    Label("Play", systemImage: "play.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(.accentColor)

                Button {
                    PlaybackViewModel.showInFinder(path: item.url.path)
                } label: {
                    Image(systemName: "folder")
                        .font(.system(size: 12, weight: .semibold))
                        .padding(6)
                }
                .buttonStyle(.bordered)
                .help("Show in Finder")
            }

            Spacer(minLength: 0)
        }
        .padding(20)
    }

    private func playTrack(at url: URL) {
        if let track = libraryVM.fetchTrack(byPath: url.path) {
            let trackItems = items.filter { !$0.isDirectory && $0.trackId != nil }
            let allFolderTracks = trackItems.compactMap { item -> TrackViewModel? in
                guard let tId = item.trackId else { return nil }
                return try? AppEnvironment.shared.db.fetchTrack(byId: tId)
            }
            
            if allFolderTracks.isEmpty {
                playbackVM.play(track: track, queue: [track], startIndex: 0, context: .hierarchy(folderUrl: url.deletingLastPathComponent()))
            } else {
                let startIndex = allFolderTracks.firstIndex(where: { $0.id == track.id }) ?? 0
                playbackVM.play(track: track, queue: allFolderTracks, startIndex: startIndex, context: .hierarchy(folderUrl: url.deletingLastPathComponent()))
            }
        } else {
            // Fallback for unscanned files
            let track = TrackViewModel(
                id: Int64(url.hashValue),
                filePath: url.path,
                title: url.deletingPathExtension().lastPathComponent,
                trackNumber: nil,
                discNumber: nil,
                duration: 0,
                sampleRate: 0,
                bitDepth: 0,
                artistName: "Unknown Artist",
                albumTitle: "Unknown Album",
                albumArtworkPath: nil,
                lyrics: nil,
                fileSize: nil,
                bitrate: nil,
                channels: 0,
                playCount: 0,
                isFavorite: false
            )
            playbackVM.play(track: track, queue: [track], startIndex: 0)
        }
    }
}

// MARK: - Shared Item Actions & Context Menu
private struct HierarchyItemContextMenuModifier: ViewModifier {
    let item: HierarchyItem
    let isSelected: Bool
    let selectedItemIds: Set<String>
    let allItems: [HierarchyItem]
    let libraryVM: LibraryViewModel
    let playbackVM: PlaybackViewModel
    let onToggleSelection: () -> Void

    @EnvironmentObject var playlistManager: PlaylistManager
    @Environment(\.openWindow) var openWindow

    private var activeItems: [HierarchyItem] {
        if selectedItemIds.contains(item.id) && selectedItemIds.count > 1 {
            return allItems.filter { selectedItemIds.contains($0.id) }
        }
        return [item]
    }

    private var regularPlaylists: [PlaylistViewModel] {
        playlistManager.playlists.filter { !$0.isSmart }
    }

    func body(content: Content) -> some View {
        content.contextMenu {
            Button(isSelected ? "Deselect" : "Select") {
                onToggleSelection()
            }
            Divider()

            if activeItems.count == 1, !item.isDirectory, let resolvedTrack = item.track {
                TrackAppleContextMenuItems(
                    track: resolvedTrack,
                    playbackVM: playbackVM,
                    onPlayNext: { performPlayNext() },
                    onEnqueue: { performAddToQueue() }
                )
            } else {
                if item.isDirectory {
                    Button {
                        performPlay(shuffled: false)
                    } label: {
                        Label("Play", systemImage: "play.fill")
                    }
                    Button {
                        performPlay(shuffled: true)
                    } label: {
                        Label("Shuffle Play", systemImage: "shuffle")
                    }
                    Button {
                        performPlayNext()
                    } label: {
                        Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward")
                    }
                    Button {
                        performAddToQueue()
                    } label: {
                        Label("Add to Queue", systemImage: "text.append")
                    }
                    Divider()
                } else {
                    Button {
                        performPlayNext()
                    } label: {
                        Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward")
                    }
                    Button {
                        performAddToQueue()
                    } label: {
                        Label("Add to Queue", systemImage: "text.append")
                    }
                    Divider()
                }

                Menu {
                    Button {
                        performAddToPlaylist(targetPlaylistId: nil)
                    } label: {
                        Label("New Playlist…", systemImage: "plus")
                    }
                    Divider()
                    if regularPlaylists.isEmpty {
                        Button("No Playlists") {}
                            .disabled(true)
                    } else {
                        ForEach(regularPlaylists) { playlist in
                            Button(playlist.name) {
                                performAddToPlaylist(targetPlaylistId: playlist.id)
                            }
                        }
                    }
                } label: {
                    Label("Add to Playlist", systemImage: "text.badge.plus")
                }

                Divider()
                Button {
                    let paths = activeItems.map(\.url.path)
                    if paths.count == 1, let single = paths.first {
                        PlaybackViewModel.showInFinder(path: single)
                    } else if !paths.isEmpty {
                        PlaybackViewModel.showInFinder(paths: paths)
                    }
                } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
            }
        }
    }

    @MainActor
    private func collectActionTracks() async -> [TrackViewModel] {
        let targets = activeItems
        var collected: [TrackViewModel] = []
        var seenPaths = Set<String>()

        for target in targets {
            if target.isDirectory {
                let folderTracks = await libraryVM.collectTracksForFolderAction(folderURL: target.url)
                for track in folderTracks where seenPaths.insert(track.filePath).inserted {
                    collected.append(track)
                }
            } else if let tId = target.trackId, let track = try? AppEnvironment.shared.db.fetchTrack(byId: tId) {
                if seenPaths.insert(track.filePath).inserted {
                    collected.append(track)
                }
            } else if let track = libraryVM.fetchTrack(byPath: target.url.path) {
                if seenPaths.insert(track.filePath).inserted {
                    collected.append(track)
                }
            } else {
                let extracted = await LibraryScanner.shared.extractTracks(from: [target.url])
                for track in extracted.tracks where seenPaths.insert(track.filePath).inserted {
                    collected.append(track)
                }
            }
        }
        return collected
    }

    private func playbackContextForActiveItems() -> PlaybackContext {
        if activeItems.count == 1, let single = activeItems.first, single.isDirectory {
            return .hierarchy(folderUrl: single.url)
        }
        return .none
    }

    private func performPlay(shuffled: Bool) {
        Task { @MainActor in
            let tracks = await collectActionTracks()
            guard let first = tracks.first else { return }
            if shuffled {
                playbackVM.playShuffled(tracks: tracks)
            } else {
                playbackVM.play(track: first, queue: tracks, startIndex: 0, context: playbackContextForActiveItems())
            }
        }
    }

    private func performPlayNext() {
        Task { @MainActor in
            let tracks = await collectActionTracks()
            guard let first = tracks.first else { return }
            if playbackVM.queue.isEmpty {
                playbackVM.play(track: first, queue: tracks, startIndex: 0, context: playbackContextForActiveItems())
            } else {
                // Reverse insertion keeps [T1, T2, ...] in order immediately after the current track.
                for track in tracks.reversed() {
                    playbackVM.playNext(track)
                }
            }
        }
    }

    private func performAddToQueue() {
        Task { @MainActor in
            let tracks = await collectActionTracks()
            guard let first = tracks.first else { return }
            if playbackVM.queue.isEmpty {
                playbackVM.play(track: first, queue: tracks, startIndex: 0, context: playbackContextForActiveItems())
            } else {
                for track in tracks {
                    playbackVM.enqueue(track)
                }
            }
        }
    }

    private func performAddToPlaylist(targetPlaylistId: Int64?) {
        Task { @MainActor in
            let tracks = await collectActionTracks()
            guard !tracks.isEmpty else { return }

            let unindexedURLs = tracks.filter { $0.id <= 0 }.map { URL(fileURLWithPath: $0.filePath) }
            if !unindexedURLs.isEmpty {
                _ = try? await LibraryScanner.shared.importExternalURLsForPlaylist(unindexedURLs, intoPlaylistId: -1)
            }

            var resolvedIds: [Int64] = []
            resolvedIds.reserveCapacity(tracks.count)
            for track in tracks {
                if track.id > 0 {
                    resolvedIds.append(track.id)
                } else if let dbTrack = libraryVM.fetchTrack(byPath: track.filePath) {
                    resolvedIds.append(dbTrack.id)
                }
            }
            guard !resolvedIds.isEmpty else { return }

            if let existingId = targetPlaylistId {
                playlistManager.addTracks(to: existingId, trackIds: resolvedIds)
                openWindow(id: "PlaylistEditor", value: existingId)
            } else if let newId = playlistManager.createPlaylist(name: "New Playlist") {
                playlistManager.addTracks(to: newId, trackIds: resolvedIds)
                openWindow(id: "PlaylistEditor", value: newId)
            }
        }
    }
}

@MainActor
private func shuffleFolder(
    _ folderURL: URL,
    libraryVM: LibraryViewModel,
    playbackVM: PlaybackViewModel
) {
    Task { @MainActor in
        let tracks = await libraryVM.collectTracksForFolderAction(folderURL: folderURL)
        if !tracks.isEmpty {
            playbackVM.playShuffled(tracks: tracks)
        }
    }
}

@MainActor
private func hierarchyActiveTrackIds(
    item: HierarchyItem,
    selectedItemIds: Set<String>,
    allItems: [HierarchyItem],
    libraryVM: LibraryViewModel
) -> [Int64] {
    var trackIds: [Int64] = []
    let activeItems = selectedItemIds.contains(item.id) && selectedItemIds.count > 1
        ? allItems.filter { selectedItemIds.contains($0.id) }
        : [item]

    for i in activeItems {
        if let tId = i.trackId {
            trackIds.append(tId)
        } else if i.isDirectory {
            let matching = libraryVM.fetchTracksRecursively(inFolder: i.url.path).map(\.id)
            trackIds.append(contentsOf: matching)
        }
    }
    return trackIds
}

// MARK: - Grid Item
struct HierarchyGridItem: View, Equatable {
    let item: HierarchyItem
    let isSelected: Bool
    let selectedItemIds: Set<String>
    let allItems: [HierarchyItem]
    let libraryVM: LibraryViewModel
    let playbackVM: PlaybackViewModel
    let onToggleSelection: () -> Void
    
    static func == (lhs: HierarchyGridItem, rhs: HierarchyGridItem) -> Bool {
        lhs.item.id == rhs.item.id &&
        lhs.item.name == rhs.item.name &&
        lhs.item.artworkPath == rhs.item.artworkPath &&
        lhs.item.trackId == rhs.item.trackId &&
        lhs.item.track?.isFavorite == rhs.item.track?.isFavorite &&
        lhs.isSelected == rhs.isSelected &&
        lhs.selectedItemIds == rhs.selectedItemIds
    }
    
    @State private var isHovered = false
    
    var body: some View {
        VStack(spacing: 12) {
            Group {
                if let path = item.artworkPath,
                   let cacheDir = ImageDownsampler.artworkCacheDirectory() {
                    let url = cacheDir.appendingPathComponent(path)
                    CachedAsyncImage(url: url) {
                        fallbackIcon
                    }
                    .scaledToFill()
                } else {
                    fallbackIcon
                }
            }
            .frame(maxWidth: .infinity)
            .aspectRatio(1, contentMode: .fit)
            .frame(maxWidth: 210)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .shadow(color: .black.opacity(0.2), radius: 8, y: 4)
            .scaleEffect(isHovered ? 1.02 : 1.0)
            .animation(.spring(response: 0.3, dampingFraction: 0.7), value: isHovered)
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 3)
            )
            .overlay(alignment: .bottomTrailing) {
                if item.isDirectory && isHovered {
                    Button {
                        shuffleFolder(item.url, libraryVM: libraryVM, playbackVM: playbackVM)
                    } label: {
                        Image(systemName: "shuffle")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(Color.black.opacity(0.62)))
                            .overlay(Circle().stroke(Color.white.opacity(0.22), lineWidth: 0.75))
                    }
                    .buttonStyle(.plain)
                    .padding(10)
                    .help("Shuffle \(item.name)")
                    .transition(.opacity.combined(with: .scale(scale: 0.88)))
                }
            }
            
            Text(item.name)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 4)
        }
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .modifier(
            HierarchyItemContextMenuModifier(
                item: item,
                isSelected: isSelected,
                selectedItemIds: selectedItemIds,
                allItems: allItems,
                libraryVM: libraryVM,
                playbackVM: playbackVM,
                onToggleSelection: onToggleSelection
            )
        )
        .draggable(createDragPayload()) {
            HierarchyDragPreview(
                item: item,
                count: (selectedItemIds.contains(item.id) && selectedItemIds.count > 1) ? selectedItemIds.count : 1
            )
        }
    }

    private func createDragPayload() -> TrackDropPayload {
        TrackDropPayload(trackIds: hierarchyActiveTrackIds(item: item, selectedItemIds: selectedItemIds, allItems: allItems, libraryVM: libraryVM))
    }
    
    private var fallbackIcon: some View {
        RoundedRectangle(cornerRadius: 12)
            .fill(item.isDirectory ? Color.blue.opacity(0.15) : Color.primary.opacity(0.05))
            .overlay(
                Image(systemName: item.isDirectory ? "folder.fill" : "music.note")
                    .font(.system(size: 40))
                    .foregroundStyle(item.isDirectory ? Color.blue.opacity(0.8) : Color.primary.opacity(0.3))
            )
    }
}

// MARK: - List Item
struct HierarchyListItem: View, Equatable {
    let item: HierarchyItem
    let isSelected: Bool
    let selectedItemIds: Set<String>
    let allItems: [HierarchyItem]
    let libraryVM: LibraryViewModel
    let playbackVM: PlaybackViewModel
    let onToggleSelection: () -> Void
    
    static func == (lhs: HierarchyListItem, rhs: HierarchyListItem) -> Bool {
        lhs.item.id == rhs.item.id &&
        lhs.item.name == rhs.item.name &&
        lhs.item.artworkPath == rhs.item.artworkPath &&
        lhs.item.trackId == rhs.item.trackId &&
        lhs.item.track?.isFavorite == rhs.item.track?.isFavorite &&
        lhs.isSelected == rhs.isSelected &&
        lhs.selectedItemIds == rhs.selectedItemIds
    }
    
    @State private var isHovered = false
    
    var body: some View {
        HStack(spacing: 16) {
            Group {
                if let path = item.artworkPath,
                   let cacheDir = ImageDownsampler.artworkCacheDirectory() {
                    let url = cacheDir.appendingPathComponent(path)
                    CachedAsyncImage(url: url) {
                        fallbackIcon
                    }
                    .scaledToFill()
                } else {
                    fallbackIcon
                }
            }
            .frame(width: 40, height: 40)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            
            Text(item.name)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
            
            Spacer()
            
            if item.isDirectory {
                Button {
                    shuffleFolder(item.url, libraryVM: libraryVM, playbackVM: playbackVM)
                } label: {
                    Image(systemName: "shuffle")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.primary.opacity(isHovered ? 0.92 : 0.45))
                        .frame(width: 24, height: 24)
                        .background(
                            Circle()
                                .fill(isHovered ? Color.primary.opacity(0.10) : Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .help("Shuffle \(item.name)")

                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.primary.opacity(0.2))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.28) : (isHovered ? Color.primary.opacity(0.06) : Color.clear))
        )
        .padding(.horizontal, 6)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .modifier(
            HierarchyItemContextMenuModifier(
                item: item,
                isSelected: isSelected,
                selectedItemIds: selectedItemIds,
                allItems: allItems,
                libraryVM: libraryVM,
                playbackVM: playbackVM,
                onToggleSelection: onToggleSelection
            )
        )
        .draggable(createDragPayload()) {
            HierarchyDragPreview(
                item: item,
                count: (selectedItemIds.contains(item.id) && selectedItemIds.count > 1) ? selectedItemIds.count : 1
            )
        }
    }
    
    private func createDragPayload() -> TrackDropPayload {
        TrackDropPayload(trackIds: hierarchyActiveTrackIds(item: item, selectedItemIds: selectedItemIds, allItems: allItems, libraryVM: libraryVM))
    }
    
    private var fallbackIcon: some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(item.isDirectory ? Color.blue.opacity(0.15) : Color.primary.opacity(0.05))
            .overlay(
                Image(systemName: item.isDirectory ? "folder.fill" : "music.note")
                    .font(.system(size: 18))
                    .foregroundStyle(item.isDirectory ? Color.blue.opacity(0.8) : Color.primary.opacity(0.3))
            )
    }
}

// MARK: - Drag Preview
struct HierarchyDragPreview: View {
    let item: HierarchyItem
    let count: Int
    
    var body: some View {
        ZStack(alignment: .topTrailing) {
            Group {
                if let path = item.artworkPath,
                   let cacheDir = ImageDownsampler.artworkCacheDirectory() {
                    let url = cacheDir.appendingPathComponent(path)
                    CachedAsyncImage(url: url) {
                        fallbackIcon
                    }
                    .scaledToFill()
                } else {
                    fallbackIcon
                }
            }
            .frame(width: 80, height: 80)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            
            if count > 1 {
                Text("\(count)")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(.primary)
                    .padding(6)
                    .background(Color.red)
                    .clipShape(Circle())
                    .offset(x: 10, y: -10)
            }
        }
    }
    
    private var fallbackIcon: some View {
        RoundedRectangle(cornerRadius: 8)
            .fill(item.isDirectory ? Color.blue.opacity(0.15) : Color.primary.opacity(0.05))
            .overlay(
                Image(systemName: item.isDirectory ? "folder.fill" : "music.note")
                    .font(.system(size: 30))
                    .foregroundStyle(item.isDirectory ? Color.blue.opacity(0.8) : Color.primary.opacity(0.3))
            )
    }
}
