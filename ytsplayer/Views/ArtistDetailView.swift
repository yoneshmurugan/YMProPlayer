// ArtistDetailView.swift
// ytsplayer

import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct ArtistDetailView: View {
    let artist: ArtistViewModel
    let initialTracks: [TrackViewModel]
    @State private var refreshedOverride: (artistId: Int64, tracks: [TrackViewModel])? = nil
    @State private var refreshedArtist: (artistId: Int64, artist: ArtistViewModel)? = nil
    @State private var enrichingArtistId: Int64? = nil
    @State private var isBioExpanded = false
    @State private var isBioTruncated = false
    @State private var showEditArtistSheet = false
    @AppStorage("autoFetchArtistMetadata") private var autoFetchArtistMetadata = true
    let playbackVM: PlaybackViewModel
    var onClose: (() -> Void)? = nil

    @EnvironmentObject var themeManager: ThemeManager

    private var displayArtist: ArtistViewModel {
        if let refreshedArtist, refreshedArtist.artistId == artist.id {
            return refreshedArtist.artist
        }
        return artist
    }

    private var isActivelyEnriching: Bool {
        enrichingArtistId == artist.id
    }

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
                HStack(alignment: .bottom, spacing: 16) {
                    artworkView
                        .frame(width: 112, height: 112)
                        .clipped()
                        .clipShape(Circle())
                        .shadow(color: .black.opacity(0.35), radius: 14)
                        .contextMenu {
                            if !tracks.isEmpty {
                                Button {
                                    playAll()
                                } label: {
                                    Label("Play All", systemImage: "play.fill")
                                }
                                Button {
                                    shuffleAll()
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
                            }
                            cloudOrFinderMenuItems(for: tracks)
                        }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(displayArtist.name)
                            .font(.system(size: 22, weight: .bold, design: .rounded))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                            .minimumScaleFactor(0.8)
                            .padding(.trailing, 34)

                        Text("\(displayArtist.albumCount) Album\(displayArtist.albumCount == 1 ? "" : "s") • \(tracks.count) Track\(tracks.count == 1 ? "" : "s")")
                            .font(.system(size: 13, design: .rounded))
                            .foregroundStyle(.secondary)

                        if !metadataPills.isEmpty {
                            ArtistDetailFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                                ForEach(Array(metadataPills.enumerated()), id: \.offset) { _, pill in
                                    HStack(spacing: 4) {
                                        Image(systemName: pill.icon)
                                            .font(.system(size: 10, weight: .semibold))
                                        Text(pill.text)
                                            .font(.system(size: 11, weight: .medium, design: .rounded))
                                            .lineLimit(1)
                                    }
                                    .foregroundStyle(.primary.opacity(0.85))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3.5)
                                    .background(.ultraThinMaterial, in: Capsule())
                                    .overlay(
                                        Capsule()
                                            .stroke(Color.primary.opacity(0.14), lineWidth: 1)
                                    )
                                }
                            }
                            .padding(.top, 2)
                        }

                        if !genreTags.isEmpty {
                            ArtistDetailFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                                ForEach(genreTags, id: \.self) { genre in
                                    Text(genre)
                                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                        .lineLimit(1)
                                        .foregroundStyle(themeManager.accentColor.color)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(themeManager.accentColor.color.opacity(0.14), in: Capsule())
                                        .overlay(
                                            Capsule()
                                                .stroke(themeManager.accentColor.color.opacity(0.28), lineWidth: 1)
                                        )
                                }
                            }
                            .padding(.top, 1)
                        }

                        ArtistDetailFlowLayout(horizontalSpacing: 8, verticalSpacing: 8) {
                            Button(action: playAll) {
                                Label("Play All", systemImage: "play.fill")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: true)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7)
                                    .background(themeManager.accentColor.color)
                                    .foregroundStyle(.white)
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .fixedSize()
                            .disabled(tracks.isEmpty)

                            Button(action: shuffleAll) {
                                Label("Shuffle", systemImage: "shuffle")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: true)
                                    .padding(.horizontal, 14)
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
                            .fixedSize()
                            .disabled(tracks.isEmpty)

                            Menu {
                                Button {
                                    showEditArtistSheet = true
                                } label: {
                                    Label("Edit Artist Name…", systemImage: "pencil")
                                }

                                Divider()

                                Button {
                                    refreshOnlineInfo()
                                } label: {
                                    Label("Refresh Online Info", systemImage: "arrow.clockwise")
                                }

                                Button {
                                    chooseCustomPhoto()
                                } label: {
                                    Label("Choose Custom Photo…", systemImage: "photo.on.rectangle")
                                }

                                Button {
                                    useSongAlbumArtwork()
                                } label: {
                                    Label("Use Song Album Artwork", systemImage: "opticaldisc")
                                }

                                Divider()

                                cloudOrFinderMenuItems(for: tracks)
                            } label: {
                                Image(systemName: "ellipsis")
                                    .font(.system(size: 13, weight: .semibold))
                                    .frame(width: 30, height: 30)
                                    .background(Color.primary.opacity(0.1))
                                    .foregroundStyle(.primary)
                                    .clipShape(Circle())
                                    .overlay(
                                        Circle()
                                            .stroke(Color.primary.opacity(0.16), lineWidth: 1)
                                    )
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .help("Artist Photo & Info")

                            if isActivelyEnriching {
                                ProgressView()
                                    .controlSize(.small)
                                    .help("Updating artist info…")
                                    .transition(.opacity)
                            }
                        }
                        .padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(18)
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 200, alignment: .bottomLeading)
                .background {
                    headerBackground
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
                if let bio = cleaned(displayArtist.bio) {
                    biographyCard(bio: bio)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 8, trailing: 16))
                }

                ForEach(albumSections) { section in
                    Section {
                        ForEach(section.items, id: \.track.id) { item in
                            AlbumTrackRow(
                                track: item.track,
                                isPlaying: playbackVM.currentTrack?.id == item.track.id && playbackVM.isPlaying,
                                playbackVM: playbackVM,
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
                            .contentShape(Rectangle())
                            .contextMenu {
                                if let firstTrack = section.items.first?.track {
                                    Button {
                                        playbackVM.navigateToAlbum(for: firstTrack)
                                    } label: {
                                        Label("Go to Album", systemImage: "square.stack")
                                    }
                                    cloudOrFinderMenuItems(for: section.items.map(\.track))
                                }
                            }
                    }
                }
            }
            .listStyle(.plain)
        }
        .frame(minWidth: 360, idealWidth: 420, maxWidth: 480, minHeight: 400)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .liquidGlassBackground(cornerRadius: 24)
        .onChange(of: artist.id) { _ in
            refreshedOverride = nil
            refreshedArtist = nil
            isBioExpanded = false
            isBioTruncated = false
        }
        .task(id: artist.id) {
            let targetArtistId = artist.id
            guard autoFetchArtistMetadata else { return }
            let snapshot = displayArtist
            guard !ArtistMetadataService.isGenericArtistName(snapshot.name) else { return }

            let needsNetworkOrFallback: Bool = {
                if snapshot.metadataUpdatedAt == nil { return true }
                let age = Date().timeIntervalSince1970 - (snapshot.metadataUpdatedAt ?? 0)
                if age >= ArtistMetadataService.defaultCooldownSeconds { return true }
                let missingBio = cleaned(snapshot.bio) == nil
                if missingBio && snapshot.artworkCachePath == nil { return true }
                return false
            }()

            if needsNetworkOrFallback {
                enrichingArtistId = targetArtistId
            }
            defer {
                if enrichingArtistId == targetArtistId {
                    enrichingArtistId = nil
                }
            }

            if let updated = await ArtistMetadataService.shared.enrichArtistIfNeeded(artistId: targetArtistId),
               !Task.isCancelled,
               artist.id == targetArtistId {
                if updated != displayArtist {
                    refreshedArtist = (artistId: targetArtistId, artist: updated)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryDidUpdate)) { _ in
            let currentArtistId = artist.id
            if let refreshed = try? AppDatabase.shared.fetchTracks(forArtistId: currentArtistId) {
                refreshedOverride = (artistId: currentArtistId, tracks: refreshed)
            }
            if let latestArtist = try? AppDatabase.shared.fetchArtist(byId: currentArtistId) {
                refreshedArtist = (artistId: currentArtistId, artist: latestArtist)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .artistMetadataDidUpdate)) { notification in
            let currentArtistId = artist.id
            if let updatedId = notification.userInfo?["artistId"] as? Int64,
               updatedId != currentArtistId {
                return
            }
            if let latestArtist = try? AppDatabase.shared.fetchArtist(byId: currentArtistId) {
                refreshedArtist = (artistId: currentArtistId, artist: latestArtist)
            }
        }
        .sheet(isPresented: $showEditArtistSheet) {
            let summary = cloudSyncSummary(for: tracks)
            ArtistNameEditSheet(
                currentName: displayArtist.name,
                hasOAuthCloudFLAC: summary.hasOAuthFLAC,
                hasPubLinkCloud: summary.hasPubLink
            ) { newName, syncToPCloud in
                await saveEditedArtistName(newName, syncToPCloud: syncToPCloud)
            }
        }
    }

    @ViewBuilder
    private func cloudOrFinderMenuItems(for targetTracks: [TrackViewModel]) -> some View {
        let allCloudTracks = !targetTracks.isEmpty && targetTracks.allSatisfy(\.isCloudTrack)
        if allCloudTracks, let firstCloud = targetTracks.first {
            Button {
                playbackVM.openInPCloudWeb(for: firstCloud)
            } label: {
                Label("Open Folder in pCloud Web", systemImage: "safari")
            }
            if let cachedURL = playbackVM.cachedCloudAudioURL(for: firstCloud) {
                Button {
                    PlaybackViewModel.showInFinder(path: cachedURL.path)
                } label: {
                    Label("Reveal Cached Audio in Finder", systemImage: "folder")
                }
            }
            Button {
                playbackVM.copyCloudURI(for: firstCloud)
            } label: {
                Label("Copy Cloud URI", systemImage: "doc.on.doc")
            }
        } else if let firstLocal = targetTracks.first(where: { !$0.isCloudTrack }) {
            Button {
                PlaybackViewModel.showInFinder(path: firstLocal.filePath)
            } label: {
                Label("Show in Finder", systemImage: "folder")
            }
        } else if targetTracks.isEmpty,
                  let path = LibraryFinderHelper.firstTrackPath(forArtistId: displayArtist.id),
                  !CloudMediaURI.isCloudURI(path) {
            Button {
                PlaybackViewModel.showInFinder(path: path)
            } label: {
                Label("Show in Finder", systemImage: "folder")
            }
        }
    }

    private func cloudSyncSummary(for tracks: [TrackViewModel]) -> (hasOAuthFLAC: Bool, hasPubLink: Bool) {
        var hasOAuthFLAC = false
        var hasPubLink = false
        var kindCache: [String: CloudProviderKind?] = [:]
        for track in tracks where track.isCloudTrack {
            let ext = (track.filePath as NSString).pathExtension.lowercased()
            if ext == "flac" && playbackVM.canSyncTagsToPCloud(for: track) {
                hasOAuthFLAC = true
            }
            if let sourceId = track.cloudSourceId ?? CloudMediaURI.parse(track.filePath)?.sourceId,
               !sourceId.isEmpty {
                let kind: CloudProviderKind?
                if let cached = kindCache[sourceId] {
                    kind = cached
                } else {
                    let fetched = (try? AppDatabase.shared.fetchCloudSource(id: sourceId))?.providerKind
                    kindCache[sourceId] = fetched
                    kind = fetched
                }
                if kind == .pcloudPubLink {
                    hasPubLink = true
                }
            }
        }
        return (hasOAuthFLAC, hasPubLink)
    }

    @MainActor
    private func saveEditedArtistName(_ newName: String, syncToPCloud: Bool) async {
        let targetId = displayArtist.id
        let cleanName = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return }
        guard let result = try? AppDatabase.shared.renameArtist(artistId: targetId, newName: cleanName) else { return }

        // Skip raw UpdateFLACMetadata on ymcloud:// paths since they are virtual URIs.
        let localFLACTracks = result.affectedTracks.filter {
            !$0.isCloudTrack &&
            !CloudMediaURI.isCloudURI($0.filePath) &&
            ($0.filePath as NSString).pathExtension.lowercased() == "flac"
        }
        await Task.detached(priority: .utility) {
            for track in localFLACTracks {
                _ = Self.writeArtistTrackFLACTags(
                    toPath: track.filePath,
                    track: track,
                    artistName: cleanName
                )
            }
        }.value

        if let latestArtist = try? AppDatabase.shared.fetchArtist(byId: result.updatedArtistId) {
            refreshedArtist = (artistId: artist.id, artist: latestArtist)
        }
        if let latestTracks = try? AppDatabase.shared.fetchTracks(forArtistId: result.updatedArtistId) {
            refreshedOverride = (artistId: artist.id, tracks: latestTracks)
        }
        NotificationCenter.default.post(
            name: .artistMetadataDidUpdate,
            object: nil,
            userInfo: ["artistId": result.updatedArtistId]
        )
        NotificationCenter.default.post(name: .libraryDidUpdate, object: nil)

        if syncToPCloud {
            let oauthCloudFLACTracks = result.affectedTracks.filter {
                ($0.isCloudTrack || CloudMediaURI.isCloudURI($0.filePath)) &&
                ($0.filePath as NSString).pathExtension.lowercased() == "flac" &&
                playbackVM.canSyncTagsToPCloud(for: $0)
            }
            if !oauthCloudFLACTracks.isEmpty {
                let vm = playbackVM
                Task(priority: .utility) {
                    for track in oauthCloudFLACTracks {
                        do {
                            try await vm.syncTrackTagsToPCloud(track: track) { tempPath in
                                Self.writeArtistTrackFLACTags(
                                    toPath: tempPath,
                                    track: track,
                                    artistName: cleanName
                                )
                            }
                        } catch {
                            await MainActor.run {
                                vm.errorMessage = "pCloud tag sync failed for \(track.title): \(error.localizedDescription)"
                            }
                        }
                    }
                }
            }
        }
    }

    private nonisolated static func writeArtistTrackFLACTags(
        toPath filePath: String,
        track: TrackViewModel,
        artistName: String
    ) -> Bool {
        UpdateFLACMetadata(
            filePath,
            track.title.isEmpty ? nil : track.title,
            artistName,
            (track.albumTitle?.isEmpty == false) ? track.albumTitle : nil,
            nil,
            0,
            UInt32(max(0, track.trackNumber ?? 0)),
            UInt32(max(0, track.discNumber ?? 0)),
            (track.genre?.isEmpty == false) ? track.genre : nil,
            (track.composer?.isEmpty == false) ? track.composer : nil,
            (track.comment?.isEmpty == false) ? track.comment : nil,
            (track.publisher?.isEmpty == false) ? track.publisher : nil,
            (track.isrc?.isEmpty == false) ? track.isrc : nil,
            UInt32(max(0, track.bpm ?? 0))
        )
    }

    @ViewBuilder
    private var headerBackground: some View {
        if let path = displayArtist.artworkCachePath,
           let cacheDir = ImageDownsampler.artworkCacheDirectory() {
            GeometryReader { geo in
                CachedAsyncImage(url: cacheDir.appendingPathComponent(path)) { Color.clear }
                    .scaledToFill()
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
            }
            .blur(radius: 40)
            .overlay(.ultraThinMaterial)
            .clipped()
        } else {
            LinearGradient(
                colors: [
                    themeManager.accentColor.color.opacity(0.35),
                    themeManager.accentColor.color.opacity(0.08)
                ],
                startPoint: .top, endPoint: .bottom
            )
        }
    }

    private func biographyCard(bio: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("About")
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundStyle(.primary)

                Spacer()

                if isBioTruncated || isBioExpanded {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isBioExpanded.toggle()
                        }
                    } label: {
                        Text(isBioExpanded ? "Show Less" : "Read More")
                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(themeManager.accentColor.color)
                    }
                    .buttonStyle(.plain)
                }
            }

            Text(bio)
                .font(.system(size: 12.5, design: .rounded))
                .foregroundStyle(.secondary)
                .lineSpacing(3)
                .lineLimit(isBioExpanded ? nil : 3)
                .fixedSize(horizontal: false, vertical: true)
                .background(
                    GeometryReader { visibleGeo in
                        Text(bio)
                            .font(.system(size: 12.5, design: .rounded))
                            .lineSpacing(3)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(width: visibleGeo.size.width, alignment: .leading)
                            .hidden()
                            .background(
                                GeometryReader { fullGeo in
                                    Color.clear
                                        .onAppear {
                                            updateBioTruncation(
                                                fullHeight: fullGeo.size.height,
                                                visibleHeight: visibleGeo.size.height
                                            )
                                        }
                                        .onChange(of: bio) { _ in
                                            updateBioTruncation(
                                                fullHeight: fullGeo.size.height,
                                                visibleHeight: visibleGeo.size.height
                                            )
                                        }
                                        .onChange(of: fullGeo.size.height) { newFullHeight in
                                            updateBioTruncation(
                                                fullHeight: newFullHeight,
                                                visibleHeight: visibleGeo.size.height
                                            )
                                        }
                                        .onChange(of: visibleGeo.size.height) { newVisibleHeight in
                                            updateBioTruncation(
                                                fullHeight: fullGeo.size.height,
                                                visibleHeight: newVisibleHeight
                                            )
                                        }
                                }
                            )
                    }
                )
        }
        .padding(14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func updateBioTruncation(fullHeight: CGFloat, visibleHeight: CGFloat) {
        guard !isBioExpanded, visibleHeight > 0 else { return }
        let truncated = fullHeight > visibleHeight + 1
        if isBioTruncated != truncated {
            isBioTruncated = truncated
        }
    }

    private func cleaned(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private var metadataPills: [(icon: String, text: String)] {
        var pills: [(icon: String, text: String)] = []
        if let type = cleaned(displayArtist.artistType) {
            let lower = type.lowercased()
            let icon: String
            if lower.contains("group") || lower.contains("band") || lower.contains("orchestra") || lower.contains("choir") {
                icon = "person.2.fill"
            } else if lower.contains("person") {
                icon = "person.fill"
            } else {
                icon = "music.mic"
            }
            pills.append((icon: icon, text: type))
        }
        if let origin = cleaned(displayArtist.origin) {
            pills.append((icon: "mappin.and.ellipse", text: origin))
        }
        if let activeYears = cleaned(displayArtist.activeYears) {
            pills.append((icon: "calendar", text: activeYears))
        }
        return pills
    }

    private var genreTags: [String] {
        guard let raw = cleaned(displayArtist.genres) else { return [] }
        return raw
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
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
        if let path = displayArtist.artworkCachePath,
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
                Text(String(displayArtist.name.prefix(1)).uppercased())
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

    @MainActor
    private func refreshOnlineInfo() {
        let targetArtistId = artist.id
        enrichingArtistId = targetArtistId
        Task { @MainActor in
            defer {
                if enrichingArtistId == targetArtistId {
                    enrichingArtistId = nil
                }
            }
            if let updated = await ArtistMetadataService.shared.enrichArtistIfNeeded(
                artistId: targetArtistId,
                force: true
            ), artist.id == targetArtistId {
                refreshedArtist = (artistId: targetArtistId, artist: updated)
            }
        }
    }

    @MainActor
    private func chooseCustomPhoto() {
        let panel = NSOpenPanel()
        panel.title = "Choose Artist Photo"
        panel.prompt = "Choose"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let selectedURL = panel.url else { return }

        let targetArtistId = artist.id
        enrichingArtistId = targetArtistId
        Task { @MainActor in
            defer {
                if enrichingArtistId == targetArtistId {
                    enrichingArtistId = nil
                }
            }
            if let updated = try? await ArtistMetadataService.shared.setCustomPhoto(
                from: selectedURL,
                forArtistId: targetArtistId
            ), artist.id == targetArtistId {
                refreshedArtist = (artistId: targetArtistId, artist: updated)
            }
        }
    }

    @MainActor
    private func useSongAlbumArtwork() {
        let targetArtistId = artist.id
        enrichingArtistId = targetArtistId
        Task { @MainActor in
            defer {
                if enrichingArtistId == targetArtistId {
                    enrichingArtistId = nil
                }
            }
            if let updated = try? await ArtistMetadataService.shared.revertToSongAlbumArt(forArtistId: targetArtistId),
               artist.id == targetArtistId {
                refreshedArtist = (artistId: targetArtistId, artist: updated)
            }
        }
    }
}

private struct ArtistDetailFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .greatestFiniteMagnitude
        return arrange(subviews: subviews, maxWidth: maxWidth).totalSize
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let arranged = arrange(subviews: subviews, maxWidth: bounds.width)
        for (index, subview) in subviews.enumerated() {
            let origin = arranged.origins[index]
            subview.place(
                at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                proposal: ProposedViewSize(arranged.sizes[index])
            )
        }
    }

    private func arrange(subviews: Subviews, maxWidth: CGFloat) -> (origins: [CGPoint], sizes: [CGSize], totalSize: CGSize) {
        guard !subviews.isEmpty else {
            return ([], [], .zero)
        }

        var origins: [CGPoint] = []
        var sizes: [CGSize] = []
        origins.reserveCapacity(subviews.count)
        sizes.reserveCapacity(subviews.count)

        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let idealSize = subview.sizeThatFits(.unspecified)
            let size: CGSize = (maxWidth.isFinite && idealSize.width > maxWidth)
                ? subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
                : idealSize

            if currentX > 0 && currentX + size.width > maxWidth {
                currentX = 0
                currentY += rowHeight + verticalSpacing
                rowHeight = 0
            }
            origins.append(CGPoint(x: currentX, y: currentY))
            sizes.append(size)
            usedWidth = max(usedWidth, currentX + size.width)
            currentX += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }

        let totalHeight = currentY + rowHeight
        let finalWidth = maxWidth.isFinite ? min(maxWidth, usedWidth) : usedWidth
        return (origins, sizes, CGSize(width: finalWidth, height: totalHeight))
    }
}

private struct ArtistNameEditSheet: View {
    let currentName: String
    let hasOAuthCloudFLAC: Bool
    let hasPubLinkCloud: Bool
    let onSave: (String, Bool) async -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var syncToPCloud = false
    @State private var isSaving = false

    init(
        currentName: String,
        hasOAuthCloudFLAC: Bool = false,
        hasPubLinkCloud: Bool = false,
        onSave: @escaping (String, Bool) async -> Void
    ) {
        self.currentName = currentName
        self.hasOAuthCloudFLAC = hasOAuthCloudFLAC
        self.hasPubLinkCloud = hasPubLinkCloud
        self.onSave = onSave
        self._name = State(initialValue: currentName)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit Artist Name")
                .font(.system(size: 16, weight: .bold, design: .rounded))

            Text("Updates the artist name in your library (merging if it already exists) and writes the Artist tag to FLAC tracks.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)

            TextField("Artist Name", text: $name)
                .textFieldStyle(.roundedBorder)

            if hasOAuthCloudFLAC {
                Toggle("Also update source files in pCloud (re-upload)", isOn: $syncToPCloud)
                    .font(.system(size: 12))
            }

            if hasPubLinkCloud {
                Label("Share Link tracks are read-only on pCloud — saved locally", systemImage: "info.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button {
                    guard !isSaving else { return }
                    isSaving = true
                    let shouldSyncToPCloud = syncToPCloud
                    Task { @MainActor in
                        await onSave(name, shouldSyncToPCloud)
                        isSaving = false
                        dismiss()
                    }
                } label: {
                    if isSaving {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Save")
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSaving)
            }
        }
        .padding(20)
        .frame(width: 400)
    }
}
