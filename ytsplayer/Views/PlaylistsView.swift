import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum PlaylistExportImportUI {
    @MainActor
    static func exportPlaylist(name: String, playlistId: Int64, preloadedTracks: [TrackViewModel]? = nil) {
        let panel = NSSavePanel()
        panel.title = "Export Playlist"
        panel.prompt = "Export"
        let sanitized = name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        panel.nameFieldStringValue = "\(sanitized.isEmpty ? "Playlist" : sanitized).m3u8"
        if let m3u8Type = UTType(filenameExtension: "m3u8") {
            panel.allowedContentTypes = [m3u8Type]
        }
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let destinationURL = panel.url else { return }

        Task {
            let tracks: [TrackViewModel]
            if let preloadedTracks {
                tracks = preloadedTracks
            } else {
                tracks = await Task.detached(priority: .userInitiated) {
                    (try? AppDatabase.shared.fetchTracks(forPlaylistId: playlistId)) ?? []
                }.value
            }

            do {
                try PlaylistPortability.exportM3U8(name: name, tracks: tracks, to: destinationURL)
            } catch {
                print("Failed to export playlist '\(name)': \(error)")
            }
        }
    }

    @MainActor
    static func pickPlaylistFilesForImport() -> [URL] {
        let panel = NSOpenPanel()
        panel.title = "Import Playlist"
        panel.prompt = "Import"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        let types = ["m3u", "m3u8", "pls"].compactMap { UTType(filenameExtension: $0) }
        if !types.isEmpty {
            panel.allowedContentTypes = types
        }
        guard panel.runModal() == .OK else { return [] }
        return panel.urls
    }

    static func formatImportSummary(results: [PlaylistImportResult], errors: [String]) -> (title: String, message: String)? {
        let missingEntries = results.flatMap { result in
            result.missingPaths.map { (playlist: result.playlistName, path: $0) }
        }
        guard !missingEntries.isEmpty || !errors.isEmpty else { return nil }

        var parts: [String] = []
        if !results.isEmpty {
            let totalMatched = results.reduce(0) { $0 + $1.matchedCount + $1.importedCount }
            parts.append("Imported \(results.count) \(results.count == 1 ? "playlist" : "playlists") (\(totalMatched) tracks resolved).")
        }
        if !missingEntries.isEmpty {
            let previewLimit = 8
            let listed = missingEntries.prefix(previewLimit).map { "• [\($0.playlist)] \($0.path)" }.joined(separator: "\n")
            let remaining = missingEntries.count - previewLimit
            let suffix = remaining > 0 ? "\n…and \(remaining) more missing file(s)." : ""
            parts.append("\(missingEntries.count) missing file(s) could not be found on disk:\n\(listed)\(suffix)")
        }
        if !errors.isEmpty {
            parts.append("Errors:\n" + errors.joined(separator: "\n"))
        }

        let title = errors.isEmpty ? "Playlist Imported with Missing Tracks" : "Playlist Import Issue"
        return (title: title, message: parts.joined(separator: "\n\n"))
    }
}

struct PlaylistsView: View {
    @EnvironmentObject var playlistManager: PlaylistManager
    @Environment(\.openWindow) var openWindow
    @Environment(\.colorScheme) private var colorScheme

    @State private var showNewSmartPlaylistSheet = false
    @State private var editingSmartPlaylist: PlaylistViewModel? = nil
    @State private var isDropTargeted = false
    @State private var importAlertTitle = ""
    @State private var importAlertMessage = ""
    @State private var showImportAlert = false

    // Grid layout: adaptive columns, minimum width 160
    let columns = [GridItem(.adaptive(minimum: 160, maximum: 200), spacing: 20)]

    private var customSmartPlaylists: [PlaylistViewModel] {
        playlistManager.playlists.filter { $0.isSmart }
    }

    private var regularPlaylists: [PlaylistViewModel] {
        playlistManager.playlists.filter { !$0.isSmart }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack(spacing: 10) {
                    Text("Playlists")
                        .font(.system(size: 32, weight: .heavy, design: .rounded))
                        .foregroundStyle(
                            LinearGradient(
                                colors: ThemePalette.headerGradientColors(for: colorScheme),
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    Spacer()

                    Button(action: importPlaylistsFromPanel) {
                        Label("Import Playlist…", systemImage: "square.and.arrow.down")
                            .font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(Color.primary.opacity(colorScheme == .light ? 0.08 : 0.12)))
                            .overlay(
                                Capsule()
                                    .strokeBorder(Color.primary.opacity(colorScheme == .light ? 0.12 : 0.08), lineWidth: 0.75)
                            )
                            .foregroundColor(.primary)
                    }
                    .buttonStyle(.plain)

                    Button(action: { showNewSmartPlaylistSheet = true }) {
                        Label("New Smart Playlist…", systemImage: "sparkles")
                            .font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(Color.indigo.opacity(colorScheme == .light ? 0.92 : 0.75)))
                            .foregroundColor(.white)
                    }
                    .buttonStyle(.plain)

                    Button(action: {
                        createNewPlaylist()
                    }) {
                        Label("New Playlist", systemImage: "plus")
                            .font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(Color.purple))
                            .foregroundColor(.white)
                    }
                    .buttonStyle(.plain)
                    .shadow(color: .purple.opacity(colorScheme == .light ? 0.25 : 0.3), radius: 8, y: 4)
                }

                // Smart Playlists Section
                VStack(alignment: .leading, spacing: 12) {
                    Text("Smart Playlists")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.secondary)

                    LazyVGrid(columns: columns, spacing: 24) {
                        SmartPlaylistCard(title: "Favorites", systemImage: "heart.fill", color: .red)
                            .onTapGesture { openWindow(id: "PlaylistEditor", value: Int64(-1)) }
                            .contextMenu {
                                Button("Open in New Window") {
                                    openWindow(id: "PlaylistEditor", value: Int64(-1))
                                }
                                Button("Play") {
                                    playPlaylist(playlistId: -1)
                                }
                                Button("Shuffle Play") {
                                    shufflePlay(playlistId: -1)
                                }
                                Divider()
                                Button("Export Playlist…") {
                                    PlaylistExportImportUI.exportPlaylist(name: "Favorites", playlistId: -1)
                                }
                                Divider()
                                Button {
                                    LibraryFinderHelper.revealFirstTrack(forPlaylistId: -1)
                                } label: {
                                    Label("Show in Finder", systemImage: "folder")
                                }
                            }
                        SmartPlaylistCard(title: "Top 50 Heavy Rotation", systemImage: "flame.fill", color: .orange)
                            .onTapGesture { openWindow(id: "PlaylistEditor", value: Int64(-2)) }
                            .contextMenu {
                                Button("Open in New Window") {
                                    openWindow(id: "PlaylistEditor", value: Int64(-2))
                                }
                                Button("Play") {
                                    playPlaylist(playlistId: -2)
                                }
                                Button("Shuffle Play") {
                                    shufflePlay(playlistId: -2)
                                }
                                Divider()
                                Button("Export Playlist…") {
                                    PlaylistExportImportUI.exportPlaylist(name: "Top 50 Heavy Rotation", playlistId: -2)
                                }
                                Divider()
                                Button {
                                    LibraryFinderHelper.revealFirstTrack(forPlaylistId: -2)
                                } label: {
                                    Label("Show in Finder", systemImage: "folder")
                                }
                            }
                        SmartPlaylistCard(title: "Hi-Res Audio", systemImage: "waveform", color: .purple)
                            .onTapGesture { openWindow(id: "PlaylistEditor", value: Int64(-3)) }
                            .contextMenu {
                                Button("Open in New Window") {
                                    openWindow(id: "PlaylistEditor", value: Int64(-3))
                                }
                                Button("Play") {
                                    playPlaylist(playlistId: -3)
                                }
                                Button("Shuffle Play") {
                                    shufflePlay(playlistId: -3)
                                }
                                Divider()
                                Button("Export Playlist…") {
                                    PlaylistExportImportUI.exportPlaylist(name: "Hi-Res Audio", playlistId: -3)
                                }
                                Divider()
                                Button {
                                    LibraryFinderHelper.revealFirstTrack(forPlaylistId: -3)
                                } label: {
                                    Label("Show in Finder", systemImage: "folder")
                                }
                            }

                        ForEach(customSmartPlaylists) { smartPlaylist in
                            SmartPlaylistCard(
                                title: smartPlaylist.name,
                                systemImage: "sparkles",
                                color: .indigo,
                                subtitle: "\(smartPlaylist.trackCount) tracks • Smart Playlist",
                                isCustom: true
                            )
                            .onTapGesture { openWindow(id: "PlaylistEditor", value: smartPlaylist.id) }
                            .contextMenu {
                                Button("Open in New Window") {
                                    openWindow(id: "PlaylistEditor", value: smartPlaylist.id)
                                }
                                Button("Play") {
                                    playPlaylist(playlistId: smartPlaylist.id)
                                }
                                Button("Shuffle Play") {
                                    shufflePlay(playlistId: smartPlaylist.id)
                                }
                                Divider()
                                Button("Export Playlist…") {
                                    PlaylistExportImportUI.exportPlaylist(name: smartPlaylist.name, playlistId: smartPlaylist.id)
                                }
                                Button("Edit Rules…") {
                                    editingSmartPlaylist = smartPlaylist
                                }
                                Divider()
                                Button {
                                    LibraryFinderHelper.revealFirstTrack(forPlaylistId: smartPlaylist.id)
                                } label: {
                                    Label("Show in Finder", systemImage: "folder")
                                }
                                Divider()
                                Button("Delete", role: .destructive) {
                                    playlistManager.deletePlaylist(id: smartPlaylist.id)
                                }
                            }
                        }
                    }
                }

                Divider().padding(.vertical, 8)

                VStack(alignment: .leading, spacing: 12) {
                    Text("Playlists")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.secondary)

                    if regularPlaylists.isEmpty {
                        VStack(spacing: 14) {
                            Image(systemName: "music.note.list")
                                .font(.system(size: 48))
                                .foregroundStyle(.secondary)
                            Text("No playlists yet")
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(colorScheme == .light ? Color.primary.opacity(0.82) : .secondary)
                            Text("Create one, or drop .m3u / .m3u8 / .pls files here to import.")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, minHeight: 260)
                    } else {
                        LazyVGrid(columns: columns, spacing: 24) {
                            ForEach(regularPlaylists) { playlist in
                                PlaylistCard(playlist: playlist)
                                    .onTapGesture {
                                        openWindow(id: "PlaylistEditor", value: playlist.id)
                                    }
                                    .contextMenu {
                                        Button("Open in New Window") {
                                            openWindow(id: "PlaylistEditor", value: playlist.id)
                                        }
                                        Button("Play") {
                                            playPlaylist(playlistId: playlist.id)
                                        }
                                        Button("Shuffle Play") {
                                            shufflePlay(playlistId: playlist.id)
                                        }
                                        Divider()
                                        Button("Export Playlist…") {
                                            PlaylistExportImportUI.exportPlaylist(name: playlist.name, playlistId: playlist.id)
                                        }
                                        Divider()
                                        Button {
                                            LibraryFinderHelper.revealFirstTrack(forPlaylistId: playlist.id)
                                        } label: {
                                            Label("Show in Finder", systemImage: "folder")
                                        }
                                        Divider()
                                        Button("Delete Playlist", role: .destructive) {
                                            playlistManager.deletePlaylist(id: playlist.id)
                                        }
                                    }
                            }
                        }
                    }
                }
            }
            .padding(24)
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.purple, style: StrokeStyle(lineWidth: 2.5, dash: [8, 6]))
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.purple.opacity(0.08))
                    )
                    .padding(12)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
        .sheet(isPresented: $showNewSmartPlaylistSheet) {
            SmartPlaylistEditorSheet { newId in
                openWindow(id: "PlaylistEditor", value: newId)
            }
            .environmentObject(playlistManager)
        }
        .sheet(item: $editingSmartPlaylist) { smartPlaylist in
            SmartPlaylistEditorSheet(existingPlaylist: smartPlaylist)
                .environmentObject(playlistManager)
        }
        .alert(importAlertTitle, isPresented: $showImportAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(importAlertMessage)
        }
    }

    private func createNewPlaylist() {
        let name = "New Playlist"
        if let id = playlistManager.createPlaylist(name: name) {
            openWindow(id: "PlaylistEditor", value: id)
        }
    }

    private func importPlaylistsFromPanel() {
        let urls = PlaylistExportImportUI.pickPlaylistFilesForImport()
        guard !urls.isEmpty else { return }
        importPlaylistURLs(urls)
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }
        let optionHeld = NSEvent.modifierFlags.contains(.option)

        Task { @MainActor in
            let urls = await ExternalDropHelper.extractFileURLs(from: fileProviders)
            let playlistURLs = urls.filter {
                PlaylistPortability.supportedPlaylistExtensions.contains($0.pathExtension.lowercased())
            }
            let nonPlaylistURLs = urls.filter {
                !PlaylistPortability.supportedPlaylistExtensions.contains($0.pathExtension.lowercased())
            }

            if !playlistURLs.isEmpty {
                importPlaylistURLs(playlistURLs)
            }
            if !nonPlaylistURLs.isEmpty {
                AppEnvironment.shared.playbackVM.handleExternalDrop(urls: nonPlaylistURLs, replaceAndPlay: optionHeld)
            }
        }
        return true
    }

    private func importPlaylistURLs(_ urls: [URL]) {
        Task { @MainActor in
            var results: [PlaylistImportResult] = []
            var errors: [String] = []

            for url in urls {
                do {
                    let res = try await PlaylistPortability.importPlaylist(from: url)
                    results.append(res)
                } catch {
                    errors.append("• \(url.lastPathComponent): \(error.localizedDescription)")
                }
            }

            playlistManager.refreshPlaylists()

            if let summary = PlaylistExportImportUI.formatImportSummary(results: results, errors: errors) {
                importAlertTitle = summary.title
                importAlertMessage = summary.message
                showImportAlert = true
            }
        }
    }

    private func playPlaylist(playlistId: Int64) {
        Task {
            let tracks = await Task.detached(priority: .userInitiated) {
                (try? AppDatabase.shared.fetchTracks(forPlaylistId: playlistId)) ?? []
            }.value
            await MainActor.run {
                if let first = tracks.first {
                    AppEnvironment.shared.playbackVM.play(track: first, queue: tracks, startIndex: 0, context: .allTracks)
                }
            }
        }
    }

    private func shufflePlay(playlistId: Int64) {
        Task {
            let tracks = await Task.detached(priority: .userInitiated) {
                (try? AppDatabase.shared.fetchTracks(forPlaylistId: playlistId)) ?? []
            }.value
            await MainActor.run {
                AppEnvironment.shared.playbackVM.playShuffled(tracks: tracks)
            }
        }
    }
}

struct PlaylistCard: View {
    let playlist: PlaylistViewModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    private func formatTotalDuration(_ duration: Double) -> String {
        let totalSeconds = Int(duration)
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return "\(minutes)m"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ZStack {
                Rectangle()
                    .fill(Color.gray.opacity(colorScheme == .light ? 0.14 : 0.1))
                    .aspectRatio(1, contentMode: .fill)

                if let path = playlist.firstArtworkCachePath, let nsImage = NSImage(contentsOfFile: path) {
                    Image(nsImage: nsImage)
                        .resizable()
                        .scaledToFill()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Image(systemName: "music.note.list")
                        .font(.system(size: 40))
                        .foregroundStyle(.secondary.opacity(colorScheme == .light ? 0.6 : 0.45))
                }

                if isHovered {
                    Rectangle()
                        .fill(Color.black.opacity(0.38))
                        .transition(.opacity)

                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 48))
                        .foregroundColor(.white)
                        .shadow(color: .black.opacity(0.35), radius: 10)
                        .scaleEffect(isHovered ? 1.0 : 0.8)
                        .animation(.spring(response: 0.3, dampingFraction: 0.6), value: isHovered)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(ThemePalette.surfaceBorder(for: colorScheme), lineWidth: colorScheme == .light ? 0.75 : 0)
            )
            .shadow(
                color: colorScheme == .light
                    ? Color.black.opacity(isHovered ? 0.20 : 0.10)
                    : Color.primary.opacity(isHovered ? 0.5 : 0.2),
                radius: isHovered ? 12 : 8,
                y: isHovered ? 8 : 4
            )
            .scaleEffect(isHovered ? 1.03 : 1.0)
            .animation(.easeOut(duration: 0.2), value: isHovered)

            VStack(alignment: .leading, spacing: 4) {
                Text(playlist.name)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(.primary)
                    .lineLimit(1)

                Text("\(playlist.trackCount) tracks • \(formatTotalDuration(playlist.totalDuration))")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(colorScheme == .light ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.primary.opacity(0.5)))
            }
            .padding(.horizontal, 4)
        }
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

struct SmartPlaylistCard: View {
    let title: String
    let systemImage: String
    let color: Color
    var subtitle: String = "Smart Playlist"
    var isCustom: Bool = false
    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ZStack {
                LinearGradient(
                    colors: colorScheme == .light
                        ? [color.opacity(0.30), color.opacity(0.12)]
                        : [color.opacity(0.6), color.opacity(0.2)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .aspectRatio(1, contentMode: .fill)

                Image(systemName: systemImage)
                    .font(.system(size: 48))
                    .foregroundColor(color)
                    .shadow(color: color.opacity(colorScheme == .light ? 0.28 : 0.5), radius: 10, y: 5)

                if isCustom {
                    VStack {
                        HStack {
                            Spacer()
                            Label("RULES", systemImage: "slider.horizontal.3")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                        Spacer()
                    }
                    .padding(10)
                }

                if isHovered {
                    Rectangle()
                        .fill(Color.black.opacity(0.28))
                        .transition(.opacity)
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 48))
                        .foregroundColor(.white)
                        .shadow(color: .black.opacity(0.35), radius: 10)
                        .scaleEffect(isHovered ? 1.0 : 0.8)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(color.opacity(colorScheme == .light ? 0.22 : 0), lineWidth: 0.75)
            )
            .shadow(
                color: color.opacity(
                    colorScheme == .light
                        ? (isHovered ? 0.30 : 0.14)
                        : (isHovered ? 0.4 : 0.15)
                ),
                radius: isHovered ? 12 : 8,
                y: isHovered ? 8 : 4
            )
            .scaleEffect(isHovered ? 1.03 : 1.0)
            .animation(.easeOut(duration: 0.2), value: isHovered)

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(.primary)
                    .lineLimit(1)

                Text(subtitle)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(colorScheme == .light ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.primary.opacity(0.5)))
                    .lineLimit(1)
            }
            .padding(.horizontal, 4)
        }
        .onHover { hovering in
            isHovered = hovering
        }
    }
}
