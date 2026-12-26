// PlaylistPortability.swift
// ytsplayer
//
// M3U / M3U8 / PLS playlist export and import helpers.

import Foundation
import GRDB

struct PlaylistImportResult: Equatable {
    let playlistId: Int64
    let playlistName: String
    let matchedCount: Int
    let importedCount: Int
    let missingPaths: [String]
}

enum PlaylistPortabilityError: LocalizedError {
    case unreadableFile(URL)
    case unsupportedFormat(String)

    var errorDescription: String? {
        switch self {
        case .unreadableFile(let url):
            return "Could not read playlist file at \(url.lastPathComponent)."
        case .unsupportedFormat(let ext):
            return "Unsupported playlist format: .\(ext)"
        }
    }
}

enum PlaylistPortability {

    static let supportedPlaylistExtensions: Set<String> = ["m3u", "m3u8", "pls"]

    /// Exports tracks to an Extended M3U8 UTF-8 playlist file.
    static func exportM3U8(
        name: String,
        tracks: [TrackViewModel],
        to destinationURL: URL,
        useRelativePaths: Bool = false
    ) throws {
        let baseDir = destinationURL.deletingLastPathComponent()
        var lines: [String] = ["#EXTM3U"]
        lines.reserveCapacity(1 + tracks.count * 2)

        for track in tracks {
            let secondsInt = max(0, Int(track.duration.rounded()))
            let cleanTitle = sanitizeSingleLine(track.title)
            let artistText = sanitizeSingleLine(track.artistName ?? "")
            let displayTitle = artistText.isEmpty ? cleanTitle : "\(artistText) - \(cleanTitle)"

            lines.append("#EXTINF:\(secondsInt),\(displayTitle)")

            if track.isCloudTrack || CloudMediaURI.isCloudURI(track.filePath) {
                lines.append(track.filePath)
            } else if useRelativePaths {
                let targetURL = URL(fileURLWithPath: track.filePath)
                lines.append(relativePath(from: baseDir, to: targetURL))
            } else {
                lines.append(track.filePath)
            }
        }

        let content = lines.joined(separator: "\n") + "\n"
        try content.write(to: destinationURL, atomically: true, encoding: .utf8)
    }

    /// Imports an .m3u, .m3u8, or .pls playlist into the library database,
    /// matching existing tracks first and indexing unindexed audio files on disk.
    static func importPlaylist(
        from url: URL,
        playlistName: String? = nil,
        into db: DatabasePool = AppDatabase.shared,
        scanner: LibraryScanner = .shared
    ) async throws -> PlaylistImportResult {
        let didAccessSecurityScope = url.startAccessingSecurityScopedResource()
        defer {
            if didAccessSecurityScope {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let ext = url.pathExtension.lowercased()
        guard supportedPlaylistExtensions.contains(ext) else {
            throw PlaylistPortabilityError.unsupportedFormat(ext)
        }

        let data = try Data(contentsOf: url)
        guard let rawContent = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .utf16)
            ?? String(data: data, encoding: .isoLatin1) else {
            throw PlaylistPortabilityError.unreadableFile(url)
        }

        let parsed = parseEntries(from: rawContent, fileExtension: ext)
        let explicitName = playlistName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackName = url.deletingPathExtension().lastPathComponent
        let resolvedName: String
        if let explicitName, !explicitName.isEmpty {
            resolvedName = explicitName
        } else if let parsedName = parsed.playlistTitle, !parsedName.isEmpty {
            resolvedName = parsedName
        } else if !fallbackName.isEmpty {
            resolvedName = fallbackName
        } else {
            resolvedName = "Imported Playlist"
        }

        let playlistDir = url.deletingLastPathComponent()
        let fm = FileManager.default

        enum ResolvedEntry {
            case matched(trackId: Int64)
            case needsImport(url: URL, rawEntry: String)
            case missing(path: String)
        }

        var entries: [ResolvedEntry] = []
        entries.reserveCapacity(parsed.entries.count)
        var urlsToImport: [URL] = []
        var seenImportPaths = Set<String>()

        for rawEntry in parsed.entries {
            let trimmedEntry = rawEntry.trimmingCharacters(in: .whitespacesAndNewlines)
            if CloudMediaURI.isCloudURI(trimmedEntry) || trimmedEntry.lowercased().hasPrefix("ymcloud://") {
                if let cloudTrackId = try lookupCloudTrackId(trimmedEntry, in: db) {
                    entries.append(.matched(trackId: cloudTrackId))
                } else {
                    entries.append(.missing(path: trimmedEntry))
                }
                continue
            }

            guard let resolvedURL = resolveEntryURL(rawEntry, relativeTo: playlistDir) else {
                entries.append(.missing(path: rawEntry))
                continue
            }

            if let existingId = try lookupTrackId(for: resolvedURL, in: db) {
                entries.append(.matched(trackId: existingId))
                continue
            }

            let candidateURL = existingDiskAudioURL(for: resolvedURL, fileManager: fm)
            if let audioURL = candidateURL {
                entries.append(.needsImport(url: audioURL, rawEntry: resolvedURL.path))
                if seenImportPaths.insert(audioURL.path).inserted {
                    urlsToImport.append(audioURL)
                }
            } else {
                entries.append(.missing(path: resolvedURL.path))
            }
        }

        if !urlsToImport.isEmpty {
            let effectiveScanner: LibraryScanner
            if db !== AppDatabase.shared && scanner === LibraryScanner.shared {
                effectiveScanner = await MainActor.run { LibraryScanner(db: db) }
            } else {
                effectiveScanner = scanner
            }
            _ = try await effectiveScanner.importExternalURLsForPlaylist(urlsToImport, intoPlaylistId: -1)
        }

        var orderedTrackIds: [Int64] = []
        orderedTrackIds.reserveCapacity(entries.count)
        var matchedCount = 0
        var importedCount = 0
        var missingPaths: [String] = []

        for entry in entries {
            switch entry {
            case .matched(let trackId):
                orderedTrackIds.append(trackId)
                matchedCount += 1
            case .needsImport(let audioURL, let rawPath):
                if let importedId = try lookupTrackId(for: audioURL, in: db) {
                    orderedTrackIds.append(importedId)
                    importedCount += 1
                } else {
                    missingPaths.append(rawPath)
                }
            case .missing(let path):
                missingPaths.append(path)
            }
        }

        let playlistId = try db.createPlaylist(name: resolvedName)
        if !orderedTrackIds.isEmpty {
            try db.addTracksToPlaylist(playlistId: playlistId, trackIds: orderedTrackIds)
        }

        await MainActor.run {
            NotificationCenter.default.post(name: .libraryDidUpdate, object: nil)
        }

        return PlaylistImportResult(
            playlistId: playlistId,
            playlistName: resolvedName,
            matchedCount: matchedCount,
            importedCount: importedCount,
            missingPaths: missingPaths
        )
    }

    // MARK: - Parsing & Path Helpers

    private struct ParsedPlaylist {
        let playlistTitle: String?
        let entries: [String]
    }

    private static func parseEntries(from content: String, fileExtension: String) -> ParsedPlaylist {
        let cleaned = content.hasPrefix("\u{FEFF}") ? String(content.dropFirst()) : content
        let lines = cleaned.components(separatedBy: .newlines)

        if fileExtension == "pls" {
            var numberedFiles: [(index: Int, order: Int, path: String)] = []
            var playlistTitle: String?
            var order = 0

            for rawLine in lines {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty, !line.hasPrefix("["), !line.hasPrefix("#"), !line.hasPrefix(";") else {
                    continue
                }
                guard let eqIdx = line.firstIndex(of: "=") else { continue }
                let key = line[..<eqIdx].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: eqIdx)...].trimmingCharacters(in: .whitespaces)
                guard !value.isEmpty else { continue }

                if key.hasPrefix("file"), let idx = Int(key.dropFirst(4)) {
                    numberedFiles.append((index: idx, order: order, path: value))
                    order += 1
                } else if key == "playlistname" && playlistTitle == nil {
                    playlistTitle = value
                }
            }

            numberedFiles.sort {
                if $0.index != $1.index { return $0.index < $1.index }
                return $0.order < $1.order
            }
            return ParsedPlaylist(playlistTitle: playlistTitle, entries: numberedFiles.map(\.path))
        }

        var entries: [String] = []
        var playlistTitle: String?

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }

            if line.hasPrefix("#") {
                if line.uppercased().hasPrefix("#PLAYLIST:") {
                    let title = String(line.dropFirst("#PLAYLIST:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !title.isEmpty && playlistTitle == nil {
                        playlistTitle = title
                    }
                }
                continue
            }

            entries.append(line)
        }

        return ParsedPlaylist(playlistTitle: playlistTitle, entries: entries)
    }

    private static func resolveEntryURL(_ rawEntry: String, relativeTo playlistDir: URL) -> URL? {
        let trimmed = rawEntry.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if CloudMediaURI.isCloudURI(trimmed) || trimmed.lowercased().hasPrefix("ymcloud://") {
            return nil
        }

        if trimmed.lowercased().hasPrefix("file://") {
            if let parsed = URL(string: trimmed), parsed.isFileURL {
                return parsed.standardizedFileURL
            }
            var stripped = String(trimmed.dropFirst("file://".count))
            if stripped.lowercased().hasPrefix("localhost/") {
                stripped = String(stripped.dropFirst("localhost".count))
            }
            let decoded = stripped.removingPercentEncoding ?? stripped
            guard !decoded.isEmpty else { return nil }
            return URL(fileURLWithPath: decoded).standardizedFileURL
        }

        let fm = FileManager.default
        let directURL = buildFileURL(path: trimmed, relativeTo: playlistDir)
        if fm.fileExists(atPath: directURL.path) {
            return directURL
        }

        if trimmed.contains("%"), let decoded = trimmed.removingPercentEncoding, decoded != trimmed {
            let decodedURL = buildFileURL(path: decoded, relativeTo: playlistDir)
            if fm.fileExists(atPath: decodedURL.path) {
                return decodedURL
            }
        }

        return directURL
    }

    private static func buildFileURL(path: String, relativeTo baseDir: URL) -> URL {
        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path).standardizedFileURL
        }
        if path.hasPrefix("~") {
            let expanded = (path as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded).standardizedFileURL
        }
        return URL(fileURLWithPath: path, relativeTo: baseDir).standardizedFileURL
    }

    private static func lookupCloudTrackId(_ virtualPath: String, in db: DatabasePool) throws -> Int64? {
        var candidates = [virtualPath]
        if virtualPath.contains("%"), let decoded = virtualPath.removingPercentEncoding, decoded != virtualPath {
            candidates.append(decoded)
        }
        return try db.read { dbConn in
            for path in candidates {
                if let trackId = try Int64.fetchOne(
                    dbConn,
                    sql: "SELECT id FROM tracks WHERE filePath = ? LIMIT 1",
                    arguments: [path]
                ) {
                    return trackId
                }
            }
            return nil
        }
    }

    private static func lookupTrackId(for url: URL, in db: DatabasePool) throws -> Int64? {
        let standardized = url.standardizedFileURL.path
        let symlinkResolved = url.resolvingSymlinksInPath().standardizedFileURL.path
        let candidates = standardized == symlinkResolved ? [standardized] : [standardized, symlinkResolved]

        return try db.read { dbConn in
            for path in candidates {
                if let trackId = try Int64.fetchOne(
                    dbConn,
                    sql: "SELECT id FROM tracks WHERE filePath = ? LIMIT 1",
                    arguments: [path]
                ) {
                    return trackId
                }
            }
            return nil
        }
    }

    private static func existingDiskAudioURL(for url: URL, fileManager: FileManager) -> URL? {
        let candidates = [url.standardizedFileURL, url.resolvingSymlinksInPath().standardizedFileURL]
        for candidate in candidates {
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: candidate.path, isDirectory: &isDir),
                  !isDir.boolValue,
                  supportedAudioExtensions.contains(candidate.pathExtension.lowercased()) else {
                continue
            }
            return candidate
        }
        return nil
    }

    private static func relativePath(from baseDir: URL, to targetURL: URL) -> String {
        let baseComponents = baseDir.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let targetComponents = targetURL.resolvingSymlinksInPath().standardizedFileURL.pathComponents

        var commonCount = 0
        let limit = min(baseComponents.count, targetComponents.count)
        while commonCount < limit && baseComponents[commonCount] == targetComponents[commonCount] {
            commonCount += 1
        }

        let upCount = max(0, baseComponents.count - commonCount)
        let relativeComponents = Array(repeating: "..", count: upCount) + Array(targetComponents.dropFirst(commonCount))
        return relativeComponents.isEmpty ? "." : relativeComponents.joined(separator: "/")
    }

    private static func sanitizeSingleLine(_ text: String) -> String {
        text.replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }
}
