import SwiftUI
import GRDB
import UniformTypeIdentifiers

struct LyricsOverlayView: View {
    @EnvironmentObject var playbackVM: PlaybackViewModel
    @State private var cachedParsedLyrics: [LyricLine] = []
    @State private var isLoading = false
    @State private var isEditingMetadata = false
    let database: DatabasePool
    var externalSelectedTab: Binding<Int>? = nil
    var showEmbeddedPicker: Bool = true
    var alignLeading: Bool = false

    // Editor State
    @State private var internalSelectedTab: Int = 0
    private var activeTab: Int {
        externalSelectedTab?.wrappedValue ?? internalSelectedTab
    }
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
    @State private var syncToPCloud = false
    @State private var cloudProviderKind: CloudProviderKind? = nil
    @State private var pcloudSyncMessage: String? = nil

    private var isFLACCurrentTrack: Bool {
        (playbackVM.currentTrack?.filePath as NSString?)?.pathExtension.lowercased() == "flac"
    }

    private var isOAuthCloudFLAC: Bool {
        guard let track = playbackVM.currentTrack else { return false }
        return (track.isCloudTrack || CloudMediaURI.isCloudURI(track.filePath)) &&
            isFLACCurrentTrack &&
            playbackVM.canSyncTagsToPCloud(for: track)
    }

    private var isPubLinkCloud: Bool {
        guard let track = playbackVM.currentTrack else { return false }
        return (track.isCloudTrack || CloudMediaURI.isCloudURI(track.filePath)) &&
            cloudProviderKind == .pcloudPubLink
    }
    
    // LRC parser helper
    struct LyricLine: Identifiable {
        let id = UUID()
        let time: Double?
        let text: String
    }
    
    var body: some View {
        ZStack(alignment: .top) {
            if showEmbeddedPicker {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(Color.clear)
                    .overlay(
                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                            .stroke(Color.white.opacity(0.1), lineWidth: 0.5)
                    )
            }
            VStack(spacing: 0) {
                if showEmbeddedPicker {
                    Picker("", selection: externalSelectedTab ?? $internalSelectedTab) {
                        Text("Lyrics").tag(0)
                        Text("Metadata").tag(1)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 250)
                    .padding(.top, 40)
                }

                if activeTab == 0 {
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
            } else {
                setLyrics(nil)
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
                    duration: playbackVM.currentTrack?.duration ?? 0,
                    alignLeading: alignLeading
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
                    if isOAuthCloudFLAC || isPubLinkCloud {
                        VStack(alignment: .leading, spacing: 8) {
                            if isOAuthCloudFLAC {
                                Toggle("Also update source files in pCloud (re-upload)", isOn: $syncToPCloud)
                                    .font(.system(size: 13))
                            }
                            if isPubLinkCloud {
                                Label("Share Link tracks are read-only on pCloud — saved locally", systemImage: "info.circle")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: 500, alignment: .leading)
                        .padding(.horizontal)
                    }

                    if let pcloudSyncMessage {
                        Text(pcloudSyncMessage)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: 500, alignment: .leading)
                            .padding(.horizontal)
                    }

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
        syncToPCloud = false
        pcloudSyncMessage = nil
        cloudProviderKind = resolveCloudProviderKind(for: track, database: database)
        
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
        pcloudSyncMessage = nil

        let isCloud = track.isCloudTrack || CloudMediaURI.isCloudURI(track.filePath)
        let isFLAC = (track.filePath as NSString).pathExtension.lowercased() == "flac"
        let shouldSyncToPCloud = syncToPCloud && isCloud && isFLAC && playbackVM.canSyncTagsToPCloud(for: track)

        let payload = TrackFLACTagPayload(
            title: mdTitle,
            artist: mdArtist,
            album: mdAlbum,
            albumArtist: mdAlbumArtist,
            year: max(0, Int32(mdYear) ?? 0),
            trackNumber: max(0, Int32(mdTrackNumber) ?? 0),
            genre: mdGenre,
            composer: mdComposer,
            comment: mdComment,
            publisher: mdPublisher,
            isrc: mdIsrc,
            bpm: UInt32(max(0, Int(mdBpm) ?? 0)),
            artworkData: mdArtworkData
        )
        let path = track.filePath
        let trackId = track.id

        Task.detached(priority: .userInitiated) {
            let success = isCloud
                ? true
                : writeFLACTagsAndArtwork(toPath: path, payload: payload)
            let newArtworkFilename: String? = {
                guard success, let artworkData = payload.artworkData,
                      let cacheDir = ImageDownsampler.artworkCacheDirectory() else {
                    return nil
                }
                return ImageDownsampler.downsampleAndCache(
                    artworkData: artworkData,
                    cacheDirectory: cacheDir
                )
            }()

            var dbUpdateSucceeded = false
            var refreshedTrack: TrackViewModel? = nil
            if success {
                if trackId > 0 {
                    // 2. Update local DB
                    do {
                        try self.database.updateTrackMetadata(
                            trackId: trackId,
                            title: payload.title,
                            artist: payload.artist,
                            album: payload.album,
                            albumArtist: payload.albumArtist,
                            year: Int(payload.year),
                            trackNumber: Int(payload.trackNumber),
                            genre: payload.genre.isEmpty ? nil : payload.genre,
                            composer: payload.composer.isEmpty ? nil : payload.composer,
                            comment: payload.comment.isEmpty ? nil : payload.comment,
                            publisher: payload.publisher.isEmpty ? nil : payload.publisher,
                            isrc: payload.isrc.isEmpty ? nil : payload.isrc,
                            bpm: payload.bpm > 0 ? Int(payload.bpm) : nil,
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
            
            let finalDBUpdateSucceeded = dbUpdateSucceeded
            let finalRefreshedTrack = refreshedTrack
            await MainActor.run {
                self.isSavingMetadata = false
                if success && finalDBUpdateSucceeded {
                    if let refreshed = finalRefreshedTrack {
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

                    if shouldSyncToPCloud {
                        let syncTarget = finalRefreshedTrack ?? track
                        let vm = self.playbackVM
                        self.pcloudSyncMessage = "Syncing source file in pCloud…"
                        Task(priority: .utility) {
                            do {
                                try await vm.syncTrackTagsToPCloud(track: syncTarget) { tempPath in
                                    writeFLACTagsAndArtwork(toPath: tempPath, payload: payload)
                                }
                                await MainActor.run {
                                    self.pcloudSyncMessage = "Updated source file in pCloud."
                                }
                            } catch {
                                await MainActor.run {
                                    self.pcloudSyncMessage = "Saved locally; pCloud sync failed: \(error.localizedDescription)"
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    
    private func setLyrics(_ text: String?) {
        self.cachedParsedLyrics = Self.parseLyrics(text)
    }

    private enum LyricsRegex {
        static let metadataTag = try! NSRegularExpression(
            pattern: #"^\s*\[(ti|ar|al|au|by|length|offset|re|ve|id|la|tool|lr|hash|sign|qq|total|language)\s*:(.*)\]\s*$"#,
            options: [.caseInsensitive]
        )
        static let leadingBracketTimestamp = try! NSRegularExpression(
            pattern: #"^\s*\[(\d{1,2}:\d{2}(?::\d{2})?(?:[.,]\d{1,3})?)\]"#
        )
        static let voicePrefix = try! NSRegularExpression(
            pattern: #"^\s*v\d+\s*:\s*"#,
            options: [.caseInsensitive]
        )
        static let backgroundVocal = try! NSRegularExpression(
            pattern: #"\[bg\s*:\s*([^\]]*)\]"#,
            options: [.caseInsensitive]
        )
        static let inlineTimestamp = try! NSRegularExpression(
            pattern: #"<(\d{1,2}:\d{2}(?::\d{2})?(?:[.,]\d{1,3})?)>"#
        )
        static let edgeInlineTimestamps = try! NSRegularExpression(
            pattern: #"^(?:\s*<\d{1,2}:\d{2}(?::\d{2})?(?:[.,]\d{1,3})?>)+|(?:\s*<\d{1,2}:\d{2}(?::\d{2})?(?:[.,]\d{1,3})?>)+\s*$"#
        )
        static let inlineTimestampRun = try! NSRegularExpression(
            pattern: #"(?:<\d{1,2}:\d{2}(?::\d{2})?(?:[.,]\d{1,3})?>)+"#
        )
        static let srtCueLine = try! NSRegularExpression(
            pattern: #"^\s*(\d{1,2}:\d{2}(?::\d{2})?(?:[.,]\d{1,3})?)\s*-->\s*(\d{1,2}:\d{2}(?::\d{2})?(?:[.,]\d{1,3})?).*$"#
        )
        static let vttTag = try! NSRegularExpression(
            pattern: #"</?(?:i|b|u|c|v)(?:\.[^>]*)?>|<v\s+[^>]*>"#,
            options: [.caseInsensitive]
        )
        static let whitespaceRun = try! NSRegularExpression(pattern: #"\s+"#)
        static let digitsOnly = try! NSRegularExpression(pattern: #"^\d+$"#)
    }

    private static func parseTimestamp(_ raw: String) -> Double? {
        let normalized = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let colonParts = normalized.components(separatedBy: ":")
        guard colonParts.count == 2 || colonParts.count == 3 else { return nil }

        let secPart = colonParts[colonParts.count - 1]
        let secComponents = secPart.components(separatedBy: ".")
        guard secComponents.count == 1 || secComponents.count == 2,
              let wholeSeconds = Double(secComponents[0]) else {
            return nil
        }

        let fractional: Double
        if secComponents.count == 2 {
            let digits = secComponents[1]
            guard !digits.isEmpty, digits.allSatisfy(\.isNumber),
                  let frac = Double("0." + digits) else {
                return nil
            }
            fractional = frac
        } else {
            fractional = 0
        }

        if colonParts.count == 2 {
            guard let minutes = Double(colonParts[0]) else { return nil }
            return minutes * 60.0 + wholeSeconds + fractional
        } else {
            guard let hours = Double(colonParts[0]),
                  let minutes = Double(colonParts[1]) else {
                return nil
            }
            return hours * 3600.0 + minutes * 60.0 + wholeSeconds + fractional
        }
    }

    private static func firstMatch(_ regex: NSRegularExpression, in string: String) -> NSTextCheckingResult? {
        regex.firstMatch(in: string, range: NSRange(string.startIndex..., in: string))
    }

    private static func matches(_ regex: NSRegularExpression, in string: String) -> [NSTextCheckingResult] {
        regex.matches(in: string, range: NSRange(string.startIndex..., in: string))
    }

    private static func replacing(_ regex: NSRegularExpression, in string: String, with template: String) -> String {
        regex.stringByReplacingMatches(in: string, range: NSRange(string.startIndex..., in: string), withTemplate: template)
    }

    private static func substring(_ string: String, range: NSRange) -> String {
        guard let swiftRange = Range(range, in: string) else { return "" }
        return String(string[swiftRange])
    }

    private static func cleanInlineTextAndTimestamps(from raw: String) -> (earliestInlineTime: Double?, text: String) {
        // Remove voice/speaker prefix like v1:, v2:, v3:
        var working = replacing(LyricsRegex.voicePrefix, in: raw, with: "")

        let inlineMatches = matches(LyricsRegex.inlineTimestamp, in: working)
        var earliestInlineTime: Double? = nil
        for match in inlineMatches {
            let tsRaw = substring(working, range: match.range(at: 1))
            if let t = parseTimestamp(tsRaw) {
                if earliestInlineTime == nil || t < earliestInlineTime! {
                    earliestInlineTime = t
                }
            }
        }

        if !inlineMatches.isEmpty {
            // Trim leading and trailing <ts> tags first before inspecting internal whitespace
            working = replacing(LyricsRegex.edgeInlineTimestamps, in: working, with: "")
            let hasWhitespace = working.contains(where: { $0.isWhitespace })
            if hasWhitespace {
                // Apple Music / Paxsenix style: spaces already present, unwrap [bg:...] and strip <ts> cleanly
                working = replacing(LyricsRegex.backgroundVocal, in: working, with: " $1 ")
                working = replacing(LyricsRegex.inlineTimestampRun, in: working, with: "")
            } else {
                // lrc.red zero-space word-tag style: unwrap [bg:...] without adding false spaces, then split on <ts>+
                working = replacing(LyricsRegex.backgroundVocal, in: working, with: "$1")
                working = replacing(LyricsRegex.inlineTimestampRun, in: working, with: " ")
            }
        } else {
            working = replacing(LyricsRegex.backgroundVocal, in: working, with: " $1 ")
        }

        working = replacing(LyricsRegex.vttTag, in: working, with: "")
        working = replacing(LyricsRegex.whitespaceRun, in: working, with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return (earliestInlineTime, working)
    }

    static func parseLyrics(_ text: String?) -> [LyricLine] {
        guard let text = text else { return [] }

        let rawLines = text.components(separatedBy: .newlines)
        var offsetSeconds: Double = 0.0
        var entries: [(rawTime: Double?, order: Int, text: String)] = []
        var orderCounter = 0

        var pendingCueTime: Double? = nil
        var pendingCueLines: [String] = []
        var isWebVTT = false
        var skippingVTTBlock = false

        func flushPendingCue() {
            guard let cueTime = pendingCueTime else { return }
            let joined = pendingCueLines.joined(separator: " ")
            let (_, cleaned) = cleanInlineTextAndTimestamps(from: joined)
            if !cleaned.isEmpty {
                entries.append((rawTime: cueTime, order: orderCounter, text: cleaned))
                orderCounter += 1
            }
            pendingCueTime = nil
            pendingCueLines.removeAll(keepingCapacity: true)
        }

        for (index, rawLine) in rawLines.enumerated() {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                flushPendingCue()
                skippingVTTBlock = false
                continue
            }

            if index == 0 && trimmed.uppercased().hasPrefix("WEBVTT") {
                isWebVTT = true
                continue
            }

            if isWebVTT {
                if skippingVTTBlock {
                    continue
                }
                let upper = trimmed.uppercased()
                if upper.hasPrefix("NOTE") || upper == "STYLE" || upper == "REGION" {
                    skippingVTTBlock = true
                    continue
                }
            }

            // SRT / WebVTT cue header line
            if let cueMatch = firstMatch(LyricsRegex.srtCueLine, in: trimmed),
               let startTime = parseTimestamp(substring(trimmed, range: cueMatch.range(at: 1))) {
                flushPendingCue()
                pendingCueTime = startTime
                continue
            }

            // Accumulate lines belonging to an active SRT / WebVTT cue block
            if pendingCueTime != nil {
                pendingCueLines.append(trimmed)
                continue
            }

            // Drop standalone SRT sequence numbers directly preceding a cue line
            if firstMatch(LyricsRegex.digitsOnly, in: trimmed) != nil,
               index + 1 < rawLines.count {
                let nextTrimmed = rawLines[index + 1].trimmingCharacters(in: .whitespaces)
                if firstMatch(LyricsRegex.srtCueLine, in: nextTrimmed) != nil {
                    continue
                }
            }

            // Strip LRC metadata tags and record [offset:ms]
            if let metaMatch = firstMatch(LyricsRegex.metadataTag, in: trimmed) {
                let tagName = substring(trimmed, range: metaMatch.range(at: 1)).lowercased()
                if tagName == "offset" {
                    let rawValue = substring(trimmed, range: metaMatch.range(at: 2)).trimmingCharacters(in: .whitespaces)
                    if let offsetMs = Double(rawValue) {
                        offsetSeconds = offsetMs / 1000.0
                    }
                }
                continue
            }

            // Collect one or more leading [mm:ss.xxx] bracket timestamps
            var remainder = trimmed
            var bracketTimestamps: [Double] = []
            while let match = firstMatch(LyricsRegex.leadingBracketTimestamp, in: remainder) {
                let tsRaw = substring(remainder, range: match.range(at: 1))
                if let t = parseTimestamp(tsRaw) {
                    bracketTimestamps.append(t)
                }
                if let fullRange = Range(match.range, in: remainder) {
                    remainder.removeSubrange(fullRange)
                } else {
                    break
                }
            }

            let (earliestInlineTime, cleaned) = cleanInlineTextAndTimestamps(from: remainder)
            guard !cleaned.isEmpty else { continue }

            if !bracketTimestamps.isEmpty {
                for t in bracketTimestamps {
                    entries.append((rawTime: t, order: orderCounter, text: cleaned))
                    orderCounter += 1
                }
            } else if let inlineTime = earliestInlineTime {
                entries.append((rawTime: inlineTime, order: orderCounter, text: cleaned))
                orderCounter += 1
            } else {
                entries.append((rawTime: nil, order: orderCounter, text: cleaned))
                orderCounter += 1
            }
        }

        flushPendingCue()

        let hasTimedLines = entries.contains(where: { $0.rawTime != nil })
        if !hasTimedLines {
            return entries.map { LyricLine(time: nil, text: $0.text) }
        }

        // Standard LRC offset: positive [offset:ms] shifts lyrics earlier.
        let adjustedTimed = entries.compactMap { entry -> (time: Double, order: Int, text: String)? in
            guard let t = entry.rawTime else { return nil }
            return (time: max(0.0, t - offsetSeconds), order: entry.order, text: entry.text)
        }.sorted { lhs, rhs in
            if lhs.time != rhs.time {
                return lhs.time < rhs.time
            }
            return lhs.order < rhs.order
        }

        return adjustedTimed.map { LyricLine(time: $0.time, text: $0.text) }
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
    var alignLeading: Bool = false
    @Environment(\.colorScheme) private var colorScheme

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
                VStack(alignment: (isCompact || alignLeading) ? .leading : .center, spacing: isCompact ? (isSynced ? 14 : 10) : (alignLeading ? 18 : 24)) {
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
                        } else if alignLeading {
                            Text(line.text.isEmpty ? " " : line.text)
                                .font(.system(
                                    size: isSynced ? (isCurrent ? 28 : 20) : 19,
                                    weight: isSynced ? (isCurrent ? .bold : .medium) : .medium,
                                    design: .rounded
                                ))
                                .foregroundStyle(
                                    isSynced
                                        ? (isCurrent
                                            ? (colorScheme == .light ? Color.primary : Color.white)
                                            : Color.primary.opacity(isPast ? 0.30 : 0.56))
                                        : Color.primary.opacity(0.88)
                                )
                                .shadow(
                                    color: (isCurrent && colorScheme == .dark) ? Color.white.opacity(0.32) : .clear,
                                    radius: isCurrent ? 12 : 0
                                )
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                                .animation(.spring(response: 0.32, dampingFraction: 0.78), value: isCurrent)
                                .id(index)
                        } else {
                            Text(line.text)
                                .font(.system(size: isCurrent ? 36 : 28, weight: isCurrent ? .bold : .semibold))
                                .foregroundColor(isCurrent ? (colorScheme == .light ? .primary : .white) : .primary.opacity(isPast ? 0.3 : 0.6))
                                .multilineTextAlignment(.center)
                                .scaleEffect(isCurrent ? 1.05 : 1.0)
                                .animation(.spring(response: 0.3, dampingFraction: 0.7), value: isCurrent)
                                .id(index)
                        }
                    }
                }
                .padding(.vertical, isCompact ? (isSynced ? 110 : 12) : (alignLeading ? 150 : 300))
                .padding(.horizontal, isCompact ? 6 : (alignLeading ? 8 : 40))
                .frame(maxWidth: .infinity, alignment: (isCompact || alignLeading) ? .leading : .center)
            }
            .onChange(of: currentLineIndex) { _, newIndex in
                if let index = newIndex {
                    withAnimation(.easeInOut(duration: isCompact ? 0.4 : 0.5)) {
                        proxy.scrollTo(index, anchor: isCompact ? UnitPoint(x: 0.5, y: 0.35) : (alignLeading ? UnitPoint(x: 0.5, y: 0.44) : .center))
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

private struct TrackFLACTagPayload: Sendable {
    let title: String
    let artist: String
    let album: String
    let albumArtist: String
    let year: Int32
    let trackNumber: Int32
    let genre: String
    let composer: String
    let comment: String
    let publisher: String
    let isrc: String
    let bpm: UInt32
    let artworkData: Data?
}

private func writeFLACTagsAndArtwork(toPath filePath: String, payload: TrackFLACTagPayload) -> Bool {
    let tagOK = UpdateFLACMetadata(
        filePath,
        payload.title.isEmpty ? nil : payload.title,
        payload.artist.isEmpty ? nil : payload.artist,
        payload.album.isEmpty ? nil : payload.album,
        payload.albumArtist.isEmpty ? nil : payload.albumArtist,
        UInt32(payload.year),
        UInt32(payload.trackNumber),
        0,
        payload.genre.isEmpty ? nil : payload.genre,
        payload.composer.isEmpty ? nil : payload.composer,
        payload.comment.isEmpty ? nil : payload.comment,
        payload.publisher.isEmpty ? nil : payload.publisher,
        payload.isrc.isEmpty ? nil : payload.isrc,
        payload.bpm
    )
    if tagOK, let artworkData = payload.artworkData {
        artworkData.withUnsafeBytes { ptr in
            if let baseAddress = ptr.baseAddress {
                _ = UpdateFLACArtwork(filePath, baseAddress, artworkData.count, "image/jpeg")
            }
        }
    }
    return tagOK
}

private func resolveCloudProviderKind(for track: TrackViewModel, database: DatabasePool) -> CloudProviderKind? {
    guard track.isCloudTrack || CloudMediaURI.isCloudURI(track.filePath) else { return nil }
    guard let sourceId = track.cloudSourceId ?? CloudMediaURI.parse(track.filePath)?.sourceId,
          !sourceId.isEmpty else {
        return nil
    }
    return (try? database.fetchCloudSource(id: sourceId))?.providerKind
}

struct TrackInfoSheetView: View {
    let track: TrackViewModel
    let database: DatabasePool
    let playbackVM: PlaybackViewModel

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var themeManager: ThemeManager

    @State private var isEditing = false
    @State private var mdTitle = ""
    @State private var mdArtist = ""
    @State private var mdAlbum = ""
    @State private var mdAlbumArtist = ""
    @State private var mdYear = ""
    @State private var mdTrackNumber = ""
    @State private var mdGenre = ""
    @State private var mdComposer = ""
    @State private var mdComment = ""
    @State private var mdPublisher = ""
    @State private var mdIsrc = ""
    @State private var mdBpm = ""
    @State private var mdArtworkData: Data? = nil
    @State private var showFileImporter = false
    @State private var isSaving = false
    @State private var saveStatusMessage: String? = nil
    @State private var saveSucceeded = false
    @State private var syncToPCloud = false
    @State private var cloudProviderKind: CloudProviderKind? = nil

    private var isFLACFile: Bool {
        (track.filePath as NSString).pathExtension.lowercased() == "flac"
    }

    private var canEditMetadata: Bool {
        isFLACFile || track.isCloudTrack || CloudMediaURI.isCloudURI(track.filePath)
    }

    private var isOAuthCloudFLAC: Bool {
        (track.isCloudTrack || CloudMediaURI.isCloudURI(track.filePath)) &&
        isFLACFile &&
        playbackVM.canSyncTagsToPCloud(for: track)
    }

    private var isPubLinkCloud: Bool {
        (track.isCloudTrack || CloudMediaURI.isCloudURI(track.filePath)) &&
        cloudProviderKind == .pcloudPubLink
    }

    private var formattedDuration: String {
        let total = max(0, Int(track.duration.rounded()))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private var formattedSampleRate: String {
        guard track.sampleRate > 0 else { return "—" }
        let kHz = Double(track.sampleRate) / 1000.0
        return abs(kHz - kHz.rounded()) < 0.01 ? "\(Int(kHz.rounded())) kHz" : String(format: "%.1f kHz", kHz)
    }

    private var formattedFileSize: String {
        guard let size = track.fileSize, size > 0 else { return "—" }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    private var formatLabel: String {
        let ext = (track.filePath as NSString).pathExtension.uppercased()
        if let codec = track.codecName, !codec.isEmpty {
            return ext.isEmpty ? codec : "\(ext) · \(codec)"
        }
        return ext.isEmpty ? "Unknown" : ext
    }

    private var channelLabel: String {
        if track.isAtmosJOC {
            return track.channelLayout.map { "\($0) · Atmos" } ?? "Dolby Atmos"
        }
        if let layout = track.channelLayout, !layout.isEmpty {
            return layout
        }
        switch track.channels {
        case 1: return "Mono"
        case 2: return "Stereo"
        case let n where n > 2: return "\(n) ch"
        default: return "—"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 14) {
                Button {
                    if isEditing && canEditMetadata {
                        showFileImporter = true
                    }
                } label: {
                    ZStack {
                        if let data = mdArtworkData, let img = NSImage(data: data) {
                            Image(nsImage: img)
                                .resizable()
                                .scaledToFill()
                        } else if let filename = track.albumArtworkPath,
                                  let cacheDir = ImageDownsampler.artworkCacheDirectory() {
                            CachedAsyncImage(url: cacheDir.appendingPathComponent(filename)) {
                                artworkFallback
                            }
                            .scaledToFill()
                        } else {
                            artworkFallback
                        }

                        if isEditing && canEditMetadata {
                            Color.black.opacity(0.35)
                            Image(systemName: "camera.fill")
                                .font(.system(size: 20))
                                .foregroundStyle(.white)
                        }
                    }
                    .frame(width: 76, height: 76)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(Color.primary.opacity(0.14), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .disabled(!(isEditing && canEditMetadata))

                VStack(alignment: .leading, spacing: 3) {
                    Text(mdTitle.isEmpty ? track.title : mdTitle)
                        .font(.system(size: 17, weight: .bold, design: .rounded))
                        .lineLimit(2)

                    Text(mdArtist.isEmpty ? (track.artistName ?? "Unknown Artist") : mdArtist)
                        .font(.system(size: 13.5, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    if let album = track.albumTitle, !album.isEmpty {
                        Text(mdAlbum.isEmpty ? album : mdAlbum)
                            .font(.system(size: 12, design: .rounded))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                if canEditMetadata {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            isEditing.toggle()
                            saveStatusMessage = nil
                        }
                    } label: {
                        Text(isEditing ? "Done" : "Edit")
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Close")
            }
            .padding(18)

            Divider().opacity(0.4)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // Technical Specs Grid
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Audio Specs")
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                            .foregroundStyle(.secondary)

                        LazyVGrid(
                            columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())],
                            alignment: .leading,
                            spacing: 10
                        ) {
                            specCell("Format", value: formatLabel)
                            specCell("Sample Rate", value: formattedSampleRate)
                            specCell("Bit Depth", value: track.bitDepth > 0 ? "\(track.bitDepth)-bit" : "—")
                            specCell("Channels", value: channelLabel)
                            specCell("Bitrate", value: track.bitrate.map { "\($0) kbps" } ?? "—")
                            specCell("File Size", value: formattedFileSize)
                            specCell("Duration", value: formattedDuration)
                            specCell("Play Count", value: "\(track.playCount)")
                            specCell("Favorite", value: track.isFavorite ? "Yes" : "No")
                        }
                        .padding(12)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                        )
                    }

                    // File Path + Actions
                    VStack(alignment: .leading, spacing: 8) {
                        Text(track.isCloudTrack ? "Cloud Location" : "File Location")
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                            .foregroundStyle(.secondary)

                        VStack(alignment: .leading, spacing: 10) {
                            Text(track.filePath)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .lineLimit(3)
                                .truncationMode(.middle)

                            FlowLayoutButtons(spacing: 8) {
                                if track.isCloudTrack {
                                    Button {
                                        playbackVM.openInPCloudWeb(for: track)
                                    } label: {
                                        Label("Open Folder in pCloud Web", systemImage: "safari")
                                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)

                                    if let cachedURL = playbackVM.cachedCloudAudioURL(for: track) {
                                        Button {
                                            PlaybackViewModel.showInFinder(path: cachedURL.path)
                                        } label: {
                                            Label("Reveal Cached Audio in Finder", systemImage: "folder")
                                                .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                    }

                                    Button {
                                        playbackVM.copyCloudURI(for: track)
                                    } label: {
                                        Label("Copy Cloud URI", systemImage: "doc.on.doc")
                                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                } else {
                                    Button {
                                        PlaybackViewModel.showInFinder(path: track.filePath)
                                    } label: {
                                        Label("Show in Finder", systemImage: "folder")
                                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }

                                Button {
                                    playbackVM.copyTrackInfo(track)
                                } label: {
                                    Label("Copy Info", systemImage: "doc.on.doc")
                                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                        .padding(12)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                        )
                    }

                    // Metadata Fields
                    sheetSection("Track Details") {
                        sheetField("Title", text: $mdTitle)
                        sheetField("Artist", text: $mdArtist)
                        sheetField("Album", text: $mdAlbum)
                        sheetField("Album Artist", text: $mdAlbumArtist)
                    }
                    .disabled(!isEditing)

                    sheetSection("Additional Info") {
                        sheetField("Track #", text: $mdTrackNumber)
                        sheetField("Year", text: $mdYear)
                        sheetField("Genre", text: $mdGenre)
                        sheetField("Composer", text: $mdComposer)
                        sheetField("BPM", text: $mdBpm)
                        sheetField("Publisher", text: $mdPublisher)
                        sheetField("ISRC", text: $mdIsrc)
                        sheetField("Comment", text: $mdComment)
                    }
                    .disabled(!isEditing)

                    if isEditing && (isOAuthCloudFLAC || isPubLinkCloud) {
                        sheetSection("pCloud Sync") {
                            VStack(alignment: .leading, spacing: 8) {
                                if isOAuthCloudFLAC {
                                    Toggle("Also update source files in pCloud (re-upload)", isOn: $syncToPCloud)
                                        .font(.system(size: 12, design: .rounded))
                                }
                                if isPubLinkCloud {
                                    Label("Share Link tracks are read-only on pCloud — saved locally", systemImage: "info.circle")
                                        .font(.system(size: 11.5, design: .rounded))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                        }
                    }

                    if let saveStatusMessage {
                        Text(saveStatusMessage)
                            .font(.system(size: 12, weight: .medium, design: .rounded))
                            .foregroundStyle(saveSucceeded ? Color.green : Color.orange)
                    }
                }
                .padding(18)
            }

            if isEditing && canEditMetadata {
                Divider().opacity(0.4)
                HStack {
                    Spacer()
                    Button("Cancel") {
                        loadMetadata()
                        isEditing = false
                    }
                    .controlSize(.small)

                    Button {
                        saveMetadata()
                    } label: {
                        if isSaving {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("Save Metadata")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(themeManager.accentColor.color)
                    .controlSize(.small)
                    .disabled(isSaving)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
            }
        }
        .frame(width: 560, height: 640)
        .background(.ultraThinMaterial)
        .onAppear { loadMetadata() }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.image],
            allowsMultipleSelection: false
        ) { result in
            do {
                guard let selectedFile = try result.get().first else { return }
                if selectedFile.startAccessingSecurityScopedResource() {
                    defer { selectedFile.stopAccessingSecurityScopedResource() }
                    mdArtworkData = try Data(contentsOf: selectedFile)
                }
            } catch {
                saveSucceeded = false
                saveStatusMessage = "Could not read image file."
            }
        }
    }

    private var artworkFallback: some View {
        ZStack {
            Color.primary.opacity(0.08)
            Image(systemName: "music.note")
                .font(.system(size: 26))
                .foregroundStyle(.secondary)
        }
    }

    private func specCell(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .foregroundStyle(.tertiary)
            Text(value)
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
    }

    private func sheetSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .foregroundStyle(.secondary)
            VStack(spacing: 0) {
                content()
            }
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
            )
        }
    }

    private func sheetField(_ label: String, text: Binding<String>) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(label)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .frame(width: 96, alignment: .leading)
                TextField(label, text: text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, design: .rounded))
                    .foregroundStyle(.primary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider().opacity(0.35).padding(.leading, 118)
        }
    }

    private func loadMetadata() {
        mdTitle = track.title
        mdArtist = track.artistName ?? ""
        mdAlbum = track.albumTitle ?? ""
        mdArtworkData = nil
        syncToPCloud = false
        cloudProviderKind = resolveCloudProviderKind(for: track, database: database)

        var resolvedAlbum: AlbumRecord? = nil
        if track.id > 0 {
            resolvedAlbum = try? database.read { db in
                if let rec = try TrackRecord.filter(Column("id") == track.id).fetchOne(db),
                   let albumId = rec.albumId {
                    return try AlbumRecord.filter(Column("id") == albumId).fetchOne(db)
                }
                return nil
            }
        }
        if resolvedAlbum == nil, let albumTitle = track.albumTitle {
            resolvedAlbum = try? database.read { db in
                if let artistName = track.artistName,
                   let artistRec = try ArtistRecord.filter(Column("name") == artistName).fetchOne(db),
                   let album = try AlbumRecord.filter(Column("title") == albumTitle && Column("artistId") == artistRec.id).fetchOne(db) {
                    return album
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
    }

    private func saveMetadata() {
        guard canEditMetadata else {
            saveSucceeded = false
            saveStatusMessage = "Metadata editing is currently supported for FLAC files."
            return
        }

        isSaving = true
        saveStatusMessage = nil

        let isCloud = track.isCloudTrack || CloudMediaURI.isCloudURI(track.filePath)
        let shouldSyncToPCloud = syncToPCloud && isCloud && isFLACFile && playbackVM.canSyncTagsToPCloud(for: track)

        let payload = TrackFLACTagPayload(
            title: mdTitle,
            artist: mdArtist,
            album: mdAlbum,
            albumArtist: mdAlbumArtist,
            year: max(0, Int32(mdYear) ?? 0),
            trackNumber: max(0, Int32(mdTrackNumber) ?? 0),
            genre: mdGenre,
            composer: mdComposer,
            comment: mdComment,
            publisher: mdPublisher,
            isrc: mdIsrc,
            bpm: UInt32(max(0, Int(mdBpm) ?? 0)),
            artworkData: mdArtworkData
        )
        let path = track.filePath
        let trackId = track.id

        Task.detached(priority: .userInitiated) {
            let success = isCloud
                ? true
                : writeFLACTagsAndArtwork(toPath: path, payload: payload)
            let newArtworkFilename: String? = {
                guard success, let artworkData = payload.artworkData,
                      let cacheDir = ImageDownsampler.artworkCacheDirectory() else {
                    return nil
                }
                return ImageDownsampler.downsampleAndCache(
                    artworkData: artworkData,
                    cacheDirectory: cacheDir
                )
            }()

            var dbUpdateSucceeded = false
            var refreshedTrack: TrackViewModel? = nil
            if success {
                if trackId > 0 {
                    do {
                        try self.database.updateTrackMetadata(
                            trackId: trackId,
                            title: payload.title,
                            artist: payload.artist,
                            album: payload.album,
                            albumArtist: payload.albumArtist,
                            year: Int(payload.year),
                            trackNumber: Int(payload.trackNumber),
                            genre: payload.genre.isEmpty ? nil : payload.genre,
                            composer: payload.composer.isEmpty ? nil : payload.composer,
                            comment: payload.comment.isEmpty ? nil : payload.comment,
                            publisher: payload.publisher.isEmpty ? nil : payload.publisher,
                            isrc: payload.isrc.isEmpty ? nil : payload.isrc,
                            bpm: payload.bpm > 0 ? Int(payload.bpm) : nil,
                            artworkCachePath: newArtworkFilename
                        )
                        dbUpdateSucceeded = true
                        refreshedTrack = try self.database.fetchTrack(byId: trackId)
                    } catch {
                        dbUpdateSucceeded = false
                    }
                } else {
                    dbUpdateSucceeded = true
                }
            }

            let finalDBUpdateSucceeded = dbUpdateSucceeded
            let finalRefreshedTrack = refreshedTrack
            await MainActor.run {
                self.isSaving = false
                if success && finalDBUpdateSucceeded {
                    if let refreshed = finalRefreshedTrack {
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
                    self.saveSucceeded = true
                    self.saveStatusMessage = shouldSyncToPCloud
                        ? "Saved locally — syncing source file in pCloud…"
                        : "Saved Successfully!"
                    self.isEditing = false

                    if shouldSyncToPCloud {
                        let syncTarget = finalRefreshedTrack ?? self.track
                        let vm = self.playbackVM
                        Task(priority: .utility) {
                            do {
                                try await vm.syncTrackTagsToPCloud(track: syncTarget) { tempPath in
                                    writeFLACTagsAndArtwork(toPath: tempPath, payload: payload)
                                }
                                await MainActor.run {
                                    self.saveSucceeded = true
                                    self.saveStatusMessage = "Saved locally & updated in pCloud!"
                                }
                            } catch {
                                await MainActor.run {
                                    self.saveSucceeded = false
                                    self.saveStatusMessage = "Saved locally; pCloud sync failed: \(error.localizedDescription)"
                                }
                            }
                        }
                    }
                } else {
                    self.saveSucceeded = false
                    self.saveStatusMessage = "Could not save metadata to file."
                }
            }
        }
    }
}

private struct FlowLayoutButtons<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: spacing) {
                content()
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: spacing) {
                content()
            }
        }
    }
}
