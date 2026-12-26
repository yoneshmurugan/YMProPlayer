// TracksView.swift
// ytsplayer

import SwiftUI
import GRDB
import AppKit

struct MenuFolderNode: Identifiable, Hashable {
    let id: URL
    let name: String
    var children: [MenuFolderNode] = []

    var isCloud: Bool {
        CloudMediaURI.isCloudURI(id.absoluteString)
    }
}

private func folderFilterString(for url: URL) -> String {
    CloudMediaURI.isCloudURI(url.absoluteString) ? url.absoluteString : url.path
}

private func cloudParentVirtualPath(of virtualPath: String) -> String? {
    let trimmed = virtualPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    guard CloudMediaURI.isCloudURI(trimmed) else { return nil }
    guard let lastSlash = trimmed.lastIndex(of: "/") else { return nil }
    let parent = String(trimmed[..<lastSlash])
    guard CloudMediaURI.isCloudURI(parent),
          parent.count > CloudMediaURI.pcloudPrefix.count else {
        return nil
    }
    return parent
}

private func cloudFolderDisplayName(for virtualPath: String, cloudSources: [CloudSourceRecord]) -> String {
    if let rootSource = cloudSources.first(where: { $0.virtualRoot == virtualPath }) {
        return rootSource.displayName
    }
    let trimmed = virtualPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    return trimmed.split(separator: "/").last.map(String.init) ?? virtualPath
}

func buildFolderTree(paths: [String], roots: [URL], cloudSources: [CloudSourceRecord] = []) -> [MenuFolderNode] {
    var dirURLs = Set<URL>()
    var cloudDirPaths = Set<String>()
    for path in paths {
        if CloudMediaURI.isCloudURI(path) {
            if let dir = cloudParentVirtualPath(of: path) {
                cloudDirPaths.insert(dir)
            }
        } else {
            dirURLs.insert(URL(fileURLWithPath: path).deletingLastPathComponent())
        }
    }

    var allDirs = Set<URL>()
    for var dir in dirURLs {
        while dir.path.count > 1 {
            allDirs.insert(dir)
            if roots.contains(dir) { break }
            dir = dir.deletingLastPathComponent()
        }
    }

    let validDirs = allDirs.filter { dir in roots.contains(where: { dir.path.hasPrefix($0.path) }) }

    var childrenByParent = [URL: [URL]]()
    for dir in validDirs {
        let parent = dir.deletingLastPathComponent()
        childrenByParent[parent, default: []].append(dir)
    }

    func assembleNode(for url: URL) -> MenuFolderNode {
        let kids = childrenByParent[url] ?? []
        let sortedKids = kids.sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
        return MenuFolderNode(
            id: url,
            name: url.lastPathComponent,
            children: sortedKids.map { assembleNode(for: $0) }
        )
    }

    var rootNodes = roots.map { assembleNode(for: $0) }

    // Build virtual tree for cloud sources
    let cloudRootStrings = cloudSources.map(\.virtualRoot)
    var allCloudDirs = Set<String>()
    for var dir in cloudDirPaths {
        while CloudMediaURI.isCloudURI(dir) {
            allCloudDirs.insert(dir)
            if cloudRootStrings.contains(dir) { break }
            guard let parent = cloudParentVirtualPath(of: dir) else { break }
            dir = parent
        }
    }

    let validCloudDirs = allCloudDirs.filter { dir in
        cloudRootStrings.contains(where: { root in dir == root || dir.hasPrefix(root + "/") })
    }

    var cloudChildrenByParent = [String: [String]]()
    for dir in validCloudDirs {
        if let parent = cloudParentVirtualPath(of: dir), validCloudDirs.contains(parent) {
            cloudChildrenByParent[parent, default: []].append(dir)
        }
    }

    func assembleCloudNode(for virtualPath: String) -> MenuFolderNode? {
        guard let url = URL(string: virtualPath) else { return nil }
        let kids = cloudChildrenByParent[virtualPath] ?? []
        let sortedKids = kids.sorted {
            cloudFolderDisplayName(for: $0, cloudSources: cloudSources)
                .localizedCaseInsensitiveCompare(cloudFolderDisplayName(for: $1, cloudSources: cloudSources)) == .orderedAscending
        }
        return MenuFolderNode(
            id: url,
            name: cloudFolderDisplayName(for: virtualPath, cloudSources: cloudSources),
            children: sortedKids.compactMap { assembleCloudNode(for: $0) }
        )
    }

    for source in cloudSources {
        if let cloudNode = assembleCloudNode(for: source.virtualRoot) {
            rootNodes.append(cloudNode)
        }
    }

    return rootNodes
}

func flatten(_ nodes: [MenuFolderNode]) -> [MenuFolderNode] {
    var result = [MenuFolderNode]()
    for node in nodes {
        result.append(node)
        result.append(contentsOf: flatten(node.children))
    }
    return result
}

struct ExpandableFolderRow: View {
    let node: MenuFolderNode
    let depth: Int
    @Binding var expandedFolders: Set<URL>
    let selectedFolder: Binding<URL?>
    let onSelect: (URL) -> Void
    
    var isExpanded: Bool { expandedFolders.contains(node.id) }
    var isSelected: Bool { selectedFolder.wrappedValue == node.id }
    
    var body: some View {
        let hasChildren = !node.children.isEmpty
        
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                // Indent
                Spacer().frame(width: CGFloat(depth * 16))
                
                // Chevron
                if hasChildren {
                    Button(action: {
                        if isExpanded {
                            expandedFolders.remove(node.id)
                        } else {
                            expandedFolders.insert(node.id)
                        }
                    }) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 16, height: 16)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else {
                    Spacer().frame(width: 16)
                }
                
                // Folder Name (Click to select)
                Button(action: {
                    onSelect(node.id)
                }) {
                    HStack {
                        Image(systemName: node.isCloud ? "icloud" : "folder.fill")
                            .foregroundStyle(node.isCloud ? .cyan : .purple.opacity(0.8))
                        Text(node.name)
                            .font(.system(size: 13, weight: isSelected ? .bold : .regular))
                            .foregroundStyle(isSelected ? .purple : .primary)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(isSelected ? Color.purple.opacity(0.15) : Color.clear)
            
            if isExpanded {
                ForEach(node.children) { child in
                    ExpandableFolderRow(
                        node: child,
                        depth: depth + 1,
                        expandedFolders: $expandedFolders,
                        selectedFolder: selectedFolder,
                        onSelect: onSelect
                    )
                }
            }
        }
        .contextMenu {
            if node.isCloud {
                Button {
                    CloudLocationHelper.openFolderInPCloudWeb(forVirtualPath: node.id.absoluteString)
                } label: {
                    Label("Open Folder in pCloud Web", systemImage: "safari")
                }
                Button {
                    CloudLocationHelper.copyCloudURI(node.id.absoluteString)
                } label: {
                    Label("Copy Cloud URI", systemImage: "doc.on.doc")
                }
            } else {
                Button {
                    PlaybackViewModel.showInFinder(path: node.id.path)
                } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
            }
        }
    }
}



struct TracksView: View {
    @ObservedObject var libraryVM: LibraryViewModel
    let playbackVM: PlaybackViewModel
    var onSearchTapped: (() -> Void)? = nil
    
    @Environment(\.openWindow) private var openWindow
    @EnvironmentObject var playlistManager: PlaylistManager

    @State private var allTracks: [TrackViewModel] = []
    @State private var trackOffset: Int = 0
    @State private var hasMoreTracks: Bool = true
    let pageSize = 2000
    @State private var totalTracksCount: Int = 0
    @State private var isLoading = true
    @State private var selectedTracks: Set<Int64> = []
    @State private var isSelectionMode = false
    @State private var lastSelectedIndex: Int? = nil
    
    @State private var currentTrackId: Int64?
    @State private var isPlaying: Bool = false
    
    // Sorting state
    // Filter state
    private var selectedRootFolder: Binding<URL?> {
        $libraryVM.tracksSelectedRootFolder
    }
    private var expandedFolders: Binding<Set<URL>> {
        $libraryVM.tracksExpandedFolders
    }
    private var folderSearchQuery: Binding<String> {
        $libraryVM.tracksFolderSearchQuery
    }
    
    @State private var folderTree: [MenuFolderNode] = []
    @State private var isShowingFolderPicker = false
    @State private var loadTracksTask: Task<Void, Never>? = nil
    
    // Column Customization & View Options (Apple Music Songs style, focused on YM Pro's useful fields)
    @State private var sortOrder: [KeyPathComparator<TrackViewModel>] = [KeyPathComparator(\.title)]
    @State private var columnCustomization = TableColumnCustomization<TrackViewModel>()
    @State private var onlyFavorites: Bool = false
    @State private var isShowingFilterMenu = false
    @State private var isShowingViewOptions = false
    @AppStorage("tracksShowArtwork") private var showArtwork: Bool = true
    @AppStorage("tracksShowGenre") private var showGenre: Bool = true
    @AppStorage("tracksShowFavorite") private var showFavoriteCol: Bool = true
    @AppStorage("tracksShowPlays") private var showPlays: Bool = true
    @AppStorage("tracksShowType") private var showType: Bool = true
    @AppStorage("tracksShowQuality") private var showQuality: Bool = true
    @AppStorage("tracksShowBitrate") private var showBitrate: Bool = false
    @AppStorage("tracksShowSize") private var showSize: Bool = false

    private var displayedTracks: [TrackViewModel] {
        onlyFavorites ? allTracks.filter(\.isFavorite) : allTracks
    }

    private func toggleColumnVisibility(id: String, visible: Bool) {
        columnCustomization[visibility: id] = visible ? .visible : .hidden
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header (standardized to match LibraryView / Albums)
            HStack(spacing: 12) {
                // Left: Location Folder Filter / Selection Control
                if !libraryVM.libraryFolders.isEmpty || !libraryVM.cloudSources.isEmpty {
                    let selectedLocationLabel: String = {
                        guard let selected = selectedRootFolder.wrappedValue else { return "All Locations" }
                        let str = selected.absoluteString
                        if CloudMediaURI.isCloudURI(str) {
                            return cloudFolderDisplayName(for: str, cloudSources: libraryVM.cloudSources)
                        }
                        return selected.lastPathComponent
                    }()
                    Button(action: {
                        isShowingFolderPicker.toggle()
                    }) {
                        HStack(spacing: 6) {
                            Image(systemName: selectedRootFolder.wrappedValue.map { CloudMediaURI.isCloudURI($0.absoluteString) } == true ? "icloud" : "folder")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(selectedRootFolder.wrappedValue.map { CloudMediaURI.isCloudURI($0.absoluteString) } == true ? .cyan : .primary.opacity(0.75))
                            Text(selectedLocationLabel)
                                .font(.system(size: 12, weight: .medium))
                                .lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 9))
                                .foregroundStyle(.primary.opacity(0.5))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.primary.opacity(0.05))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: 240, alignment: .leading)
                    .popover(isPresented: $isShowingFolderPicker, arrowEdge: .bottom) {
                        VStack(spacing: 0) {
                            // Search bar
                            HStack {
                                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                                TextField("Search folders...", text: folderSearchQuery)
                                    .textFieldStyle(.plain)
                            }
                            .padding(10)
                            .background(Color.primary.opacity(0.2))
                            
                            Divider()
                            
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 0) {
                                    Button(action: {
                                        selectedRootFolder.wrappedValue = nil
                                        isShowingFolderPicker = false
                                    }) {
                                        Text("All Locations")
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 8)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    
                                    if folderSearchQuery.wrappedValue.isEmpty {
                                        ForEach(folderTree) { rootNode in
                                            ExpandableFolderRow(
                                                node: rootNode,
                                                depth: 0,
                                                expandedFolders: expandedFolders,
                                                selectedFolder: selectedRootFolder,
                                                onSelect: { url in
                                                    selectedRootFolder.wrappedValue = url
                                                    isShowingFolderPicker = false
                                                }
                                            )
                                        }
                                    } else {
                                        let allNodes = flatten(folderTree)
                                        let filtered = allNodes.filter { $0.name.localizedCaseInsensitiveContains(folderSearchQuery.wrappedValue) }
                                        ForEach(filtered) { node in
                                            Button(action: {
                                                selectedRootFolder.wrappedValue = node.id
                                                isShowingFolderPicker = false
                                            }) {
                                                HStack {
                                                    Image(systemName: node.isCloud ? "icloud" : "folder.fill")
                                                        .foregroundStyle(node.isCloud ? .cyan : .purple.opacity(0.8))
                                                    Text(node.name)
                                                }
                                                .padding(.horizontal, 12)
                                                .padding(.vertical, 8)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                                .contentShape(Rectangle())
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }
                            }
                        }
                        .frame(width: 300, height: 400)
                    }
                }

                Spacer()

                let isFilteredByFolder = selectedRootFolder.wrappedValue != nil
                let displayCount = isFilteredByFolder
                    ? (totalTracksCount > 0 ? totalTracksCount : allTracks.count)
                    : (libraryVM.totalTrackCount > 0 ? libraryVM.totalTrackCount : (totalTracksCount > 0 ? totalTracksCount : allTracks.count))
                let totalDuration = libraryVM.totalTrackDuration
                let totalSize = libraryVM.totalTrackSize
                Text("\(displayCount) tracks • \(formatTotalDuration(totalDuration)) • \(formatSize(totalSize))")
                    .font(.system(size: 12))
                    .foregroundStyle(.primary.opacity(0.4))
                    .lineLimit(1)
                    .padding(.trailing, 8)

                HStack(spacing: 16) {
                    if isSelectionMode {
                        Button(action: {
                            if selectedTracks.count == allTracks.count {
                                selectedTracks.removeAll()
                            } else {
                                selectedTracks = Set(allTracks.map { $0.id })
                            }
                        }) {
                            Text(selectedTracks.count == allTracks.count ? "Deselect All" : "Select All")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(Color.primary.opacity(0.8))
                        }
                        .buttonStyle(.plain)
                    }

                    Button(action: {
                        withAnimation { isSelectionMode.toggle() }
                        if !isSelectionMode { selectedTracks.removeAll() }
                    }) {
                        Text(isSelectionMode ? "Done" : "Select")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(isSelectionMode ? Color.purple : Color.primary.opacity(0.85))
                    }
                    .buttonStyle(.plain)

                    // Apple Music–style Filter / Sort / View Options menu
                    tracksFilterMenu
                        .popover(isPresented: $isShowingViewOptions, arrowEdge: .bottom) {
                            tracksViewOptionsPopover
                        }

                    if let onSearchTapped = onSearchTapped {
                        Button(action: onSearchTapped) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 16))
                                .foregroundStyle(.primary.opacity(0.7))
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 24)
            .padding(.bottom, 12)
            
            // Selection Header
            if !selectedTracks.isEmpty {
                HStack {
                    Text("\(selectedTracks.count) selected")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.purple)
                    Spacer()
                    Button("Clear Selection") {
                        selectedTracks.removeAll()
                    }
                    .font(.system(size: 12))
                    .buttonStyle(.plain)
                    .foregroundStyle(.primary.opacity(0.6))
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                .background(Color.purple.opacity(0.1))
            }

            if isLoading {
                Spacer()
                ProgressView()
                    .tint(.purple)
                Spacer()
            } else if allTracks.isEmpty {
                Spacer()
                VStack(spacing: 16) {
                    Image(systemName: "music.note.list")
                        .font(.system(size: 60))
                        .foregroundStyle(.primary.opacity(0.2))
                    Text("No Tracks")
                        .font(.title2)
                        .foregroundStyle(.primary.opacity(0.4))
                }
                Spacer()
            } else {
                tracksTableView
            }
        }
        .onAppear {
            loadTracks(for: selectedRootFolder.wrappedValue, forceRefresh: false)
            if libraryVM.totalTrackCount == 0 {
                libraryVM.refreshTracksTotals()
            }
        }
        .onChange(of: sortOrder) { _ in
            loadTracks(for: selectedRootFolder.wrappedValue, forceRefresh: true)
        }
        .onChange(of: libraryVM.albums.count) { _ in loadTracks(for: selectedRootFolder.wrappedValue, forceRefresh: true) }
        .onReceive(NotificationCenter.default.publisher(for: .libraryDidUpdate)) { _ in
            loadTracks(for: selectedRootFolder.wrappedValue, forceRefresh: true)
        }
        .onChange(of: selectedRootFolder.wrappedValue) { newRoot in
            loadTracks(for: newRoot, forceRefresh: true)
        }
        .onChange(of: folderSearchQuery.wrappedValue) { _ in
            loadTracks(for: selectedRootFolder.wrappedValue, forceRefresh: true)
        }
        .onReceive(playbackVM.$currentTrack) { track in
            currentTrackId = track?.id
        }
        .onReceive(playbackVM.$isPlaying) { playing in
            isPlaying = playing
        }
        .onAppear {
            currentTrackId = playbackVM.currentTrack?.id
            isPlaying = playbackVM.isPlaying
        }
    }
    
    // MARK: - Table Cell Helpers
    
    private var tracksFilterMenu: some View {
        let currentSortOrder = sortOrder.first?.order ?? .forward
        return Menu {
            Button {
                onlyFavorites = false
            } label: {
                if !onlyFavorites {
                    Label("All Songs", systemImage: "checkmark")
                } else {
                    Text("All Songs")
                }
            }
            Button {
                onlyFavorites = true
            } label: {
                if onlyFavorites {
                    Label("Only Favorites", systemImage: "checkmark")
                } else {
                    Text("Only Favorites")
                }
            }
            Divider()
            Menu("Sort Options") {
                sortMenuItem("Title", keyPath: \TrackViewModel.title)
                sortMenuItem("Artist", keyPath: \TrackViewModel.sortArtist)
                sortMenuItem("Album", keyPath: \TrackViewModel.sortAlbum)
                sortMenuItem("Genre", keyPath: \TrackViewModel.sortGenre)
                sortMenuItem("Time", keyPath: \TrackViewModel.duration)
                sortMenuItem("Plays", keyPath: \TrackViewModel.playCount)
                sortMenuItem("Sample Rate", keyPath: \TrackViewModel.sampleRate)
                Divider()
                Button {
                    if var first = sortOrder.first {
                        first.order = .forward
                        sortOrder = [first]
                    }
                } label: {
                    if currentSortOrder == .forward {
                        Label("Ascending", systemImage: "checkmark")
                    } else {
                        Text("Ascending")
                    }
                }
                Button {
                    if var first = sortOrder.first {
                        first.order = .reverse
                        sortOrder = [first]
                    }
                } label: {
                    if currentSortOrder == .reverse {
                        Label("Descending", systemImage: "checkmark")
                    } else {
                        Text("Descending")
                    }
                }
            }
            Divider()
            Button("Show View Options…") {
                isShowingViewOptions = true
            }
        } label: {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(onlyFavorites ? Color.accentColor : Color.primary.opacity(0.8))
                .frame(width: 28, height: 26)
                .background(Color.primary.opacity(onlyFavorites ? 0.14 : 0.06))
                .clipShape(Circle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Filter, Sort & View Options")
    }

    @ViewBuilder
    private var tracksViewOptionsPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("View Options")
                .font(.system(size: 13, weight: .bold, design: .rounded))
            Toggle("Show Artwork", isOn: $showArtwork)
                .toggleStyle(.checkbox)
            Divider()
            Text("Columns")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                GridRow {
                    Toggle("Genre", isOn: Binding(
                        get: { showGenre },
                        set: { showGenre = $0; toggleColumnVisibility(id: "Genre", visible: $0) }
                    ))
                    Toggle("Favorite", isOn: Binding(
                        get: { showFavoriteCol },
                        set: { showFavoriteCol = $0; toggleColumnVisibility(id: "Favorite", visible: $0) }
                    ))
                }
                GridRow {
                    Toggle("Plays", isOn: Binding(
                        get: { showPlays },
                        set: { showPlays = $0; toggleColumnVisibility(id: "Plays", visible: $0) }
                    ))
                    Toggle("Format", isOn: Binding(
                        get: { showType },
                        set: { showType = $0; toggleColumnVisibility(id: "Type", visible: $0) }
                    ))
                }
                GridRow {
                    Toggle("Quality", isOn: Binding(
                        get: { showQuality },
                        set: { showQuality = $0; toggleColumnVisibility(id: "Quality", visible: $0) }
                    ))
                    Toggle("Bit Rate", isOn: Binding(
                        get: { showBitrate },
                        set: { showBitrate = $0; toggleColumnVisibility(id: "Bitrate", visible: $0) }
                    ))
                }
                GridRow {
                    Toggle("Size", isOn: Binding(
                        get: { showSize },
                        set: { showSize = $0; toggleColumnVisibility(id: "Size", visible: $0) }
                    ))
                    Color.clear.frame(height: 1)
                }
            }
            .toggleStyle(.checkbox)
            .font(.system(size: 12))
        }
        .padding(14)
        .frame(width: 240)
    }

    @ViewBuilder
    private func sortMenuItem<V: Comparable>(_ label: String, keyPath: KeyPath<TrackViewModel, V>) -> some View {
        Button {
            let order = sortOrder.first?.order ?? .forward
            sortOrder = [KeyPathComparator(keyPath, order: order)]
        } label: {
            if sortOrder.first?.keyPath == keyPath {
                Label(label, systemImage: "checkmark")
            } else {
                Text(label)
            }
        }
    }

    @ViewBuilder
    private func trackNumberCell(for track: TrackViewModel) -> some View {
        if isSelectionMode {
            let isSelected = selectedTracks.contains(track.id)
            Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                .foregroundColor(isSelected ? .purple : .secondary)
                .font(.system(size: 14))
                .onTapGesture {
                    handleTrackSelectionTap(trackId: track.id)
                }
        } else {
            Text(track.trackNumber.map { String($0) } ?? "—").foregroundStyle(.secondary)
        }
    }

    private func handleTrackSelectionTap(trackId: TrackViewModel.ID) {
        let isShiftPressed = NSEvent.modifierFlags.contains(.shift)
        guard let currentIndex = allTracks.firstIndex(where: { $0.id == trackId }) else { return }
        if isShiftPressed, let lastIdx = lastSelectedIndex {
            let range = min(currentIndex, lastIdx)...max(currentIndex, lastIdx)
            for i in range {
                selectedTracks.insert(allTracks[i].id)
            }
        } else {
            if selectedTracks.contains(trackId) {
                selectedTracks.remove(trackId)
            } else {
                selectedTracks.insert(trackId)
            }
            lastSelectedIndex = currentIndex
        }
    }

    @ViewBuilder
    private var tracksTableView: some View {
        Table(displayedTracks, selection: $selectedTracks, sortOrder: $sortOrder, columnCustomization: $columnCustomization) {
            Group {
                TableColumn("#", value: \.sortTrackNumber) { track in
                    trackNumberCell(for: track)
                }
                .width(min: 30, ideal: 40)
                .customizationID("TrackNumber")

                TableColumn("Title", value: \.title) { track in
                    trackTitleView(for: track)
                        .draggable(TrackDropPayload(trackIds: selectedTracks.contains(track.id) && selectedTracks.count > 1 ? Array(selectedTracks) : [track.id]))
                        .onAppear {
                            if track.id == allTracks.last?.id {
                                loadMoreTracks()
                            }
                        }
                }
                .width(min: 200, ideal: 300)
                .customizationID("Title")

                TableColumn("Time", value: \.duration) { track in
                    trackTimeView(for: track)
                }
                .width(min: 56, ideal: 68)
                .customizationID("Time")

                TableColumn("Artist", value: \.sortArtist) { track in
                    Text(track.artistName ?? "—").foregroundStyle(.secondary)
                }
                .width(min: 140, ideal: 190)
                .customizationID("Artist")

                TableColumn("Album", value: \.sortAlbum) { track in
                    Text(track.albumTitle ?? "—").foregroundStyle(.secondary)
                }
                .width(min: 140, ideal: 190)
                .customizationID("Album")

                TableColumn("Genre", value: \.sortGenre) { track in
                    Text((track.genre?.isEmpty == false ? track.genre : nil) ?? "—")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .width(min: 80, ideal: 110)
                .customizationID("Genre")
            }

            Group {
                TableColumn("★", value: \.sortFavorite) { track in
                    trackFavView(for: track)
                }
                .width(min: 30, ideal: 36)
                .customizationID("Favorite")

                TableColumn("Plays", value: \.playCount) { track in
                    Text("\(track.playCount)").foregroundStyle(.secondary)
                }
                .width(min: 48, ideal: 58)
                .customizationID("Plays")

                TableColumn("Type", value: \.sortType) { track in
                    trackTypeView(for: track)
                }
                .width(min: 56, ideal: 72)
                .customizationID("Type")

                TableColumn("Quality", value: \.sampleRate) { track in
                    Text(String(format: "%.1f kHz / %d-bit", Double(track.sampleRate) / 1000.0, track.bitDepth))
                        .foregroundStyle(.secondary)
                }
                .width(min: 100, ideal: 120)
                .customizationID("Quality")

                TableColumn("Bit Rate", value: \.sortBitrate) { track in
                    Text(track.bitrate.map { "\($0 / 1000) kbps" } ?? "—").foregroundStyle(.secondary)
                }
                .width(min: 76, ideal: 92)
                .customizationID("Bitrate")

                TableColumn("Size", value: \.sortSize) { track in
                    Text(track.fileSize.map { formatSize($0) } ?? "—").foregroundStyle(.secondary)
                }
                .width(min: 60, ideal: 78)
                .customizationID("Size")
            }
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
        .onAppear {
            toggleColumnVisibility(id: "Genre", visible: showGenre)
            toggleColumnVisibility(id: "Favorite", visible: showFavoriteCol)
            toggleColumnVisibility(id: "Plays", visible: showPlays)
            toggleColumnVisibility(id: "Type", visible: showType)
            toggleColumnVisibility(id: "Quality", visible: showQuality)
            toggleColumnVisibility(id: "Bitrate", visible: showBitrate)
            toggleColumnVisibility(id: "Size", visible: showSize)
        }
        .contextMenu(forSelectionType: TrackViewModel.ID.self) { (items: Set<TrackViewModel.ID>) in
            tracksContextMenu(for: items)
        } primaryAction: { (items: Set<TrackViewModel.ID>) in
            handlePrimaryAction(for: items)
        }
    }
    
    private func formatTotalDuration(_ duration: Double) -> String {
        let totalSeconds = Int(duration)
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        if hours > 0 {
            return "\(hours) hr \(minutes) min"
        } else {
            return "\(minutes) min"
        }
    }
    
    private func formatSize(_ bytes: Int64) -> String {
        let b = Double(bytes)
        if b > 1_073_741_824 { return String(format: "%.2f GB", b / 1_073_741_824) }
        if b > 1_048_576 { return String(format: "%.1f MB", b / 1_048_576) }
        return String(format: "%.0f KB", b / 1024)
    }
    
    @ViewBuilder
    private func trackTitleView(for track: TrackViewModel) -> some View {
        HStack(spacing: 8) {
            if showArtwork {
                if let path = track.albumArtworkPath, let cacheDir = ImageDownsampler.artworkCacheDirectory() {
                    CachedAsyncImage(url: cacheDir.appendingPathComponent(path)) {
                        RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.1))
                    }
                    .frame(width: 24, height: 24).clipShape(RoundedRectangle(cornerRadius: 4))
                } else {
                    RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.08))
                        .frame(width: 24, height: 24)
                        .overlay(Image(systemName: "music.note").font(.system(size: 10)).foregroundStyle(.primary.opacity(0.3)))
                }
            }
            Text(track.title)
                .font(.system(size: 13, weight: currentTrackId == track.id ? .semibold : .regular))
                .foregroundStyle(currentTrackId == track.id ? Color.purple : Color.primary)
                .lineLimit(1)

            if MultichannelBadgeHelper.isMultichannel(track) {
                DolbyInlineIcon(
                    height: 8,
                    color: currentTrackId == track.id ? Color.purple : Color.primary.opacity(0.6)
                )
            }

            if track.isFavorite {
                Image(systemName: "heart.fill")
                    .foregroundColor(.red)
                    .font(.system(size: 11))
                    .transition(.scale.combined(with: .opacity))
            }
        }
    }
    
    @ViewBuilder
    private func trackTypeView(for track: TrackViewModel) -> some View {
        Text(track.sortType)
            .foregroundStyle(Color.orange.opacity(0.8))
    }
    
    @ViewBuilder
    private func trackTimeView(for track: TrackViewModel) -> some View {
        let s = Int(track.duration)
        Text(String(format: "%d:%02d", s / 60, s % 60)).foregroundStyle(.secondary)
    }
    
    @ViewBuilder
    private func trackFavView(for track: TrackViewModel) -> some View {
        Button(action: {
            if let isFav = try? playlistManager.toggleFavorite(forTrackId: track.id) {
                if let idx = allTracks.firstIndex(where: { $0.id == track.id }) {
                    allTracks[idx].isFavorite = isFav
                }
            }
        }) {
            Image(systemName: track.isFavorite ? "heart.fill" : "heart")
                .foregroundColor(track.isFavorite ? .red : .gray.opacity(0.4))
        }
        .buttonStyle(.plain)
    }
    
    @ViewBuilder
    private func tracksContextMenu(for items: Set<TrackViewModel.ID>) -> some View {
        Button(selectedTracks.isEmpty ? "Select" : "Deselect All") {
            if selectedTracks.isEmpty {
                for item in items { selectedTracks.insert(item) }
            } else {
                selectedTracks.removeAll()
            }
        }
        if items.count == 1,
           let singleId = items.first,
           let idx = allTracks.firstIndex(where: { $0.id == singleId }) {
            let track = allTracks[idx]
            Divider()
            TrackAppleContextMenuItems(
                track: track,
                playbackVM: playbackVM,
                onToggleFavorite: {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.5)) {
                        allTracks[idx].isFavorite.toggle()
                        playbackVM.toggleFavorite(for: track)
                        libraryVM.cachedTracks = allTracks
                    }
                }
            )
        } else {
            Button("Toggle Favorite") {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.5)) {
                    for trackId in items {
                        if let idx = allTracks.firstIndex(where: { $0.id == trackId }) {
                            let targetTrack = allTracks[idx]
                            allTracks[idx].isFavorite.toggle()
                            playbackVM.toggleFavorite(for: targetTrack)
                        }
                    }
                    libraryVM.cachedTracks = allTracks // update cache
                }
            }
            Divider()
            let editablePlaylists = playlistManager.playlists.filter { !$0.isSmart }
            Button {
                for trackId in items {
                    if let track = allTracks.first(where: { $0.id == trackId }) {
                        playbackVM.playNext(track)
                    }
                }
            } label: {
                Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward")
            }
            Button {
                for trackId in items {
                    if let track = allTracks.first(where: { $0.id == trackId }) {
                        playbackVM.enqueue(track)
                    }
                }
            } label: {
                Label("Add to Queue", systemImage: "text.append")
            }
            Menu {
                Button {
                    if let id = playlistManager.createPlaylist(name: "New Playlist") {
                        playlistManager.addTracks(to: id, trackIds: Array(items))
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
                            playlistManager.addTracks(to: playlist.id, trackIds: Array(items))
                        }
                    }
                }
            } label: {
                Label("Add to Playlist", systemImage: "text.badge.plus")
            }
            Divider()
            let selectedTrackObjects = items.compactMap { id in
                allTracks.first(where: { $0.id == id })
            }
            CloudTrackCollectionLocationMenuItems(
                tracks: selectedTrackObjects,
                playbackVM: playbackVM
            )
        }
    }
    
    private func handlePrimaryAction(for items: Set<TrackViewModel.ID>) {
        if let firstId = items.first, let idx = allTracks.firstIndex(where: { $0.id == firstId }) {
            let queueEnd = min(idx + 39, allTracks.count - 1)
            let slice = allTracks[idx...queueEnd]
            let queuedTracks = Array(slice)
            playbackVM.play(track: allTracks[idx], queue: queuedTracks, startIndex: 0, context: .allTracks)
        }
    }

    
    
    private func sqlSortField() -> String {
        guard let sortDesc = sortOrder.first else { return "title" }
        switch sortDesc.keyPath {
        case \TrackViewModel.sortArtist: return "sortArtist"
        case \TrackViewModel.sortAlbum: return "sortAlbum"
        case \TrackViewModel.title: return "title"
        case \TrackViewModel.sortSize: return "sortSize"
        case \TrackViewModel.sortType: return "sortType"
        case \TrackViewModel.duration: return "duration"
        case \TrackViewModel.sampleRate: return "sampleRate"
        case \TrackViewModel.sortTrackNumber: return "sortTrackNumber"
        case \TrackViewModel.playCount: return "playCount"
        case \TrackViewModel.sortFavorite: return "sortFavorite"
        case \TrackViewModel.sortGenre: return "sortGenre"
        case \TrackViewModel.sortBitrate: return "sortBitrate"
        default: return "title"
        }
    }

    private func loadTracks(for root: URL?, forceRefresh: Bool = false) {
        if !forceRefresh, let cached = libraryVM.cachedTracks, root == selectedRootFolder.wrappedValue {
            self.allTracks = cached
            self.trackOffset = libraryVM.cachedTrackOffset
            self.hasMoreTracks = libraryVM.cachedHasMoreTracks
            if let cachedPaths = libraryVM.cachedFolderPaths {
                self.folderTree = buildFolderTree(
                    paths: cachedPaths,
                    roots: libraryVM.libraryFolders,
                    cloudSources: libraryVM.cloudSources
                )
            }
            self.isLoading = false
            return
        }
        
        if forceRefresh || root != selectedRootFolder.wrappedValue {
            trackOffset = 0
            hasMoreTracks = true
            allTracks = []
        }
        
        guard hasMoreTracks else { return }
        let currentOffset = trackOffset
        if currentOffset == 0 { isLoading = true }
        
        loadTracksTask?.cancel()
        loadTracksTask = Task {
            let field = sqlSortField()
            var ascending = true
            if let first = sortOrder.first {
                ascending = first.order == .forward
            }
            let filterPath = root.map { folderFilterString(for: $0) }
            
            let fetched = libraryVM.fetchTracksPage(limit: pageSize, offset: currentOffset, sortBy: field, ascending: ascending, filterPath: filterPath)
            let total = currentOffset == 0 ? libraryVM.countTotalTracks(filterPath: filterPath) : 0
            
            // Build folder tree efficiently using distinct paths if we are starting fresh
            let tree: [MenuFolderNode]?
            let fetchedPaths: [String]?
            if currentOffset == 0 {
                let allPaths = libraryVM.fetchDistinctFilePaths()
                fetchedPaths = allPaths
                tree = buildFolderTree(
                    paths: allPaths,
                    roots: libraryVM.libraryFolders,
                    cloudSources: libraryVM.cloudSources
                )
            } else {
                fetchedPaths = nil
                tree = nil
            }
            
            guard !Task.isCancelled else { return }

            await MainActor.run {
                guard !Task.isCancelled else { return }
                self.selectedRootFolder.wrappedValue = root
                if let tree = tree {
                    self.folderTree = tree
                }
                
                if currentOffset == 0 {
                    self.allTracks = fetched
                    self.totalTracksCount = total
                } else {
                    self.allTracks.append(contentsOf: fetched)
                }
                
                self.trackOffset += fetched.count
                self.hasMoreTracks = fetched.count == self.pageSize
                
                // Update Cache
                self.libraryVM.cachedTracks = self.allTracks
                self.libraryVM.cachedTrackOffset = self.trackOffset
                self.libraryVM.cachedHasMoreTracks = self.hasMoreTracks
                if let fetchedPaths = fetchedPaths {
                    self.libraryVM.cachedFolderPaths = fetchedPaths
                }
                
                self.isLoading = false
            }
        }
    }
    
    private func loadMoreTracks() {
        guard hasMoreTracks, !isLoading else { return }
        loadTracks(for: selectedRootFolder.wrappedValue, forceRefresh: false)
    }
}

// MARK: - Track Row

struct TrackRow: View, Equatable {
    static func == (lhs: TrackRow, rhs: TrackRow) -> Bool {
        lhs.track.id == rhs.track.id &&
        lhs.isPlaying == rhs.isPlaying &&
        lhs.isSelected == rhs.isSelected &&
        lhs.selectedTracks == rhs.selectedTracks
    }
    
    let index: Int
    let track: TrackViewModel
    let isPlaying: Bool
    let playbackVM: PlaybackViewModel
    var isSelected: Bool = false
    var selectedTracks: Set<Int64> = []
    var isVisible: (String) -> Bool = { _ in false }
    var onPlayNext: (() -> Void)? = nil
    var onEnqueue: (() -> Void)? = nil
    var onToggleSelection: (() -> Void)? = nil
    var showDragHandle: Bool = false
    var enableExportDrag: Bool = true
    var onDragStarted: (() -> NSItemProvider)? = nil
    
    @State private var isHovered = false
    @State private var isFavoriteLocal = false
    
    @EnvironmentObject var playlistManager: PlaylistManager
    @Environment(\.openWindow) var openWindow

    private var artworkURL: URL? {
        guard let path = track.albumArtworkPath,
              let cacheDir = ImageDownsampler.artworkCacheDirectory()
        else { return nil }
        return cacheDir.appendingPathComponent(path)
    }

    var body: some View {
        HStack(spacing: 0) {
            // Artwork
            if let url = artworkURL {
                CachedAsyncImage(url: url) {
                    RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.1))
                }
                .frame(width: 36, height: 36)
                .clipShape(RoundedRectangle(cornerRadius: 4))
            } else {
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.primary.opacity(0.08))
                    .frame(width: 36, height: 36)
                    .overlay(Image(systemName: "music.note").font(.system(size: 12)).foregroundStyle(.primary.opacity(0.3)))
            }

            // Title
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(track.title)
                        .font(.system(size: 13, weight: isPlaying ? .semibold : .regular))
                        .foregroundStyle(isPlaying ? Color.purple : Color.white)
                        .lineLimit(1)
                    if MultichannelBadgeHelper.isMultichannel(track) {
                        DolbyInlineIcon(
                            height: 8,
                            color: isPlaying ? Color.purple : Color.white.opacity(0.65)
                        )
                    }
                }
            }
            .padding(.leading, 10)
            .frame(maxWidth: .infinity, alignment: .leading)

            // Dynamic Columns
            if isVisible("Artist") {
                Text(track.artistName ?? "—")
                    .font(.system(size: 12))
                    .foregroundStyle(.primary.opacity(0.55))
                    .lineLimit(1)
                    .frame(width: 140, alignment: .leading)
            }
            
            if isVisible("Album") {
                Text(track.albumTitle ?? "—")
                    .font(.system(size: 12))
                    .foregroundStyle(.primary.opacity(0.4))
                    .lineLimit(1)
                    .frame(width: 140, alignment: .leading)
            }
            
            if isVisible("Type") {
                Text((track.filePath as NSString).pathExtension.uppercased())
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.orange.opacity(0.8))
                    .frame(width: 60, alignment: .leading)
            }
            
            if isVisible("Sample Rate") {
                Text(String(format: "%.1f kHz", Double(track.sampleRate) / 1000.0))
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.primary.opacity(0.45))
                    .frame(width: 85, alignment: .trailing)
            }
            
            if isVisible("Bit Depth") {
                Text("\(track.bitDepth)-bit")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.primary.opacity(0.45))
                    .frame(width: 70, alignment: .trailing)
            }
            
            if isVisible("Channels") {
                let channelText = track.channelLayout ?? (track.channels == 1 ? "Mono" : (track.channels == 2 ? "Stereo" : "\(track.channels) ch"))
                Text(channelText)
                    .font(.system(size: 12))
                    .foregroundStyle(.primary.opacity(0.45))
                    .frame(width: 70, alignment: .trailing)
            }
            
            if isVisible("Bitrate") {
                if let br = track.bitrate {
                    Text("\(br / 1000) kbps")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.primary.opacity(0.45))
                        .frame(width: 70, alignment: .trailing)
                } else {
                    Text("—")
                        .frame(width: 70, alignment: .trailing)
                }
            }
            
            if isVisible("Size") {
                if let size = track.fileSize {
                    Text(String(format: "%.1f MB", Double(size) / 1_048_576.0))
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.primary.opacity(0.45))
                        .frame(width: 70, alignment: .trailing)
                } else {
                    Text("—")
                        .frame(width: 70, alignment: .trailing)
                }
            }
            
            if isVisible("Views") {
                Text("\(track.playCount)")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.primary.opacity(0.45))
                    .frame(width: 50, alignment: .trailing)
            }
            
            // Favorite Button
            Button(action: {
                if let next = try? playlistManager.toggleFavorite(forTrackId: track.id) {
                    // Ideally we'd have a local @State to update the UI instantly without reloading the entire DB view.
                    // For now, we rely on the DB refresh if any.
                    isFavoriteLocal.toggle()
                }
            }) {
                Image(systemName: isFavoriteLocal ? "heart.fill" : "heart")
                    .foregroundColor(isFavoriteLocal ? .red : .primary.opacity(isHovered ? 0.4 : 0))
            }
            .buttonStyle(.plain)
            .frame(width: 30)

            if isVisible("Time") {
                Text(formatDuration(track.duration))
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.primary.opacity(0.4))
                    .frame(width: 52, alignment: .trailing)
                    .padding(.trailing, 20)
            }
            
            // Drag Handle
            if showDragHandle {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 14))
                    .foregroundStyle(isHovered ? Color.primary.opacity(0.6) : Color.primary.opacity(0.2))
                    .padding(.leading, 8)
                    .contentShape(Rectangle())
                    .onDrag {
                        onDragStarted?() ?? NSItemProvider()
                    }
            }
        }
        .frame(height: 48)
        .background(isHovered || isSelected ? Color.primary.opacity(isSelected ? 0.15 : 0.05) : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .onHover { isHovered = $0 }
        .onAppear {
            isFavoriteLocal = track.isFavorite
        }
        .modifier(DraggableModifier(
            isEnabled: enableExportDrag,
            payload: selectedTracks.contains(track.id) && selectedTracks.count > 1
                ? TrackDropPayload(trackIds: Array(selectedTracks))
                : TrackDropPayload(trackIds: [track.id])
        ))
        .contextMenu {
            Button(isSelected ? "Deselect" : "Select") {
                onToggleSelection?()
            }
            Divider()
            let activeIds = selectedTracks.contains(track.id) && selectedTracks.count > 1 ? Array(selectedTracks) : [track.id]
            let activePaths = selectedTracks.contains(track.id) && selectedTracks.count > 1
                ? LibraryFinderHelper.trackPaths(forTrackIds: activeIds)
                : [track.filePath]
            TrackAppleContextMenuItems(
                track: track,
                playbackVM: playbackVM,
                onPlayNext: onPlayNext,
                onEnqueue: onEnqueue,
                onToggleFavorite: {
                    playbackVM.toggleFavorite(for: track)
                    isFavoriteLocal.toggle()
                },
                playlistTrackIds: activeIds,
                finderPaths: activePaths
            )
        }
    }

    private func formatDuration(_ seconds: Double) -> String {
        let s = Int(seconds)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

struct DraggableModifier: ViewModifier {
    let isEnabled: Bool
    let payload: TrackDropPayload
    
    func body(content: Content) -> some View {
        if isEnabled {
            content.draggable(payload)
        } else {
            content
        }
    }
}


