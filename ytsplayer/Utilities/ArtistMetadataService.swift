// ArtistMetadataService.swift
// ytsplayer
//
// Keyless online artist metadata & portrait pipeline:
// 1. Deezer Search API (artist portrait photo)
// 2. MusicBrainz WS/2 API (type, origin, active years, genres, Wikipedia/Wikidata links; >= 1.1s spacing)
// 3. Wikipedia REST v1 Summary + MediaWiki Search fallback (bio, tagline, portrait fallback)
// 4. ImageDownsampler caching with "artist_" prefix
// 5. Embedded track artwork fallback via TagLib / AVURLAsset when no online or album cover exists

import Foundation
import AVFoundation
import GRDB

struct AlbumOnlineMetadata: Sendable, Equatable {
    let releaseDate: String?
    let recordLabel: String?
    let summary: String?
    let genre: String?
}

extension Notification.Name {
    static let albumMetadataDidUpdate = Notification.Name("ytsplayer.albumMetadataDidUpdate")
}

enum ArtistMetadataError: Error, LocalizedError {
    case artistNotFound
    case invalidImageURL
    case invalidImageData
    case cacheDirectoryUnavailable

    var errorDescription: String? {
        switch self {
        case .artistNotFound:
            return "Artist could not be found in the library database."
        case .invalidImageURL:
            return "The selected image URL is invalid or unreadable."
        case .invalidImageData:
            return "The selected image could not be decoded."
        case .cacheDirectoryUnavailable:
            return "The artwork cache directory is unavailable."
        }
    }
}

actor ArtistMetadataService {
    static let shared = ArtistMetadataService()

    nonisolated static let userAgent = "YMPro/2.4.1 (macOS Audio Player; https://github.com)"
    nonisolated static let autoFetchDefaultsKey = "autoFetchArtistMetadata"
    nonisolated static let defaultCooldownSeconds: TimeInterval = 7 * 24 * 60 * 60

    private let session: URLSession
    private let musicBrainzMinIntervalNs: UInt64 = 1_150_000_000 // Strictly >= 1.1s between MusicBrainz calls
    private var nextMusicBrainzAllowedUptimeNs: UInt64 = 0

    private var inFlightArtistTasks: [String: Task<ArtistViewModel?, Never>] = [:]
    private var activeBatchTasks: [ObjectIdentifier: (force: Bool, task: Task<Void, Never>)] = [:]

    private init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 25
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)
    }

    // MARK: - Pure Static Helpers (Unit-Testable)

    nonisolated static func isGenericArtistName(_ name: String) -> Bool {
        let collapsed = name
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .lowercased()
        if collapsed.isEmpty { return true }
        let sentinels: Set<String> = [
            "unknown artist",
            "various artists",
            "va",
            "v.a.",
            "unknown"
        ]
        return sentinels.contains(collapsed)
    }

    nonisolated static func normalizeArtistName(_ name: String) -> String {
        let folded = name
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "’", with: "")
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "&", with: " and ")

        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(folded.unicodeScalars.count)
        let allowed = CharacterSet.alphanumerics
        for scalar in folded.unicodeScalars {
            if allowed.contains(scalar) {
                scalars.append(scalar)
            } else {
                scalars.append(" ")
            }
        }

        let cleaned = String(scalars)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")

        return cleaned.isEmpty ? folded : cleaned
    }

    nonisolated static func isPlaceholderDeezerImageURL(_ urlString: String) -> Bool {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        let lower = trimmed.lowercased()
        if lower.contains("/artist//") || lower.contains("d41d8cd98f00b204e9800998ecf8427e") {
            return true
        }
        return URL(string: trimmed) == nil
    }

    nonisolated static func parseDeezerBestArtistPhotoURL(from data: Data, targetArtist: String) -> String? {
        guard !isGenericArtistName(targetArtist),
              let response = try? JSONDecoder().decode(DeezerSearchResponse.self, from: data),
              let candidates = response.data,
              !candidates.isEmpty else {
            return nil
        }

        var bestCandidate: (url: String, tier: Int, fans: Int, albums: Int)?

        for candidate in candidates {
            guard let candidateName = cleanedNonEmpty(candidate.name) else { continue }
            let matchTier = artistNameMatchTier(candidateName, targetArtist)
            guard matchTier > 0 else { continue }

            let orderedURLs = [candidate.pictureXL, candidate.pictureBig, candidate.pictureMedium]
            guard let validURL = orderedURLs.compactMap({ cleanedNonEmpty($0) })
                .first(where: { !isPlaceholderDeezerImageURL($0) }) else {
                continue
            }

            let fans = candidate.nbFan ?? 0
            let albums = candidate.nbAlbum ?? 0

            if let current = bestCandidate {
                let isBetter = (matchTier, fans, albums) > (current.tier, current.fans, current.albums)
                if isBetter {
                    bestCandidate = (validURL, matchTier, fans, albums)
                }
            } else {
                bestCandidate = (validURL, matchTier, fans, albums)
            }
        }

        return bestCandidate?.url
    }

    nonisolated static func parseMusicBrainzDetails(
        from data: Data,
        targetArtist: String
    ) -> (artistType: String?, origin: String?, activeYears: String?, genres: String?, wikipediaTitle: String?, wikidataID: String?) {
        let parsed = parseMusicBrainzDetailsInternal(from: data, targetArtist: targetArtist)
        return (
            artistType: parsed.artistType,
            origin: parsed.origin,
            activeYears: parsed.activeYears,
            genres: parsed.genres,
            wikipediaTitle: parsed.wikipediaTitle,
            wikidataID: parsed.wikidataID
        )
    }

    nonisolated static func parseWikipediaSummary(
        from data: Data,
        targetArtist: String,
        requireMusicSignal: Bool
    ) -> (bio: String?, description: String?, imageURL: String?) {
        guard let summary = try? JSONDecoder().decode(WikipediaSummaryResponse.self, from: data) else {
            return (nil, nil, nil)
        }

        if summary.type?.lowercased() == "disambiguation" {
            return (nil, nil, nil)
        }

        let description = cleanedNonEmpty(summary.description)
        let bio = cleanedNonEmpty(summary.extract)

        if let descLower = description?.lowercased(), descLower.contains("disambiguation") {
            return (nil, nil, nil)
        }
        if let bioLower = bio?.lowercased(), bioLower.contains("may refer to:") {
            return (nil, nil, nil)
        }
        guard bio != nil || description != nil else {
            return (nil, nil, nil)
        }

        if requireMusicSignal {
            let combined = [summary.title, description, bio]
                .compactMap { $0 }
                .joined(separator: " ")
            guard containsMusicSignal(combined) else {
                return (nil, nil, nil)
            }
        }

        _ = targetArtist // Retained for signature compatibility and future relevance heuristics.
        let imageURL = validWikimediaImageURL(summary.originalimage?.source)
            ?? validWikimediaImageURL(summary.thumbnail?.source)

        return (bio: bio, description: description, imageURL: imageURL)
    }

    nonisolated static func parseiTunesAlbumJSON(
        _ data: Data,
        targetTitle: String,
        targetArtist: String
    ) -> AlbumOnlineMetadata? {
        guard let response = try? JSONDecoder().decode(iTunesAlbumSearchResponse.self, from: data),
              let results = response.results,
              !results.isEmpty else {
            return nil
        }

        let normTargetTitle = normalizeAlbumTitle(targetTitle)
        let normTargetArtist = normalizeArtistName(targetArtist)
        let hasArtistTarget = !normTargetArtist.isEmpty && !isGenericArtistName(targetArtist)

        var best: (item: iTunesAlbumItem, score: Int)?
        for item in results {
            guard let name = cleanedNonEmpty(item.collectionName) else { continue }
            let titleScore = albumTitleMatchScore(name, targetTitle: targetTitle, normalizedTarget: normTargetTitle)
            guard titleScore > 0 else { continue }

            var score = titleScore * 10
            if hasArtistTarget, let artist = cleanedNonEmpty(item.artistName) {
                let artistTier = artistNameMatchTier(artist, targetArtist)
                if artistTier > 0 {
                    score += artistTier * 8
                } else {
                    score -= 10
                }
            }

            if let current = best {
                if score > current.score {
                    best = (item, score)
                }
            } else {
                best = (item, score)
            }
        }

        guard let winner = best?.item else { return nil }
        let releaseDate = formatReleaseDate(winner.releaseDate)
        let recordLabel = cleanedNonEmpty(winner.copyright)
        let genre = cleanedNonEmpty(winner.primaryGenreName)

        guard releaseDate != nil || recordLabel != nil || genre != nil else {
            return nil
        }
        return AlbumOnlineMetadata(
            releaseDate: releaseDate,
            recordLabel: recordLabel,
            summary: nil,
            genre: genre
        )
    }

    func fetchAlbumDetails(
        title: String,
        artist: String,
        year: Int?
    ) async -> AlbumOnlineMetadata? {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else { return nil }

        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveArtist = Self.isGenericArtistName(cleanArtist) ? "" : cleanArtist

        async let iTunesMeta = fetchiTunesAlbumDetails(title: trimmedTitle, artist: effectiveArtist)
        async let wikiSummary = fetchAlbumWikipediaSummary(title: trimmedTitle, artist: effectiveArtist, year: year)

        let itunes = await iTunesMeta
        let summary = await wikiSummary

        let releaseDate = itunes?.releaseDate
        let recordLabel = itunes?.recordLabel
        let genre = itunes?.genre

        guard releaseDate != nil || recordLabel != nil || summary != nil || genre != nil else {
            return nil
        }
        return AlbumOnlineMetadata(
            releaseDate: releaseDate,
            recordLabel: recordLabel,
            summary: summary,
            genre: genre
        )
    }

    // MARK: - Public Async APIs

    func enrichArtistIfNeeded(
        artistId: Int64,
        force: Bool = false,
        db: DatabasePool = AppDatabase.shared
    ) async -> ArtistViewModel? {
        let taskKey = "\(ObjectIdentifier(db).hashValue)_\(artistId)"

        if let existingTask = inFlightArtistTasks[taskKey] {
            let existingResult = await existingTask.value
            if !force {
                return existingResult
            }
        }

        let task = Task<ArtistViewModel?, Never> { [weak self] in
            guard let self else { return nil }
            return await self.performEnrichArtist(artistId: artistId, force: force, db: db)
        }
        inFlightArtistTasks[taskKey] = task
        let result = await task.value
        if inFlightArtistTasks[taskKey] == task {
            inFlightArtistTasks.removeValue(forKey: taskKey)
        }
        return result
    }

    func enrichMissingArtistsInBackground(
        limit: Int = 40,
        force: Bool = false,
        db: DatabasePool = AppDatabase.shared
    ) async {
        if !force {
            let autoFetchEnabled = UserDefaults.standard.object(forKey: Self.autoFetchDefaultsKey) as? Bool ?? true
            guard autoFetchEnabled else { return }
        }

        let dbKey = ObjectIdentifier(db)
        if let existing = activeBatchTasks[dbKey] {
            if !force {
                // Deduplicate concurrent automatic background runs.
                return
            }
            if existing.force {
                await existing.task.value
                return
            }
            existing.task.cancel()
            await existing.task.value
        }

        let batchTask = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.performBatchEnrichment(limit: limit, force: force, db: db)
        }
        activeBatchTasks[dbKey] = (force: force, task: batchTask)
        await batchTask.value
        if activeBatchTasks[dbKey]?.task == batchTask {
            activeBatchTasks.removeValue(forKey: dbKey)
        }
    }

    func setCustomPhoto(
        from imageURL: URL,
        forArtistId artistId: Int64,
        db: DatabasePool = AppDatabase.shared
    ) async throws -> ArtistViewModel? {
        let existing = try db.fetchArtist(byId: artistId)
        guard let existing else {
            throw ArtistMetadataError.artistNotFound
        }

        let accessed = imageURL.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                imageURL.stopAccessingSecurityScopedResource()
            }
        }

        let imageData: Data
        do {
            imageData = try Data(contentsOf: imageURL)
        } catch {
            throw ArtistMetadataError.invalidImageURL
        }

        guard !imageData.isEmpty else {
            throw ArtistMetadataError.invalidImageData
        }
        guard let cacheDir = ImageDownsampler.artworkCacheDirectory() else {
            throw ArtistMetadataError.cacheDirectoryUnavailable
        }
        guard let filename = ImageDownsampler.downsampleAndCache(
            artworkData: imageData,
            cacheDirectory: cacheDir,
            filenamePrefix: "artist_"
        ) else {
            throw ArtistMetadataError.invalidImageData
        }

        // Keep prior metadataUpdatedAt (or 0 if never fetched) so missing bio/details can still enrich later.
        let preservedTimestamp = existing.metadataUpdatedAt ?? 0
        try db.updateArtistMetadata(
            artistId: artistId,
            photoCachePath: filename,
            bio: nil,
            artistType: nil,
            origin: nil,
            activeYears: nil,
            genres: nil,
            photoSource: "custom",
            updatedAt: preservedTimestamp,
            preserveExistingPhotoIfNil: false
        )

        let updated = try db.fetchArtist(byId: artistId)
        await postArtistMetadataNotifications(artistId: artistId, includeLibraryUpdate: true)
        return updated
    }

    func revertToSongAlbumArt(
        forArtistId artistId: Int64,
        db: DatabasePool = AppDatabase.shared
    ) async throws -> ArtistViewModel? {
        guard (try db.fetchArtist(byId: artistId)) != nil else {
            throw ArtistMetadataError.artistNotFound
        }

        try db.clearArtistPhotoOverride(artistId: artistId)
        var updated = try db.fetchArtist(byId: artistId)

        // If the DB has no album-level artwork for this artist's albums or tracks,
        // try extracting embedded artwork from the artist's first track on disk.
        if updated?.artworkCachePath == nil,
           let trackPath = try db.firstTrackFilePath(forArtistId: artistId),
           let filename = await extractAndCacheTrackFallbackPhoto(fromFilePath: trackPath) {
            let preservedTimestamp = updated?.metadataUpdatedAt ?? 0
            try db.updateArtistMetadata(
                artistId: artistId,
                photoCachePath: filename,
                bio: nil,
                artistType: nil,
                origin: nil,
                activeYears: nil,
                genres: nil,
                photoSource: "track_fallback",
                updatedAt: preservedTimestamp,
                preserveExistingPhotoIfNil: true
            )
            updated = try db.fetchArtist(byId: artistId)
        }

        await postArtistMetadataNotifications(artistId: artistId, includeLibraryUpdate: true)
        return updated
    }

    // MARK: - Pipeline Implementation

    private func performBatchEnrichment(limit: Int, force: Bool, db: DatabasePool) async {
        let cooldown: TimeInterval = force ? 0 : Self.defaultCooldownSeconds
        guard let candidates = try? db.fetchArtistsNeedingMetadataEnrichment(
            cooldownSeconds: cooldown,
            limit: limit
        ), !candidates.isEmpty else {
            return
        }

        var didUpdateAny = false

        for candidate in candidates {
            if Task.isCancelled { break }
            if !force {
                let stillEnabled = UserDefaults.standard.object(forKey: Self.autoFetchDefaultsKey) as? Bool ?? true
                if !stillEnabled { break }
            }

            let before = try? db.fetchArtist(byId: candidate.id)
            let after = await enrichArtistIfNeeded(artistId: candidate.id, force: force, db: db)

            if let after, after != before {
                didUpdateAny = true
            }
        }

        if didUpdateAny {
            await postArtistMetadataNotifications(artistId: nil, includeLibraryUpdate: true)
        }
    }

    private func performEnrichArtist(
        artistId: Int64,
        force: Bool,
        db: DatabasePool
    ) async -> ArtistViewModel? {
        guard let existing = try? db.fetchArtist(byId: artistId) else {
            return nil
        }

        if Self.isGenericArtistName(existing.name) {
            return existing
        }

        let hasCustomPhoto = existing.photoSource == "custom" && Self.cleanedNonEmpty(existing.artworkCachePath) != nil
        let hasAlbumFallbackOverride = existing.photoSource == "album_fallback"
        let hasUsableExistingPhoto = hasCustomPhoto || hasAlbumFallbackOverride || photoFileExists(existing.artworkCachePath)

        if !force, let updatedAt = existing.metadataUpdatedAt, updatedAt > 0 {
            let age = Date().timeIntervalSince1970 - updatedAt
            let hasBio = Self.cleanedNonEmpty(existing.bio) != nil
            if age < Self.defaultCooldownSeconds && (hasUsableExistingPhoto || hasBio) {
                return existing
            }
        }

        let shouldUpdatePhoto: Bool = {
            if hasCustomPhoto { return false }
            if !force && hasAlbumFallbackOverride { return false }
            if !force && (existing.photoSource == "deezer" || existing.photoSource == "wikipedia") && photoFileExists(existing.artworkCachePath) {
                return false
            }
            return true
        }()

        // 1. Deezer Search API (best non-placeholder portrait URL)
        var deezerPhotoURL: String? = nil
        if shouldUpdatePhoto {
            deezerPhotoURL = await fetchDeezerArtistPhotoURL(artistName: existing.name)
        }

        // 2. MusicBrainz WS/2 API (rate-limited >= 1.1s)
        var mbResult = await fetchMusicBrainzDetails(artistName: existing.name)

        // If search hit a valid MBID without wiki relations or genres, perform one rate-limited lookup
        if let mbid = mbResult.mbid,
           (mbResult.wikipediaTitle == nil && mbResult.wikidataID == nil) || mbResult.genres == nil {
            if let lookup = await fetchMusicBrainzArtistByMBID(mbid, targetArtist: existing.name) {
                mbResult = MusicBrainzParsedDetails(
                    mbid: mbid,
                    artistType: mbResult.artistType ?? lookup.artistType,
                    origin: mbResult.origin ?? lookup.origin,
                    activeYears: mbResult.activeYears ?? lookup.activeYears,
                    genres: lookup.genres ?? mbResult.genres,
                    wikipediaTitle: lookup.wikipediaTitle ?? mbResult.wikipediaTitle,
                    wikidataID: lookup.wikidataID ?? mbResult.wikidataID
                )
            }
        }

        // 3. Wikipedia REST v1 Summary + Wikidata / MediaWiki Search fallback
        var wikiResult: (bio: String?, description: String?, imageURL: String?)? = nil

        if let wikiTitle = mbResult.wikipediaTitle {
            wikiResult = await fetchWikipediaSummary(
                title: wikiTitle,
                targetArtist: existing.name,
                requireMusicSignal: false
            )
        }

        if wikiResult == nil, let wikidataID = mbResult.wikidataID {
            if let enwikiTitle = await fetchEnglishWikipediaTitle(wikidataID: wikidataID) {
                wikiResult = await fetchWikipediaSummary(
                    title: enwikiTitle,
                    targetArtist: existing.name,
                    requireMusicSignal: false
                )
            }
        }

        if wikiResult == nil {
            wikiResult = await searchAndFetchWikipediaSummary(artistName: existing.name)
        }

        let resolvedBio = wikiResult?.bio ?? wikiResult?.description

        // 4. Download portrait image bytes & downsample with "artist_" prefix
        var savedPhotoPath: String? = nil
        var savedPhotoSource: String? = nil

        if shouldUpdatePhoto {
            if let deezerPhotoURL,
               let cached = await downloadAndCachePortrait(from: deezerPhotoURL) {
                savedPhotoPath = cached
                savedPhotoSource = "deezer"
            } else if let wikiImageURL = wikiResult?.imageURL,
                      let cached = await downloadAndCachePortrait(from: wikiImageURL) {
                savedPhotoPath = cached
                savedPhotoSource = "wikipedia"
            }
        }

        // 5. Track Metadata Photo Fallback when no online photo AND DB still resolves artworkCachePath == nil
        if shouldUpdatePhoto,
           savedPhotoPath == nil,
           existing.artworkCachePath == nil,
           let trackPath = try? db.firstTrackFilePath(forArtistId: artistId),
           let fallbackPath = await extractAndCacheTrackFallbackPhoto(fromFilePath: trackPath) {
            savedPhotoPath = fallbackPath
            savedPhotoSource = "track_fallback"
        }

        let now = Date().timeIntervalSince1970
        try? db.updateArtistMetadata(
            artistId: artistId,
            photoCachePath: savedPhotoPath,
            bio: resolvedBio,
            artistType: mbResult.artistType,
            origin: mbResult.origin,
            activeYears: mbResult.activeYears,
            genres: mbResult.genres,
            photoSource: savedPhotoSource,
            updatedAt: now,
            preserveExistingPhotoIfNil: true
        )

        let updated = try? db.fetchArtist(byId: artistId)
        if updated != existing {
            await postArtistMetadataNotifications(artistId: artistId, includeLibraryUpdate: false)
        }
        return updated ?? existing
    }

    // MARK: - Network Requests

    private func fetchiTunesAlbumDetails(title: String, artist: String) async -> AlbumOnlineMetadata? {
        let term = artist.isEmpty ? title : "\(title) \(artist)"
        var components = URLComponents(string: "https://itunes.apple.com/search")
        components?.queryItems = [
            URLQueryItem(name: "term", value: term),
            URLQueryItem(name: "entity", value: "album"),
            URLQueryItem(name: "limit", value: "5")
        ]
        guard let url = components?.url else { return nil }
        var request = makeRequest(url: url, includeUserAgent: false)
        request.timeoutInterval = 6
        guard let data = await fetchData(for: request) else { return nil }
        return Self.parseiTunesAlbumJSON(data, targetTitle: title, targetArtist: artist)
    }

    private func fetchAlbumWikipediaSummary(title: String, artist: String, year: Int?) async -> String? {
        let candidateTitles: [String] = [
            "\(title) (album)",
            artist.isEmpty ? nil : "\(title) (\(artist) album)",
            title
        ].compactMap { $0 }

        var tried = Set<String>()
        for candidate in candidateTitles {
            if Task.isCancelled { return nil }
            let key = candidate.lowercased()
            guard tried.insert(key).inserted else { continue }
            if let summary = await fetchAlbumSummaryByTitle(candidate, targetTitle: title, targetArtist: artist, year: year) {
                return summary
            }
        }
        return nil
    }

    private func fetchAlbumSummaryByTitle(
        _ wikiTitle: String,
        targetTitle: String,
        targetArtist: String,
        year: Int?
    ) async -> String? {
        let underscored = wikiTitle
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "_")
        guard !underscored.isEmpty else { return nil }

        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        guard let encoded = underscored.addingPercentEncoding(withAllowedCharacters: allowed),
              let url = URL(string: "https://en.wikipedia.org/api/rest_v1/page/summary/\(encoded)") else {
            return nil
        }

        var request = makeRequest(url: url, includeUserAgent: true)
        request.timeoutInterval = 6
        guard let data = await fetchData(for: request) else { return nil }
        let parsed = Self.parseWikipediaSummary(
            from: data,
            targetArtist: targetArtist,
            requireMusicSignal: true
        )
        guard let bio = parsed.bio else { return nil }

        let combinedLower = "\(parsed.description ?? "") \(bio)".lowercased()
        let hasAlbumHint = combinedLower.contains("album")
            || combinedLower.contains("soundtrack")
            || combinedLower.contains("extended play")
            || combinedLower.contains("ep by")
            || combinedLower.contains("mixtape")
        guard hasAlbumHint else { return nil }

        let normTargetTitle = Self.normalizeAlbumTitle(targetTitle)
        if !normTargetTitle.isEmpty && !combinedLower.contains(normTargetTitle) {
            // Check raw lowercase title if punctuation differs significantly.
            if !combinedLower.contains(targetTitle.lowercased()) {
                return nil
            }
        }

        if !targetArtist.isEmpty {
            let normArtist = Self.normalizeArtistName(targetArtist)
            let normCombined = Self.normalizeArtistName(combinedLower)
            if !normArtist.isEmpty && !normCombined.contains(normArtist) {
                if let year, !combinedLower.contains("\(year)") {
                    return nil
                }
            }
        }

        return bio
    }

    private func makeRequest(url: URL, includeUserAgent: Bool) -> URLRequest {
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if includeUserAgent {
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        }
        return request
    }

    private func fetchData(for request: URLRequest) async -> Data? {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  !data.isEmpty else {
                return nil
            }
            return data
        } catch {
            return nil
        }
    }

    private func fetchDeezerArtistPhotoURL(artistName: String) async -> String? {
        var components = URLComponents(string: "https://api.deezer.com/search/artist")
        components?.queryItems = [
            URLQueryItem(name: "q", value: artistName),
            URLQueryItem(name: "limit", value: "5")
        ]
        guard let url = components?.url else { return nil }
        let request = makeRequest(url: url, includeUserAgent: false)
        guard let data = await fetchData(for: request) else { return nil }
        return Self.parseDeezerBestArtistPhotoURL(from: data, targetArtist: artistName)
    }

    private func waitForMusicBrainzRateLimit() async {
        let now = DispatchTime.now().uptimeNanoseconds
        let scheduled = max(now, nextMusicBrainzAllowedUptimeNs)
        nextMusicBrainzAllowedUptimeNs = scheduled + musicBrainzMinIntervalNs
        if scheduled > now {
            try? await Task.sleep(nanoseconds: scheduled - now)
        }
    }

    private func fetchMusicBrainzDetails(artistName: String) async -> MusicBrainzParsedDetails {
        await waitForMusicBrainzRateLimit()
        if Task.isCancelled { return .empty }

        let escaped = artistName
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        var components = URLComponents(string: "https://musicbrainz.org/ws/2/artist/")
        components?.queryItems = [
            URLQueryItem(name: "query", value: "artist:\"\(escaped)\""),
            URLQueryItem(name: "fmt", value: "json"),
            URLQueryItem(name: "limit", value: "3")
        ]
        guard let url = components?.url else { return .empty }
        let request = makeRequest(url: url, includeUserAgent: true)
        guard let data = await fetchData(for: request) else { return .empty }
        return Self.parseMusicBrainzDetailsInternal(from: data, targetArtist: artistName)
    }

    private func fetchMusicBrainzArtistByMBID(_ mbid: String, targetArtist: String) async -> MusicBrainzParsedDetails? {
        let cleanMBID = mbid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanMBID.isEmpty else { return nil }

        await waitForMusicBrainzRateLimit()
        if Task.isCancelled { return nil }

        var components = URLComponents(string: "https://musicbrainz.org/ws/2/artist/\(cleanMBID)")
        components?.queryItems = [
            URLQueryItem(name: "inc", value: "url-rels+genres+tags"),
            URLQueryItem(name: "fmt", value: "json")
        ]
        guard let url = components?.url else { return nil }
        let request = makeRequest(url: url, includeUserAgent: true)
        guard let data = await fetchData(for: request) else { return nil }
        return Self.parseMusicBrainzDetailsInternal(from: data, targetArtist: targetArtist)
    }

    private func fetchEnglishWikipediaTitle(wikidataID: String) async -> String? {
        let cleanID = wikidataID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty else { return nil }

        var components = URLComponents(string: "https://www.wikidata.org/w/api.php")
        components?.queryItems = [
            URLQueryItem(name: "action", value: "wbgetentities"),
            URLQueryItem(name: "ids", value: cleanID),
            URLQueryItem(name: "props", value: "sitelinks"),
            URLQueryItem(name: "sitefilter", value: "enwiki"),
            URLQueryItem(name: "format", value: "json")
        ]
        guard let url = components?.url else { return nil }
        let request = makeRequest(url: url, includeUserAgent: true)
        guard let data = await fetchData(for: request),
              let decoded = try? JSONDecoder().decode(WikidataEntitiesResponse.self, from: data),
              let title = decoded.entities?[cleanID]?.sitelinks?["enwiki"]?.title else {
            return nil
        }
        return Self.cleanedNonEmpty(title)
    }

    private func fetchWikipediaSummary(
        title: String,
        targetArtist: String,
        requireMusicSignal: Bool
    ) async -> (bio: String?, description: String?, imageURL: String?)? {
        let underscored = title
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "_")
        guard !underscored.isEmpty else { return nil }

        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        guard let encodedTitle = underscored.addingPercentEncoding(withAllowedCharacters: allowed),
              let url = URL(string: "https://en.wikipedia.org/api/rest_v1/page/summary/\(encodedTitle)") else {
            return nil
        }

        let request = makeRequest(url: url, includeUserAgent: true)
        guard let data = await fetchData(for: request) else { return nil }
        let parsed = Self.parseWikipediaSummary(
            from: data,
            targetArtist: targetArtist,
            requireMusicSignal: requireMusicSignal
        )
        if parsed.bio == nil && parsed.description == nil {
            return nil
        }
        return parsed
    }

    private func searchAndFetchWikipediaSummary(
        artistName: String
    ) async -> (bio: String?, description: String?, imageURL: String?)? {
        let queries = [
            artistName,
            "\"\(artistName)\" musician OR band OR singer"
        ]

        var triedTitles = Set<String>()

        for query in queries {
            if Task.isCancelled { return nil }
            let candidates = await fetchMediaWikiSearchTitles(query: query, targetArtist: artistName)
            for candidateTitle in candidates.prefix(3) {
                let normalizedTitle = candidateTitle.lowercased()
                guard triedTitles.insert(normalizedTitle).inserted else { continue }
                if let summary = await fetchWikipediaSummary(
                    title: candidateTitle,
                    targetArtist: artistName,
                    requireMusicSignal: true
                ) {
                    return summary
                }
            }
        }
        return nil
    }

    private func fetchMediaWikiSearchTitles(query: String, targetArtist: String) async -> [String] {
        var components = URLComponents(string: "https://en.wikipedia.org/w/api.php")
        components?.queryItems = [
            URLQueryItem(name: "action", value: "query"),
            URLQueryItem(name: "list", value: "search"),
            URLQueryItem(name: "srsearch", value: query),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "srlimit", value: "5")
        ]
        guard let url = components?.url else { return [] }
        let request = makeRequest(url: url, includeUserAgent: true)
        guard let data = await fetchData(for: request),
              let response = try? JSONDecoder().decode(MediaWikiSearchResponse.self, from: data),
              let items = response.query?.search,
              !items.isEmpty else {
            return []
        }

        let normTarget = Self.normalizeArtistName(targetArtist)
        let scored = items.enumerated().map { index, item -> (title: String, score: Int, index: Int) in
            let title = item.title
            let lowerTitle = title.lowercased()
            let normTitle = Self.normalizeArtistName(title)
            var score = 0

            if normTitle == normTarget {
                score += 100
            } else if normTitle.hasPrefix(normTarget + " ") {
                score += 60
            } else if normTitle.contains(normTarget) {
                score += 30
            }

            let musicTitleHints = ["(band)", "(musician)", "(singer)", "(rapper)", "(composer)", "(dj)", "(duo)", "(group)", "(music)"]
            if musicTitleHints.contains(where: { lowerTitle.contains($0) }) {
                score += 80
            }
            if let snippet = item.snippet, Self.containsMusicSignal(snippet) {
                score += 40
            }
            return (title: title, score: score, index: index)
        }

        return scored
            .sorted {
                if $0.score != $1.score { return $0.score > $1.score }
                return $0.index < $1.index
            }
            .map(\.title)
    }

    private func downloadAndCachePortrait(from urlString: String) async -> String? {
        guard let url = URL(string: urlString),
              let cacheDir = ImageDownsampler.artworkCacheDirectory() else {
            return nil
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("image/*", forHTTPHeaderField: "Accept")

        guard let data = await fetchData(for: request) else { return nil }
        return ImageDownsampler.downsampleAndCache(
            artworkData: data,
            cacheDirectory: cacheDir,
            filenamePrefix: "artist_"
        )
    }

    private func extractAndCacheTrackFallbackPhoto(fromFilePath filePath: String) async -> String? {
        guard let cacheDir = ImageDownsampler.artworkCacheDirectory(),
              let artworkData = await Self.extractEmbeddedArtworkData(fromFilePath: filePath),
              !artworkData.isEmpty else {
            return nil
        }
        return ImageDownsampler.downsampleAndCache(
            artworkData: artworkData,
            cacheDirectory: cacheDir,
            filenamePrefix: "artist_"
        )
    }

    private nonisolated static func extractTagLibArtworkData(from url: URL) -> Data? {
        var meta = ExtractedTrackMetadata()
        let tagLibSuccess = url.path.withCString { cPath in
            ExtractFLACMetadata(cPath, &meta)
        }
        defer { ExtractedMetadata_FreeArtwork(&meta) }

        if tagLibSuccess, let artworkPtr = meta.artworkData, meta.artworkSize > 0 {
            return Data(bytes: artworkPtr, count: meta.artworkSize)
        }
        return nil
    }

    private nonisolated static func extractEmbeddedArtworkData(fromFilePath filePath: String) async -> Data? {
        let url = URL(fileURLWithPath: filePath)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }

        // 1. TagLib extraction (supports FLAC, MP3, MP4/M4A/ALAC, WAV, AIFF)
        if let tagLibArtwork = extractTagLibArtworkData(from: url) {
            return tagLibArtwork
        }

        // 2. AVURLAsset fallback
        let asset = AVURLAsset(url: url)
        let commonItems = (try? await asset.load(.commonMetadata)) ?? []
        let allItems = (try? await asset.load(.metadata)) ?? []
        for item in commonItems + allItems {
            guard let identifier = item.identifier else { continue }
            switch identifier {
            case .commonIdentifierArtwork, .iTunesMetadataCoverArt, .id3MetadataAttachedPicture:
                if let data = try? await item.load(.dataValue), !data.isEmpty {
                    return data
                }
                if let data = (try? await item.load(.value)) as? Data, !data.isEmpty {
                    return data
                }
            default:
                break
            }
        }
        return nil
    }

    // MARK: - Helpers & Notifications

    private func photoFileExists(_ relativePath: String?) -> Bool {
        guard let relativePath = Self.cleanedNonEmpty(relativePath),
              let cacheDir = ImageDownsampler.artworkCacheDirectory() else {
            return false
        }
        return FileManager.default.fileExists(atPath: cacheDir.appendingPathComponent(relativePath).path)
    }

    private func postArtistMetadataNotifications(artistId: Int64?, includeLibraryUpdate: Bool) async {
        await MainActor.run {
            let userInfo: [AnyHashable: Any]? = artistId.map { ["artistId": $0] }
            NotificationCenter.default.post(name: .artistMetadataDidUpdate, object: nil, userInfo: userInfo)
            if includeLibraryUpdate {
                NotificationCenter.default.post(name: .libraryDidUpdate, object: nil)
            }
        }
    }

    // MARK: - Private Parsing Helpers

    private struct MusicBrainzParsedDetails {
        let mbid: String?
        let artistType: String?
        let origin: String?
        let activeYears: String?
        let genres: String?
        let wikipediaTitle: String?
        let wikidataID: String?

        static let empty = MusicBrainzParsedDetails(
            mbid: nil,
            artistType: nil,
            origin: nil,
            activeYears: nil,
            genres: nil,
            wikipediaTitle: nil,
            wikidataID: nil
        )
    }

    private nonisolated static func parseMusicBrainzDetailsInternal(
        from data: Data,
        targetArtist: String
    ) -> MusicBrainzParsedDetails {
        let decoder = JSONDecoder()
        let selectedArtist: MusicBrainzArtist?

        if let searchResp = try? decoder.decode(MusicBrainzSearchResponse.self, from: data),
           let candidates = searchResp.artists {
            selectedArtist = bestMusicBrainzArtist(from: candidates, targetArtist: targetArtist)
        } else if let singleArtist = try? decoder.decode(MusicBrainzArtist.self, from: data) {
            if let name = cleanedNonEmpty(singleArtist.name),
               targetArtist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || artistNameMatchTier(name, targetArtist) > 0 {
                selectedArtist = singleArtist
            } else {
                selectedArtist = nil
            }
        } else {
            selectedArtist = nil
        }

        guard let artist = selectedArtist else { return .empty }

        let artistType = cleanedNonEmpty(artist.type)

        let beginArea = cleanedNonEmpty(artist.beginArea?.name)
        let areaName = cleanedNonEmpty(artist.area?.name)
        let countryCode = cleanedNonEmpty(artist.country)
        let origin: String?
        if let beginArea, let areaName {
            if beginArea.caseInsensitiveCompare(areaName) == .orderedSame {
                origin = areaName
            } else {
                origin = "\(beginArea), \(areaName)"
            }
        } else if let areaName {
            origin = areaName
        } else if let beginArea {
            origin = beginArea
        } else {
            origin = countryCode
        }

        let beginYear = extractFourDigitYear(artist.lifeSpan?.begin)
        let endYear = extractFourDigitYear(artist.lifeSpan?.end)
        let ended = artist.lifeSpan?.ended ?? false
        let activeYears: String?
        if let beginYear, let endYear {
            activeYears = "\(beginYear)–\(endYear)"
        } else if let beginYear {
            activeYears = ended ? beginYear : "\(beginYear)–present"
        } else if let endYear {
            activeYears = endYear
        } else {
            activeYears = nil
        }

        let genres = formatMusicBrainzGenres(genres: artist.genres, tags: artist.tags)
        let (wikipediaTitle, wikidataID) = extractWikiRelations(from: artist.relations)

        return MusicBrainzParsedDetails(
            mbid: cleanedNonEmpty(artist.id),
            artistType: artistType,
            origin: origin,
            activeYears: activeYears,
            genres: genres,
            wikipediaTitle: wikipediaTitle,
            wikidataID: wikidataID
        )
    }

    private nonisolated static func bestMusicBrainzArtist(
        from candidates: [MusicBrainzArtist],
        targetArtist: String
    ) -> MusicBrainzArtist? {
        var best: (artist: MusicBrainzArtist, tier: Int, score: Int, bonus: Int)?
        for artist in candidates {
            guard let name = cleanedNonEmpty(artist.name) else { continue }
            let tier = artistNameMatchTier(name, targetArtist)
            guard tier > 0 else { continue }
            let score = artist.score ?? 0
            let hasDetails = (artist.relations?.isEmpty == false ? 2 : 0) + (artist.type != nil ? 1 : 0)
            if let current = best {
                if (tier, score, hasDetails) > (current.tier, current.score, current.bonus) {
                    best = (artist, tier, score, hasDetails)
                }
            } else {
                best = (artist, tier, score, hasDetails)
            }
        }
        return best?.artist
    }

    private nonisolated static func formatMusicBrainzGenres(
        genres: [MusicBrainzTag]?,
        tags: [MusicBrainzTag]?
    ) -> String? {
        let ignoredTags: Set<String> = ["seen live", "fixme", "check", "under 2000 listeners"]
        var countsByLowerName: [String: (display: String, count: Int, order: Int)] = [:]
        var index = 0

        for item in (genres ?? []) + (tags ?? []) {
            guard let raw = cleanedNonEmpty(item.name) else { continue }
            let lower = raw.lowercased()
            guard !ignoredTags.contains(lower) else { continue }
            let count = item.count ?? 1
            if let existing = countsByLowerName[lower] {
                if count > existing.count {
                    countsByLowerName[lower] = (raw, count, existing.order)
                }
            } else {
                countsByLowerName[lower] = (raw, count, index)
                index += 1
            }
        }

        guard !countsByLowerName.isEmpty else { return nil }

        let top = countsByLowerName.values
            .sorted {
                if $0.count != $1.count { return $0.count > $1.count }
                return $0.order < $1.order
            }
            .prefix(4)
            .map { formatGenreDisplay($0.display) }

        return top.isEmpty ? nil : top.joined(separator: ", ")
    }

    private nonisolated static func formatGenreDisplay(_ raw: String) -> String {
        raw.split(separator: " ").map { word -> String in
            let str = String(word)
            if str.count > 1 && str == str.uppercased() && str.rangeOfCharacter(from: .letters) != nil {
                return str
            }
            return str.localizedCapitalized
        }.joined(separator: " ")
    }

    private nonisolated static func extractWikiRelations(
        from relations: [MusicBrainzRelation]?
    ) -> (wikipediaTitle: String?, wikidataID: String?) {
        guard let relations, !relations.isEmpty else { return (nil, nil) }

        var englishWikiTitle: String?
        var fallbackWikiTitle: String?
        var wikidataID: String?

        for rel in relations {
            guard let resource = cleanedNonEmpty(rel.url?.resource) else { continue }
            let typeLower = rel.type?.lowercased() ?? ""
            let resourceLower = resource.lowercased()

            if typeLower == "wikipedia" || resourceLower.contains("wikipedia.org/wiki/") {
                if let extracted = extractWikipediaTitle(fromURLString: resource) {
                    if resourceLower.contains("//en.wikipedia.org/") {
                        englishWikiTitle = englishWikiTitle ?? extracted
                    } else {
                        fallbackWikiTitle = fallbackWikiTitle ?? extracted
                    }
                }
            } else if typeLower == "wikidata" || resourceLower.contains("wikidata.org/wiki/") {
                if let extracted = extractWikidataID(fromURLString: resource) {
                    wikidataID = wikidataID ?? extracted
                }
            }
        }

        return (englishWikiTitle ?? fallbackWikiTitle, wikidataID)
    }

    private nonisolated static func extractWikipediaTitle(fromURLString urlString: String) -> String? {
        guard let range = urlString.range(of: "/wiki/") else { return nil }
        var rawPath = String(urlString[range.upperBound...])
        if let hashIndex = rawPath.firstIndex(of: "#") {
            rawPath = String(rawPath[..<hashIndex])
        }
        if let queryIndex = rawPath.firstIndex(of: "?") {
            rawPath = String(rawPath[..<queryIndex])
        }
        let decoded = (rawPath.removingPercentEncoding ?? rawPath)
            .replacingOccurrences(of: "_", with: " ")
        return cleanedNonEmpty(decoded)
    }

    private nonisolated static func extractWikidataID(fromURLString urlString: String) -> String? {
        guard let url = URL(string: urlString) else { return nil }
        let last = url.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        return last.isEmpty ? nil : last
    }

    private nonisolated static func extractFourDigitYear(_ raw: String?) -> String? {
        guard let trimmed = cleanedNonEmpty(raw) else { return nil }
        let prefix = String(trimmed.prefix(4))
        guard prefix.count == 4, prefix.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return nil
        }
        return prefix
    }

    private nonisolated static func validWikimediaImageURL(_ raw: String?) -> String? {
        guard let trimmed = cleanedNonEmpty(raw),
              let url = URL(string: trimmed) else {
            return nil
        }
        if url.pathExtension.lowercased() == "svg" {
            return nil
        }
        return trimmed
    }

    private nonisolated static func artistNameMatchTier(_ candidate: String, _ target: String) -> Int {
        let candTrim = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        let targTrim = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candTrim.isEmpty, !targTrim.isEmpty else { return 0 }

        if candTrim.caseInsensitiveCompare(targTrim) == .orderedSame {
            return 4
        }

        let normCand = normalizeArtistName(candTrim)
        let normTarg = normalizeArtistName(targTrim)
        if normCand == normTarg {
            return 3
        }

        let spacelessCand = normCand.replacingOccurrences(of: " ", with: "")
        let spacelessTarg = normTarg.replacingOccurrences(of: " ", with: "")
        if !spacelessCand.isEmpty && spacelessCand == spacelessTarg {
            return 3
        }

        let stripThe: (String) -> String = { value in
            if value.hasPrefix("the ") && value.count > 4 {
                return String(value.dropFirst(4))
            }
            return value
        }
        let candNoThe = stripThe(normCand)
        let targNoThe = stripThe(normTarg)
        if !candNoThe.isEmpty && candNoThe == targNoThe {
            return 2
        }

        return 0
    }

    private nonisolated static func containsMusicSignal(_ text: String) -> Bool {
        let lower = text
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()

        let musicPhrases = [
            "record label",
            "hip hop",
            "hip-hop",
            "recording artist",
            "playback singer",
            "music group",
            "musical duo",
            "electronic duo",
            "rock band",
            "pop group",
            "r&b",
            "disc jockey",
            "synth-pop",
            "k-pop"
        ]
        if musicPhrases.contains(where: { lower.contains($0) }) {
            return true
        }

        let tokens = Set(
            lower.components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
        )
        let musicTokens: Set<String> = [
            "music", "musical", "musician", "musicians",
            "singer", "singers", "songwriter", "songwriters",
            "rapper", "rappers", "dj", "composer", "composers",
            "conductor", "vocalist", "guitarist", "pianist",
            "drummer", "bassist", "violinist", "instrumentalist",
            "band", "bands", "orchestra", "choir", "ensemble",
            "album", "albums", "discography", "soundtrack",
            "grammy", "billboard", "symphony", "concerto",
            "rock", "pop", "jazz", "metal", "punk", "folk",
            "blues", "reggae", "techno", "edm", "soul", "bollywood"
        ]
        return !tokens.isDisjoint(with: musicTokens)
    }

    private nonisolated static func normalizeAlbumTitle(_ title: String) -> String {
        var working = title
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()

        // Strip common trailing edition/soundtrack parentheticals for resilient matching.
        let patterns = [
            "\\s*\\([^)]*(deluxe|expanded|remaster|edition|version|soundtrack|bonus|mono|stereo|atmos|anniversary|special|explicit|clean)[^)]*\\)$",
            "\\s*\\[[^\\]]*(deluxe|expanded|remaster|edition|version|soundtrack|bonus|mono|stereo|atmos|anniversary|special|explicit|clean)[^\\]]*\\]$"
        ]
        for pattern in patterns {
            working = working.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }

        return normalizeArtistName(working)
    }

    private nonisolated static func albumTitleMatchScore(
        _ candidate: String,
        targetTitle: String,
        normalizedTarget: String
    ) -> Int {
        let candTrim = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        let targTrim = targetTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candTrim.isEmpty, !targTrim.isEmpty else { return 0 }

        if candTrim.caseInsensitiveCompare(targTrim) == .orderedSame {
            return 4
        }

        let normCand = normalizeAlbumTitle(candTrim)
        if !normalizedTarget.isEmpty && normCand == normalizedTarget {
            return 3
        }

        if !normalizedTarget.isEmpty && (normCand.hasPrefix(normalizedTarget + " ") || normalizedTarget.hasPrefix(normCand + " ")) {
            return 2
        }

        return 0
    }

    private nonisolated static func formatReleaseDate(_ raw: String?) -> String? {
        guard let trimmed = cleanedNonEmpty(raw) else { return nil }
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoStd = ISO8601DateFormatter()
        isoStd.formatOptions = [.withInternetDateTime]
        let dayFmt = DateFormatter()
        dayFmt.locale = Locale(identifier: "en_US_POSIX")
        dayFmt.timeZone = TimeZone(secondsFromGMT: 0)
        dayFmt.dateFormat = "yyyy-MM-dd"

        guard let date = isoFrac.date(from: trimmed)
            ?? isoStd.date(from: trimmed)
            ?? dayFmt.date(from: String(trimmed.prefix(10))) else {
            return trimmed
        }

        let outFmt = DateFormatter()
        outFmt.locale = Locale(identifier: "en_US_POSIX")
        outFmt.timeZone = TimeZone(secondsFromGMT: 0)
        outFmt.dateFormat = "MMMM d, yyyy"
        return outFmt.string(from: date)
    }

    private nonisolated static func cleanedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    // MARK: - Codable Payloads

    private struct iTunesAlbumSearchResponse: Decodable {
        let results: [iTunesAlbumItem]?
    }

    private struct iTunesAlbumItem: Decodable {
        let collectionName: String?
        let artistName: String?
        let releaseDate: String?
        let copyright: String?
        let primaryGenreName: String?
    }

    private struct DeezerSearchResponse: Decodable {
        let data: [DeezerArtist]?
    }

    private struct DeezerArtist: Decodable {
        let name: String?
        let pictureXL: String?
        let pictureBig: String?
        let pictureMedium: String?
        let nbAlbum: Int?
        let nbFan: Int?

        enum CodingKeys: String, CodingKey {
            case name
            case pictureXL = "picture_xl"
            case pictureBig = "picture_big"
            case pictureMedium = "picture_medium"
            case nbAlbum = "nb_album"
            case nbFan = "nb_fan"
        }
    }

    private struct MusicBrainzSearchResponse: Decodable {
        let artists: [MusicBrainzArtist]?
    }

    private struct MusicBrainzArtist: Decodable {
        let id: String?
        let name: String?
        let type: String?
        let score: Int?
        let country: String?
        let area: MusicBrainzArea?
        let beginArea: MusicBrainzArea?
        let lifeSpan: MusicBrainzLifeSpan?
        let tags: [MusicBrainzTag]?
        let genres: [MusicBrainzTag]?
        let relations: [MusicBrainzRelation]?

        enum CodingKeys: String, CodingKey {
            case id, name, type, score, country, area, tags, genres, relations
            case beginArea = "begin-area"
            case lifeSpan = "life-span"
        }
    }

    private struct MusicBrainzArea: Decodable {
        let name: String?
    }

    private struct MusicBrainzLifeSpan: Decodable {
        let begin: String?
        let end: String?
        let ended: Bool?
    }

    private struct MusicBrainzTag: Decodable {
        let name: String?
        let count: Int?
    }

    private struct MusicBrainzRelation: Decodable {
        let type: String?
        let url: MusicBrainzRelationURL?
    }

    private struct MusicBrainzRelationURL: Decodable {
        let resource: String?
    }

    private struct WikipediaSummaryResponse: Decodable {
        let type: String?
        let title: String?
        let description: String?
        let extract: String?
        let originalimage: WikipediaImage?
        let thumbnail: WikipediaImage?
    }

    private struct WikipediaImage: Decodable {
        let source: String?
    }

    private struct MediaWikiSearchResponse: Decodable {
        let query: MediaWikiSearchQuery?
    }

    private struct MediaWikiSearchQuery: Decodable {
        let search: [MediaWikiSearchItem]?
    }

    private struct MediaWikiSearchItem: Decodable {
        let title: String
        let snippet: String?
    }

    private struct WikidataEntitiesResponse: Decodable {
        let entities: [String: WikidataEntity]?
    }

    private struct WikidataEntity: Decodable {
        let sitelinks: [String: WikidataSitelink]?
    }

    private struct WikidataSitelink: Decodable {
        let title: String?
    }
}
