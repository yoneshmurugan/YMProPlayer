// ContentView.swift
// ytsplayer

import SwiftUI
import GRDB
import UniformTypeIdentifiers

enum AppTab: Hashable {
    case home
    case albums
    case artists
    case tracks
    case hierarchy
    case playlists
    case playlist(Int64)
    case search
    case mock(String)
}

struct ContentView: View {
    @EnvironmentObject var playlistManager: PlaylistManager
    let playbackVM: PlaybackViewModel
    @StateObject private var libraryVM:  LibraryViewModel
    @StateObject private var searchVM:   SearchViewModel
    @Environment(\.openWindow) var openWindow

    private let halEngine: CoreAudioHALEngine
    private let db: DatabasePool

    @State private var selectedTab: AppTab? = .home
    @State private var showFullScreenPlayer = false
    @State private var showSettings = false
    @State private var showWhatsNew = false
    @State private var pendingSupportFromWhatsNew = false
    @State private var whatsNewCheckTask: Task<Void, Never>? = nil
    @State private var appStoreUpdateCheckTask: Task<Void, Never>? = nil
    @State private var settingsSelectedTab = "appearance"
    @State private var showFolderPicker = false
    @State private var isAllPlaylistsDropTargeted = false
    @AppStorage("showNowPlayingInspector") private var showInspector = false
    @State private var isFullScreen: Bool = false
    @State private var didTriggerSpatialBackfill = false
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject var themeManager: ThemeManager
    #if !DIRECT_DISTRIBUTION
    @ObservedObject private var appStoreUpdateChecker = AppStoreUpdateChecker.shared
    #endif

    @AppStorage("introFinished") private var introFinished = false
    @State private var remoteConnectedIntroFinished = true
    @State private var remoteConnectedSubtitle = ""
    @AppStorage("lastSeenWhatsNewVersion") private var lastSeenWhatsNewVersion = ""

    private var currentAppVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.4.1"
    }

    private var currentBuildNumber: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "16"
    }
    init(halEngine: CoreAudioHALEngine, db: DatabasePool, playbackVM: PlaybackViewModel) {
        self.halEngine = halEngine
        self.db = db
        self.playbackVM = playbackVM
        _libraryVM  = StateObject(wrappedValue: LibraryViewModel(db: db))
        _searchVM   = StateObject(wrappedValue: SearchViewModel(db: db))
    }

    var body: some View {
        // Note: WhatsNew sheet attaches directly to NavigationSplitView (no outer Group wrapper).
        NavigationSplitView {
            // ── Sidebar ────────────────────────────────────────────────────
            VStack(spacing: 0) {
                List(selection: $selectedTab) {

                    
                    Section("Listen Now") {
                        Label("Listen Now", systemImage: "play.circle").tag(AppTab.home)
                        Label("Search", systemImage: "magnifyingglass").tag(AppTab.search)
                    }
                    
                    Section("Library") {
                        Label("Albums", systemImage: "rectangle.stack").tag(AppTab.albums)
                        Label("Artists", systemImage: "music.mic").tag(AppTab.artists)
                        Label("Tracks", systemImage: "music.note.list").tag(AppTab.tracks)
                        Label("Hierarchy", systemImage: "folder").tag(AppTab.hierarchy)
                        Button(action: {
                            settingsSelectedTab = "appearance"
                            showSettings = true
                        }) {
                            Label("Settings", systemImage: "gearshape")
                        }
                        .buttonStyle(.plain)
                        SidebarRemoteButton(remoteServer: AppEnvironment.shared.remoteServer) {
                            settingsSelectedTab = "remote"
                            showSettings = true
                        }
                    }
                    
                    Section("Playlists") {
                        Label("All Playlists", systemImage: "square.grid.2x2")
                            .padding(.vertical, 2)
                            .padding(.horizontal, 4)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isAllPlaylistsDropTargeted ? Color.accentColor.opacity(0.22) : Color.clear)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .stroke(isAllPlaylistsDropTargeted ? Color.accentColor : Color.clear, lineWidth: 1.5)
                            )
                            .onDrop(of: [UTType.fileURL], isTargeted: $isAllPlaylistsDropTargeted) { providers in
                                handlePlaylistSectionDrop(providers: providers)
                            }
                            .tag(AppTab.playlists)
                        
                        ForEach(playlistManager.playlists) { pl in
                            SidebarPlaylistRow(
                                playlist: pl,
                                playlistManager: playlistManager,
                                onOpenWindow: {
                                    openWindow(id: "PlaylistEditor", value: pl.id)
                                },
                                onDelete: {
                                    playlistManager.deletePlaylist(id: pl.id)
                                    if selectedTab == .playlist(pl.id) {
                                        selectedTab = .playlists
                                    }
                                }
                            )
                            .tag(AppTab.playlist(pl.id))
                        }
                    }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                .background(.clear)
                .tint(themeManager.accentColor.color)
                .symbolEffect(.bounce, value: selectedTab)
                
                Divider()
                    .background(Color.primary.opacity(0.1))
                
                VStack(spacing: 8) {
                    SidebarSupportButton(accent: themeManager.accentColor.color) {
                        settingsSelectedTab = "support"
                        showSettings = true
                    }

                    SidebarOutputStatusCard(playbackVM: playbackVM, halEngine: halEngine)

                    Text("YM Pro v\(currentAppVersion)")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 14)
                .background(Color.clear)
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 260)

        } detail: {
            // ── Detail Pane ────────────────────────────────────────────────
            // IMPORTANT: NowPlayingBar is broken out into its own view (DetailContentView)
            // so that its @ObservedObject (playbackProgress ticking every second) does NOT
            // cause ContentView to re-evaluate, which would thrash the inspector's
            // _NSConstraintBasedLayoutHostingView and crash with constraint loop on macOS 27.
            DetailContentView(
                selectedTab: $selectedTab,
                showFullScreenPlayer: $showFullScreenPlayer,
                showSettings: $showSettings,
                showInspector: $showInspector,
                playbackVM: playbackVM,
                libraryVM: libraryVM,
                searchVM: searchVM,
                db: db
            )
        }
        .navigationSplitViewStyle(.balanced)
        .toolbarBackground(.hidden, for: .windowToolbar)
        .background(
            ZStack {
                // ── Ambient Vibrant Background ──
                LinearGradient(
                    colors: ThemePalette.canvasGradientColors(for: colorScheme),
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                
                // Static positioned circles without GeometryReader to avoid layout loops
                Circle()
                    .fill(ThemePalette.primaryGlowColor(for: colorScheme))
                    .blur(radius: 120)
                    .frame(width: 600, height: 600)
                    .offset(x: -100, y: -100)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                
                Circle()
                    .fill(ThemePalette.secondaryGlowColor(for: colorScheme))
                    .blur(radius: 150)
                    .frame(width: 700, height: 700)
                    .offset(x: 100, y: 100)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                
                Color.clear
                    .onAppear {
                        DispatchQueue.main.async {
                            isFullScreen = NSApplication.shared.windows.first(where: { $0.isKeyWindow })?.styleMask.contains(.fullScreen) ?? false
                        }
                    }
            }
            .drawingGroup()
            .allowsHitTesting(false)
            .ignoresSafeArea(.container, edges: .top)
        )
        .overlay(
            Group {
                // ── Intro Video Loader (plays once on launch) ──
                if !introFinished {
                    IntroVideoView(isFinished: $introFinished)
                        .transition(.opacity)
                        .zIndex(200)
                }

                // ── Remote Connected Celebration Intro ──
                if !remoteConnectedIntroFinished && introFinished {
                    IntroVideoView(
                        isFinished: $remoteConnectedIntroFinished,
                        statusBadgeTitle: "Remote Connected",
                        statusBadgeSubtitle: remoteConnectedSubtitle
                    )
                    .transition(.opacity)
                    .zIndex(210)
                }
                
                // ── Full-Screen Player Overlay (Liquid Glass) ──
                if showFullScreenPlayer {
                    FullScreenPlayerView(vm: playbackVM, database: db, isPresented: $showFullScreenPlayer)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .zIndex(100)
                }
            }
        )
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in
            isFullScreen = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
            isFullScreen = false
        }

        .sheet(isPresented: $showSettings) {
            SettingsView(
                libraryVM: libraryVM,
                playbackVM: playbackVM,
                halEngine: halEngine,
                initialTab: settingsSelectedTab
            )
            .id(settingsSelectedTab)
            .frame(width: 740, height: 590)
        }
        .background(
            Button("") {
                settingsSelectedTab = "appearance"
                showSettings = true
            }
                .keyboardShortcut(",", modifiers: .command)
                .hidden()
            #if !DIRECT_DISTRIBUTION
            .sheet(isPresented: $appStoreUpdateChecker.showUpdateSheet) {
                if let update = appStoreUpdateChecker.availableUpdate {
                    UpdateAvailableSheetView(
                        update: update,
                        currentVersion: currentAppVersion,
                        currentBuild: currentBuildNumber,
                        onUpdate: {
                            appStoreUpdateChecker.openAppStoreForUpdate()
                            appStoreUpdateChecker.showUpdateSheet = false
                        },
                        onLater: {
                            appStoreUpdateChecker.showUpdateSheet = false
                        },
                        onSkip: {
                            appStoreUpdateChecker.skipVersion(update.version)
                        }
                    )
                }
            }
            #endif
        )
        .navigationTitle("YM Pro")
        .frame(minWidth: 1000, minHeight: 650)
        .onAppear {
            playbackVM.onTrackPlayed = { id in
                try? db.incrementPlayCount(forTrackId: id)
                libraryVM.refreshMostPlayed()
            }
            playbackVM.onQueueEnded = {
                handleQueueEnded()
            }
            if !didTriggerSpatialBackfill {
                didTriggerSpatialBackfill = true
                libraryVM.scanner.startSpatialMetadataBackfillIfNeeded()
            }
            scheduleWhatsNewCheckIfNeeded()
            scheduleAppStoreUpdateCheckIfNeeded()
        }
        .onChange(of: introFinished) { _, isFinished in
            if isFinished {
                scheduleWhatsNewCheckIfNeeded()
                scheduleAppStoreUpdateCheckIfNeeded()
            }
        }
        .onDisappear {
            whatsNewCheckTask?.cancel()
            whatsNewCheckTask = nil
            appStoreUpdateCheckTask?.cancel()
            appStoreUpdateCheckTask = nil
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
        .onReceive(NotificationCenter.default.publisher(for: .openAddMusicFolder)) { _ in
            showFolderPicker = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .openSearch)) { _ in
            selectedTab = .search
        }
        .onReceive(NotificationCenter.default.publisher(for: .openRemoteSettings)) { _ in
            settingsSelectedTab = "remote"
            showSettings = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .remoteClientConnectedCelebration)) { note in
            guard introFinished else { return }
            let count = (note.userInfo?["connectedCount"] as? Int) ?? 1
            let maxRemotes = (note.userInfo?["maxRemotes"] as? Int) ?? RemoteControlServer.maxConnectedRemotes
            let isFreshPairing = (note.userInfo?["isFreshPairing"] as? Bool) ?? false
            remoteConnectedSubtitle = "\(count) of \(maxRemotes) \(count == 1 ? "remote" : "remotes") active · Couch control ready"
            if isFreshPairing && showSettings {
                showSettings = false
            }
            withAnimation(.easeInOut(duration: 0.35)) {
                remoteConnectedIntroFinished = false
            }
        }
        .sheet(
            isPresented: $showWhatsNew,
            onDismiss: {
                if pendingSupportFromWhatsNew {
                    pendingSupportFromWhatsNew = false
                    settingsSelectedTab = "support"
                    showSettings = true
                }
            }
        ) {
            WhatsNewSheetView(
                version: currentAppVersion,
                onContinue: {
                    showWhatsNew = false
                },
                onSupport: {
                    pendingSupportFromWhatsNew = true
                    showWhatsNew = false
                }
            )
        }
    }

    private func scheduleWhatsNewCheckIfNeeded() {
        guard introFinished,
              !showSettings,
              !showWhatsNew,
              !showFullScreenPlayer,
              !showFolderPicker,
              !playbackVM.isPlaying,
              lastSeenWhatsNewVersion != currentAppVersion else {
            return
        }

        whatsNewCheckTask?.cancel()
        whatsNewCheckTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled,
                  introFinished,
                  !showSettings,
                  !showWhatsNew,
                  !showFullScreenPlayer,
                  !showFolderPicker,
                  !playbackVM.isPlaying,
                  lastSeenWhatsNewVersion != currentAppVersion else {
                return
            }
            // Mark version as seen immediately when presenting so dismissing early never re-triggers.
            lastSeenWhatsNewVersion = currentAppVersion
            showWhatsNew = true
        }
    }

    private func scheduleAppStoreUpdateCheckIfNeeded() {
        #if !DIRECT_DISTRIBUTION
        guard introFinished,
              appStoreUpdateChecker.isAutoCheckEnabled,
              appStoreUpdateChecker.shouldRunAutomaticCheckOnLaunch(),
              !showWhatsNew else {
            return
        }

        appStoreUpdateCheckTask?.cancel()
        appStoreUpdateCheckTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard !Task.isCancelled,
                  introFinished,
                  !showWhatsNew,
                  !showSettings,
                  !showFullScreenPlayer,
                  !showFolderPicker else {
                return
            }
            await appStoreUpdateChecker.checkForUpdates(manual: false, currentVersion: currentAppVersion)
        }
        #endif
    }

    private func handlePlaylistSectionDrop(providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }

        Task { @MainActor in
            let urls = await ExternalDropHelper.extractFileURLs(from: fileProviders)
            let playlistURLs = urls.filter {
                PlaylistPortability.supportedPlaylistExtensions.contains($0.pathExtension.lowercased())
            }
            guard !playlistURLs.isEmpty else { return }

            for url in playlistURLs {
                do {
                    _ = try await PlaylistPortability.importPlaylist(from: url)
                } catch {
                    print("Failed to import dropped playlist \(url.lastPathComponent): \(error)")
                }
            }
            playlistManager.refreshPlaylists()
        }
        return true
    }
    
    private func handleQueueEnded() {
        switch playbackVM.currentContext {
        case .album(let albumId):
            if let idx = libraryVM.albums.firstIndex(where: { $0.id == albumId }), idx + 1 < libraryVM.albums.count {
                let nextAlbum = libraryVM.albums[idx + 1]
                let tracks = libraryVM.fetchTracks(for: nextAlbum)
                if let first = tracks.first {
                    playbackVM.play(track: first, queue: tracks, startIndex: 0, context: .album(albumId: nextAlbum.id))
                }
            }
        case .hierarchy(let folderUrl):
            if let currentVirtual = CloudMediaURI.virtualPath(from: folderUrl),
               let parsed = CloudMediaURI.parse(currentVirtual) {
                let nextDirPath: String? = {
                    let relParts = parsed.relativePath.split(separator: "/").map(String.init).filter { !$0.isEmpty }
                    if relParts.isEmpty {
                        let roots = libraryVM.cloudSources
                        guard let idx = roots.firstIndex(where: { $0.virtualRoot == currentVirtual }),
                              idx + 1 < roots.count else {
                            return nil
                        }
                        return roots[idx + 1].virtualRoot
                    } else {
                        let sourceRoot = CloudMediaURI.virtualRoot(sourceId: parsed.sourceId)
                        let parentPrefix = relParts.count > 1
                            ? "\(sourceRoot)/\(relParts.dropLast().joined(separator: "/"))"
                            : sourceRoot
                        let siblingDirs = ((try? db.fetchCloudVirtualChildren(virtualPrefix: parentPrefix)) ?? [])
                            .filter(\.isDirectory)
                        guard let idx = siblingDirs.firstIndex(where: { $0.fullVirtualPath == currentVirtual }),
                              idx + 1 < siblingDirs.count else {
                            return nil
                        }
                        return siblingDirs[idx + 1].fullVirtualPath
                    }
                }()

                if let nextDirPath {
                    let directTracks = ((try? db.fetchCloudVirtualChildren(virtualPrefix: nextDirPath)) ?? [])
                        .filter { !$0.isDirectory }
                        .compactMap(\.track)
                    let tracks = !directTracks.isEmpty
                        ? directTracks
                        : ((try? db.fetchTracksRecursively(inFolder: nextDirPath)) ?? [])
                    if let first = tracks.first {
                        let nextURL = CloudMediaURI.folderURL(fromVirtualPath: nextDirPath)
                        playbackVM.play(track: first, queue: tracks, startIndex: 0, context: .hierarchy(folderUrl: nextURL))
                    }
                }
                return
            }

            let fm = FileManager.default
            let parent = folderUrl.deletingLastPathComponent()
            if let urls = try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
                let dirs = urls
                    .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
                    .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                if let idx = dirs.firstIndex(of: folderUrl), idx + 1 < dirs.count {
                    let nextDir = dirs[idx + 1]
                    let files = (try? fm.contentsOfDirectory(at: nextDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
                    let trackPaths = files
                        .filter { supportedAudioExtensions.contains($0.pathExtension.lowercased()) }
                        .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                        .map { $0.path }
                    let tracks = trackPaths.compactMap { libraryVM.fetchTrack(byPath: $0) }
                    if let first = tracks.first {
                        playbackVM.play(track: first, queue: tracks, startIndex: 0, context: .hierarchy(folderUrl: nextDir))
                    }
                }
            }
        default:
            break
        }
    }
}

private struct SidebarOutputStatusCard: View {
    // Plain references (NOT @ObservedObject) so ContentView and this card never
    // re-evaluate on 1-second playbackProgress timer ticks.
    let playbackVM: PlaybackViewModel
    let halEngine: CoreAudioHALEngine

    @Environment(\.colorScheme) private var colorScheme
    @State private var isSignalPathPresented = false
    @State private var sampleRate: Int = 0
    @State private var bitDepth: Int = 0
    @State private var hardwareSampleRate: Double = 0
    @State private var isBitPerfect: Bool = false
    @State private var isHogMode: Bool = false
    @State private var isSpatialActive: Bool = false
    @State private var isAppleAtmosActive: Bool = false
    @State private var isSpatialEnabled: Bool = false
    @State private var currentTrackChannels: Int = 0
    @State private var currentChannelLayout: String? = nil
    @State private var currentTrackIsAtmosJOC: Bool = false

    private var activeRateText: String {
        let activeHz = sampleRate > 0 ? Double(sampleRate) : hardwareSampleRate
        guard activeHz > 0 else { return "Standby" }
        return String(format: "%.1f kHz", activeHz / 1000.0)
    }

    private var activeDetailText: String? {
        guard sampleRate > 0 else { return nil }
        let chLabel: String = {
            if let layout = currentChannelLayout?.trimmingCharacters(in: .whitespacesAndNewlines),
               !layout.isEmpty {
                return layout
            }
            if currentTrackChannels > 2 {
                return "\(currentTrackChannels)ch"
            }
            return "2.0"
        }()
        if bitDepth > 0 {
            return "\(bitDepth)-bit · \(chLabel)"
        }
        return chLabel
    }

    private var spatialHighlighted: Bool {
        isSpatialActive || isAppleAtmosActive || (isSpatialEnabled && currentTrackChannels > 2)
    }

    private var atmosJOCHighlighted: Bool {
        spatialHighlighted && currentTrackIsAtmosJOC
    }

    private var atmosJOCColor: Color {
        colorScheme == .light
            ? Color(red: 0.72, green: 0.49, blue: 0.05)
            : Color(red: 0.90, green: 0.70, blue: 0.25)
    }

    private var bpColor: Color {
        colorScheme == .light
            ? Color(red: 0.08, green: 0.56, blue: 0.30)
            : Color(red: 0.27, green: 0.84, blue: 0.50)
    }

    private var hogColor: Color {
        colorScheme == .light
            ? Color(red: 0.78, green: 0.44, blue: 0.0)
            : Color(red: 0.96, green: 0.66, blue: 0.22)
    }

    private var spatialColor: Color {
        ThemePalette.accentHighlightPurple(for: colorScheme)
    }

    var body: some View {
        Button(action: { isSignalPathPresented.toggle() }) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text(activeRateText)
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if let detail = activeDetailText {
                        Text(detail)
                            .font(.system(size: 10.5, weight: .regular, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 0)
                }

                VStack(alignment: .leading, spacing: 4.5) {
                    HStack(spacing: 0) {
                        statusDotPill("BP", isOn: isBitPerfect && !spatialHighlighted, color: bpColor)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        statusDotPill("HOG", isOn: isHogMode && !spatialHighlighted, color: hogColor)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    HStack(spacing: 0) {
                        statusDotPill("SPATIAL", isOn: spatialHighlighted, color: spatialColor)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        statusDotPill("ATMOS JOC", isOn: atmosJOCHighlighted, color: atmosJOCColor)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9.5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                colorScheme == .light
                    ? Color.white.opacity(0.76)
                    : Color.white.opacity(0.04),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(
                        colorScheme == .light ? Color.black.opacity(0.10) : Color.white.opacity(0.09),
                        lineWidth: 0.9
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help("Audio Signal Path — Click to inspect pipeline & switch output device")
        .popover(isPresented: $isSignalPathPresented, arrowEdge: .trailing) {
            SignalPathPopoverView(playbackVM: playbackVM)
        }
        .onAppear { syncSnapshot() }
        .onReceive(playbackVM.$currentSampleRate) { _ in scheduleSyncSnapshot() }
        .onReceive(playbackVM.$currentBitDepth) { _ in scheduleSyncSnapshot() }
        .onReceive(playbackVM.$isBitPerfect) { _ in scheduleSyncSnapshot() }
        .onReceive(playbackVM.$isHogMode) { _ in scheduleSyncSnapshot() }
        .onReceive(playbackVM.$eqEnabled) { _ in scheduleSyncSnapshot() }
        .onReceive(playbackVM.$crossfeedEnabled) { _ in scheduleSyncSnapshot() }
        .onReceive(playbackVM.$isSpatialActive) { _ in scheduleSyncSnapshot() }
        .onReceive(playbackVM.$isAppleAtmosActive) { _ in scheduleSyncSnapshot() }
        .onReceive(playbackVM.$activeAudioPlaybackMode) { _ in scheduleSyncSnapshot() }
        .onReceive(playbackVM.$spatialMode) { _ in scheduleSyncSnapshot() }
        .onReceive(playbackVM.$hdmiDiscreteSurroundEnabled) { _ in scheduleSyncSnapshot() }
        .onReceive(playbackVM.$useAppleAtmosDecoder) { _ in scheduleSyncSnapshot() }
        .onReceive(playbackVM.$currentTrack) { _ in scheduleSyncSnapshot() }
        .onReceive(NotificationCenter.default.publisher(for: .audioDeviceDidChange)) { _ in
            scheduleSyncSnapshot()
        }
        .onReceive(NotificationCenter.default.publisher(for: .hogModeDidChange)) { _ in
            scheduleSyncSnapshot()
        }
    }

    private func statusDotPill(_ label: String, isOn: Bool, color: Color) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(isOn ? color : Color.secondary.opacity(0.42))
                .frame(width: 5.5, height: 5.5)
            Text(label)
                .font(.system(size: 9.5, weight: isOn ? .semibold : .medium, design: .monospaced))
                .tracking(0.35)
                .foregroundStyle(isOn ? Color.primary.opacity(0.95) : Color.secondary.opacity(0.62))
                .lineLimit(1)
        }
    }

    private func scheduleSyncSnapshot() {
        // Defer one tick so @Published willSet publications have committed before reading computed labels.
        DispatchQueue.main.async {
            syncSnapshot()
        }
    }

    private func syncSnapshot() {
        sampleRate = playbackVM.currentSampleRate
        bitDepth = playbackVM.currentBitDepth
        hardwareSampleRate = halEngine.currentHardwareSampleRate
        isBitPerfect = playbackVM.isBitPerfect
        isHogMode = playbackVM.isHogMode
        isSpatialActive = playbackVM.isSpatialActive
        isAppleAtmosActive = playbackVM.isAppleAtmosActive
        isSpatialEnabled = playbackVM.isSpatialAudioEnabled
        currentTrackChannels = playbackVM.currentTrack?.channels ?? 0
        currentChannelLayout = playbackVM.currentTrack?.channelLayout
        currentTrackIsAtmosJOC = playbackVM.currentTrack?.isAtmosJOC ?? false
    }
}

private struct SidebarPlaylistRow: View {
    let playlist: PlaylistViewModel
    @ObservedObject var playlistManager: PlaylistManager
    let onOpenWindow: () -> Void
    let onDelete: () -> Void

    @State private var isDropTargeted = false

    var body: some View {
        Label(playlist.name, systemImage: playlist.isSmart ? "wand.and.stars" : "music.note.list")
            .padding(.vertical, 2)
            .padding(.horizontal, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isDropTargeted ? Color.accentColor.opacity(0.22) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(isDropTargeted ? Color.accentColor : Color.clear, lineWidth: 1.5)
            )
            .onDrop(of: [UTType.ytsplayerTrack, UTType.fileURL], isTargeted: $isDropTargeted) { providers in
                handleDrop(providers: providers)
            }
            .contextMenu {
                Button("Open in New Window", action: onOpenWindow)
                Button("Delete Playlist", role: .destructive, action: onDelete)
            }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        let trackProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.ytsplayerTrack.identifier) }
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !trackProviders.isEmpty || !fileProviders.isEmpty else { return false }

        Task { @MainActor in
            if !trackProviders.isEmpty && !playlist.isSmart {
                let payloads = await ExternalDropHelper.extractTrackPayloads(from: trackProviders)
                let trackIds = payloads.flatMap { $0.trackIds }
                if !trackIds.isEmpty {
                    playlistManager.addTracks(to: playlist.id, trackIds: trackIds)
                }
            }
            if !fileProviders.isEmpty {
                let urls = await ExternalDropHelper.extractFileURLs(from: fileProviders)
                let playlistURLs = urls.filter {
                    PlaylistPortability.supportedPlaylistExtensions.contains($0.pathExtension.lowercased())
                }
                let otherURLs = urls.filter {
                    !PlaylistPortability.supportedPlaylistExtensions.contains($0.pathExtension.lowercased())
                }

                for plURL in playlistURLs {
                    do {
                        _ = try await PlaylistPortability.importPlaylist(from: plURL)
                    } catch {
                        print("Failed to import dropped playlist \(plURL.lastPathComponent): \(error)")
                    }
                }
                if !playlistURLs.isEmpty {
                    playlistManager.refreshPlaylists()
                }

                if !otherURLs.isEmpty && !playlist.isSmart {
                    do {
                        _ = try await LibraryScanner.shared.importExternalURLsForPlaylist(otherURLs, intoPlaylistId: playlist.id)
                        playlistManager.refreshPlaylists()
                    } catch {
                        print("Failed to import dropped files into playlist \(playlist.id): \(error)")
                    }
                }
            }
        }
        return true
    }
}

private struct SidebarSupportButton: View {
    let accent: Color
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var tipJar = TipJarManager.shared
    @State private var isHovered = false

    private var glowPurple: Color {
        ThemePalette.accentHighlightPurple(for: colorScheme)
    }

    private var buttonFill: Color {
        ThemePalette.supportButtonFill(for: colorScheme)
    }

    private var borderPurple: Color {
        Color(red: 0.70, green: 0.36, blue: 1.0)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image("Logo")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 24, height: 24)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(borderPurple.opacity(isHovered ? 0.85 : 0.45), lineWidth: 0.8)
                    )

                VStack(alignment: .leading, spacing: 1) {
                    Text("Support YM Pro")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    #if DIRECT_DISTRIBUTION
                    Text("Free forever · GitHub Sponsors")
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundStyle(.primary.opacity(0.72))
                        .lineLimit(1)
                    #else
                    Text(tipJar.totalTipsCount > 0 ? "Active Supporter · Free forever" : "Free forever · Tip jar")
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundStyle(.primary.opacity(0.72))
                        .lineLimit(1)
                    #endif
                }

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(glowPurple.opacity(isHovered ? 0.95 : 0.72))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background {
                // Pre-baked translucent purple glow in its own rasterized backing layer so
                // scrolling detail views over SplitView vibrancy never trigger multi-pass shadow blurs.
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(buttonFill)
                        .shadow(
                            color: borderPurple.opacity(
                                colorScheme == .light
                                    ? (isHovered ? 0.28 : 0.16)
                                    : (isHovered ? 0.62 : 0.44)
                            ),
                            radius: isHovered ? 11 : 8,
                            x: 0,
                            y: 0
                        )

                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: colorScheme == .light
                                    ? [
                                        borderPurple.opacity(isHovered ? 0.18 : 0.11),
                                        accent.opacity(isHovered ? 0.11 : 0.06),
                                        borderPurple.opacity(isHovered ? 0.08 : 0.04)
                                    ]
                                    : [
                                        borderPurple.opacity(isHovered ? 0.32 : 0.21),
                                        accent.opacity(isHovered ? 0.18 : 0.09),
                                        borderPurple.opacity(isHovered ? 0.14 : 0.07)
                                    ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: colorScheme == .light
                                ? [
                                    borderPurple.opacity(isHovered ? 0.75 : 0.48),
                                    Color(red: 0.52, green: 0.28, blue: 0.88).opacity(isHovered ? 0.55 : 0.30),
                                    borderPurple.opacity(isHovered ? 0.65 : 0.38)
                                ]
                                : [
                                    borderPurple.opacity(isHovered ? 0.92 : 0.65),
                                    Color(red: 0.82, green: 0.62, blue: 1.0).opacity(isHovered ? 0.65 : 0.38),
                                    borderPurple.opacity(isHovered ? 0.80 : 0.50)
                                ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: isHovered ? 1.25 : 1.0
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .animation(.easeOut(duration: 0.18), value: isHovered)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { isHovered = $0 }
        .help("Support independent development of YM Pro")
    }
}

private struct SidebarRemoteButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var remoteServer: RemoteControlServer
    let onTap: () -> Void

    private static let statusGreen = Color(red: 0x4A / 255.0, green: 0xDE / 255.0, blue: 0x80 / 255.0)
    private static let statusGreenLight = Color(red: 0.11, green: 0.55, blue: 0.29)

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 6) {
                Label("Remote", systemImage: "iphone.radiowaves.left.and.right")
                Spacer(minLength: 4)
                if remoteServer.connectedClientsCount > 0 {
                    Text("\(remoteServer.connectedClientsCount)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color.black.opacity(0.9))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Self.statusGreen, in: Capsule())
                        .transition(.scale.combined(with: .opacity))
                } else if remoteServer.isRunning {
                    Text("ON")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(colorScheme == .light ? Self.statusGreenLight : Self.statusGreen)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background((colorScheme == .light ? Self.statusGreenLight : Self.statusGreen).opacity(0.14), in: Capsule())
                }
            }
            .contentShape(Rectangle())
            .animation(.spring(response: 0.35, dampingFraction: 0.78), value: remoteServer.connectedClientsCount)
        }
        .buttonStyle(.plain)
    }
}
