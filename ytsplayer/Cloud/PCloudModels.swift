// PCloudModels.swift
// ytsplayer
//
// Self-contained models, share-link parser, and error types for the pCloud REST API.

import Foundation

/// Supported pCloud API regional clusters.
enum PCloudRegion: String, CaseIterable, Codable, Sendable {
    case us = "api.pcloud.com"
    case eu = "eapi.pcloud.com"

    /// API hostname (`api.pcloud.com` for US, `eapi.pcloud.com` for EU).
    var apiHost: String { rawValue }

    /// Web host used for OAuth 2.0 authorization and web file manager links.
    var webAuthHost: String {
        switch self {
        case .us: return "my.pcloud.com"
        case .eu: return "e.pcloud.com"
        }
    }

    /// Web host used for browser public share links.
    var pubLinkWebHost: String {
        switch self {
        case .us: return "u.pcloud.link"
        case .eu: return "e.pcloud.link"
        }
    }

    /// pCloud OAuth `locationid` integer (`1` = US, `2` = EU).
    var locationId: Int {
        switch self {
        case .us: return 1
        case .eu: return 2
        }
    }

    /// Alternate region used for cross-region `7002` public-link fallback.
    var alternate: PCloudRegion {
        switch self {
        case .us: return .eu
        case .eu: return .us
        }
    }

    /// Human-readable label for Settings UI.
    var displayName: String {
        switch self {
        case .us: return "US (my.pcloud.com)"
        case .eu: return "EU (e.pcloud.com)"
        }
    }

    /// Maps pCloud's OAuth `locationid` (`1` = US, `2` = EU). Unknown IDs default to US.
    init(locationId: Int) {
        switch locationId {
        case 2:
            self = .eu
        default:
            self = .us
        }
    }

    /// Resolves a region from any known pCloud API or web hostname.
    init?(host: String) {
        let normalized = host
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        switch normalized {
        case "api.pcloud.com", "my.pcloud.com", "u.pcloud.link", "us":
            self = .us
        case "eapi.pcloud.com", "e.pcloud.com", "e.pcloud.link", "eu":
            self = .eu
        default:
            return nil
        }
    }
}

/// Authenticated pCloud account credentials stored securely in the macOS Keychain.
struct PCloudAccountCredentials: Codable, Equatable, Sendable, Identifiable {
    let userId: String
    let email: String?
    let accessToken: String
    let apiHost: String

    var id: String { userId }

    var region: PCloudRegion {
        PCloudRegion(host: apiHost) ?? .us
    }

    init(
        userId: String,
        email: String? = nil,
        accessToken: String,
        apiHost: String
    ) {
        self.userId = userId
        self.email = email
        self.accessToken = accessToken
        self.apiHost = apiHost
    }
}

/// Authenticated user profile returned by `/userinfo`.
struct PCloudUserInfo: Equatable, Sendable {
    let userId: String
    let email: String?
    let quota: Int64?
    let usedQuota: Int64?

    init(
        userId: String,
        email: String? = nil,
        quota: Int64? = nil,
        usedQuota: Int64? = nil
    ) {
        self.userId = userId
        self.email = email
        self.quota = quota
        self.usedQuota = usedQuota
    }
}

/// A remote file or folder entry returned by `/listfolder`, `/showpublink`, or `/uploadfile`.
struct PCloudRemoteEntry: Identifiable, Equatable, Sendable {
    let fileId: String
    let folderId: String?
    let name: String
    let relativeFolderPath: String
    let isFolder: Bool
    let size: Int64
    let hash: String?
    let modifiedAt: Double?
    let contentType: String?

    var id: String {
        if isFolder {
            return "folder:\(folderId ?? fileId)"
        }
        return fileId
    }

    init(
        fileId: String,
        folderId: String?,
        name: String,
        relativeFolderPath: String,
        isFolder: Bool,
        size: Int64,
        hash: String? = nil,
        modifiedAt: Double? = nil,
        contentType: String? = nil
    ) {
        self.fileId = fileId
        self.folderId = folderId
        self.name = name
        self.relativeFolderPath = relativeFolderPath
        self.isFolder = isFolder
        self.size = size
        self.hash = hash
        self.modifiedAt = modifiedAt
        self.contentType = contentType
    }
}

/// Parsed pCloud public share link code and optional regional hint.
struct PCloudPubLinkTarget: Equatable, Sendable {
    let code: String
    let preferredRegion: PCloudRegion?
    let originalURLString: String

    init(
        code: String,
        preferredRegion: PCloudRegion? = nil,
        originalURLString: String
    ) {
        self.code = code
        self.preferredRegion = preferredRegion
        self.originalURLString = originalURLString
    }

    /// Parses pCloud share links across `u.pc.cd`, `u.pcloud.link`, `e.pcloud.link`,
    /// `my.pcloud.com`, `e.pcloud.com`, API URLs, and raw share codes.
    static func parse(_ rawInput: String) throws -> PCloudPubLinkTarget {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw PCloudAPIError.unsupportedFormat
        }

        // Normalize scheme-less pCloud URLs like "u.pc.cd/SLurtalK" or "my.pcloud.com/..."
        let urlCandidateString: String?
        if trimmed.contains("://") {
            urlCandidateString = trimmed
        } else if looksLikeDomainPath(trimmed) {
            urlCandidateString = "https://\(trimmed)"
        } else {
            urlCandidateString = nil
        }

        if let urlString = urlCandidateString {
            guard let components = URLComponents(string: urlString),
                  let host = components.host?.lowercased(),
                  !host.isEmpty else {
                throw PCloudAPIError.unsupportedFormat
            }
            return try parseURLComponents(components, host: host, originalURLString: trimmed)
        }

        // Raw share code fallback (alphanumeric, hyphens, underscores only; no whitespace or slashes).
        guard isValidRawShareCode(trimmed) else {
            throw PCloudAPIError.unsupportedFormat
        }

        return PCloudPubLinkTarget(
            code: trimmed,
            preferredRegion: nil,
            originalURLString: trimmed
        )
    }

    private static func parseURLComponents(
        _ components: URLComponents,
        host: String,
        originalURLString: String
    ) throws -> PCloudPubLinkTarget {
        // Short links: http(s)://u.pc.cd/<short> or pc.cd/<short>
        if host == "u.pc.cd" || host == "pc.cd" {
            let pathSegments = components.path
                .split(separator: "/")
                .map(String.init)
                .filter { !$0.isEmpty }
            if let shortCode = pathSegments.first, isValidRawShareCode(shortCode) {
                return PCloudPubLinkTarget(
                    code: shortCode,
                    preferredRegion: nil,
                    originalURLString: originalURLString
                )
            }
            if let queryCode = extractCode(from: components), isValidRawShareCode(queryCode) {
                return PCloudPubLinkTarget(
                    code: queryCode,
                    preferredRegion: nil,
                    originalURLString: originalURLString
                )
            }
            throw PCloudAPIError.unsupportedFormat
        }

        let region: PCloudRegion
        switch host {
        case "u.pcloud.link", "my.pcloud.com", "api.pcloud.com":
            region = .us
        case "e.pcloud.link", "e.pcloud.com", "eapi.pcloud.com":
            region = .eu
        default:
            throw PCloudAPIError.unsupportedFormat
        }

        if let code = extractCode(from: components), isValidRawShareCode(code) {
            return PCloudPubLinkTarget(
                code: code,
                preferredRegion: region,
                originalURLString: originalURLString
            )
        }

        // Also support /publink/show/<code> path style if encountered.
        let segments = components.path
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty }
        if segments.count >= 3,
           segments[0].lowercased() == "publink",
           segments[1].lowercased() == "show",
           isValidRawShareCode(segments[2]) {
            return PCloudPubLinkTarget(
                code: segments[2],
                preferredRegion: region,
                originalURLString: originalURLString
            )
        }

        throw PCloudAPIError.unsupportedFormat
    }

    private static func extractCode(from components: URLComponents) -> String? {
        if let queryCode = components.queryItems?
            .first(where: { $0.name.caseInsensitiveCompare("code") == .orderedSame })?
            .value?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !queryCode.isEmpty {
            return queryCode
        }

        guard let fragment = components.fragment, !fragment.isEmpty else {
            return nil
        }

        // Fragments look like "page=publink&code=XYZ" or "/?page=publink&code=XYZ"
        let trimmedFragment = fragment
            .trimmingCharacters(in: CharacterSet(charactersIn: "?!/"))
        if let fragmentComponents = URLComponents(string: "https://pcloud.invalid?\(trimmedFragment)"),
           let fragmentCode = fragmentComponents.queryItems?
            .first(where: { $0.name.caseInsensitiveCompare("code") == .orderedSame })?
            .value?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !fragmentCode.isEmpty {
            return fragmentCode
        }

        return nil
    }

    private static func looksLikeDomainPath(_ input: String) -> Bool {
        if input.contains("/") {
            return true
        }
        let lower = input.lowercased()
        return lower.hasPrefix("u.pc.cd")
            || lower.hasPrefix("pc.cd")
            || lower.hasPrefix("u.pcloud.link")
            || lower.hasPrefix("e.pcloud.link")
            || lower.hasPrefix("my.pcloud.com")
            || lower.hasPrefix("e.pcloud.com")
            || lower.hasPrefix("api.pcloud.com")
            || lower.hasPrefix("eapi.pcloud.com")
    }

    private static func isValidRawShareCode(_ value: String) -> Bool {
        guard value.count >= 4, value.count <= 256 else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        return value.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}

/// Temporary direct HTTPS CDN URL returned by `/getfilelink` or `/getpublinkdownload`.
struct PCloudDownloadURL: Equatable, Sendable {
    let url: URL
    let expiresAt: Date?

    init(url: URL, expiresAt: Date? = nil) {
        self.url = url
        self.expiresAt = expiresAt
    }
}

/// Typed errors surfaced by pCloud authentication, link parsing, and REST requests.
enum PCloudAPIError: LocalizedError, Equatable, Sendable {
    case missingClientID
    case authCancelled
    case invalidRedirect
    case invalidToken
    case linkNotFound
    case trafficLimitExceeded
    case unsupportedFormat
    case httpError(Int, String)
    case apiError(Int, String)

    /// Maps pCloud numeric `result` codes to strongly typed errors.
    static func fromPCloudResult(_ code: Int, message: String) -> PCloudAPIError {
        switch code {
        case 2000, 2094, 2095:
            return .invalidToken
        case 7002:
            return .linkNotFound
        case 7005:
            return .trafficLimitExceeded
        default:
            return .apiError(code, message)
        }
    }

    var errorDescription: String? {
        switch self {
        case .missingClientID:
            return "pCloud OAuth Client ID is not configured. Add a Client ID in Settings → Cloud Sources or Info.plist."
        case .authCancelled:
            return "pCloud sign-in was cancelled."
        case .invalidRedirect:
            return "pCloud OAuth redirect was missing a valid access token."
        case .invalidToken:
            return "pCloud session token is invalid or expired. Please sign in again."
        case .linkNotFound:
            return "pCloud share link was not found or has been removed (error 7002)."
        case .trafficLimitExceeded:
            return "pCloud shared link monthly traffic limit reached (error 7005). Try again later or connect via OAuth."
        case .unsupportedFormat:
            return "Unsupported pCloud share link or code format."
        case .httpError(let statusCode, let message):
            if message.isEmpty {
                return "pCloud HTTP error \(statusCode)."
            }
            return "pCloud HTTP \(statusCode): \(message)"
        case .apiError(let code, let message):
            if message.isEmpty {
                return "pCloud API error \(code)."
            }
            return "pCloud error \(code): \(message)"
        }
    }
}
