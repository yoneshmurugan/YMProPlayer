// RemoteSecurity.swift
// ytsplayer
//
// Security primitives for the LAN Remote web server and WebSocket control plane:
// Keychain-backed 256-bit pairing token, rotating 6-digit manual PIN, brute-force
// rate limiter, SHA-256 session digest store with constant-time validation,
// LAN IPv4 discovery, Host/Origin DNS-rebinding guards, and artwork path sanitization.

import Foundation
import Security
import CryptoKit
import Network
import Darwin

/// Outcome of checking or recording a pairing attempt against the rate limiter.
struct RateLimitResult: Equatable, Sendable {
    let isAllowed: Bool
    let remainingAttempts: Int
    let retryAfterSeconds: Int

    var isLockedOut: Bool { !isAllowed }
}

/// Current rotating 6-digit manual pairing PIN and its expiration timestamp.
struct ManualPINStatus: Equatable, Sendable {
    let pin: String
    let expiresAt: Date

    func remainingSeconds(at now: Date = Date()) -> Int {
        max(0, Int(ceil(expiresAt.timeIntervalSince(now))))
    }
}

/// Outcome of authenticating a pairing token or manual 6-digit PIN.
enum PairingAuthResult: Equatable, Sendable {
    case authenticated(sessionToken: String)
    case invalidCredentials(remainingAttempts: Int)
    case rateLimited(retryAfterSeconds: Int)
}

/// Credential extracted from incoming HTTP or WebSocket upgrade headers.
struct SessionCredential: Equatable, Sendable {
    enum Source: String, Sendable {
        case cookie
        case bearer
        case webSocketProtocol
    }

    let token: String
    let source: Source
    let matchedSubprotocol: String?
}

/// Backing storage abstraction for the 256-bit pairing secret.
protocol PairingTokenStorage: Sendable {
    var isUsingInMemoryFallback: Bool { get }
    func loadToken() -> String?
    func saveToken(_ token: String)
    func deleteToken()
}

/// In-memory pairing token storage for isolated unit tests.
final class InMemoryPairingTokenStore: PairingTokenStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var storedToken: String?

    var isUsingInMemoryFallback: Bool { true }

    init(initialToken: String? = nil) {
        self.storedToken = initialToken
    }

    func loadToken() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storedToken
    }

    func saveToken(_ token: String) {
        lock.lock()
        defer { lock.unlock() }
        storedToken = token
    }

    func deleteToken() {
        lock.lock()
        defer { lock.unlock() }
        storedToken = nil
    }
}

/// Keychain-backed pairing token store with automatic in-memory fallback when Keychain is unavailable.
final class KeychainPairingTokenStore: PairingTokenStorage, @unchecked Sendable {
    private let lock = NSLock()
    private let service: String
    private let account: String
    private var memoryFallbackToken: String?
    private var fallbackActive = false

    var isUsingInMemoryFallback: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fallbackActive
    }

    init(
        service: String = "com.yonesh.ympro.mac.remote",
        account: String = "pairing_token"
    ) {
        self.service = service
        self.account = account
    }

    func loadToken() -> String? {
        lock.lock()
        defer { lock.unlock() }

        if fallbackActive {
            return memoryFallbackToken
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data,
                  let token = String(data: data, encoding: .utf8),
                  !token.isEmpty else {
                return nil
            }
            return token
        case errSecItemNotFound:
            return nil
        default:
            fallbackActive = true
            return memoryFallbackToken
        }
    }

    func saveToken(_ token: String) {
        lock.lock()
        defer { lock.unlock() }

        if fallbackActive {
            memoryFallbackToken = token
            return
        }

        let data = Data(token.utf8)
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let updateAttributes: [String: Any] = [
            kSecValueData as String: data
        ]

        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }

        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            addQuery[kSecValueData as String] = data
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus == errSecSuccess {
                return
            }
            if addStatus == errSecDuplicateItem,
               SecItemUpdate(baseQuery as CFDictionary, updateAttributes as CFDictionary) == errSecSuccess {
                return
            }
        }

        fallbackActive = true
        memoryFallbackToken = token
    }

    func deleteToken() {
        lock.lock()
        defer { lock.unlock() }

        memoryFallbackToken = nil
        if fallbackActive {
            return
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            fallbackActive = true
        }
    }
}

/// Sliding-window brute-force rate limiter for pairing endpoints.
/// Locks out a client after 5 failed attempts within 60 seconds.
final class PairingRateLimiter: @unchecked Sendable {
    private struct ClientEntry {
        var failureTimestamps: [Date] = []
        var lockedUntil: Date?
    }

    let maxFailedAttempts: Int
    let windowSeconds: TimeInterval
    let lockoutSeconds: TimeInterval

    private let lock = NSLock()
    private let now: @Sendable () -> Date
    private var entries: [String: ClientEntry] = [:]

    init(
        maxFailedAttempts: Int = 5,
        windowSeconds: TimeInterval = 60,
        lockoutSeconds: TimeInterval = 60,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.maxFailedAttempts = max(1, maxFailedAttempts)
        self.windowSeconds = max(1, windowSeconds)
        self.lockoutSeconds = max(1, lockoutSeconds)
        self.now = now
    }

    func checkStatus(for clientKey: String) -> RateLimitResult {
        lock.lock()
        defer { lock.unlock() }

        let key = RemoteSecurityManager.normalizedClientKey(clientKey)
        let currentTime = now()
        pruneEntryIfNeeded(for: key, at: currentTime)

        guard let entry = entries[key] else {
            return RateLimitResult(isAllowed: true, remainingAttempts: maxFailedAttempts, retryAfterSeconds: 0)
        }

        if let lockedUntil = entry.lockedUntil, currentTime < lockedUntil {
            let retry = max(1, Int(ceil(lockedUntil.timeIntervalSince(currentTime))))
            return RateLimitResult(isAllowed: false, remainingAttempts: 0, retryAfterSeconds: retry)
        }

        let remaining = max(0, maxFailedAttempts - entry.failureTimestamps.count)
        return RateLimitResult(isAllowed: true, remainingAttempts: remaining, retryAfterSeconds: 0)
    }

    func recordFailure(for clientKey: String) -> RateLimitResult {
        lock.lock()
        defer { lock.unlock() }

        let key = RemoteSecurityManager.normalizedClientKey(clientKey)
        let currentTime = now()
        pruneEntryIfNeeded(for: key, at: currentTime)

        var entry = entries[key] ?? ClientEntry()
        if let lockedUntil = entry.lockedUntil, currentTime < lockedUntil {
            let retry = max(1, Int(ceil(lockedUntil.timeIntervalSince(currentTime))))
            return RateLimitResult(isAllowed: false, remainingAttempts: 0, retryAfterSeconds: retry)
        }

        entry.failureTimestamps.append(currentTime)
        if entry.failureTimestamps.count >= maxFailedAttempts {
            let lockedUntil = currentTime.addingTimeInterval(lockoutSeconds)
            entry.lockedUntil = lockedUntil
            entries[key] = entry
            pruneStaleEntriesIfOversized(at: currentTime)
            return RateLimitResult(
                isAllowed: false,
                remainingAttempts: 0,
                retryAfterSeconds: max(1, Int(ceil(lockoutSeconds)))
            )
        }

        entries[key] = entry
        pruneStaleEntriesIfOversized(at: currentTime)
        let remaining = max(0, maxFailedAttempts - entry.failureTimestamps.count)
        return RateLimitResult(isAllowed: true, remainingAttempts: remaining, retryAfterSeconds: 0)
    }

    func reset(for clientKey: String) {
        lock.lock()
        defer { lock.unlock() }
        let key = RemoteSecurityManager.normalizedClientKey(clientKey)
        entries.removeValue(forKey: key)
    }

    func resetAll() {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll()
    }

    private func pruneEntryIfNeeded(for key: String, at currentTime: Date) {
        guard var entry = entries[key] else { return }
        if let lockedUntil = entry.lockedUntil, currentTime >= lockedUntil {
            entry.lockedUntil = nil
        }
        entry.failureTimestamps.removeAll { currentTime.timeIntervalSince($0) >= windowSeconds }
        if entry.lockedUntil == nil && entry.failureTimestamps.isEmpty {
            entries.removeValue(forKey: key)
        } else {
            entries[key] = entry
        }
    }

    private func pruneStaleEntriesIfOversized(at currentTime: Date) {
        guard entries.count > 128 else { return }
        for key in Array(entries.keys) {
            pruneEntryIfNeeded(for: key, at: currentTime)
        }
    }
}

/// Thread-safe security manager coordinating pairing credentials, session SHA-256 digests,
/// rate limiting, network interface discovery, Host/Origin validation, and artwork paths.
final class RemoteSecurityManager: @unchecked Sendable {
    static let shared = RemoteSecurityManager()

    static let sessionCookieName = "ympro_session"
    static let webSocketAuthProtocolPrefix = "ympro-auth."
    static let defaultPinTTL: TimeInterval = 300
    static let defaultMaxFailedAttempts: Int = 5
    static let defaultRateLimitWindow: TimeInterval = 60
    static let defaultLockoutDuration: TimeInterval = 60

    private struct SessionRecord {
        let digest: Data
        let createdAt: Date
        var lastUsedAt: Date
    }

    private static let maxStoredSessions = 128
    private static let artworkFilenameRegex: NSRegularExpression = {
        // \A...\z ensures trailing newlines are rejected unlike $.
        try! NSRegularExpression(pattern: "\\A[A-Za-z0-9_-]+\\.(jpg|jpeg|png)\\z", options: [])
    }()

    private let lock = NSLock()
    private let tokenStore: PairingTokenStorage
    private let rateLimiter: PairingRateLimiter
    private let pinTTL: TimeInterval
    private let now: @Sendable () -> Date

    private var cachedPairingToken: String?
    private var activePIN: ManualPINStatus?
    private var sessions: [SessionRecord] = []

    init(
        tokenStore: PairingTokenStorage = KeychainPairingTokenStore(),
        rateLimiter: PairingRateLimiter? = nil,
        pinTTL: TimeInterval = RemoteSecurityManager.defaultPinTTL,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.tokenStore = tokenStore
        self.pinTTL = max(1, pinTTL)
        self.now = now
        self.rateLimiter = rateLimiter ?? PairingRateLimiter(
            maxFailedAttempts: Self.defaultMaxFailedAttempts,
            windowSeconds: Self.defaultRateLimitWindow,
            lockoutSeconds: Self.defaultLockoutDuration,
            now: now
        )
    }

    /// Creates an isolated security manager backed by in-memory storage for deterministic tests.
    static func makeEphemeralForTesting(
        now: @escaping @Sendable () -> Date = { Date() },
        pinTTL: TimeInterval = defaultPinTTL,
        maxFailedAttempts: Int = defaultMaxFailedAttempts,
        windowSeconds: TimeInterval = defaultRateLimitWindow,
        lockoutSeconds: TimeInterval = defaultLockoutDuration
    ) -> RemoteSecurityManager {
        let limiter = PairingRateLimiter(
            maxFailedAttempts: maxFailedAttempts,
            windowSeconds: windowSeconds,
            lockoutSeconds: lockoutSeconds,
            now: now
        )
        return RemoteSecurityManager(
            tokenStore: InMemoryPairingTokenStore(),
            rateLimiter: limiter,
            pinTTL: pinTTL,
            now: now
        )
    }

    var isUsingInMemoryFallback: Bool {
        tokenStore.isUsingInMemoryFallback
    }

    /// Active 256-bit pairing token (lazily loaded from Keychain or generated with SecRandomCopyBytes).
    var pairingToken: String {
        lock.lock()
        defer { lock.unlock() }
        return ensurePairingTokenLocked()
    }

    /// Number of currently valid session digests held in memory.
    var activeSessionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return sessions.count
    }

    /// Generates a new 256-bit pairing token, persists it, revokes all active sessions, and rotates the PIN.
    @discardableResult
    func regeneratePairingToken() -> String {
        lock.lock()
        defer { lock.unlock() }

        let newToken = Self.generateRandom256BitToken()
        cachedPairingToken = newToken
        tokenStore.saveToken(newToken)
        sessions.removeAll()
        activePIN = ManualPINStatus(
            pin: Self.generateSixDigitPIN(),
            expiresAt: now().addingTimeInterval(pinTTL)
        )
        return newToken
    }

    /// Returns the pairing URL (`http://<host>:<port>/#pair=<token>`) for QR codes / handoff.
    func pairingURL(host: String, port: UInt16) -> URL? {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, port > 0 else { return nil }
        let formattedHost: String
        if trimmed.contains(":") && !trimmed.hasPrefix("[") {
            formattedHost = "[\(trimmed)]"
        } else {
            formattedHost = trimmed
        }
        let token = pairingToken
        return URL(string: "http://\(formattedHost):\(port)/#pair=\(token)")
    }

    /// Returns the current rotating 6-digit PIN, generating a fresh one if missing or expired (5-minute TTL).
    func currentManualPIN() -> ManualPINStatus {
        lock.lock()
        defer { lock.unlock() }
        return ensureManualPINLocked(at: now())
    }

    /// Immediately rotates the 6-digit manual PIN with a fresh 5-minute TTL.
    @discardableResult
    func regenerateManualPIN() -> ManualPINStatus {
        lock.lock()
        defer { lock.unlock() }
        let status = ManualPINStatus(
            pin: Self.generateSixDigitPIN(),
            expiresAt: now().addingTimeInterval(pinTTL)
        )
        activePIN = status
        return status
    }

    /// Authenticates either a 256-bit pairing token or a 6-digit manual PIN, subject to rate limiting.
    func authenticatePairing(token: String?, pin: String?, clientKey: String) -> PairingAuthResult {
        if let token, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return authenticatePairingToken(token.trimmingCharacters(in: .whitespacesAndNewlines), clientKey: clientKey)
        }
        if let pin, !pin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return authenticateManualPIN(pin.trimmingCharacters(in: .whitespacesAndNewlines), clientKey: clientKey)
        }
        let rl = rateLimiter.recordFailure(for: clientKey)
        if !rl.isAllowed {
            return .rateLimited(retryAfterSeconds: rl.retryAfterSeconds)
        }
        return .invalidCredentials(remainingAttempts: rl.remainingAttempts)
    }

    /// Validates a 256-bit pairing token using constant-time SHA-256 digest comparison and issues a session token.
    func authenticatePairingToken(_ candidateToken: String, clientKey: String) -> PairingAuthResult {
        let preCheck = rateLimiter.checkStatus(for: clientKey)
        if !preCheck.isAllowed {
            return .rateLimited(retryAfterSeconds: preCheck.retryAfterSeconds)
        }

        let expectedToken = pairingToken
        guard !candidateToken.isEmpty,
              Self.constantTimeEqualStrings(candidateToken, expectedToken) else {
            let rl = rateLimiter.recordFailure(for: clientKey)
            if !rl.isAllowed {
                return .rateLimited(retryAfterSeconds: rl.retryAfterSeconds)
            }
            return .invalidCredentials(remainingAttempts: rl.remainingAttempts)
        }

        rateLimiter.reset(for: clientKey)
        return .authenticated(sessionToken: issueSessionToken())
    }

    /// Validates a 6-digit manual PIN against the active non-expired PIN and rate-limits failed attempts.
    func authenticateManualPIN(_ candidatePIN: String, clientKey: String) -> PairingAuthResult {
        let preCheck = rateLimiter.checkStatus(for: clientKey)
        if !preCheck.isAllowed {
            return .rateLimited(retryAfterSeconds: preCheck.retryAfterSeconds)
        }

        let pinStatus = currentManualPIN()
        let isValidLengthAndDigits = candidatePIN.count == 6 && candidatePIN.allSatisfy(\.isASCII) && candidatePIN.allSatisfy(\.isNumber)
        guard isValidLengthAndDigits,
              Self.constantTimeEqualStrings(candidatePIN, pinStatus.pin) else {
            let rl = rateLimiter.recordFailure(for: clientKey)
            if !rl.isAllowed {
                return .rateLimited(retryAfterSeconds: rl.retryAfterSeconds)
            }
            return .invalidCredentials(remainingAttempts: rl.remainingAttempts)
        }

        rateLimiter.reset(for: clientKey)
        return .authenticated(sessionToken: issueSessionToken())
    }

    /// Issues a new 256-bit session token and stores only its CryptoKit SHA-256 digest in memory.
    func issueSessionToken() -> String {
        let rawToken = Self.generateRandom256BitToken()
        let digest = Self.sha256Digest(for: rawToken)
        let currentTime = now()

        lock.lock()
        defer { lock.unlock() }
        if sessions.count >= Self.maxStoredSessions {
            if let oldestIndex = sessions.indices.min(by: { sessions[$0].lastUsedAt < sessions[$1].lastUsedAt }) {
                sessions.remove(at: oldestIndex)
            }
        }
        sessions.append(SessionRecord(digest: digest, createdAt: currentTime, lastUsedAt: currentTime))
        return rawToken
    }

    /// Validates a session token against stored SHA-256 digests using constant-time `timingsafe_bcmp`.
    func validateSessionToken(_ candidateToken: String) -> Bool {
        guard !candidateToken.isEmpty,
              candidateToken.utf8.count <= 256,
              candidateToken.unicodeScalars.allSatisfy({ $0.isASCII && !$0.properties.isWhitespace }) else {
            return false
        }

        let candidateDigest = Self.sha256Digest(for: candidateToken)
        let currentTime = now()

        lock.lock()
        defer { lock.unlock() }

        var matchedIndex: Int?
        for index in sessions.indices {
            if Self.constantTimeEqual(candidateDigest, sessions[index].digest) {
                matchedIndex = index
            }
        }

        if let matchedIndex {
            sessions[matchedIndex].lastUsedAt = currentTime
            return true
        }
        return false
    }

    /// Extracts Cookie (`ympro_session`), `Authorization: Bearer`, or `Sec-WebSocket-Protocol: ympro-auth.<token>`
    /// credentials from HTTP headers and returns the first valid credential.
    func validateRequest(headers: [String: String]) -> SessionCredential? {
        let credentials = Self.extractSessionCredentials(from: headers)
        for credential in credentials where validateSessionToken(credential.token) {
            return credential
        }
        return nil
    }

    /// Revokes all issued sessions immediately.
    func revokeAllSessions() {
        lock.lock()
        defer { lock.unlock() }
        sessions.removeAll()
    }

    func rateLimitStatus(for clientKey: String) -> RateLimitResult {
        rateLimiter.checkStatus(for: clientKey)
    }

    /// Formats an `HttpOnly; SameSite=Strict` cookie suitable for LAN HTTP connections.
    func sessionCookieHeaderValue(for token: String, maxAgeSeconds: Int = 60 * 60 * 24 * 30) -> String {
        "\(Self.sessionCookieName)=\(token); Path=/; HttpOnly; SameSite=Strict; Max-Age=\(max(0, maxAgeSeconds))"
    }

    func clearSessionCookieHeaderValue() -> String {
        "\(Self.sessionCookieName)=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0"
    }

    // MARK: - Private Locked Helpers

    private func ensurePairingTokenLocked() -> String {
        if let cached = cachedPairingToken, !cached.isEmpty {
            return cached
        }
        if let stored = tokenStore.loadToken(), !stored.isEmpty {
            cachedPairingToken = stored
            return stored
        }
        let generated = Self.generateRandom256BitToken()
        cachedPairingToken = generated
        tokenStore.saveToken(generated)
        return generated
    }

    private func ensureManualPINLocked(at currentTime: Date) -> ManualPINStatus {
        if let current = activePIN, currentTime < current.expiresAt {
            return current
        }
        let fresh = ManualPINStatus(
            pin: Self.generateSixDigitPIN(),
            expiresAt: currentTime.addingTimeInterval(pinTTL)
        )
        activePIN = fresh
        return fresh
    }

    // MARK: - Cryptography & Constant-Time Comparison

    /// Generates a 256-bit CSPRNG token encoded as URL-safe Base64 without padding (43 characters).
    static func generateRandom256BitToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            for index in bytes.indices {
                bytes[index] = UInt8.random(in: UInt8.min...UInt8.max, using: &rng)
            }
        }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Generates a uniform zero-padded 6-digit PIN without modulo bias using `SecRandomCopyBytes`.
    static func generateSixDigitPIN() -> String {
        let upperBound: UInt32 = 1_000_000
        let limit: UInt32 = UInt32.max - (UInt32.max % upperBound)

        var value: UInt32 = 0
        repeat {
            var bytes = [UInt8](repeating: 0, count: MemoryLayout<UInt32>.size)
            let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            if status == errSecSuccess {
                value = bytes.withUnsafeBytes { $0.load(as: UInt32.self) }
            } else {
                value = UInt32.random(in: UInt32.min...UInt32.max)
            }
        } while value >= limit

        return String(format: "%06u", value % upperBound)
    }

    static func sha256Digest(for token: String) -> Data {
        Data(SHA256.hash(data: Data(token.utf8)))
    }

    /// Constant-time comparison backed by Darwin `timingsafe_bcmp`.
    static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        if lhs.isEmpty { return true }
        return lhs.withUnsafeBytes { lhsPtr in
            rhs.withUnsafeBytes { rhsPtr in
                guard let lhsBase = lhsPtr.baseAddress, let rhsBase = rhsPtr.baseAddress else {
                    return false
                }
                return timingsafe_bcmp(lhsBase, rhsBase, lhs.count) == 0
            }
        }
    }

    /// Compares two strings via SHA-256 digests and `timingsafe_bcmp` so length and content stay constant-time.
    static func constantTimeEqualStrings(_ lhs: String, _ rhs: String) -> Bool {
        constantTimeEqual(sha256Digest(for: lhs), sha256Digest(for: rhs))
    }

    // MARK: - HTTP / WebSocket Header Parsing

    /// Extracts credentials from `Authorization: Bearer`, `Sec-WebSocket-Protocol: ympro-auth.<token>`,
    /// and `Cookie: ympro_session=<token>`.
    static func extractSessionCredentials(from headers: [String: String]) -> [SessionCredential] {
        var credentials: [SessionCredential] = []

        if let authHeader = headerValue(named: "Authorization", in: headers) {
            let trimmed = authHeader.trimmingCharacters(in: .whitespacesAndNewlines)
            if let spaceIdx = trimmed.firstIndex(where: { $0.isWhitespace }) {
                let scheme = trimmed[..<spaceIdx]
                if scheme.caseInsensitiveCompare("Bearer") == .orderedSame {
                    let token = trimmed[trimmed.index(after: spaceIdx)...]
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !token.isEmpty {
                        credentials.append(SessionCredential(
                            token: token,
                            source: .bearer,
                            matchedSubprotocol: nil
                        ))
                    }
                }
            }
        }

        if let wsProtoHeader = headerValue(named: "Sec-WebSocket-Protocol", in: headers) {
            let candidates = wsProtoHeader.split(separator: ",", omittingEmptySubsequences: true)
            for rawCandidate in candidates {
                let candidate = rawCandidate.trimmingCharacters(in: .whitespacesAndNewlines)
                if candidate.hasPrefix(webSocketAuthProtocolPrefix) {
                    let token = String(candidate.dropFirst(webSocketAuthProtocolPrefix.count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !token.isEmpty {
                        credentials.append(SessionCredential(
                            token: token,
                            source: .webSocketProtocol,
                            matchedSubprotocol: candidate
                        ))
                    }
                }
            }
        }

        if let cookieHeader = headerValue(named: "Cookie", in: headers) {
            let pairs = cookieHeader.split(separator: ";", omittingEmptySubsequences: true)
            for pair in pairs {
                guard let eqIdx = pair.firstIndex(of: "=") else { continue }
                let name = pair[..<eqIdx].trimmingCharacters(in: .whitespacesAndNewlines)
                guard name == sessionCookieName else { continue }
                var value = pair[pair.index(after: eqIdx)...].trimmingCharacters(in: .whitespacesAndNewlines)
                if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
                    value = String(value.dropFirst().dropLast())
                }
                if !value.isEmpty {
                    credentials.append(SessionCredential(
                        token: value,
                        source: .cookie,
                        matchedSubprotocol: nil
                    ))
                }
            }
        }

        return credentials
    }

    private static func headerValue(named targetName: String, in headers: [String: String]) -> String? {
        for (key, value) in headers where key.caseInsensitiveCompare(targetName) == .orderedSame {
            return value
        }
        return nil
    }

    // MARK: - Network Interfaces, Host Whitelist, Origin Guard, and Artwork Path Sanitizer

    /// Discovers active non-loopback IPv4 addresses on `en*`, `bridge*`, and `utun*` interfaces via `getifaddrs`.
    static func activeIPv4Addresses() -> [String] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else {
            return []
        }
        defer { freeifaddrs(ifaddr) }

        var enAddresses: [String] = []
        var bridgeAddresses: [String] = []
        var utunAddresses: [String] = []

        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let ptr = cursor {
            defer { cursor = ptr.pointee.ifa_next }

            let flags = Int32(ptr.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_RUNNING) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let sa = ptr.pointee.ifa_addr,
                  sa.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }

            let name = String(cString: ptr.pointee.ifa_name)
            let bucket: Int
            if name.hasPrefix("en") {
                bucket = 0
            } else if name.hasPrefix("bridge") {
                bucket = 1
            } else if name.hasPrefix("utun") {
                bucket = 2
            } else {
                continue
            }

            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                sa,
                socklen_t(sa.pointee.sa_len),
                &hostBuffer,
                socklen_t(hostBuffer.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }
            let ipBytes = hostBuffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
            let ip = String(decoding: ipBytes, as: UTF8.self)
            guard !ip.isEmpty,
                  ip != "0.0.0.0",
                  !ip.hasPrefix("127."),
                  !ip.hasPrefix("169.254.") else {
                continue
            }

            switch bucket {
            case 0: enAddresses.append(ip)
            case 1: bridgeAddresses.append(ip)
            default: utunAddresses.append(ip)
            }
        }

        var seen = Set<String>()
        var ordered: [String] = []
        for ip in enAddresses + bridgeAddresses + utunAddresses where seen.insert(ip).inserted {
            ordered.append(ip)
        }
        return ordered
    }

    /// Normalizes a peer address (e.g. from `NWConnection`) for consistent rate limiting.
    static func normalizedClientKey(_ rawClientAddress: String) -> String {
        var cleaned = rawClientAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("[") && cleaned.hasSuffix("]") && cleaned.count > 2 {
            cleaned = String(cleaned.dropFirst().dropLast())
        }
        if let pct = cleaned.firstIndex(of: "%") {
            cleaned = String(cleaned[..<pct])
        }
        if let v6 = IPv6Address(cleaned) {
            if let v4 = v6.asIPv4 {
                return v4.debugDescription
            }
            return v6.debugDescription
        }
        if let v4 = IPv4Address(cleaned) {
            return v4.debugDescription
        }
        return cleaned.lowercased()
    }

    /// Extracts a normalized peer IP identifier from a Network framework `NWEndpoint`.
    static func normalizedClientKey(from endpoint: NWEndpoint) -> String {
        switch endpoint {
        case .hostPort(let host, _):
            switch host {
            case .ipv4(let addr):
                return addr.debugDescription
            case .ipv6(let addr):
                return addr.asIPv4?.debugDescription ?? addr.debugDescription
            case .name(let name, _):
                return normalizedClientKey(name)
            @unknown default:
                return normalizedClientKey(String(describing: host))
            }
        default:
            return normalizedClientKey(String(describing: endpoint))
        }
    }

    /// Builds the allowed hostname set for DNS-rebinding protection.
    static func allowedHostNames(
        lanAddresses: [String] = activeIPv4Addresses(),
        hostName: String = ProcessInfo.processInfo.hostName
    ) -> Set<String> {
        var allowed: Set<String> = ["localhost", "127.0.0.1", "::1", "[::1]"]
        for ip in lanAddresses {
            let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !trimmed.isEmpty {
                allowed.insert(trimmed)
            }
        }

        var normalizedHost = hostName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalizedHost.hasSuffix(".") {
            normalizedHost.removeLast()
        }
        if !normalizedHost.isEmpty {
            allowed.insert(normalizedHost)
            let baseName: String
            if normalizedHost.hasSuffix(".local") {
                baseName = String(normalizedHost.dropLast(".local".count))
            } else if let dotIdx = normalizedHost.firstIndex(of: ".") {
                baseName = String(normalizedHost[..<dotIdx])
            } else {
                baseName = normalizedHost
            }
            if !baseName.isEmpty {
                allowed.insert(baseName)
                allowed.insert("\(baseName).local")
            }
        }

        return allowed
    }

    /// Validates the HTTP `Host` header against bound LAN IPs, loopback (`localhost`, `127.0.0.1`, `[::1]`),
    /// and the Mac's host name + `.local` variants on the active server port.
    static func isValidHostHeader(
        _ hostHeader: String?,
        activePort: UInt16,
        lanAddresses: [String] = activeIPv4Addresses(),
        hostName: String = ProcessInfo.processInfo.hostName
    ) -> Bool {
        guard activePort > 0,
              let rawHeader = hostHeader,
              let parsed = parseHostAndPort(rawHeader) else {
            return false
        }

        if let port = parsed.port {
            guard port == activePort else { return false }
        } else {
            guard activePort == 80 else { return false }
        }

        let allowed = allowedHostNames(lanAddresses: lanAddresses, hostName: hostName)
        return allowed.contains(parsed.host)
    }

    /// Validates the `Origin` header when present (requires `http`, allowed host, and matching active port).
    /// Absent `Origin` headers pass; explicit `Origin: null` or malformed origins are rejected.
    static func isValidOriginHeader(
        _ originHeader: String?,
        activePort: UInt16,
        lanAddresses: [String] = activeIPv4Addresses(),
        hostName: String = ProcessInfo.processInfo.hostName
    ) -> Bool {
        guard let originHeader else {
            return true
        }
        guard activePort > 0 else {
            return false
        }

        let trimmed = originHeader.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.caseInsensitiveCompare("null") != .orderedSame else {
            return false
        }

        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme,
              scheme.caseInsensitiveCompare("http") == .orderedSame,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              components.path.isEmpty,
              let rawHost = components.host,
              !rawHost.isEmpty else {
            return false
        }

        let portMatches: Bool
        if let port = components.port {
            portMatches = port == Int(activePort)
        } else {
            portMatches = activePort == 80
        }
        guard portMatches else { return false }

        var normalizedHost = rawHost.lowercased()
        if normalizedHost.hasSuffix(".") {
            normalizedHost.removeLast()
        }
        let allowed = allowedHostNames(lanAddresses: lanAddresses, hostName: hostName)
        if allowed.contains(normalizedHost) {
            return true
        }
        if normalizedHost.hasPrefix("[") && normalizedHost.hasSuffix("]") && normalizedHost.count > 2 {
            let unbracketed = String(normalizedHost.dropFirst().dropLast())
            return allowed.contains(unbracketed)
        }
        return false
    }

    /// Enforces `^[A-Za-z0-9_-]+\.(jpg|jpeg|png)$` and verifies resolution stays inside `artworkCacheDirectory`.
    static func sanitizedArtworkFilename(
        _ filename: String,
        cacheDirectory: URL? = ImageDownsampler.artworkCacheDirectory()
    ) -> String? {
        guard !filename.isEmpty, filename.utf8.count <= 255 else {
            return nil
        }

        let range = NSRange(filename.startIndex..<filename.endIndex, in: filename)
        guard artworkFilenameRegex.firstMatch(in: filename, options: [], range: range) != nil else {
            return nil
        }

        guard let baseDirectory = cacheDirectory?.standardizedFileURL else {
            return nil
        }
        let basePrefix = baseDirectory.path.hasSuffix("/") ? baseDirectory.path : baseDirectory.path + "/"
        let candidateURL = baseDirectory.appendingPathComponent(filename, isDirectory: false).standardizedFileURL
        guard candidateURL.path.hasPrefix(basePrefix) else {
            return nil
        }

        if FileManager.default.fileExists(atPath: candidateURL.path) {
            let realBase = baseDirectory.resolvingSymlinksInPath()
            let realBasePrefix = realBase.path.hasSuffix("/") ? realBase.path : realBase.path + "/"
            let realCandidate = candidateURL.resolvingSymlinksInPath()
            guard realCandidate.path.hasPrefix(realBasePrefix) else {
                return nil
            }
        }

        return filename
    }

    /// Resolves a sanitized artwork filename to a standardized file URL inside `cacheDirectory`.
    static func resolvedArtworkFileURL(
        for filename: String,
        cacheDirectory: URL? = ImageDownsampler.artworkCacheDirectory()
    ) -> URL? {
        guard let safe = sanitizedArtworkFilename(filename, cacheDirectory: cacheDirectory),
              let baseDirectory = cacheDirectory?.standardizedFileURL else {
            return nil
        }
        return baseDirectory.appendingPathComponent(safe, isDirectory: false).standardizedFileURL
    }

    private static func parseHostAndPort(_ rawValue: String) -> (host: String, port: UInt16?)? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("@"),
              !trimmed.contains("?"),
              !trimmed.contains("#"),
              !trimmed.contains(where: { $0.isWhitespace }) else {
            return nil
        }

        if trimmed.hasPrefix("[") {
            guard let closeIdx = trimmed.firstIndex(of: "]") else { return nil }
            let inner = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx]).lowercased()
            guard !inner.isEmpty, IPv6Address(inner) != nil else { return nil }

            let remainder = trimmed[trimmed.index(after: closeIdx)...]
            if remainder.isEmpty {
                return (inner, nil)
            }
            guard remainder.hasPrefix(":") else { return nil }
            let portStr = String(remainder.dropFirst())
            guard let port = parseStrictPort(portStr) else { return nil }
            return (inner, port)
        }

        guard !trimmed.contains("[") && !trimmed.contains("]") else {
            return nil
        }

        let colonParts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        if colonParts.count == 1 {
            var host = String(colonParts[0]).lowercased()
            if host.hasSuffix(".") { host.removeLast() }
            return host.isEmpty ? nil : (host, nil)
        } else if colonParts.count == 2 {
            var host = String(colonParts[0]).lowercased()
            if host.hasSuffix(".") { host.removeLast() }
            guard !host.isEmpty, let port = parseStrictPort(String(colonParts[1])) else {
                return nil
            }
            return (host, port)
        }
        return nil
    }

    private static func parseStrictPort(_ rawPort: String) -> UInt16? {
        guard !rawPort.isEmpty,
              rawPort.allSatisfy(\.isASCII),
              rawPort.allSatisfy(\.isNumber),
              let port = UInt16(rawPort),
              port > 0 else {
            return nil
        }
        return port
    }
}
