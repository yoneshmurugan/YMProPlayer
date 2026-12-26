// DetailContentView.swift
// ytsplayer
//
// CRITICAL ARCHITECTURE NOTE (macOS 27 constraint loop fix):
//
// ContentView previously held `@ObservedObject var playbackVM` AND rendered the
// NowPlayingBar + inspector together. Every time `playbackProgress` ticked (every
// ~0.25s from the playback timer), SwiftUI re-evaluated ContentView.body. This
// caused the `.inspector` hosting view (_NSConstraintBasedLayoutHostingView) to
// cancel its async render and demand a new constraint pass, which in turn triggered
// another render cancellation — an infinite loop that crashed with NSGenericException
// ("Update Constraints in Window passes exceeded view count").
//
// The fix: move everything that needs @ObservedObject playbackVM into THIS view.
// ContentView now only renders the NavigationSplitView shell and static chrome.
// When the timer ticks, only DetailContentView re-evaluates — the inspector host
// is a stable child of THIS view, not ContentView, so constraint churn stops.

import SwiftUI
import GRDB
import UniformTypeIdentifiers
import AppKit

class HeroState: ObservableObject {
    @Published var selectedAlbum: AlbumViewModel? = nil {
        didSet {
            if selectedAlbum != nil, selectedArtist != nil {
                selectedArtist = nil
            }
        }
    }
    @Published var selectedArtist: ArtistViewModel? = nil {
        didSet {
            if selectedArtist != nil, selectedAlbum != nil {
                selectedAlbum = nil
            }
        }
    }
}

struct HeroNamespaceKey: EnvironmentKey {
    static var defaultValue: Namespace.ID? = nil
}

extension EnvironmentValues {
    var heroNamespace: Namespace.ID? {
        get { self[HeroNamespaceKey.self] }
        set { self[HeroNamespaceKey.self] = newValue }
    }
}

struct DetailContentView: View {
    @Binding var selectedTab: AppTab?
    @Binding var showFullScreenPlayer: Bool
    @Binding var showSettings: Bool
    @Binding var showInspector: Bool

    let playbackVM: PlaybackViewModel
    @ObservedObject var libraryVM: LibraryViewModel
    @ObservedObject var searchVM: SearchViewModel
    @EnvironmentObject var themeManager: ThemeManager
    @EnvironmentObject var playlistManager: PlaylistManager

    let db: DatabasePool
    
    @Namespace private var heroNamespace
    @StateObject private var heroState = HeroState()
    @State private var isExternalDropTargeted = false
    @State private var getInfoTrack: TrackViewModel? = nil
    @State private var visitedTabs: Set<AppTab> = [.home]

    private var activeTab: AppTab {
        selectedTab ?? .home
    }

    var body: some View {
        HStack(spacing: 0) {
            ZStack(alignment: .bottom) {
            // ── Tab Content (lazily mounted & preserved across switches) ────
            ZStack {
                if shouldKeepMounted(.home) {
                    tabLayer(isActive: activeTab == .home) {
                        HomeView(
                            libraryVM: libraryVM,
                            playbackVM: playbackVM,
                            onSearchTapped: { selectedTab = .search },
                            onProfileTapped: { showSettings = true },
                            onNavigateToTab: { tab in selectedTab = tab }
                        )
                    }
                }

                if shouldKeepMounted(.albums) {
                    tabLayer(isActive: activeTab == .albums) {
                        LibraryView(libraryVM: libraryVM, playbackVM: playbackVM, onSearchTapped: { selectedTab = .search })
                    }
                }

                if shouldKeepMounted(.artists) {
                    tabLayer(isActive: activeTab == .artists) {
                        ArtistsView(libraryVM: libraryVM, playbackVM: playbackVM, onSearchTapped: { selectedTab = .search })
                    }
                }

                if shouldKeepMounted(.tracks) {
                    tabLayer(isActive: activeTab == .tracks) {
                        TracksView(libraryVM: libraryVM, playbackVM: playbackVM, onSearchTapped: { selectedTab = .search })
                    }
                }

                if shouldKeepMounted(.hierarchy) {
                    tabLayer(isActive: activeTab == .hierarchy) {
                        HierarchyView(libraryVM: libraryVM, playbackVM: playbackVM, onSearchTapped: { selectedTab = .search })
                    }
                }

                if shouldKeepMounted(.playlists) {
                    tabLayer(isActive: activeTab == .playlists) {
                        PlaylistsView()
                    }
                }

                if shouldKeepMounted(.search) {
                    tabLayer(isActive: activeTab == .search) {
                        SearchView(
                            searchVM: searchVM,
                            libraryVM: libraryVM,
                            playbackVM: playbackVM,
                            onSelectPlaylist: { id in selectedTab = .playlist(id) }
                        )
                    }
                }

                if case .playlist(let id) = activeTab {
                    tabLayer(isActive: true) {
                        PlaylistEditorView(playlistId: id, db: db)
                            .environmentObject(playbackVM)
                            .id(id)
                    }
                } else if case .mock(let title) = activeTab {
                    tabLayer(isActive: true) {
                        mockView(title)
                    }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            .background(
                Color.black.opacity(themeManager.themeMode == .light ? 0.02 : 0.12)
                    .allowsHitTesting(false)
                    .ignoresSafeArea(.container, edges: .top)
            )
            .zIndex(0)

            // ── Now Playing Bar (Floating) ──────────────────────────────────
            NowPlayingBar(
                vm: playbackVM,
                onArtworkTap: {
                    if playbackVM.currentTrack != nil {
                        showFullScreenPlayer = true
                    }
                }
            )
            .zIndex(10)
            } // Close ZStack
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .overlay {
                if isExternalDropTargeted {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                        .background(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(Color.accentColor.opacity(0.08))
                        )
                        .overlay(
                            VStack(spacing: 8) {
                                Image(systemName: "music.note.list")
                                    .font(.system(size: 36, weight: .semibold))
                                    .foregroundStyle(Color.accentColor)
                                Text("Drop Audio Files or Folders to Play")
                                    .font(.system(size: 15, weight: .semibold))
                                Text("Hold ⌥ Option to replace current queue")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 24)
                            .padding(.vertical, 16)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        )
                        .padding(12)
                        .allowsHitTesting(false)
                }
            }
            .onDrop(of: [.fileURL], isTargeted: $isExternalDropTargeted) { providers in
                let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
                guard !fileProviders.isEmpty else { return false }
                let optionHeld = NSEvent.modifierFlags.contains(.option)
                Task { @MainActor in
                    let urls = await Self.extractFileURLs(from: fileProviders)
                    guard !urls.isEmpty else { return }
                    playbackVM.handleExternalDrop(urls: urls, replaceAndPlay: optionHeld)
                }
                return true
            }
            
            // ── Hero Overlay ──
            if let heroAlbum = heroState.selectedAlbum {
                AlbumDetailView(
                    album: heroAlbum,
                    tracks: libraryVM.fetchTracks(for: heroAlbum),
                    playbackVM: playbackVM,
                    onClose: {
                        withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) {
                            heroState.selectedAlbum = nil
                        }
                    }
                )
                .layoutPriority(1)
                .background(themeManager.glassIntensity.material) // Strong background behind the hero
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                .transition(.move(edge: .trailing).combined(with: .opacity)) // Slide in from trailing
                .zIndex(100)
            } else if let heroArtist = heroState.selectedArtist {
                ArtistDetailView(
                    artist: heroArtist,
                    tracks: libraryVM.fetchTracks(for: heroArtist),
                    playbackVM: playbackVM,
                    onClose: {
                        withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) {
                            heroState.selectedArtist = nil
                        }
                    }
                )
                .layoutPriority(1)
                .background(themeManager.glassIntensity.material) // Strong background behind the hero
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                .transition(.move(edge: .trailing).combined(with: .opacity)) // Slide in from trailing
                .zIndex(100)
            }

            if showInspector {
                Divider()
                    .allowsHitTesting(false)
                    .ignoresSafeArea(.container, edges: .top)
                NowPlayingInspectorView(vm: playbackVM) {
                    if playbackVM.currentTrack != nil {
                        showFullScreenPlayer = true
                    }
                }
                .frame(width: 280)
                .layoutPriority(1)
                .background(
                    Color.clear
                        .background(themeManager.glassIntensity.material, ignoresSafeAreaEdges: .top)
                        .allowsHitTesting(false)
                ) // Match standard sidebar feel and bleed behind titlebar without stealing clicks
                .transition(.move(edge: .trailing))
            }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.75), value: showInspector)
        .toolbarBackground(.hidden, for: .windowToolbar)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(action: {
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.75)) {
                        showInspector.toggle()
                    }
                }) {
                    Image(systemName: "sidebar.right")
                        .foregroundStyle(showInspector ? Color.accentColor : Color.primary)
                }
                .help("Toggle Now Playing Inspector")
            }
        }
        .frame(minWidth: 300, minHeight: 300)
        .background(NowPlayingTouchBar(playbackVM: playbackVM))
        .onAppear {
            recordVisitedTab(selectedTab)
        }
        .onChange(of: selectedTab) { _, newTab in
            recordVisitedTab(newTab)
        }
        .onReceive(NotificationCenter.default.publisher(for: .artistMetadataDidUpdate)) { notification in
            syncSelectedArtistFromDatabase(notification: notification)
        }
        .onReceive(NotificationCenter.default.publisher(for: .albumMetadataDidUpdate)) { notification in
            syncSelectedAlbumFromDatabase(notification: notification)
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryDidUpdate)) { _ in
            syncSelectedArtistFromDatabase(notification: nil)
            syncSelectedAlbumFromDatabase(notification: nil)
        }
        .onReceive(playbackVM.$requestedAlbumNavigation) { album in
            guard let album else { return }
            withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) {
                heroState.selectedAlbum = album
            }
            DispatchQueue.main.async {
                playbackVM.requestedAlbumNavigation = nil
            }
        }
        .onReceive(playbackVM.$requestedArtistNavigation) { artist in
            guard let artist else { return }
            withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) {
                heroState.selectedArtist = artist
            }
            DispatchQueue.main.async {
                playbackVM.requestedArtistNavigation = nil
            }
        }
        .onReceive(playbackVM.$requestedGetInfoTrack) { track in
            guard let track else { return }
            getInfoTrack = track
            DispatchQueue.main.async {
                playbackVM.requestedGetInfoTrack = nil
            }
        }
        .sheet(item: $getInfoTrack) { track in
            TrackInfoSheetView(track: track, database: db, playbackVM: playbackVM)
                .environmentObject(themeManager)
        }
        .environment(\.heroNamespace, heroNamespace)
        .environmentObject(heroState)
    }

    private func shouldKeepMounted(_ tab: AppTab) -> Bool {
        visitedTabs.contains(tab) || activeTab == tab
    }

    private func recordVisitedTab(_ tab: AppTab?) {
        let resolved = tab ?? .home
        switch resolved {
        case .home, .albums, .artists, .tracks, .hierarchy, .playlists, .search:
            if !visitedTabs.contains(resolved) {
                visitedTabs.insert(resolved)
            }
        case .playlist, .mock:
            break
        }
    }

    private func tabLayer<Content: View>(isActive: Bool, @ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            .opacity(isActive ? 1 : 0)
            .allowsHitTesting(isActive)
            .accessibilityHidden(!isActive)
            .zIndex(isActive ? 1 : 0)
            .clipped()
    }

    private func syncSelectedArtistFromDatabase(notification: Notification?) {
        guard let currentArtist = heroState.selectedArtist else { return }
        if let updatedId = notification?.userInfo?["artistId"] as? Int64,
           updatedId != currentArtist.id {
            return
        }
        if let updated = try? db.fetchArtist(byId: currentArtist.id),
           updated != currentArtist {
            heroState.selectedArtist = updated
        }
    }

    private func syncSelectedAlbumFromDatabase(notification: Notification?) {
        guard let currentAlbum = heroState.selectedAlbum else { return }
        if let updatedId = notification?.userInfo?["albumId"] as? Int64,
           updatedId != currentAlbum.id {
            return
        }
        if let updated = try? db.fetchAlbum(byId: currentAlbum.id),
           updated != currentAlbum {
            heroState.selectedAlbum = updated
        }
    }

    private static func extractFileURLs(from providers: [NSItemProvider]) async -> [URL] {
        var urls: [URL] = []
        for provider in providers {
            let url: URL? = await withCheckedContinuation { continuation in
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    if let url = item as? URL {
                        continuation.resume(returning: url)
                    } else if let data = item as? Data,
                              let url = URL(dataRepresentation: data, relativeTo: nil) ?? String(data: data, encoding: .utf8).flatMap({ URL(string: $0) }) {
                        continuation.resume(returning: url)
                    } else if let str = item as? String, let url = URL(string: str) {
                        continuation.resume(returning: url)
                    } else {
                        continuation.resume(returning: nil)
                    }
                }
            }
            if let url {
                urls.append(url)
            }
        }
        return urls
    }

    private func mockView(_ title: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "hammer.fill")
                .font(.system(size: 48))
                .foregroundStyle(.purple)
            Text("\(title) is coming soon")
                .font(.title2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct NowPlayingTouchBar: View {
    @ObservedObject var playbackVM: PlaybackViewModel
    
    var body: some View {
        Color.clear
            .touchBar {
                // Premium Static Icon (Replaces buggy NSImage)
                Image("Logo")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 30, height: 30)
                
                // Static Track Info (Expanded width + Audiophile Stats)
                if let track = playbackVM.currentTrack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(track.title)
                            .font(.system(size: 14, weight: .bold))
                            .lineLimit(1)
                        
                        let stats = "\(playbackVM.currentBitDepth)-bit / \(playbackVM.currentSampleRate / 1000)kHz"
                        Text("\(track.artistName ?? "Unknown") • \(stats)")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: 300, alignment: .leading)
                    .clipped()
                } else {
                    Text("YM Pro")
                        .font(.system(size: 15, weight: .bold))
                }
                
                // Format Badge, Hi-Res Logo
                if let track = playbackVM.currentTrack {
                    if playbackVM.currentBitDepth >= 24, let nsImage = NSImage(named: "hires.png") {
                        let _ = { nsImage.isTemplate = false }()
                        Image(nsImage: nsImage)
                            .resizable()
                            .renderingMode(.original)
                            .scaledToFit()
                            .frame(height: 14)
                    }
                }
                
                Spacer(minLength: 16)
                
                NowPlayingTouchBarTimeView(progressState: playbackVM.progressState)
                
                // Volume Slider (Locked when Bit-Perfect + Hog Mode, or Bit-Perfect without hardware volume)
                if playbackVM.isVolumeControlLocked {
                    HStack(spacing: 6) {
                        Image(systemName: "speaker.slash.fill")
                            .font(.system(size: 12))
                        Text("Volume Locked")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundColor(.gray)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.gray.opacity(0.25))
                    .clipShape(Capsule())
                    .frame(width: 150)
                    .id("touchbar-volume-locked")
                } else {
                    Slider(value: $playbackVM.volume, in: 0...1) {
                        Image(systemName: "speaker.wave.2.fill")
                    }
                    .frame(width: 150)
                    .tint(.purple)
                    .id("touchbar-volume-unlocked")
                }
            }
    }
}

private struct NowPlayingTouchBarTimeView: View {
    @ObservedObject var progressState: PlaybackProgressState

    var body: some View {
        Text("\(progressState.currentTimeString) / \(progressState.totalTimeString)")
            .font(.system(size: 12, design: .monospaced))
            .foregroundColor(.secondary)
            .frame(width: 75)
            .layoutPriority(1)
    }
}
