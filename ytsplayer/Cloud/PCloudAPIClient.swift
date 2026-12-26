// PCloudAPIClient.swift
// ytsplayer
//
// Self-contained pCloud Keychain credential store, ASWebAuthenticationSession OAuth 2.0
// manager, REST API client, multipart overwrite uploader, HTTP Range reader, and TagLib C-callback bridge.

import Foundation
import AuthenticationServices
import Security
#if canImport(AppKit)
import AppKit
#endif

// MARK: - Keychain & Client ID Store

/// Thread-safe Keychain wrapper for pCloud OAuth credentials and Client ID overrides.
final class PCloudTokenStore: @unchecked Sendable {
    static let shared = PCloudTokenStore()

    static let defaultService: String = {
        let bundleID = Bundle.main.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let bundleID, !bundleID.isEmpty {
            return "\(bundleID).pcloud"
        }
        return "com.yonesh.ympro.mac.pcloud"
    }()

    static let infoPlistClientIDKey = "PCloudClientID"
    static let customClientIDDefaultsKey = "pcloudCustomClientID"
    static let activeAccountIdDefaultsKey = "pcloudActiveAccountId"

    private let service: String
    private let defaults: UserDefaults
    private let infoPlistClientIDValue: String?
    private let lock = NSLock()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(
        service: String = PCloudTokenStore.defaultService,
        defaults: UserDefaults = .standard,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) {
        self.service = service
        self.defaults = defaults
        if let rawPlistID = infoDictionary?[Self.infoPlistClientIDKey] as? String {
            self.infoPlistClientIDValue = Self.sanitizeClientID(rawPlistID)
        } else {
            self.infoPlistClientIDValue = nil
        }
    }

    // MARK: Client ID Configuration

    /// Info.plist `PCloudClientID` fallback (nil if unset or unresolved build-setting placeholder).
    var infoPlistClientID: String? {
        infoPlistClientIDValue
    }

    /// Optional custom Client ID stored in `UserDefaults` (`pcloudCustomClientID`).
    var customClientID: String? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return Self.sanitizeClientID(defaults.string(forKey: Self.customClientIDDefaultsKey))
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            if let sanitized = Self.sanitizeClientID(newValue) {
                defaults.set(sanitized, forKey: Self.customClientIDDefaultsKey)
            } else {
                defaults.removeObject(forKey: Self.customClientIDDefaultsKey)
            }
        }
    }

    func setCustomClientID(_ clientID: String?) {
        customClientID = clientID
    }

    /// Resolves the effective Client ID: custom UserDefaults override first, then `Info.plist` fallback.
    func resolvedClientID() -> String? {
        if let custom = customClientID {
            return custom
        }
        return infoPlistClientIDValue
    }

    // MARK: Active Account & Keychain CRUD

    var activeAccountId: String? {
        get {
            lock.lock()
            defer { lock.unlock() }
            let value = defaults.string(forKey: Self.activeAccountIdDefaultsKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (value?.isEmpty == false) ? value : nil
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            let trimmed = newValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let trimmed, !trimmed.isEmpty {
                defaults.set(trimmed, forKey: Self.activeAccountIdDefaultsKey)
            } else {
                defaults.removeObject(forKey: Self.activeAccountIdDefaultsKey)
            }
        }
    }

    /// Saves or updates credentials in macOS Keychain keyed by `userId`, and marks it active.
    func saveCredentials(_ credentials: PCloudAccountCredentials) throws {
        let accountKey = try accountKey(for: credentials.userId)
        let data = try encoder.encode(credentials)

        lock.lock()
        defer { lock.unlock() }

        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountKey
        ]
        let deleteStatus = SecItemDelete(deleteQuery as CFDictionary)
        if deleteStatus != errSecSuccess && deleteStatus != errSecItemNotFound {
            throw keychainError(status: deleteStatus, operation: "SecItemDelete")
        }

        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountKey,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw keychainError(status: addStatus, operation: "SecItemAdd")
        }

        defaults.set(credentials.userId, forKey: Self.activeAccountIdDefaultsKey)
    }

    /// Loads credentials for a specific `userId` from macOS Keychain.
    func loadCredentials(userId: String) throws -> PCloudAccountCredentials? {
        let accountKey = try accountKey(for: userId)

        lock.lock()
        defer { lock.unlock() }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountKey,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let data = result as? Data else {
            throw keychainError(status: status, operation: "SecItemCopyMatching")
        }
        return try decoder.decode(PCloudAccountCredentials.self, from: data)
    }

    /// Loads credentials for the currently active `activeAccountId` (or the first stored account if unset).
    func loadActiveCredentials() throws -> PCloudAccountCredentials? {
        if let activeID = activeAccountId {
            if let creds = try loadCredentials(userId: activeID) {
                return creds
            }
        }
        let all = try listAllCredentials()
        if let first = all.first {
            activeAccountId = first.userId
            return first
        }
        return nil
    }

    /// Returns all pCloud credentials saved under this store's Keychain service.
    func listAllCredentials() throws -> [PCloudAccountCredentials] {
        lock.lock()
        defer { lock.unlock() }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return []
        }
        guard status == errSecSuccess else {
            throw keychainError(status: status, operation: "SecItemCopyMatching(All)")
        }

        guard let items = result as? [[String: Any]] else {
            return []
        }

        return items.compactMap { item in
            guard let data = item[kSecValueData as String] as? Data else { return nil }
            return try? decoder.decode(PCloudAccountCredentials.self, from: data)
        }
    }

    /// Deletes credentials for `userId` and clears or updates `activeAccountId`.
    func deleteCredentials(userId: String) throws {
        let accountKey = try accountKey(for: userId)

        lock.lock()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountKey
        ]
        let status = SecItemDelete(query as CFDictionary)
        let currentActive = defaults.string(forKey: Self.activeAccountIdDefaultsKey)
        if currentActive == userId {
            defaults.removeObject(forKey: Self.activeAccountIdDefaultsKey)
        }
        lock.unlock()

        if status != errSecSuccess && status != errSecItemNotFound {
            throw keychainError(status: status, operation: "SecItemDelete")
        }

        // Promote another saved account if one remains.
        if currentActive == userId, let next = try? listAllCredentials().first {
            activeAccountId = next.userId
        }
    }

    /// Deletes all pCloud credentials stored under this Keychain service.
    func deleteAllCredentials() throws {
        lock.lock()
        defer { lock.unlock() }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service
        ]
        let status = SecItemDelete(query as CFDictionary)
        defaults.removeObject(forKey: Self.activeAccountIdDefaultsKey)

        if status != errSecSuccess && status != errSecItemNotFound {
            throw keychainError(status: status, operation: "SecItemDelete(All)")
        }
    }

    // MARK: Private Helpers

    private func accountKey(for userId: String) throws -> String {
        let trimmed = userId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw PCloudAPIError.invalidRedirect
        }
        return "pcloud_oauth_\(trimmed)"
    }

    private func keychainError(status: OSStatus, operation: String) -> NSError {
        let message = (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
        return NSError(
            domain: NSOSStatusErrorDomain,
            code: Int(status),
            userInfo: [NSLocalizedDescriptionKey: "Keychain \(operation) failed: \(message)"]
        )
    }

    private static func sanitizeClientID(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              !trimmed.hasPrefix("$(") else {
            return nil
        }
        return trimmed
    }
}

// MARK: - OAuth 2.0 Manager

/// Coordinates pCloud OAuth 2.0 implicit flow via `ASWebAuthenticationSession`.
@MainActor
final class PCloudOAuthManager: NSObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = PCloudOAuthManager()

    nonisolated static let redirectURI = "ympro://oauth"
    nonisolated static let callbackScheme = "ympro"

    private let tokenStore: PCloudTokenStore
    private let apiClient: PCloudAPIClient
    private var activeSession: ASWebAuthenticationSession?

    init(
        tokenStore: PCloudTokenStore = .shared,
        apiClient: PCloudAPIClient = .shared
    ) {
        self.tokenStore = tokenStore
        self.apiClient = apiClient
        super.init()
    }

    /// Launches `ASWebAuthenticationSession` against pCloud's US or EU OAuth authorize page,
    /// verifies the token via `/userinfo`, and persists credentials in `PCloudTokenStore`.
    func signIn(
        region: PCloudRegion = .us,
        clientIDOverride: String? = nil,
        prefersEphemeralSession: Bool = false
    ) async throws -> PCloudAccountCredentials {
        let effectiveClientID: String
        if let override = clientIDOverride?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            effectiveClientID = override
        } else if let stored = tokenStore.resolvedClientID() {
            effectiveClientID = stored
        } else {
            throw PCloudAPIError.missingClientID
        }

        let authURL = try Self.authorizationURL(region: region, clientID: effectiveClientID)
        let callbackURL = try await runAuthenticationSession(
            authURL: authURL,
            prefersEphemeralSession: prefersEphemeralSession
        )

        let parsed = try Self.parseOAuthCallbackURL(callbackURL, fallbackRegion: region)
        let resolvedHost = parsed.region.apiHost

        let userInfo = try await apiClient.fetchUserInfo(
            apiHost: resolvedHost,
            accessToken: parsed.accessToken
        )

        let resolvedUserId = !userInfo.userId.isEmpty ? userInfo.userId : (parsed.userId ?? "")
        guard !resolvedUserId.isEmpty else {
            throw PCloudAPIError.invalidRedirect
        }

        let credentials = PCloudAccountCredentials(
            userId: resolvedUserId,
            email: userInfo.email,
            accessToken: parsed.accessToken,
            apiHost: resolvedHost
        )
        try tokenStore.saveCredentials(credentials)
        return credentials
    }

    /// Cancels an active in-flight `ASWebAuthenticationSession`, if any.
    func cancelSignIn() {
        activeSession?.cancel()
        activeSession = nil
    }

    // MARK: URL Construction & Callback Parsing

    nonisolated static func authorizationURL(region: PCloudRegion, clientID: String) throws -> URL {
        let trimmedClientID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedClientID.isEmpty else {
            throw PCloudAPIError.missingClientID
        }

        var components = URLComponents()
        components.scheme = "https"
        components.host = region.webAuthHost
        components.path = "/oauth2/authorize"
        components.queryItems = [
            URLQueryItem(name: "client_id", value: trimmedClientID),
            URLQueryItem(name: "response_type", value: "token"),
            URLQueryItem(name: "redirect_uri", value: redirectURI)
        ]

        guard let url = components.url else {
            throw PCloudAPIError.invalidRedirect
        }
        return url
    }

    /// Extracts `(accessToken, userId, region)` from `#access_token=...` fragment or `?access_token=...` query.
    nonisolated static func parseOAuthCallbackURL(
        _ url: URL,
        fallbackRegion: PCloudRegion = .us
    ) throws -> (accessToken: String, userId: String?, region: PCloudRegion) {
        let params = extractCallbackParameters(from: url)

        if let errorParam = params["error"]?.lowercased(), !errorParam.isEmpty {
            if errorParam == "access_denied" {
                throw PCloudAPIError.authCancelled
            }
            throw PCloudAPIError.invalidRedirect
        }

        guard let accessToken = params["access_token"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !accessToken.isEmpty else {
            throw PCloudAPIError.invalidRedirect
        }

        let userId = (params["userid"] ?? params["uid"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyUserId = (userId?.isEmpty == false) ? userId : nil

        let region: PCloudRegion
        if let hostname = params["hostname"], let hostRegion = PCloudRegion(host: hostname) {
            region = hostRegion
        } else if let locationRaw = params["locationid"], let locationId = Int(locationRaw) {
            region = PCloudRegion(locationId: locationId)
        } else {
            region = fallbackRegion
        }

        return (accessToken: accessToken, userId: nonEmptyUserId, region: region)
    }

    // MARK: ASWebAuthenticationPresentationContextProviding

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        #if canImport(AppKit)
        if let keyWindow = NSApplication.shared.keyWindow {
            return keyWindow
        }
        if let mainWindow = NSApplication.shared.mainWindow {
            return mainWindow
        }
        if let visibleWindow = NSApplication.shared.windows.first(where: { $0.isVisible }) {
            return visibleWindow
        }
        return NSWindow()
        #else
        return ASPresentationAnchor()
        #endif
    }

    // MARK: Private Session Runner

    private func runAuthenticationSession(
        authURL: URL,
        prefersEphemeralSession: Bool
    ) async throws -> URL {
        activeSession?.cancel()
        defer { activeSession = nil }

        return try await withCheckedThrowingContinuation { continuation in
            let resumeGate = LockedOnceFlag()
            let session = ASWebAuthenticationSession(
                url: authURL,
                callbackURLScheme: Self.callbackScheme
            ) { callbackURL, error in
                guard resumeGate.claim() else { return }

                if let authError = error as? ASWebAuthenticationSessionError,
                   authError.code == .canceledLogin {
                    continuation.resume(throwing: PCloudAPIError.authCancelled)
                    return
                }
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let callbackURL else {
                    continuation.resume(throwing: PCloudAPIError.invalidRedirect)
                    return
                }
                continuation.resume(returning: callbackURL)
            }

            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = prefersEphemeralSession
            self.activeSession = session

            if !session.start() {
                if resumeGate.claim() {
                    continuation.resume(throwing: PCloudAPIError.authCancelled)
                }
            }
        }
    }

    private nonisolated static func extractCallbackParameters(from url: URL) -> [String: String] {
        var params: [String: String] = [:]

        if let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            for item in components.queryItems ?? [] {
                if let value = item.value {
                    params[item.name.lowercased()] = value
                }
            }

            if let fragment = components.fragment, !fragment.isEmpty {
                let cleanedFragment = fragment.trimmingCharacters(in: CharacterSet(charactersIn: "?/"))
                if let fragComponents = URLComponents(string: "https://pcloud.invalid?\(cleanedFragment)") {
                    for item in fragComponents.queryItems ?? [] {
                        if let value = item.value {
                            params[item.name.lowercased()] = value
                        }
                    }
                }
            }
        }

        return params
    }
}

// MARK: - TagLib Synchronous Range Stream Bridge Context

/// State container passed as `void *context` to TagLib's `MetadataStreamReadCallback`.
final class PCloudStreamReadContext: @unchecked Sendable {
    let client: PCloudAPIClient
    let url: URL

    private let lock = NSLock()
    private var _bytesRead: Int64 = 0
    private var _requestCount: Int = 0
    private var _lastError: Error?

    var bytesRead: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return _bytesRead
    }

    var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _requestCount
    }

    var lastError: Error? {
        lock.lock()
        defer { lock.unlock() }
        return _lastError
    }

    init(client: PCloudAPIClient, url: URL) {
        self.client = client
        self.url = url
    }

    fileprivate func recordSuccess(byteCount: Int) {
        lock.lock()
        _bytesRead += Int64(byteCount)
        _requestCount += 1
        lock.unlock()
    }

    fileprivate func recordFailure(_ error: Error) {
        lock.lock()
        _lastError = error
        _requestCount += 1
        lock.unlock()
    }
}

// MARK: - pCloud REST API Client

/// Stateless, thread-safe pCloud HTTPS REST client supporting OAuth endpoints, public share links,
/// multipart file overwrite uploads, HTTP `Range` streaming reads, and TagLib C-callback bridging.
final class PCloudAPIClient: Sendable {
    static let shared = PCloudAPIClient()

    /// Dedicated GCD queue off Swift's cooperative thread pool for blocking TagLib IO callbacks.
    private static let streamBridgeQueue = DispatchQueue(
        label: "com.yonesh.ympro.pcloud.stream-bridge",
        qos: .utility,
        attributes: .concurrent
    )

    private static let smallUploadInMemoryLimitBytes: Int64 = 8 * 1024 * 1024

    let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    // MARK: OAuth User Info

    func fetchUserInfo(apiHost: String, accessToken: String) async throws -> PCloudUserInfo {
        let url = try buildAPIURL(
            apiHost: apiHost,
            endpoint: "userinfo",
            queryItems: [URLQueryItem(name: "timeformat", value: "timestamp")]
        )
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let data = try await performDataRequest(request)
        let dto = try decodeAPIResponse(UserInfoResponseDTO.self, from: data)
        return PCloudUserInfo(
            userId: dto.userid?.value ?? "",
            email: dto.email,
            quota: dto.quota,
            usedQuota: dto.usedquota
        )
    }

    // MARK: Folder Listing & Public Share Links

    /// Lists a user folder via `/listfolder`. When `recursive` is true, flattens the entire tree
    /// into `[PCloudRemoteEntry]` with accurate `relativeFolderPath` values.
    func listFolder(
        apiHost: String,
        accessToken: String,
        folderId: String = "0",
        recursive: Bool = false
    ) async throws -> (folderName: String, entries: [PCloudRemoteEntry]) {
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "recursive", value: recursive ? "1" : "0"),
            URLQueryItem(name: "timeformat", value: "timestamp")
        ]
        if folderId.hasPrefix("/") {
            queryItems.append(URLQueryItem(name: "path", value: folderId))
        } else {
            queryItems.append(URLQueryItem(name: "folderid", value: folderId.isEmpty ? "0" : folderId))
        }

        let url = try buildAPIURL(apiHost: apiHost, endpoint: "listfolder", queryItems: queryItems)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let data = try await performDataRequest(request)
        let dto = try decodeAPIResponse(MetadataResponseDTO.self, from: data)
        guard let metadata = dto.metadata else {
            throw PCloudAPIError.apiError(-1, "Missing metadata in /listfolder response")
        }

        let folderName = metadata.name ?? (folderId == "0" ? "pCloud" : "")
        let rootFolderID = metadata.folderid?.value ?? folderId
        var flattened: [PCloudRemoteEntry] = []
        Self.flattenMetadata(
            metadata.contents ?? [],
            relativeFolderPath: "",
            parentFolderId: rootFolderID,
            recursive: recursive,
            into: &flattened
        )
        return (folderName: folderName, entries: flattened)
    }

    /// Resolves a public share link via `/showpublink`, trying `target.preferredRegion` (or US)
    /// first and automatically falling back to the alternate region (`eapi.pcloud.com`) on `7002`.
    func showPubLink(
        target: PCloudPubLinkTarget
    ) async throws -> (apiHost: String, code: String, rootName: String, entries: [PCloudRemoteEntry]) {
        let primaryRegion = target.preferredRegion ?? .us
        let candidateHosts = [primaryRegion.apiHost, primaryRegion.alternate.apiHost]

        var lastNotFoundError: PCloudAPIError?
        for host in candidateHosts {
            do {
                let result = try await fetchShowPubLink(apiHost: host, code: target.code)
                return (
                    apiHost: host,
                    code: target.code,
                    rootName: result.rootName,
                    entries: result.entries
                )
            } catch let error as PCloudAPIError where error == .linkNotFound {
                lastNotFoundError = error
                continue
            }
        }

        throw lastNotFoundError ?? PCloudAPIError.linkNotFound
    }

    private func fetchShowPubLink(
        apiHost: String,
        code: String
    ) async throws -> (rootName: String, entries: [PCloudRemoteEntry]) {
        let url = try buildAPIURL(
            apiHost: apiHost,
            endpoint: "showpublink",
            queryItems: [
                URLQueryItem(name: "code", value: code),
                URLQueryItem(name: "timeformat", value: "timestamp")
            ]
        )
        var request = URLRequest(url: url)
        request.httpMethod = "GET"

        let data = try await performDataRequest(request)
        let dto = try decodeAPIResponse(MetadataResponseDTO.self, from: data)
        guard let metadata = dto.metadata else {
            throw PCloudAPIError.apiError(-1, "Missing metadata in /showpublink response")
        }

        let rootName = metadata.name ?? code
        if metadata.isfolder == false {
            let singleEntry = PCloudRemoteEntry(
                fileId: metadata.fileid?.value ?? "",
                folderId: metadata.parentfolderid?.value,
                name: metadata.name ?? code,
                relativeFolderPath: "",
                isFolder: false,
                size: metadata.size ?? 0,
                hash: metadata.hash?.value,
                modifiedAt: metadata.modified?.timestamp ?? metadata.created?.timestamp,
                contentType: metadata.contenttype
            )
            return (rootName: rootName, entries: [singleEntry])
        }

        var flattened: [PCloudRemoteEntry] = []
        Self.flattenMetadata(
            metadata.contents ?? [],
            relativeFolderPath: "",
            parentFolderId: metadata.folderid?.value,
            recursive: true,
            into: &flattened
        )
        return (rootName: rootName, entries: flattened)
    }

    // MARK: Direct Download Link Resolution

    /// Resolves a temporary CDN HTTPS download link for an authenticated user file (`/getfilelink`).
    func getFileLink(
        apiHost: String,
        accessToken: String,
        fileId: String
    ) async throws -> PCloudDownloadURL {
        let url = try buildAPIURL(
            apiHost: apiHost,
            endpoint: "getfilelink",
            queryItems: [
                URLQueryItem(name: "fileid", value: fileId),
                URLQueryItem(name: "timeformat", value: "timestamp")
            ]
        )
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let data = try await performDataRequest(request)
        return try parseDownloadLinkResponse(data)
    }

    /// Resolves a temporary CDN HTTPS download link for a file inside a public link (`/getpublinkdownload`).
    func getPubLinkDownload(
        apiHost: String,
        code: String,
        fileId: String? = nil
    ) async throws -> PCloudDownloadURL {
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "code", value: code),
            URLQueryItem(name: "timeformat", value: "timestamp")
        ]
        if let fileId, !fileId.isEmpty {
            queryItems.append(URLQueryItem(name: "fileid", value: fileId))
        }

        let url = try buildAPIURL(
            apiHost: apiHost,
            endpoint: "getpublinkdownload",
            queryItems: queryItems
        )
        var request = URLRequest(url: url)
        request.httpMethod = "GET"

        let data = try await performDataRequest(request)
        return try parseDownloadLinkResponse(data)
    }

    // MARK: Upload / Overwrite

    /// Uploads and overwrites an existing file in a pCloud folder via `POST /uploadfile` (`multipart/form-data`).
    func uploadFileOverwrite(
        apiHost: String,
        accessToken: String,
        folderId: String,
        filename: String,
        localFileURL: URL
    ) async throws -> PCloudRemoteEntry {
        let resolvedFolderID = folderId.isEmpty ? "0" : folderId
        let url = try buildAPIURL(
            apiHost: apiHost,
            endpoint: "uploadfile",
            queryItems: [
                URLQueryItem(name: "folderid", value: resolvedFolderID),
                URLQueryItem(name: "filename", value: filename),
                URLQueryItem(name: "nopartial", value: "1"),
                URLQueryItem(name: "renameifexists", value: "0"),
                URLQueryItem(name: "timeformat", value: "timestamp")
            ]
        )

        let boundary = "Boundary-\(UUID().uuidString)"
        let safeHeaderFilename = filename
            .replacingOccurrences(of: "\"", with: "_")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")

        let preambleString = "--\(boundary)\r\n"
            + "Content-Disposition: form-data; name=\"file\"; filename=\"\(safeHeaderFilename)\"\r\n"
            + "Content-Type: application/octet-stream\r\n\r\n"
        let epilogueString = "\r\n--\(boundary)--\r\n"

        guard let preambleData = preambleString.data(using: .utf8),
              let epilogueData = epilogueString.data(using: .utf8) else {
            throw PCloudAPIError.unsupportedFormat
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let fileSize = (try? localFileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize)
            .map(Int64.init) ?? 0

        let responseData: Data
        let response: URLResponse

        if fileSize <= Self.smallUploadInMemoryLimitBytes {
            let fileData = try Data(contentsOf: localFileURL)
            var body = Data(capacity: preambleData.count + fileData.count + epilogueData.count)
            body.append(preambleData)
            body.append(fileData)
            body.append(epilogueData)
            (responseData, response) = try await session.upload(for: request, from: body)
        } else {
            let tempMultipartURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("pcloud_upload_\(UUID().uuidString).multipart")
            defer { try? FileManager.default.removeItem(at: tempMultipartURL) }

            try writeMultipartBodyFile(
                to: tempMultipartURL,
                preamble: preambleData,
                sourceFileURL: localFileURL,
                epilogue: epilogueData
            )
            (responseData, response) = try await session.upload(for: request, fromFile: tempMultipartURL)
        }

        let validData = try validateHTTPResponse(data: responseData, response: response)
        let dto = try decodeAPIResponse(UploadFileResponseDTO.self, from: validData)

        if let meta = dto.metadata?.items.first {
            return PCloudRemoteEntry(
                fileId: meta.fileid?.value ?? dto.fileids?.first?.value ?? "",
                folderId: meta.parentfolderid?.value ?? resolvedFolderID,
                name: meta.name ?? filename,
                relativeFolderPath: "",
                isFolder: false,
                size: meta.size ?? fileSize,
                hash: meta.hash?.value,
                modifiedAt: meta.modified?.timestamp ?? meta.created?.timestamp,
                contentType: meta.contenttype
            )
        }

        guard let firstFileID = dto.fileids?.first?.value, !firstFileID.isEmpty else {
            throw PCloudAPIError.apiError(-1, "Missing uploaded file metadata in /uploadfile response")
        }

        return PCloudRemoteEntry(
            fileId: firstFileID,
            folderId: resolvedFolderID,
            name: filename,
            relativeFolderPath: "",
            isFolder: false,
            size: fileSize,
            hash: nil,
            modifiedAt: nil,
            contentType: nil
        )
    }

    // MARK: HTTP Range Reads & TagLib C-Callback Bridge

    /// Reads `[offset, offset + length)` using an HTTP `Range` request, handling both `206 Partial Content`
    /// and `200 OK` (full-body fallback slicing) cleanly.
    func readByteRange(url: URL, offset: UInt64, length: Int) async throws -> Data {
        guard length > 0 else { return Data() }
        let request = makeRangeRequest(url: url, offset: offset, length: length)
        let (data, response) = try await session.data(for: request)
        return try Self.extractRangeData(data: data, response: response, offset: offset, length: length)
    }

    /// Synchronous blocking HTTP `Range` read backed by `DispatchSemaphore` on `URLSession.dataTask`.
    /// IMPORTANT: Invoke ONLY from a detached background / GCD thread — never from the main thread
    /// or Swift's cooperative async thread pool.
    func readByteRangeSynchronously(url: URL, offset: UInt64, length: Int) throws -> Data {
        guard length > 0 else { return Data() }
        let request = makeRangeRequest(url: url, offset: offset, length: length)

        let semaphore = DispatchSemaphore(value: 0)
        let outcome = LockedResultBox()

        let task = session.dataTask(with: request) { data, response, error in
            if let error {
                outcome.set(.failure(error))
            } else if let data, let response {
                do {
                    let sliced = try Self.extractRangeData(
                        data: data,
                        response: response,
                        offset: offset,
                        length: length
                    )
                    outcome.set(.success(sliced))
                } catch {
                    outcome.set(.failure(error))
                }
            } else {
                outcome.set(.failure(URLError(.badServerResponse)))
            }
            semaphore.signal()
        }
        task.resume()
        semaphore.wait()

        switch outcome.get() {
        case .success(let data):
            return data
        case .failure(let error):
            throw error
        case .none:
            throw URLError(.unknown)
        }
    }

    /// C-compatible read callback matching TagLib's `MetadataStreamReadCallback` signature:
    /// `int64_t (*)(void *context, uint64_t offset, size_t requestedLength, uint8_t *outBuffer)`.
    /// Returns bytes read (`0` at EOF), or `-1` on error (recording error in `PCloudStreamReadContext.lastError`).
    static let metadataStreamReadCallback: @convention(c) (
        UnsafeMutableRawPointer?,
        UInt64,
        Int,
        UnsafeMutablePointer<UInt8>?
    ) -> Int64 = { rawContext, offset, requestedLength, outBuffer in
        guard let rawContext, requestedLength >= 0 else {
            return -1
        }
        if requestedLength == 0 {
            return 0
        }
        guard let outBuffer else {
            return -1
        }

        let context = Unmanaged<PCloudStreamReadContext>
            .fromOpaque(rawContext)
            .takeUnretainedValue()

        do {
            let chunk = try context.client.readByteRangeSynchronously(
                url: context.url,
                offset: offset,
                length: requestedLength
            )
            if !chunk.isEmpty {
                chunk.copyBytes(to: outBuffer, count: chunk.count)
            }
            context.recordSuccess(byteCount: chunk.count)
            return Int64(chunk.count)
        } catch {
            context.recordFailure(error)
            return -1
        }
    }

    /// Runs a blocking TagLib stream-extraction closure on a dedicated GCD queue off Swift's cooperative pool,
    /// bridging `PCloudStreamReadContext` and `metadataStreamReadCallback` safely back to async callers.
    func runMetadataExtractionOffCooperativePool<T: Sendable>(
        url: URL,
        _ work: @escaping @Sendable (
            _ callback: @convention(c) (UnsafeMutableRawPointer?, UInt64, Int, UnsafeMutablePointer<UInt8>?) -> Int64,
            _ context: UnsafeMutableRawPointer,
            _ readContext: PCloudStreamReadContext
        ) throws -> T
    ) async throws -> T {
        let readContext = PCloudStreamReadContext(client: self, url: url)
        return try await withCheckedThrowingContinuation { continuation in
            Self.streamBridgeQueue.async {
                let rawPointer = Unmanaged.passUnretained(readContext).toOpaque()
                do {
                    let result = try withExtendedLifetime(readContext) {
                        try work(Self.metadataStreamReadCallback, rawPointer, readContext)
                    }
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: Web URL Builders

    func webFolderURL(apiHost: String, folderId: String) -> URL? {
        Self.webFolderURL(apiHost: apiHost, folderId: folderId)
    }

    static func webFolderURL(apiHost: String, folderId: String) -> URL? {
        let region = PCloudRegion(host: apiHost) ?? .us
        let cleanFolderID = folderId.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetFolder = cleanFolderID.isEmpty ? "0" : cleanFolderID

        var components = URLComponents()
        components.scheme = "https"
        components.host = region.webAuthHost
        components.path = "/"
        let encodedFolder = targetFolder
            .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "0"
        components.fragment = "page=filemanager&folder=\(encodedFolder)"
        return components.url
    }

    func webPubLinkURL(targetOrCode: String, apiHost: String? = nil) -> URL? {
        Self.webPubLinkURL(targetOrCode: targetOrCode, apiHost: apiHost)
    }

    static func webPubLinkURL(targetOrCode: String, apiHost: String? = nil) -> URL? {
        let trimmed = targetOrCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let parsed = try? PCloudPubLinkTarget.parse(trimmed) {
            if let existingURL = URL(string: parsed.originalURLString),
               let scheme = existingURL.scheme?.lowercased(),
               scheme == "http" || scheme == "https",
               let host = existingURL.host?.lowercased(),
               host == "u.pc.cd" || host == "pc.cd" {
                var httpsComponents = URLComponents(url: existingURL, resolvingAgainstBaseURL: false)
                httpsComponents?.scheme = "https"
                return httpsComponents?.url
            }

            let region = parsed.preferredRegion
                ?? apiHost.flatMap { PCloudRegion(host: $0) }
                ?? .us
            return buildPubLinkWebURL(code: parsed.code, region: region)
        }

        let region = apiHost.flatMap { PCloudRegion(host: $0) } ?? .us
        return buildPubLinkWebURL(code: trimmed, region: region)
    }

    // MARK: Private Networking & Decoding Helpers

    private static func buildPubLinkWebURL(code: String, region: PCloudRegion) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = region.pubLinkWebHost
        components.path = "/publink/show"
        components.queryItems = [URLQueryItem(name: "code", value: code)]
        return components.url
    }

    private func buildAPIURL(
        apiHost: String,
        endpoint: String,
        queryItems: [URLQueryItem]
    ) throws -> URL {
        let host = Self.normalizeAPIHost(apiHost)
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = "/\(endpoint)"
        components.queryItems = queryItems.isEmpty ? nil : queryItems

        guard let url = components.url else {
            throw PCloudAPIError.unsupportedFormat
        }
        return url
    }

    private static func normalizeAPIHost(_ host: String) -> String {
        let stripped = host
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return stripped.isEmpty ? PCloudRegion.us.apiHost : stripped
    }

    private func makeRangeRequest(url: URL, offset: UInt64, length: Int) -> URLRequest {
        let byteCount = UInt64(max(1, length))
        let (sum, overflow) = offset.addingReportingOverflow(byteCount - 1)
        let endByte = overflow ? UInt64.max : sum

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("bytes=\(offset)-\(endByte)", forHTTPHeaderField: "Range")
        return request
    }

    private static func extractRangeData(
        data: Data,
        response: URLResponse,
        offset: UInt64,
        length: Int
    ) throws -> Data {
        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }

        switch httpResponse.statusCode {
        case 206:
            if data.count > length {
                return Data(data.prefix(length))
            }
            return data
        case 200:
            guard offset < UInt64(data.count) else {
                return Data()
            }
            let startIndex = data.startIndex + Int(offset)
            let endIndex = min(data.endIndex, startIndex + length)
            return Data(data[startIndex..<endIndex])
        case 416:
            return Data()
        default:
            let snippet = String(data: data.prefix(512), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw PCloudAPIError.httpError(httpResponse.statusCode, snippet)
        }
    }

    private func performDataRequest(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        return try validateHTTPResponse(data: data, response: response)
    }

    private func validateHTTPResponse(data: Data, response: URLResponse) throws -> Data {
        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            // Preserve semantic pCloud errors if embedded in a non-2xx JSON payload.
            if let envelope = try? JSONDecoder().decode(APIStatusEnvelope.self, from: data),
               envelope.result != 0 {
                let mapped = PCloudAPIError.fromPCloudResult(
                    envelope.result,
                    message: envelope.error ?? ""
                )
                switch mapped {
                case .invalidToken, .linkNotFound, .trafficLimitExceeded:
                    throw mapped
                case .apiError, .missingClientID, .authCancelled, .invalidRedirect, .unsupportedFormat, .httpError:
                    break
                }
            }

            let snippet = String(data: data.prefix(512), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw PCloudAPIError.httpError(httpResponse.statusCode, snippet)
        }

        return data
    }

    private func decodeAPIResponse<T: Decodable & APIResultContainer>(
        _ type: T.Type,
        from data: Data
    ) throws -> T {
        let envelope = try JSONDecoder().decode(APIStatusEnvelope.self, from: data)
        if envelope.result != 0 {
            throw PCloudAPIError.fromPCloudResult(
                envelope.result,
                message: envelope.error ?? ""
            )
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func parseDownloadLinkResponse(_ data: Data) throws -> PCloudDownloadURL {
        let dto = try decodeAPIResponse(DownloadLinkResponseDTO.self, from: data)
        guard let rawHost = dto.hosts.first?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawHost.isEmpty,
              let rawPath = dto.path?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawPath.isEmpty else {
            throw PCloudAPIError.apiError(-1, "Missing CDN host or path in download link response")
        }

        let cleanHost = Self.normalizeAPIHost(rawHost)
        let normalizedPath = rawPath.hasPrefix("/") ? rawPath : "/\(rawPath)"
        let urlString = "https://\(cleanHost)\(normalizedPath)"
        let resolvedURL: URL
        if let direct = URL(string: urlString) {
            resolvedURL = direct
        } else if let encodedPath = normalizedPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                  let fallback = URL(string: "https://\(cleanHost)\(encodedPath)") {
            resolvedURL = fallback
        } else {
            throw PCloudAPIError.unsupportedFormat
        }

        let expiresAt = dto.expires?.timestamp.map { Date(timeIntervalSince1970: $0) }
        return PCloudDownloadURL(url: resolvedURL, expiresAt: expiresAt)
    }

    private static func flattenMetadata(
        _ items: [RawMetadataDTO],
        relativeFolderPath: String,
        parentFolderId: String?,
        recursive: Bool,
        into output: inout [PCloudRemoteEntry]
    ) {
        for item in items {
            let name = item.name ?? ""
            let isFolder = item.isfolder ?? false
            let modifiedAt = item.modified?.timestamp ?? item.created?.timestamp

            if isFolder {
                let ownFolderID = item.folderid?.value
                let entry = PCloudRemoteEntry(
                    fileId: ownFolderID ?? "",
                    folderId: ownFolderID,
                    name: name,
                    relativeFolderPath: relativeFolderPath,
                    isFolder: true,
                    size: 0,
                    hash: item.hash?.value,
                    modifiedAt: modifiedAt,
                    contentType: item.contenttype
                )
                output.append(entry)

                if recursive, let children = item.contents, !children.isEmpty {
                    let childRelativePath: String
                    if relativeFolderPath.isEmpty {
                        childRelativePath = name
                    } else if name.isEmpty {
                        childRelativePath = relativeFolderPath
                    } else {
                        childRelativePath = "\(relativeFolderPath)/\(name)"
                    }
                    flattenMetadata(
                        children,
                        relativeFolderPath: childRelativePath,
                        parentFolderId: ownFolderID ?? parentFolderId,
                        recursive: true,
                        into: &output
                    )
                }
            } else {
                let entry = PCloudRemoteEntry(
                    fileId: item.fileid?.value ?? "",
                    folderId: item.parentfolderid?.value ?? parentFolderId,
                    name: name,
                    relativeFolderPath: relativeFolderPath,
                    isFolder: false,
                    size: item.size ?? 0,
                    hash: item.hash?.value,
                    modifiedAt: modifiedAt,
                    contentType: item.contenttype
                )
                output.append(entry)
            }
        }
    }

    private func writeMultipartBodyFile(
        to destinationURL: URL,
        preamble: Data,
        sourceFileURL: URL,
        epilogue: Data
    ) throws {
        FileManager.default.createFile(atPath: destinationURL.path, contents: nil)
        let writer = try FileHandle(forWritingTo: destinationURL)
        defer { try? writer.close() }

        let reader = try FileHandle(forReadingFrom: sourceFileURL)
        defer { try? reader.close() }

        try writer.write(contentsOf: preamble)
        let chunkSize = 1024 * 1024
        while true {
            let chunk = try reader.read(upToCount: chunkSize) ?? Data()
            if chunk.isEmpty { break }
            try writer.write(contentsOf: chunk)
        }
        try writer.write(contentsOf: epilogue)
    }
}

// MARK: - Internal DTOs & Concurrency Helpers

private protocol APIResultContainer {
    var result: Int { get }
    var error: String? { get }
}

private struct APIStatusEnvelope: Decodable {
    let result: Int
    let error: String?
}

private struct UserInfoResponseDTO: Decodable, APIResultContainer {
    let result: Int
    let error: String?
    let userid: FlexibleStringValue?
    let email: String?
    let quota: Int64?
    let usedquota: Int64?
}

private struct MetadataResponseDTO: Decodable, APIResultContainer {
    let result: Int
    let error: String?
    let metadata: RawMetadataDTO?
}

private struct DownloadLinkResponseDTO: Decodable, APIResultContainer {
    let result: Int
    let error: String?
    let hosts: [String]
    let path: String?
    let expires: FlexibleTimestampValue?
}

private struct UploadFileResponseDTO: Decodable, APIResultContainer {
    let result: Int
    let error: String?
    let fileids: [FlexibleStringValue]?
    let metadata: SingleOrArray<RawMetadataDTO>?
}

private struct RawMetadataDTO: Decodable {
    let name: String?
    let isfolder: Bool?
    let fileid: FlexibleStringValue?
    let folderid: FlexibleStringValue?
    let parentfolderid: FlexibleStringValue?
    let size: Int64?
    let hash: FlexibleStringValue?
    let modified: FlexibleTimestampValue?
    let created: FlexibleTimestampValue?
    let contenttype: String?
    let contents: [RawMetadataDTO]?
}

private struct SingleOrArray<T: Decodable>: Decodable {
    let items: [T]

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let array = try? container.decode([T].self) {
            self.items = array
        } else {
            let single = try container.decode(T.self)
            self.items = [single]
        }
    }
}

private struct FlexibleStringValue: Decodable {
    let value: String

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let uintVal = try? container.decode(UInt64.self) {
            self.value = String(uintVal)
        } else if let intVal = try? container.decode(Int64.self) {
            self.value = String(intVal)
        } else if let stringVal = try? container.decode(String.self) {
            self.value = stringVal
        } else {
            throw DecodingError.typeMismatch(
                String.self,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Expected integer or string identifier"
                )
            )
        }
    }
}

private struct FlexibleTimestampValue: Decodable {
    let timestamp: Double?

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let doubleVal = try? container.decode(Double.self) {
            self.timestamp = doubleVal
            return
        }
        if let intVal = try? container.decode(Int64.self) {
            self.timestamp = Double(intVal)
            return
        }
        if let rawString = try? container.decode(String.self) {
            let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
            if let numeric = Double(trimmed) {
                self.timestamp = numeric
                return
            }
            if let date = Self.parseHTTPOrISO8601Date(trimmed) {
                self.timestamp = date.timeIntervalSince1970
                return
            }
        }
        self.timestamp = nil
    }

    private static func parseHTTPOrISO8601Date(_ string: String) -> Date? {
        let rfcFormatter = DateFormatter()
        rfcFormatter.locale = Locale(identifier: "en_US_POSIX")
        rfcFormatter.timeZone = TimeZone(secondsFromGMT: 0)
        rfcFormatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        if let parsed = rfcFormatter.date(from: string) {
            return parsed
        }

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = isoFormatter.date(from: string) {
            return parsed
        }

        isoFormatter.formatOptions = [.withInternetDateTime]
        return isoFormatter.date(from: string)
    }
}

private final class LockedOnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !claimed else { return false }
        claimed = true
        return true
    }
}

private final class LockedResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Data, Error>?

    func set(_ value: Result<Data, Error>) {
        lock.lock()
        result = value
        lock.unlock()
    }

    func get() -> Result<Data, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return result
    }
}
