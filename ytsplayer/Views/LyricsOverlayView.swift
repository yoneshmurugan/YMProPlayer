import SwiftUI
import GRDB
import UniformTypeIdentifiers

struct LyricsOverlayView: View {
    @EnvironmentObject var playbackVM: PlaybackViewModel
    @State private var cachedParsedLyrics: [LyricLine] = []
    @State private var isLoading = false
    @State private var isEditingMetadata = false
    let database: DatabasePool
    
    // Editor State
    @State private var selectedTab: Int = 0
    @State private var mdTitle: String = ""
    @State private var mdArtist: String = ""
    @State private var mdAlbum: String = ""
    @State private var mdAlbumArtist: String = ""
    @State private var mdYear: String = ""
    @State private var mdTrackNumber: String = ""
    @State private var mdGenre: String = ""
    @State private var mdComposer: String = ""
    @State private var mdComment: String = ""
    @State private var mdPublisher: String = ""
    @State private var mdIsrc: String = ""
    @State private var mdBpm: String = ""
    @State private var mdArtworkData: Data? = nil
    @State private var showFileImporter = false
    @State private var isSavingMetadata = false
    @State private var showSaveSuccess = false
    
    // LRC parser helper
    struct LyricLine: Identifiable {
        let id = UUID()
        let time: Double?
        let text: String
    }
    
    var body: some View {
        ZStack(alignment: .top) {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Color.clear)
                .overlay(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .stroke(Color.white.opacity(0.1), lineWidth: 0.5)
                )
            VStack {
                Picker("", selection: $selectedTab) {
                    Text("Lyrics").tag(0)
                    Text("Metadata").tag(1)
                }
                .pickerStyle(.segmented)
                .frame(width: 250)
                .padding(.top, 40)
                
                if selectedTab == 0 {
                    lyricsContent
                } else {
                    metadataContent
                }
            }
        }
        .onAppear { loadInitialData() }
        .onChange(of: playbackVM.currentTrack?.id) { _, _ in loadInitialData() }
        .onChange(of: playbackVM.currentTrack?.lyrics) { _, newLyrics in
            if let l = newLyrics, !l.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                setLyrics(l)
            }
        }
    }
    
    private var lyricsContent: some View {
        ZStack {
            if isLoading {
                ProgressView()
                    .scaleEffect(1.5)
            } else if cachedParsedLyrics.isEmpty {
                VStack(spacing: 16) {
                    Image(systemName: "music.mic")
                        .font(.system(size: 48))
                        .foregroundColor(.primary.opacity(0.5))
                    Text("No Lyrics Found")
                        .font(.title2.bold())
                        .foregroundColor(.primary)
                    Button("Fetch Online") {
                        Task { await fetchLyrics() }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.purple)
                }
            } else {
                SyncedLyricsScrollView(
                    progressState: playbackVM.progressState,
                    parsedLines: cachedParsedLyrics,
                    duration: playbackVM.currentTrack?.duration ?? 0
                )
            }
        }
    }
    
    private var metadataContent: some View {
        ScrollView {
            VStack(spacing: 24) {
                HStack {
                    Text(isEditingMetadata ? "Edit Track Metadata" : "Track Metadata")
                        .font(.title2.bold())
                        .foregroundColor(.primary)
                    Spacer()
                    Button(action: {
                        withAnimation { isEditingMetadata.toggle() }
                    }) {
                        Image(systemName: isEditingMetadata ? "pencil.circle.fill" : "pencil.circle")
                            .font(.title2)
                            .foregroundColor(.purple)
                    }
                    .buttonStyle(.plain)
                }
                .frame(maxWidth: 500)
                .padding(.horizontal)
                
                // Artwork Preview / Editor
                Button(action: {
                    if isEditingMetadata {
                        showFileImporter = true
                    }
                }) {
                    ZStack {
                        if let previewData = mdArtworkData, let nsImage = NSImage(data: previewData) {
                            Image(nsImage: nsImage)
                                .resizable()
                                .scaledToFill()
                        } else if let filename = playbackVM.currentTrack?.albumArtworkPath,
                                  let cacheDir = ImageDownsampler.artworkCacheDirectory(),
                                  let nsImage = NSImage(contentsOfFile: cacheDir.appendingPathComponent(filename).path) {
                            Image(nsImage: nsImage)
                                .resizable()
                                .scaledToFill()
                        } else {
                            Rectangle()
                                .fill(Color.primary.opacity(0.1))
                            Image(systemName: "music.note")
                                .font(.system(size: 40))
                                .foregroundColor(.primary.opacity(0.3))
                        }
                        
                        if isEditingMetadata {
                            Rectangle()
                                .fill(Color.primary.opacity(0.4))
                            Image(systemName: "camera.fill")
                                .font(.system(size: 30))
                                .foregroundColor(.primary)
                        }
                    }
                    .frame(width: 150, height: 150)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.2), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(!isEditingMetadata)
                .fileImporter(
                    isPresented: $showFileImporter,
                    allowedContentTypes: [.image],
                    allowsMultipleSelection: false
                ) { result in
                    do {
                        guard let selectedFile = try result.get().first else { return }
                        if selectedFile.startAccessingSecurityScopedResource() {
                            defer { selectedFile.stopAccessingSecurityScopedResource() }
                            let data = try Data(contentsOf: selectedFile)
                            self.mdArtworkData = data
                        }
                    } catch {
                        print("Failed to load artwork image: \(error)")
                    }
                }
                
                VStack(spacing: 20) {
                    metadataSection(title: "Track Details") {
                        metadataField("Title", text: $mdTitle)
                        metadataField("Artist", text: $mdArtist)
                        metadataField("Album", text: $mdAlbum)
                        metadataField("Album Artist", text: $mdAlbumArtist)
                    }
                    
                    metadataSection(title: "Additional Info") {
                        metadataField("Track Number", text: $mdTrackNumber)
                        metadataField("Year", text: $mdYear)
                        metadataField("Genre", text: $mdGenre)
                    }
                    
                    metadataSection(title: "Production & Credits") {
                        metadataField("Composer", text: $mdComposer)
                        metadataField("BPM", text: $mdBpm)
                        metadataField("Publisher", text: $mdPublisher)
                        metadataField("ISRC", text: $mdIsrc)
                    }
                    
                    metadataSection(title: "Comments") {
                        metadataField("Comment", text: $mdComment)
                    }
                }
                .frame(maxWidth: 500)
                .padding(.horizontal)
                .disabled(!isEditingMetadata)
                
                if isEditingMetadata {
                    HStack(spacing: 20) {
                        if showSaveSuccess {
                            Text("Saved Successfully!")
                                .foregroundColor(.green)
                                .transition(.opacity)
                        }
                        
                        Button(action: saveMetadata) {
                            if isSavingMetadata {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("Save Metadata")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.purple)
                        .disabled(isSavingMetadata)
                    }
                    .padding(.bottom, 40)
                }
            }
            .padding(.top, 20)
        }
    }
    
    private func loadInitialData() {
        guard let track = playbackVM.currentTrack else {
            setLyrics(nil)
            return
        }
        
        mdTitle = track.title
        mdArtist = track.artistName ?? ""
        mdAlbum = track.albumTitle ?? ""
        mdArtworkData = nil
        
        // Try to fetch full album via the track's own albumId to get album artist and year
        var resolvedAlbum: AlbumRecord? = nil
        if track.id > 0 {
            resolvedAlbum = try? database.read { db in
                if let trackRec = try TrackRecord.filter(Column("id") == track.id).fetchOne(db),
                   let albumId = trackRec.albumId {
                    return try AlbumRecord.filter(Column("id") == albumId).fetchOne(db)
                }
                return nil
            }
        }
        if resolvedAlbum == nil, let albumTitle = track.albumTitle {
            resolvedAlbum = try? database.read { db in
                if let artistName = track.artistName,
                   let artistRec = try ArtistRecord.filter(Column("name") == artistName).fetchOne(db) {
                    if let album = try AlbumRecord.filter(Column("title") == albumTitle && Column("artistId") == artistRec.id).fetchOne(db) {
                        return album
                    }
                }
                return try AlbumRecord.filter(Column("title") == albumTitle).fetchOne(db)
            }
        }
        mdAlbumArtist = resolvedAlbum?.albumArtist ?? ""
        mdYear = resolvedAlbum?.year.map { String($0) } ?? ""
        
        mdTrackNumber = track.trackNumber.map { String($0) } ?? ""
        mdGenre = track.genre ?? ""
        mdComposer = track.composer ?? ""
        mdComment = track.comment ?? ""
        mdPublisher = track.publisher ?? ""
        mdIsrc = track.isrc ?? ""
        mdBpm = track.bpm.map { String($0) } ?? ""
        
        if let localLyrics = Self.resolveLocalLyrics(for: track, database: database) {
            setLyrics(localLyrics)
        } else {
            setLyrics(nil)
        }
    }
    
    private func saveMetadata() {
        guard let track = playbackVM.currentTrack else { return }
        isSavingMetadata = true
        showSaveSuccess = false
        
        let path = track.filePath
        let title = mdTitle
        let artist = mdArtist
        let album = mdAlbum
        let albumArtist = mdAlbumArtist
        let year = Int32(mdYear) ?? 0
        let trackNumber = Int32(mdTrackNumber) ?? 0
        let genre = mdGenre
        let composer = mdComposer
        let comment = mdComment
        let publisher = mdPublisher
        let isrc = mdIsrc
        let bpm = UInt32(mdBpm) ?? 0
        let trackId = track.id
        let newArtworkData = mdArtworkData
        
        Task.detached(priority: .userInitiated) {
            // 1. Save to FLAC file via TagLib C++ Bridge
            let success = UpdateFLACMetadata(
                path,
                title.isEmpty ? nil : title,
                artist.isEmpty ? nil : artist,
                album.isEmpty ? nil : album,
                albumArtist.isEmpty ? nil : albumArtist,
                UInt32(year),
                UInt32(trackNumber),
                0, // discNumber unchanged for now
                genre.isEmpty ? nil : genre,
                composer.isEmpty ? nil : composer,
                comment.isEmpty ? nil : comment,
                publisher.isEmpty ? nil : publisher,
                isrc.isEmpty ? nil : isrc,
                bpm
            )
            
            var newArtworkFilename: String? = nil
            if success, let artworkData = newArtworkData {
                // Update artwork in FLAC
                artworkData.withUnsafeBytes { ptr in
                    if let baseAddress = ptr.baseAddress {
                        _ = UpdateFLACArtwork(path, baseAddress, artworkData.count, "image/jpeg")
                    }
                }
                
                // Downsample and cache locally
                if let cacheDir = ImageDownsampler.artworkCacheDirectory() {
                    newArtworkFilename = ImageDownsampler.downsampleAndCache(
                        artworkData: artworkData,
                        cacheDirectory: cacheDir
                    )
                }
            }
            
            var dbUpdateSucceeded = false
            var refreshedTrack: TrackViewModel? = nil
            if success {
                if trackId > 0 {
                    // 2. Update local DB
                    do {
                        try self.database.updateTrackMetadata(
                            trackId: trackId,
                            title: title,
                            artist: artist,
                            album: album,
                            albumArtist: albumArtist,
                            year: Int(year),
                            trackNumber: Int(trackNumber),
                            genre: genre.isEmpty ? nil : genre,
                            composer: composer.isEmpty ? nil : composer,
                            comment: comment.isEmpty ? nil : comment,
                            publisher: publisher.isEmpty ? nil : publisher,
                            isrc: isrc.isEmpty ? nil : isrc,
                            bpm: bpm > 0 ? Int(bpm) : nil,
                            artworkCachePath: newArtworkFilename
                        )
                        dbUpdateSucceeded = true
                        refreshedTrack = try self.database.fetchTrack(byId: trackId)
                    } catch {
                        print("Failed to update database: \(error)")
                    }
                } else {
                    dbUpdateSucceeded = true
                }
            }
            
            await MainActor.run {
                self.isSavingMetadata = false
                if success && dbUpdateSucceeded {
                    if let refreshed = refreshedTrack {
                        if self.playbackVM.currentTrack?.id == trackId {
                            self.playbackVM.currentTrack = refreshed
                        }
                        for idx in self.playbackVM.queue.indices where self.playbackVM.queue[idx].track.id == trackId {
                            self.playbackVM.queue[idx] = QueueItem(track: refreshed)
                        }
                        if refreshed.albumArtworkPath != nil {
                            self.mdArtworkData = nil
                        }
                    }
                    NotificationCenter.default.post(name: .libraryDidUpdate, object: nil)
                    withAnimation { self.showSaveSuccess = true }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        withAnimation { self.showSaveSuccess = false }
                    }
                }
            }
        }
    }
    
    private func setLyrics(_ text: String?) {
        self.cachedParsedLyrics = Self.parseLyrics(text)
    }

    static func parseLyrics(_ text: String?) -> [LyricLine] {
        guard let text = text else { return [] }

        return text.components(separatedBy: .newlines).compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { return nil }
            if trimmed.hasPrefix("["), let closeIdx = trimmed.firstIndex(of: "]") {
                let timeString = trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx]
                let parts = timeString.components(separatedBy: ":")
                if parts.count == 2, let min = Double(parts[0]), let sec = Double(parts[1]) {
                    let afterBracket = trimmed[trimmed.index(after: closeIdx)...]
                        .trimmingCharacters(in: .whitespaces)
                    return LyricLine(time: min * 60 + sec, text: afterBracket)
                }
            }
            return LyricLine(time: nil, text: trimmed)
        }
    }

    static func resolveLocalLyrics(for track: TrackViewModel, database: DatabasePool?) -> String? {
        if let lyrics = track.lyrics, !lyrics.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return lyrics
        }
        guard track.id > 0, let database else { return nil }
        let dbLyrics: String? = try? database.read { db in
            try String.fetchOne(db, sql: "SELECT lyrics FROM tracks WHERE id = ?", arguments: [track.id])
        }
        if let dbLyrics, !dbLyrics.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return dbLyrics
        }
        return nil
    }

    static func fetchLyrics(for track: TrackViewModel, database: DatabasePool) async throws -> String {
        try await LyricsService.shared.fetchAndEmbedLyrics(for: track, database: database)
    }

    private func fetchLyrics() async {
        guard let track = playbackVM.currentTrack else { return }
        let requestedTrackId = track.id
        isLoading = true
        do {
            let fetched = try await Self.fetchLyrics(for: track, database: database)
            await MainActor.run {
                if self.playbackVM.currentTrack?.id == requestedTrackId {
                    self.setLyrics(fetched)
                    self.playbackVM.currentTrack?.lyrics = fetched
                }
                self.isLoading = false
            }
        } catch {
            await MainActor.run {
                self.isLoading = false
            }
            print("Lyrics fetch failed: \(error)")
        }
    }
}

// MARK: - View Helpers
extension LyricsOverlayView {
    
    private func metadataSection<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.headline)
                .foregroundColor(.gray)
                .padding(.bottom, 4)
            
            VStack(spacing: 0) {
                content()
            }
            .background(Color.primary.opacity(0.05))
            .cornerRadius(10)
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color.primary.opacity(0.1), lineWidth: 1)
            )
        }
    }
    
    private func metadataField(_ placeholder: String, text: Binding<String>) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text(placeholder)
                    .foregroundColor(.primary.opacity(0.8))
                    .frame(width: 120, alignment: .leading)
                
                TextField(placeholder, text: text)
                    .textFieldStyle(.plain)
                    .foregroundColor(.primary)
            }
            .padding()
            
            Divider()
                .background(Color.primary.opacity(0.1))
                .padding(.leading, 120 + 16)
        }
    }
}

struct SyncedLyricsScrollView: View {
    @ObservedObject var progressState: PlaybackProgressState
    let parsedLines: [LyricsOverlayView.LyricLine]
    let duration: Double
    var isCompact: Bool = false

    private var isSynced: Bool {
        parsedLines.contains(where: { $0.time != nil })
    }

    private var currentLineIndex: Int? {
        guard isSynced, duration > 0 else { return nil }
        let currentProgress = progressState.playbackProgress * duration
        var lastValidIndex: Int = 0
        for (i, line) in parsedLines.enumerated() {
            if let t = line.time {
                if currentProgress >= t {
                    lastValidIndex = i
                } else {
                    break
                }
            }
        }
        return lastValidIndex
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: !isCompact) {
                VStack(alignment: isCompact ? .leading : .center, spacing: isCompact ? (isSynced ? 14 : 10) : 24) {
                    let activeIndex = currentLineIndex
                    ForEach(Array(parsedLines.enumerated()), id: \.element.id) { index, line in
                        let isCurrent = isSynced && index == activeIndex
                        let isPast = isSynced && activeIndex != nil && index < activeIndex!

                        if isCompact {
                            Text(line.text.isEmpty ? " " : line.text)
                                .font(.system(
                                    size: isSynced ? (isCurrent ? 18 : 15) : 14,
                                    weight: isSynced ? (isCurrent ? .bold : .semibold) : .medium,
                                    design: .rounded
                                ))
                                .foregroundStyle(
                                    isSynced
                                        ? (isCurrent ? Color.primary : Color.primary.opacity(isPast ? 0.32 : 0.55))
                                        : Color.primary.opacity(0.86)
                                )
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                                .animation(.easeOut(duration: 0.2), value: isCurrent)
                                .id(index)
                        } else {
                            Text(line.text)
                                .font(.system(size: isCurrent ? 36 : 28, weight: isCurrent ? .bold : .semibold))
                                .foregroundColor(isCurrent ? .white : .primary.opacity(isPast ? 0.3 : 0.6))
                                .multilineTextAlignment(.center)
                                .scaleEffect(isCurrent ? 1.05 : 1.0)
                                .animation(.spring(response: 0.3, dampingFraction: 0.7), value: isCurrent)
                                .id(index)
                        }
                    }
                }
                .padding(.vertical, isCompact ? (isSynced ? 110 : 12) : 300)
                .padding(.horizontal, isCompact ? 6 : 40)
                .frame(maxWidth: .infinity, alignment: isCompact ? .leading : .center)
            }
            .onChange(of: currentLineIndex) { _, newIndex in
                if let index = newIndex {
                    withAnimation(.easeInOut(duration: isCompact ? 0.4 : 0.5)) {
                        proxy.scrollTo(index, anchor: isCompact ? UnitPoint(x: 0.5, y: 0.35) : .center)
                    }
                }
            }
        }
        .mask(
            LinearGradient(
                gradient: Gradient(stops: isCompact
                    ? (isSynced
                        ? [
                            .init(color: .clear, location: 0),
                            .init(color: .black, location: 0.08),
                            .init(color: .black, location: 0.88),
                            .init(color: .clear, location: 1)
                        ]
                        : [
                            .init(color: .clear, location: 0),
                            .init(color: .black, location: 0.03),
                            .init(color: .black, location: 0.92),
                            .init(color: .clear, location: 1)
                        ])
                    : [
                        .init(color: .clear, location: 0),
                        .init(color: .black, location: 0.2),
                        .init(color: .black, location: 0.8),
                        .init(color: .clear, location: 1)
                    ]),
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }
}
