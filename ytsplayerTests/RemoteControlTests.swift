// RemoteControlTests.swift
// ytsplayerTests

import XCTest
import CoreAudio
import GRDB
import Network
@testable import YM_Pro

final class RemoteControlTests: XCTestCase {

    private static let trackedStandardDefaultsKeys = [
        "isBitPerfect",
        "hogModeEnabled",
        "dspEqEnabled",
        "dspCrossfeedEnabled",
        "allowDownsampling",
        "outputDeviceUID",
        "outputDeviceID",
        "repeatMode",
        "replayGainMode",
        "perOutputEQLockEnabled",
        "perOutputEQProfilesJSON",
        "dspEqGains",
        "dspEqPreampDB",
        "dspEqPresetName",
        "useAppleAtmosDecoder",
        "hdmiDiscreteSurroundEnabled"
    ]

    private nonisolated(unsafe) var savedStandardDefaults: [String: Any] = [:]

    override func setUpWithError() throws {
        try super.setUpWithError()
        savedStandardDefaults = [:]
        for key in Self.trackedStandardDefaultsKeys {
            if let value = UserDefaults.standard.object(forKey: key) {
                savedStandardDefaults[key] = value
            }
        }
        for key in ["isBitPerfect", "hogModeEnabled", "dspEqEnabled", "dspCrossfeedEnabled", "repeatMode", "perOutputEQLockEnabled", "useAppleAtmosDecoder"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    override func tearDownWithError() throws {
        for key in Self.trackedStandardDefaultsKeys {
            if let value = savedStandardDefaults[key] {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        savedStandardDefaults = [:]
        try super.tearDownWithError()
    }

    // MARK: - 1. Security & Rate Limiting (RemoteSecurityManager)

    func testPairingTokenRegenerationInvalidatesSessionsAndBuildsFragmentURL() {
        let security = RemoteSecurityManager.makeEphemeralForTesting()
        let initialToken = security.pairingToken
        XCTAssertEqual(initialToken.count, 43, "256-bit URL-safe base64 token without padding must be 43 chars")

        let firstAuth = security.authenticatePairingToken(initialToken, clientKey: "192.168.1.20")
        guard case .authenticated(let sessionToken) = firstAuth else {
            return XCTFail("Expected initial pairing token authentication to succeed, got \(firstAuth)")
        }
        XCTAssertTrue(security.validateSessionToken(sessionToken))
        XCTAssertEqual(security.activeSessionCount, 1)

        let rotatedToken = security.regeneratePairingToken()
        XCTAssertNotEqual(rotatedToken, initialToken)
        XCTAssertFalse(security.validateSessionToken(sessionToken), "Regenerating pairing token must invalidate existing sessions")
        XCTAssertEqual(security.activeSessionCount, 0)

        let oldAttempt = security.authenticatePairingToken(initialToken, clientKey: "192.168.1.20")
        XCTAssertEqual(oldAttempt, .invalidCredentials(remainingAttempts: 4))

        let newAttempt = security.authenticatePairingToken(rotatedToken, clientKey: "192.168.1.20")
        guard case .authenticated(let newSessionToken) = newAttempt else {
            return XCTFail("Expected rotated pairing token authentication to succeed, got \(newAttempt)")
        }
        XCTAssertTrue(security.validateSessionToken(newSessionToken))

        let lanURL = security.pairingURL(host: "192.168.1.42", port: 8848)
        XCTAssertEqual(lanURL?.absoluteString, "http://192.168.1.42:8848/#pair=\(rotatedToken)")
        XCTAssertEqual(lanURL?.fragment, "pair=\(rotatedToken)")

        let ipv6URL = security.pairingURL(host: "::1", port: 8848)
        XCTAssertEqual(ipv6URL?.absoluteString, "http://[::1]:8848/#pair=\(rotatedToken)")

        XCTAssertNil(security.pairingURL(host: "   ", port: 8848))
        XCTAssertNil(security.pairingURL(host: "192.168.1.42", port: 0))
    }

    func testManualPINExpiryRateLimitingAndResetOnSecretRotation() {
        let start = Date(timeIntervalSince1970: 1_780_000_000)
        let clock = TestClock(initial: start)
        let security = RemoteSecurityManager.makeEphemeralForTesting(
            now: { clock.now },
            pinTTL: 300,
            maxFailedAttempts: 5,
            windowSeconds: 60,
            lockoutSeconds: 60
        )

        let initialPIN = security.currentManualPIN()
        XCTAssertEqual(initialPIN.pin.count, 6)
        XCTAssertTrue(initialPIN.pin.allSatisfy { $0.isASCII && $0.isNumber })
        XCTAssertEqual(initialPIN.remainingSeconds(at: clock.now), 300)

        // Advance just under TTL -> same PIN remains valid
        clock.advance(by: 299)
        XCTAssertEqual(security.currentManualPIN(), initialPIN)
        XCTAssertEqual(security.currentManualPIN().remainingSeconds(at: clock.now), 1)
        guard case .authenticated = security.authenticateManualPIN(initialPIN.pin, clientKey: "192.168.1.30") else {
            return XCTFail("PIN should still authenticate before TTL expiry")
        }

        // Advance past 300s TTL -> new expiry window is issued cleanly
        clock.advance(by: 2)
        let refreshedPIN = security.currentManualPIN()
        XCTAssertGreaterThan(refreshedPIN.expiresAt, initialPIN.expiresAt)
        XCTAssertEqual(refreshedPIN.remainingSeconds(at: clock.now), 300)

        // Secret rotation resets active sessions and rotates the manual PIN with a fresh TTL
        clock.advance(by: 15)
        var rotatedPINStatus = security.currentManualPIN()
        let beforeRotationExpiresAt = rotatedPINStatus.expiresAt
        _ = security.regeneratePairingToken()
        rotatedPINStatus = security.currentManualPIN()
        XCTAssertGreaterThan(rotatedPINStatus.expiresAt, beforeRotationExpiresAt)
        XCTAssertEqual(rotatedPINStatus.remainingSeconds(at: clock.now), 300)
        XCTAssertEqual(security.activeSessionCount, 0)

        // Ensure an explicit distinct PIN after rotation rejects the stale PIN
        let stalePin = rotatedPINStatus.pin
        var distinctStatus = security.regenerateManualPIN()
        while distinctStatus.pin == stalePin {
            distinctStatus = security.regenerateManualPIN()
        }
        let staleAttempt = security.authenticateManualPIN(stalePin, clientKey: "192.168.1.31")
        XCTAssertEqual(staleAttempt, .invalidCredentials(remainingAttempts: 4))

        // Reset client key and verify 5 failed attempts within 60s trigger lockout
        let attackerIP = "192.168.1.50"
        let wrongPIN = distinctStatus.pin == "000000" ? "999999" : "000000"
        for expectedRemaining in stride(from: 4, through: 1, by: -1) {
            let result = security.authenticateManualPIN(wrongPIN, clientKey: attackerIP)
            XCTAssertEqual(result, .invalidCredentials(remainingAttempts: expectedRemaining))
            clock.advance(by: 5)
        }

        let fifthFailure = security.authenticateManualPIN(wrongPIN, clientKey: attackerIP)
        XCTAssertEqual(fifthFailure, .rateLimited(retryAfterSeconds: 60))
        XCTAssertTrue(security.rateLimitStatus(for: attackerIP).isLockedOut)

        // Even the real PIN is blocked while locked out
        let lockedOutValidAttempt = security.authenticateManualPIN(distinctStatus.pin, clientKey: attackerIP)
        XCTAssertEqual(lockedOutValidAttempt, .rateLimited(retryAfterSeconds: 60))

        // Unrelated client IP remains unaffected
        let innocentAttempt = security.authenticateManualPIN(distinctStatus.pin, clientKey: "192.168.1.99")
        guard case .authenticated = innocentAttempt else {
            return XCTFail("Rate limiter should isolate lockouts per client key")
        }

        // Advance past 60s lockout -> valid PIN succeeds again
        clock.advance(by: 60)
        XCTAssertFalse(security.rateLimitStatus(for: attackerIP).isLockedOut)
        let recoveredAttempt = security.authenticateManualPIN(distinctStatus.pin, clientKey: attackerIP)
        guard case .authenticated = recoveredAttempt else {
            return XCTFail("Client should recover after 60s lockout window expires")
        }
    }

    func testHostAndOriginValidationGuards() {
        let lanIPs = ["192.168.1.55", "10.0.0.12"]
        let hostName = "Studio-MacBook.local"
        let port: UInt16 = 8848

        // Host header checks
        XCTAssertFalse(RemoteSecurityManager.isValidHostHeader("evil.com:8848", activePort: port, lanAddresses: lanIPs, hostName: hostName))
        XCTAssertFalse(RemoteSecurityManager.isValidHostHeader("evil.com", activePort: port, lanAddresses: lanIPs, hostName: hostName))
        XCTAssertFalse(RemoteSecurityManager.isValidHostHeader("localhost:9999", activePort: port, lanAddresses: lanIPs, hostName: hostName))
        XCTAssertFalse(RemoteSecurityManager.isValidHostHeader("localhost", activePort: port, lanAddresses: lanIPs, hostName: hostName))
        XCTAssertFalse(RemoteSecurityManager.isValidHostHeader(nil, activePort: port, lanAddresses: lanIPs, hostName: hostName))
        XCTAssertFalse(RemoteSecurityManager.isValidHostHeader("", activePort: port, lanAddresses: lanIPs, hostName: hostName))
        XCTAssertFalse(RemoteSecurityManager.isValidHostHeader("user@localhost:8848", activePort: port, lanAddresses: lanIPs, hostName: hostName))
        XCTAssertFalse(RemoteSecurityManager.isValidHostHeader("localhost:8848/path", activePort: port, lanAddresses: lanIPs, hostName: hostName))

        XCTAssertTrue(RemoteSecurityManager.isValidHostHeader("192.168.1.55:8848", activePort: port, lanAddresses: lanIPs, hostName: hostName))
        XCTAssertTrue(RemoteSecurityManager.isValidHostHeader("localhost:8848", activePort: port, lanAddresses: lanIPs, hostName: hostName))
        XCTAssertTrue(RemoteSecurityManager.isValidHostHeader("127.0.0.1:8848", activePort: port, lanAddresses: lanIPs, hostName: hostName))
        XCTAssertTrue(RemoteSecurityManager.isValidHostHeader("[::1]:8848", activePort: port, lanAddresses: lanIPs, hostName: hostName))
        XCTAssertTrue(RemoteSecurityManager.isValidHostHeader("studio-macbook.local:8848", activePort: port, lanAddresses: lanIPs, hostName: hostName))
        XCTAssertTrue(RemoteSecurityManager.isValidHostHeader("localhost", activePort: 80, lanAddresses: lanIPs, hostName: hostName))

        // Origin header checks
        XCTAssertFalse(RemoteSecurityManager.isValidOriginHeader("https://evil.com", activePort: port, lanAddresses: lanIPs, hostName: hostName))
        XCTAssertFalse(RemoteSecurityManager.isValidOriginHeader("http://evil.com:8848", activePort: port, lanAddresses: lanIPs, hostName: hostName))
        XCTAssertFalse(RemoteSecurityManager.isValidOriginHeader("https://localhost:8848", activePort: port, lanAddresses: lanIPs, hostName: hostName))
        XCTAssertFalse(RemoteSecurityManager.isValidOriginHeader("http://127.0.0.1:9999", activePort: port, lanAddresses: lanIPs, hostName: hostName))
        XCTAssertFalse(RemoteSecurityManager.isValidOriginHeader("http://localhost:8848/subpath", activePort: port, lanAddresses: lanIPs, hostName: hostName))
        XCTAssertFalse(RemoteSecurityManager.isValidOriginHeader("null", activePort: port, lanAddresses: lanIPs, hostName: hostName))
        XCTAssertFalse(RemoteSecurityManager.isValidOriginHeader("", activePort: port, lanAddresses: lanIPs, hostName: hostName))

        XCTAssertTrue(RemoteSecurityManager.isValidOriginHeader(nil, activePort: port, lanAddresses: lanIPs, hostName: hostName))
        XCTAssertTrue(RemoteSecurityManager.isValidOriginHeader("http://localhost:8848", activePort: port, lanAddresses: lanIPs, hostName: hostName))
        XCTAssertTrue(RemoteSecurityManager.isValidOriginHeader("http://127.0.0.1:8848", activePort: port, lanAddresses: lanIPs, hostName: hostName))
        XCTAssertTrue(RemoteSecurityManager.isValidOriginHeader("http://192.168.1.55:8848", activePort: port, lanAddresses: lanIPs, hostName: hostName))
        XCTAssertTrue(RemoteSecurityManager.isValidOriginHeader("http://studio-macbook.local:8848", activePort: port, lanAddresses: lanIPs, hostName: hostName))
    }

    func testArtworkFilenameSanitizationAndPathResolution() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoteArtworkTests_\(UUID().uuidString)", isDirectory: true)
        let cacheDir = tempRoot.appendingPathComponent("artwork", isDirectory: true)
        let outsideFile = tempRoot.appendingPathComponent("outside.jpg")
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: outsideFile)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let rejectedInputs = [
            "..%2F..%2Fetc%2Fpasswd",
            "..%2F..%2Fetc%2Fpasswd.jpg",
            "../secret.png",
            "/etc/passwd",
            "cover.svg",
            ".svg",
            "hashed123.jpg\n",
            "nested/hashed123.jpg",
            ""
        ]
        for candidate in rejectedInputs {
            XCTAssertNil(
                RemoteSecurityManager.sanitizedArtworkFilename(candidate, cacheDirectory: cacheDir),
                "Expected sanitization to reject '\(candidate)'"
            )
            XCTAssertNil(
                RemoteSecurityManager.resolvedArtworkFileURL(for: candidate, cacheDirectory: cacheDir),
                "Expected path resolution to reject '\(candidate)'"
            )
        }

        // Symlink inside cache pointing outside must be rejected
        let symlinkInsideCache = cacheDir.appendingPathComponent("symlink_escape.jpg")
        try FileManager.default.createSymbolicLink(at: symlinkInsideCache, withDestinationURL: outsideFile)
        XCTAssertNil(
            RemoteSecurityManager.sanitizedArtworkFilename("symlink_escape.jpg", cacheDirectory: cacheDir),
            "Symlink escaping artwork cache directory must be rejected"
        )

        let validNames = [
            "0123456789abcdef0123456789abcdef.jpg",
            "album_cover-01.png",
            "front-art.jpeg"
        ]
        let standardizedCachePrefix = cacheDir.standardizedFileURL.path.hasSuffix("/")
            ? cacheDir.standardizedFileURL.path
            : cacheDir.standardizedFileURL.path + "/"

        for valid in validNames {
            XCTAssertEqual(
                RemoteSecurityManager.sanitizedArtworkFilename(valid, cacheDirectory: cacheDir),
                valid
            )
            let resolved = try XCTUnwrap(
                RemoteSecurityManager.resolvedArtworkFileURL(for: valid, cacheDirectory: cacheDir)
            )
            XCTAssertTrue(resolved.path.hasPrefix(standardizedCachePrefix))
            XCTAssertEqual(resolved.lastPathComponent, valid)
        }
    }

    // MARK: - 2. Protocol & Command Safety (RemoteProtocolModels)

    @MainActor
    func testRemoteTrackAndSnapshotPrivacyAndWaveformNormalization() throws {
        let secretTrack = TrackViewModel(
            id: 42,
            filePath: "/Users/privateuser/Music/SecretVault/01 - Hidden.flac",
            title: "Hidden Master",
            trackNumber: 1,
            discNumber: 1,
            duration: 245.5,
            sampleRate: 192_000,
            bitDepth: 24,
            artistName: "Test Artist",
            albumTitle: "Private Album",
            albumArtworkPath: "aabbccddeeff00112233445566778899.jpg",
            lyrics: nil,
            fileSize: 80_000_000,
            bitrate: 4_500_000,
            channels: 2,
            playCount: 3,
            isFavorite: true,
            genre: "Jazz",
            composer: nil,
            comment: nil,
            publisher: nil,
            isrc: nil,
            bpm: nil
        )
        let traversalArtworkTrack = TrackViewModel(
            id: 43,
            filePath: "/Users/privateuser/Music/SecretVault/02 - Next.wav",
            title: "Second Track",
            trackNumber: 2,
            discNumber: 1,
            duration: 180.0,
            sampleRate: 44_100,
            bitDepth: 16,
            artistName: "Test Artist",
            albumTitle: "Private Album",
            albumArtworkPath: "../outside/cover.svg",
            lyrics: nil,
            fileSize: 20_000_000,
            bitrate: 1_411_200,
            channels: 2,
            playCount: 0,
            isFavorite: false
        )

        let trackDTO = RemoteTrackDTO.from(track: secretTrack, waveformPeaks: [0, 50, 150])
        XCTAssertEqual(trackDTO.artworkURL, "/api/artwork/aabbccddeeff00112233445566778899.jpg")
        XCTAssertEqual(trackDTO.formatLabel, "FLAC")
        XCTAssertEqual(trackDTO.waveformPeaks.count, 48)
        XCTAssertTrue(trackDTO.waveformPeaks.allSatisfy { (12...100).contains($0) })

        let unsafeTrackDTO = RemoteTrackDTO.from(track: traversalArtworkTrack, waveformPeaks: nil)
        XCTAssertNil(unsafeTrackDTO.artworkURL, "Traversal / SVG artwork path must not be exposed")
        XCTAssertEqual(unsafeTrackDTO.waveformPeaks.count, 48)
        XCTAssertTrue(unsafeTrackDTO.waveformPeaks.allSatisfy { (12...100).contains($0) })

        // Verify downsampling > 48 bars and float waveform peaks stay 48 bars in 12...100
        let oversizedPeaks = (0..<120).map { $0 % 2 == 0 ? -40 : 250 }
        let normalizedFromLarge = RemoteTrackDTO.normalizedWaveformPeaks(oversizedPeaks)
        XCTAssertEqual(normalizedFromLarge.count, 48)
        XCTAssertTrue(normalizedFromLarge.allSatisfy { (12...100).contains($0) })

        let normalizedFromFloats = RemoteTrackDTO.normalizedWaveformPeaks(fromFloats: [-0.5, 0.0, 0.5, 1.5, .nan, .infinity])
        XCTAssertEqual(normalizedFromFloats.count, 48)
        XCTAssertTrue(normalizedFromFloats.allSatisfy { (12...100).contains($0) })

        let engine = CoreAudioHALEngine()
        let vm = PlaybackViewModel(halEngine: engine)
        defer {
            vm.clearQueue()
            _ = engine.setHogModeSafe(false)
            engine.stopPlayback()
        }
        vm.queue = [QueueItem(track: secretTrack), QueueItem(track: traversalArtworkTrack)]
        vm.queueIndex = 99 // Out of range should safely normalize to 0 in snapshot
        vm.currentTrack = secretTrack

        let snapshot = RemoteStateSnapshot.from(playbackVM: vm, allowHardwareControl: true)
        XCTAssertEqual(snapshot.queueIndex, 0)

        let encodedData = try JSONEncoder().encode(snapshot)
        let encodedJSON = try XCTUnwrap(String(data: encodedData, encoding: .utf8))
        XCTAssertFalse(encodedJSON.contains("filePath"))
        XCTAssertFalse(encodedJSON.contains("/Users/privateuser"))
        XCTAssertFalse(encodedJSON.contains("SecretVault"))
        XCTAssertFalse(encodedJSON.contains(".flac"))
        XCTAssertFalse(encodedJSON.contains(".wav"))

        let jsonObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: encodedData) as? [String: Any])
        let currentTrackDict = try XCTUnwrap(jsonObj["currentTrack"] as? [String: Any])
        XCTAssertNil(currentTrackDict["filePath"])
        let queueArray = try XCTUnwrap(jsonObj["queue"] as? [[String: Any]])
        XCTAssertEqual(queueArray.count, 2)
        for item in queueArray {
            XCTAssertNil(item["filePath"])
        }
    }

    @MainActor
    func testRemoteCommandDecodingClampingAndQueueBoundsSafety() throws {
        let decoder = JSONDecoder()

        let seekLow = try decoder.decode(
            RemoteCommand.self,
            from: Data(#"{"type":"command","action":"seek","fraction":-0.45}"#.utf8)
        )
        XCTAssertEqual(seekLow.action, .seek(fraction: 0.0))

        let seekHigh = try decoder.decode(
            RemoteCommand.self,
            from: Data(#"{"type":"command","action":"seek","fraction":1.8}"#.utf8)
        )
        XCTAssertEqual(seekHigh.action, .seek(fraction: 1.0))

        let volLow = try decoder.decode(
            RemoteCommand.self,
            from: Data(#"{"type":"command","action":"setVolume","value":-0.3}"#.utf8)
        )
        XCTAssertEqual(volLow.action, .setVolume(value: 0.0))

        let volHigh = try decoder.decode(
            RemoteCommand.self,
            from: Data(#"{"type":"command","action":"setVolume","value":2.75}"#.utf8)
        )
        XCTAssertEqual(volHigh.action, .setVolume(value: 1.0))

        let programmaticClamped = RemoteCommand(action: .seek(fraction: .nan))
        XCTAssertEqual(programmaticClamped.action, .seek(fraction: 0.0))

        XCTAssertThrowsError(
            try decoder.decode(
                RemoteCommand.self,
                from: Data(#"{"type":"not_a_command","action":"togglePlay"}"#.utf8)
            )
        )

        // Verify out-of-range jumpToQueueIndex on PlaybackViewModel is safely ignored
        let engine = CoreAudioHALEngine()
        let vm = PlaybackViewModel(halEngine: engine)
        defer {
            vm.clearQueue()
            _ = engine.setHogModeSafe(false)
            engine.stopPlayback()
        }

        let t1 = Self.makeTrack(id: 1, title: "One")
        let t2 = Self.makeTrack(id: 2, title: "Two")
        vm.queue = [QueueItem(track: t1), QueueItem(track: t2)]
        vm.queueIndex = 1
        vm.currentTrack = t2

        vm.jumpToQueueIndex(-1)
        XCTAssertEqual(vm.queueIndex, 1)
        XCTAssertEqual(vm.currentTrack?.id, 2)

        vm.jumpToQueueIndex(99)
        XCTAssertEqual(vm.queueIndex, 1)
        XCTAssertEqual(vm.currentTrack?.id, 2)
    }

    // MARK: - 3. End-to-End Loopback Server Integration

    @MainActor
    func testServerBundleWebUISecurityHeadersAndAuthGuards() async throws {
        // Confirm RemoteWebUI.html and RemoteManifest.webmanifest are bundled in host app
        let htmlURL = try XCTUnwrap(
            Bundle.main.url(forResource: "RemoteWebUI", withExtension: "html"),
            "RemoteWebUI.html must be present in host app bundle Resources"
        )
        let manifestURL = try XCTUnwrap(
            Bundle.main.url(forResource: "RemoteManifest", withExtension: "webmanifest"),
            "RemoteManifest.webmanifest must be present in host app bundle Resources"
        )
        let bundledHTML = try Data(contentsOf: htmlURL)
        let bundledManifest = try Data(contentsOf: manifestURL)
        XCTAssertGreaterThan(bundledHTML.count, 1000)
        XCTAssertGreaterThan(bundledManifest.count, 50)

        let harness = try await makeRunningServerHarness()
        defer { harness.tearDown() }

        let port = harness.server.activePort
        let session = Self.makeEphemeralURLSession()
        defer { session.invalidateAndCancel() }

        // 1. GET / -> 200 with CSP, X-Frame-Options: DENY, and offline HTML
        let rootURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/"))
        let (rootData, rootResp) = try await session.data(from: rootURL)
        let rootHTTP = try XCTUnwrap(rootResp as? HTTPURLResponse)
        XCTAssertEqual(rootHTTP.statusCode, 200)
        XCTAssertEqual(rootHTTP.value(forHTTPHeaderField: "X-Frame-Options"), "DENY")
        XCTAssertEqual(rootHTTP.value(forHTTPHeaderField: "X-Content-Type-Options"), "nosniff")
        let csp = try XCTUnwrap(rootHTTP.value(forHTTPHeaderField: "Content-Security-Policy"))
        XCTAssertTrue(csp.contains("default-src 'self'"))
        XCTAssertTrue(csp.contains("frame-ancestors 'none'"))
        XCTAssertEqual(rootData, bundledHTML)
        let rootHTMLText = try XCTUnwrap(String(data: rootData, encoding: .utf8))
        XCTAssertTrue(rootHTMLText.contains("<title>YM Pro Remote</title>"))
        XCTAssertFalse(rootHTMLText.contains("http://"))
        XCTAssertFalse(rootHTMLText.contains("https://"))
        // Regression guard: album card artist subtitle (.asb) must not collide with full-screen action sheet backdrop (.asbg)
        XCTAssertFalse(rootHTMLText.contains(".asb{position:fixed"))
        XCTAssertTrue(rootHTMLText.contains(".asbg{position:fixed"))
        XCTAssertTrue(rootHTMLText.contains(#"id="actionSheetBackdrop" class="asbg hd""#))
        XCTAssertTrue(rootHTMLText.contains(#"<div class="asb tc">"#))
        XCTAssertTrue(rootHTMLText.contains(#"id="headerDacName" class="dnm tc""#))
        XCTAssertTrue(rootHTMLText.contains(".av.dlg{"))
        XCTAssertTrue(rootHTMLText.contains(".dpb{"))
        XCTAssertTrue(rootHTMLText.contains(".qdh{"))
        XCTAssertTrue(rootHTMLText.contains(#"send("moveQueueItem""#))
        XCTAssertTrue(rootHTMLText.contains(#"id="shareSignalBtn""#))
        XCTAssertTrue(rootHTMLText.contains("/api/signal-card.png"))
        XCTAssertTrue(rootHTMLText.contains(#"id="spDecoder""#))
        XCTAssertTrue(rootHTMLText.contains(#"id="spBuf""#))

        // 2. Unauthenticated GET /api/artwork/test.jpg and /api/signal-card.png -> 401
        let artworkURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/api/artwork/test.jpg"))
        let (_, artResp) = try await session.data(from: artworkURL)
        let artHTTP = try XCTUnwrap(artResp as? HTTPURLResponse)
        XCTAssertEqual(artHTTP.statusCode, 401)

        let cardURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/api/signal-card.png"))
        let (_, cardUnauthResp) = try await session.data(from: cardURL)
        let cardUnauthHTTP = try XCTUnwrap(cardUnauthResp as? HTTPURLResponse)
        XCTAssertEqual(cardUnauthHTTP.statusCode, 401)

        // 3. Unauthenticated WebSocket upgrade /ws -> 401
        let wsClient = WebSocketTestClient()
        let wsURL = try XCTUnwrap(URL(string: "ws://127.0.0.1:\(port)/ws"))
        wsClient.connect(url: wsURL, protocols: [])
        let wsFailureStatus = try await wsClient.waitForHTTPFailureStatus()
        XCTAssertEqual(wsFailureStatus, 401)
        wsClient.close()

        // 4. Adversarial Host: evil.com:<port> -> 403
        let evilHostRawRequest = "GET / HTTP/1.1\r\nHost: evil.com:\(port)\r\nConnection: close\r\n\r\n"
        let evilHostResp = try await RawLoopbackHTTPClient.send(
            host: "127.0.0.1",
            port: port,
            rawRequest: evilHostRawRequest
        )
        XCTAssertEqual(evilHostResp.statusCode, 403)
        XCTAssertTrue(String(data: evilHostResp.body, encoding: .utf8)?.contains("invalid_host") == true)

        // 5. Adversarial Origin: https://evil.com -> 403
        let evilOriginRawRequest = "GET / HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nOrigin: https://evil.com\r\nConnection: close\r\n\r\n"
        let evilOriginResp = try await RawLoopbackHTTPClient.send(
            host: "127.0.0.1",
            port: port,
            rawRequest: evilOriginRawRequest
        )
        XCTAssertEqual(evilOriginResp.statusCode, 403)
        XCTAssertTrue(String(data: evilOriginResp.body, encoding: .utf8)?.contains("invalid_origin") == true)
    }

    @MainActor
    func testServerPairCSRFGuardAndBruteForceRateLimiting() async throws {
        let harness = try await makeRunningServerHarness()
        defer { harness.tearDown() }

        let port = harness.server.activePort
        let pairURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/api/pair"))
        let session = Self.makeEphemeralURLSession()
        defer { session.invalidateAndCancel() }

        let activePIN = harness.server.currentPINStatus.pin

        // 1. POST /api/pair without X-YMPro-Client: 1 -> 403
        var noHeaderReq = URLRequest(url: pairURL)
        noHeaderReq.httpMethod = "POST"
        noHeaderReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        noHeaderReq.httpBody = Data(#"{"pin":"\#(activePIN)"}"#.utf8)
        let (noHeaderData, noHeaderResp) = try await session.data(for: noHeaderReq)
        let noHeaderHTTP = try XCTUnwrap(noHeaderResp as? HTTPURLResponse)
        XCTAssertEqual(noHeaderHTTP.statusCode, 403)
        XCTAssertTrue(String(data: noHeaderData, encoding: .utf8)?.contains("forbidden") == true)

        // 2. Wrong PIN attempts -> 401 for attempts 1..4, then 429 on 5th & 6th (even with real PIN!)
        let wrongPIN = activePIN == "000000" ? "999999" : "000000"
        for attempt in 1...4 {
            var wrongReq = URLRequest(url: pairURL)
            wrongReq.httpMethod = "POST"
            wrongReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            wrongReq.setValue("1", forHTTPHeaderField: "X-YMPro-Client")
            wrongReq.httpBody = Data(#"{"pin":"\#(wrongPIN)"}"#.utf8)

            let (data, resp) = try await session.data(for: wrongReq)
            let httpResp = try XCTUnwrap(resp as? HTTPURLResponse)
            XCTAssertEqual(httpResp.statusCode, 401, "Attempt \(attempt) should return 401")
            let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(obj["error"] as? String, "invalid_credentials")
            XCTAssertEqual(obj["remainingAttempts"] as? Int, 5 - attempt)
        }

        // 5th wrong attempt triggers 429 lockout
        var fifthReq = URLRequest(url: pairURL)
        fifthReq.httpMethod = "POST"
        fifthReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        fifthReq.setValue("1", forHTTPHeaderField: "X-YMPro-Client")
        fifthReq.httpBody = Data(#"{"pin":"\#(wrongPIN)"}"#.utf8)
        let (_, fifthResp) = try await session.data(for: fifthReq)
        let fifthHTTP = try XCTUnwrap(fifthResp as? HTTPURLResponse)
        XCTAssertEqual(fifthHTTP.statusCode, 429)
        XCTAssertNotNil(fifthHTTP.value(forHTTPHeaderField: "Retry-After"))

        // 6th attempt (even with valid PIN!) is rejected with 429 Too Many Requests
        var sixthReq = URLRequest(url: pairURL)
        sixthReq.httpMethod = "POST"
        sixthReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        sixthReq.setValue("1", forHTTPHeaderField: "X-YMPro-Client")
        sixthReq.httpBody = Data(#"{"pin":"\#(activePIN)"}"#.utf8)
        let (sixthData, sixthResp) = try await session.data(for: sixthReq)
        let sixthHTTP = try XCTUnwrap(sixthResp as? HTTPURLResponse)
        XCTAssertEqual(sixthHTTP.statusCode, 429)
        XCTAssertNotNil(sixthHTTP.value(forHTTPHeaderField: "Retry-After"))
        let sixthObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: sixthData) as? [String: Any])
        XCTAssertEqual(sixthObj["error"] as? String, "rate_limited")
    }

    @MainActor
    func testServerEndToEndPairWebSocketCommandsHardwareLockAndResetClose4001() async throws {
        let harness = try await makeRunningServerHarness()
        defer { harness.tearDown() }

        // Place a temporary artwork file in the artwork cache directory to verify authenticated artwork serving
        let cacheDir = try XCTUnwrap(ImageDownsampler.artworkCacheDirectory())
        let testArtworkName = "remote_test_\(UUID().uuidString.replacingOccurrences(of: "-", with: "")).jpg"
        let testArtworkURL = cacheDir.appendingPathComponent(testArtworkName)
        let fakeJPEGBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0xFF, 0xD9])
        try fakeJPEGBytes.write(to: testArtworkURL)
        defer { try? FileManager.default.removeItem(at: testArtworkURL) }

        let t1 = Self.makeTrack(id: 101, title: "So What", artworkPath: testArtworkName)
        let t2 = Self.makeTrack(id: 102, title: "Freddie Freeloader")
        harness.playbackVM.queue = [QueueItem(track: t1), QueueItem(track: t2)]
        harness.playbackVM.queueIndex = 0
        harness.playbackVM.currentTrack = t1

        let port = harness.server.activePort
        let session = Self.makeEphemeralURLSession()
        defer { session.invalidateAndCancel() }

        // 1. POST /api/pair with valid PIN -> 200 + sessionToken + Set-Cookie
        let pairURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/api/pair"))
        var pairReq = URLRequest(url: pairURL)
        pairReq.httpMethod = "POST"
        pairReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        pairReq.setValue("1", forHTTPHeaderField: "X-YMPro-Client")
        pairReq.httpBody = Data(#"{"pin":"\#(harness.server.currentPINStatus.pin)"}"#.utf8)

        let (pairData, pairResp) = try await session.data(for: pairReq)
        let pairHTTP = try XCTUnwrap(pairResp as? HTTPURLResponse)
        XCTAssertEqual(pairHTTP.statusCode, 200)
        let pairJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: pairData) as? [String: Any])
        let sessionToken = try XCTUnwrap(pairJSON["sessionToken"] as? String)
        XCTAssertFalse(sessionToken.isEmpty)
        let setCookie = try XCTUnwrap(pairHTTP.value(forHTTPHeaderField: "Set-Cookie"))
        XCTAssertTrue(setCookie.contains("ympro_session=\(sessionToken)"))
        XCTAssertTrue(setCookie.contains("HttpOnly"))

        // 2. Authenticated GET /api/artwork/<testArtworkName> -> 200 JPEG; traversal -> 404
        let artworkURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/api/artwork/\(testArtworkName)"))
        var artReq = URLRequest(url: artworkURL)
        artReq.setValue("Bearer \(sessionToken)", forHTTPHeaderField: "Authorization")
        let (artData, artResp) = try await session.data(for: artReq)
        let artHTTP = try XCTUnwrap(artResp as? HTTPURLResponse)
        XCTAssertEqual(artHTTP.statusCode, 200)
        XCTAssertEqual(artHTTP.value(forHTTPHeaderField: "Content-Type"), "image/jpeg")
        XCTAssertEqual(artData, fakeJPEGBytes)

        let traversalRawReq = "GET /api/artwork/..%2F..%2Fetc%2Fpasswd HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(sessionToken)\r\nConnection: close\r\n\r\n"
        let traversalResp = try await RawLoopbackHTTPClient.send(host: "127.0.0.1", port: port, rawRequest: traversalRawReq)
        XCTAssertEqual(traversalResp.statusCode, 404)

        // 2b. Authenticated GET /api/signal-card.png -> 200 valid PNG
        let cardURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/api/signal-card.png"))
        var cardReq = URLRequest(url: cardURL)
        cardReq.setValue("Bearer \(sessionToken)", forHTTPHeaderField: "Authorization")
        let (cardData, cardResp) = try await session.data(for: cardReq)
        let cardHTTP = try XCTUnwrap(cardResp as? HTTPURLResponse)
        XCTAssertEqual(cardHTTP.statusCode, 200)
        XCTAssertEqual(cardHTTP.value(forHTTPHeaderField: "Content-Type"), "image/png")
        XCTAssertEqual(cardHTTP.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        XCTAssertGreaterThan(cardData.count, 1000)
        XCTAssertEqual(Array(cardData.prefix(4)), [0x89, 0x50, 0x4E, 0x47])

        // 3. Connect authenticated URLSessionWebSocketTask via ympro-auth.<sessionToken>
        let wsClient = WebSocketTestClient()
        defer { wsClient.close() }
        let wsURL = try XCTUnwrap(URL(string: "ws://127.0.0.1:\(port)/ws"))
        wsClient.connect(url: wsURL, protocols: ["ympro-auth.\(sessionToken)"])

        let initialMsg = try await wsClient.receiveNextServerMessage()
        guard case .state(let initialSnapshot) = initialMsg else {
            return XCTFail("Expected initial WebSocket message to be state snapshot, got \(initialMsg)")
        }
        XCTAssertFalse(initialSnapshot.isShuffled)
        XCTAssertEqual(initialSnapshot.repeatMode, "off")
        XCTAssertTrue(initialSnapshot.allowHardwareControl)
        XCTAssertEqual(initialSnapshot.currentTrack?.title, "So What")
        XCTAssertEqual(initialSnapshot.currentTrack?.artworkURL, "/api/artwork/\(testArtworkName)")
        XCTAssertEqual(initialSnapshot.signalPath.decoderName, "libFLAC Native Decoder")
        XCTAssertNotNil(initialSnapshot.signalPath.trackDetail)
        XCTAssertNotNil(initialSnapshot.signalPath.buffersLabel)
        XCTAssertNotNil(initialSnapshot.signalPath.transportLabel)
        XCTAssertEqual(initialSnapshot.queue.count, 2)
        XCTAssertEqual(harness.server.connectedClientsCount, 1)

        // 4. Dispatch setShuffle (toggle) and cycleRepeat commands -> mutates PlaybackViewModel & broadcasts snapshot
        try await wsClient.sendText(#"{"type":"command","action":"setShuffle"}"#)
        try await wsClient.sendText(#"{"type":"command","action":"cycleRepeat"}"#)

        try await waitUntil(message: "PlaybackViewModel should reflect shuffled + repeatAll") {
            harness.playbackVM.isShuffled && harness.playbackVM.repeatMode == .all
        }

        let updatedMsg = try await wsClient.receiveNextServerMessage { msg in
            if case .state(let snap) = msg {
                return snap.isShuffled && snap.repeatMode == "all"
            }
            return false
        }
        guard case .state(let updatedSnapshot) = updatedMsg else {
            return XCTFail("Expected updated state snapshot with shuffle + repeatAll")
        }
        XCTAssertTrue(updatedSnapshot.isShuffled)
        XCTAssertEqual(updatedSnapshot.repeatMode, "all")

        // 5. Out-of-range jumpToQueueIndex returns invalid_index error without mutating queueIndex
        let queueIndexBefore = harness.playbackVM.queueIndex
        try await wsClient.sendText(#"{"type":"command","action":"jumpToQueueIndex","index":99}"#)
        let invalidIdxMsg = try await wsClient.receiveNextServerMessage { msg in
            if case .error(let code, _) = msg { return code == "invalid_index" }
            return false
        }
        guard case .error(let idxErrCode, _) = invalidIdxMsg else {
            return XCTFail("Expected invalid_index error")
        }
        XCTAssertEqual(idxErrCode, "invalid_index")
        XCTAssertEqual(harness.playbackVM.queueIndex, queueIndexBefore)

        // 5b. moveQueueItem reorders queue and preserves active queueIndex tracking
        try await wsClient.sendText(#"{"type":"command","action":"moveQueueItem","from":0,"to":2}"#)
        try await waitUntil(message: "PlaybackViewModel should reorder queue after moveQueueItem") {
            harness.playbackVM.queue.map(\.track.title) == ["Freddie Freeloader", "So What"] &&
            harness.playbackVM.queueIndex == 1
        }
        let reorderedMsg = try await wsClient.receiveNextServerMessage { msg in
            if case .state(let snap) = msg {
                return snap.queue.map(\.title) == ["Freddie Freeloader", "So What"] && snap.queueIndex == 1
            }
            return false
        }
        guard case .state(let reorderedSnapshot) = reorderedMsg else {
            return XCTFail("Expected updated state snapshot with reordered queue")
        }
        XCTAssertEqual(reorderedSnapshot.queue.map(\.title), ["Freddie Freeloader", "So What"])
        XCTAssertEqual(reorderedSnapshot.queueIndex, 1)

        // 6. allowHardwareControl = false -> setBitPerfect returns error(code: "hardware_disabled")
        harness.server.setAllowHardwareControl(false)
        try await wsClient.sendText(#"{"type":"command","action":"setBitPerfect","enabled":true}"#)
        let hwDisabledMsg = try await wsClient.receiveNextServerMessage { msg in
            if case .error(let code, _) = msg { return code == "hardware_disabled" }
            return false
        }
        guard case .error(let hwCode, _) = hwDisabledMsg else {
            return XCTFail("Expected hardware_disabled error")
        }
        XCTAssertEqual(hwCode, "hardware_disabled")
        XCTAssertFalse(harness.playbackVM.isBitPerfect)

        // 7. isVolumeControlLocked -> setVolume is rejected with error(code: "volume_locked")
        harness.server.setAllowHardwareControl(true)
        harness.playbackVM.isBitPerfect = false
        harness.playbackVM.volume = 0.5
        harness.playbackVM.isBitPerfect = true
        harness.playbackVM.setHogMode(true)
        if !harness.playbackVM.isVolumeControlLocked {
            // Fallback for hardware output devices that report volume scalar and refuse hog mode
            harness.halEngine.setOutputDevice(to: AudioObjectID(kAudioObjectUnknown), isManualOverride: false)
            harness.playbackVM.isBitPerfect = true
        }
        XCTAssertTrue(harness.playbackVM.isVolumeControlLocked, "Volume control must be locked for this verification")
        let lockedVolume = harness.playbackVM.volume

        try await wsClient.sendText(#"{"type":"command","action":"setVolume","value":0.2}"#)
        let volLockedMsg = try await wsClient.receiveNextServerMessage { msg in
            if case .error(let code, _) = msg { return code == "volume_locked" }
            return false
        }
        guard case .error(let volCode, _) = volLockedMsg else {
            return XCTFail("Expected volume_locked error")
        }
        XCTAssertEqual(volCode, "volume_locked")
        XCTAssertEqual(harness.playbackVM.volume, lockedVolume, accuracy: 0.0001)

        // 8. regeneratePairingAndDisconnectAll() sends WS close code 4001 and revokes session token
        harness.server.regeneratePairingAndDisconnectAll()
        let closeResult = try await wsClient.waitForClose()
        XCTAssertEqual(closeResult.code, 4001)
        XCTAssertEqual(closeResult.reason, "Pairing reset")

        try await waitUntil(message: "Connected client count should drop to 0 after pairing reset") {
            harness.server.connectedClientsCount == 0
        }

        // Old session token is now rejected with 401
        var revokedReq = URLRequest(url: artworkURL)
        revokedReq.setValue("Bearer \(sessionToken)", forHTTPHeaderField: "Authorization")
        let (_, revokedResp) = try await session.data(for: revokedReq)
        let revokedHTTP = try XCTUnwrap(revokedResp as? HTTPURLResponse)
        XCTAssertEqual(revokedHTTP.statusCode, 401)
    }

    @MainActor
    func testServerEnforcesMaxFourConcurrentRemotes() async throws {
        XCTAssertEqual(RemoteControlServer.maxConnectedRemotes, 4)

        let harness = try await makeRunningServerHarness()
        defer { harness.tearDown() }

        let port = harness.server.activePort
        let session = Self.makeEphemeralURLSession()
        defer { session.invalidateAndCancel() }

        var pairReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/pair")!)
        pairReq.httpMethod = "POST"
        pairReq.setValue("1", forHTTPHeaderField: "X-YMPro-Client")
        pairReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        pairReq.httpBody = try JSONEncoder().encode(["token": harness.security.pairingToken])

        let (pairData, pairResp) = try await session.data(for: pairReq)
        let pairHTTP = try XCTUnwrap(pairResp as? HTTPURLResponse)
        XCTAssertEqual(pairHTTP.statusCode, 200)
        let pairJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: pairData) as? [String: Any])
        let sessionToken = try XCTUnwrap(pairJSON["sessionToken"] as? String)

        let wsURL = URL(string: "ws://127.0.0.1:\(port)/ws")!
        let proto = RemoteSecurityManager.webSocketAuthProtocolPrefix + sessionToken

        var clients: [WebSocketTestClient] = []
        defer { clients.forEach { $0.close() } }

        for expectedCount in 1...RemoteControlServer.maxConnectedRemotes {
            let client = WebSocketTestClient()
            client.connect(url: wsURL, protocols: [proto])
            clients.append(client)

            let firstMsg = try await client.receiveNextServerMessage()
            guard case .state = firstMsg else {
                return XCTFail("Expected initial state snapshot on client #\(expectedCount)")
            }

            try await waitUntil(message: "connectedClientsCount should reach \(expectedCount)") {
                harness.server.connectedClientsCount == expectedCount
            }
        }

        // 5th concurrent WebSocket client must be rejected cleanly with 503 remote_limit_reached
        let overflowClient = WebSocketTestClient()
        defer { overflowClient.close() }
        overflowClient.connect(url: wsURL, protocols: [proto])
        let overflowStatus = try await overflowClient.waitForHTTPFailureStatus()
        XCTAssertEqual(overflowStatus, 503)

        let rawOverflow = try await RawLoopbackHTTPClient.send(
            host: "127.0.0.1",
            port: port,
            rawRequest: "GET /ws HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\nAuthorization: Bearer \(sessionToken)\r\n\r\n"
        )
        XCTAssertEqual(rawOverflow.statusCode, 503)
        let rawBodyString = String(data: rawOverflow.body, encoding: .utf8) ?? ""
        XCTAssertTrue(rawBodyString.contains("remote_limit_reached"))
        XCTAssertEqual(harness.server.connectedClientsCount, RemoteControlServer.maxConnectedRemotes)

        // Closing one client frees a slot immediately
        clients[0].close()
        clients.removeFirst()
        try await waitUntil(message: "Closing one client should lower connectedClientsCount to 3") {
            harness.server.connectedClientsCount == 3
        }

        let replacement = WebSocketTestClient()
        defer { replacement.close() }
        replacement.connect(url: wsURL, protocols: [proto])
        let replMsg = try await replacement.receiveNextServerMessage()
        guard case .state = replMsg else {
            return XCTFail("Expected state snapshot once a slot opened")
        }
        try await waitUntil(message: "Replacement client should raise connectedClientsCount back to 4") {
            harness.server.connectedClientsCount == 4
        }
    }

    @MainActor
    func testConnectionCelebrationOnFirstConnectFreshPairAndCooldown() async throws {
        let harness = try await makeRunningServerHarness(celebrationCooldownSeconds: 25.0)
        defer { harness.tearDown() }

        let port = harness.server.activePort
        let session = Self.makeEphemeralURLSession()
        defer { session.invalidateAndCancel() }

        let collector = CelebrationCollector()
        let token = NotificationCenter.default.addObserver(
            forName: .remoteClientConnectedCelebration,
            object: nil,
            queue: .main
        ) { note in
            let count = (note.userInfo?["connectedCount"] as? Int) ?? -1
            let maxRemotes = (note.userInfo?["maxRemotes"] as? Int) ?? -1
            let fresh = (note.userInfo?["isFreshPairing"] as? Bool) ?? false
            collector.append((count, maxRemotes, fresh))
        }
        defer { NotificationCenter.default.removeObserver(token) }

        // 1. Fresh pair + first connect (0 -> 1) emits celebration notification
        var pairReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/pair")!)
        pairReq.httpMethod = "POST"
        pairReq.setValue("1", forHTTPHeaderField: "X-YMPro-Client")
        pairReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        pairReq.httpBody = try JSONEncoder().encode(["token": harness.security.pairingToken])

        let (pairData, pairResp) = try await session.data(for: pairReq)
        XCTAssertEqual((pairResp as? HTTPURLResponse)?.statusCode, 200)
        let pairJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: pairData) as? [String: Any])
        let sessionToken1 = try XCTUnwrap(pairJSON["sessionToken"] as? String)

        let wsURL = URL(string: "ws://127.0.0.1:\(port)/ws")!
        let ws1 = WebSocketTestClient()
        ws1.connect(url: wsURL, protocols: [RemoteSecurityManager.webSocketAuthProtocolPrefix + sessionToken1])
        defer { ws1.close() }
        _ = try await ws1.receiveNextServerMessage()

        try await waitUntil(message: "First connect celebration should fire") {
            collector.count == 1 && harness.server.lastConnectionCelebration != nil
        }
        let first = try XCTUnwrap(collector.snapshot.first)
        XCTAssertEqual(first.connectedCount, 1)
        XCTAssertEqual(first.maxRemotes, RemoteControlServer.maxConnectedRemotes)
        XCTAssertTrue(first.isFreshPairing)

        // 2. Quick disconnect & reconnect inside cooldown suppresses duplicate intro celebration
        ws1.close()
        try await waitUntil(message: "Disconnect should drop connectedClientsCount to 0") {
            harness.server.connectedClientsCount == 0
        }

        let ws2 = WebSocketTestClient()
        ws2.connect(url: wsURL, protocols: [RemoteSecurityManager.webSocketAuthProtocolPrefix + sessionToken1])
        defer { ws2.close() }
        _ = try await ws2.receiveNextServerMessage()

        try await waitUntil(message: "Quick reconnect should succeed") {
            harness.server.connectedClientsCount == 1
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(collector.count, 1, "Cooldown should suppress repeat celebration within 25s")

        // 3. Resetting pairing clears cooldown so fresh pairing celebrates again immediately
        harness.server.regeneratePairingAndDisconnectAll()
        _ = try await ws2.waitForClose()

        var pairReq2 = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/pair")!)
        pairReq2.httpMethod = "POST"
        pairReq2.setValue("1", forHTTPHeaderField: "X-YMPro-Client")
        pairReq2.setValue("application/json", forHTTPHeaderField: "Content-Type")
        pairReq2.httpBody = try JSONEncoder().encode(["token": harness.security.pairingToken])
        let (pairData2, pairResp2) = try await session.data(for: pairReq2)
        XCTAssertEqual((pairResp2 as? HTTPURLResponse)?.statusCode, 200)
        let pairJSON2 = try XCTUnwrap(try JSONSerialization.jsonObject(with: pairData2) as? [String: Any])
        let sessionToken2 = try XCTUnwrap(pairJSON2["sessionToken"] as? String)

        let ws3 = WebSocketTestClient()
        ws3.connect(url: wsURL, protocols: [RemoteSecurityManager.webSocketAuthProtocolPrefix + sessionToken2])
        defer { ws3.close() }
        _ = try await ws3.receiveNextServerMessage()

        try await waitUntil(message: "Celebration should trigger after pairing reset") {
            collector.count == 2
        }
        XCTAssertTrue(collector.snapshot[1].isFreshPairing)
    }

    // MARK: - 4. Milestone 2 Library, Windowed Queue, Play Guards & HTTP/1.1 Keep-Alive

    @MainActor
    func testLibraryEndpointsReturn503WhenDatabaseIsUnavailable() async throws {
        let harness = try await makeRunningServerHarness(includeDatabase: false)
        defer { harness.tearDown() }

        let port = harness.server.activePort
        let session = Self.makeEphemeralURLSession()
        defer { session.invalidateAndCancel() }

        let sessionToken = try await pairAndGetSessionToken(
            port: port,
            pairingToken: harness.security.pairingToken,
            session: session
        )

        let homeURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/api/library/home"))
        let (homeData, homeHTTP) = try await performAuthenticatedGET(
            url: homeURL,
            sessionToken: sessionToken,
            session: session
        )
        XCTAssertEqual(homeHTTP.statusCode, 503)
        let errorObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: homeData) as? [String: Any])
        XCTAssertEqual(errorObj["error"] as? String, "database_unavailable")

        // Queue endpoint does not require the library database and remains available.
        let queueURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/api/queue?offset=0&limit=50"))
        let (queueData, queueHTTP) = try await performAuthenticatedGET(
            url: queueURL,
            sessionToken: sessionToken,
            session: session
        )
        XCTAssertEqual(queueHTTP.statusCode, 200)
        let queueDTO = try JSONDecoder().decode(RemoteQueuePageDTO.self, from: queueData)
        XCTAssertEqual(queueDTO.total, 0)
        XCTAssertTrue(queueDTO.items.isEmpty)
    }

    @MainActor
    func testLibraryScalePaginationSearchAndZeroFilePathLeak() async throws {
        let (harness, seed) = try await makeRunningServerHarness { db, tempDir in
            try Self.seedLargeSyntheticLibrary(in: db, tempBasePath: tempDir.path)
        }
        defer { harness.tearDown() }

        let port = harness.server.activePort
        let session = Self.makeEphemeralURLSession()
        defer { session.invalidateAndCancel() }

        // 1. All library & queue endpoints must reject unauthenticated callers with 401.
        let unauthPaths = [
            "/api/library/home",
            "/api/library/albums",
            "/api/library/albums/\(seed.compositeAlbumId)",
            "/api/library/artists",
            "/api/library/artists/\(seed.targetArtistId)",
            "/api/library/playlists",
            "/api/library/playlists/-3",
            "/api/library/tracks",
            "/api/library/search?q=Album&filter=all",
            "/api/queue"
        ]
        for path in unauthPaths {
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(path)"))
            let (data, resp) = try await session.data(from: url)
            let http = try XCTUnwrap(resp as? HTTPURLResponse)
            XCTAssertEqual(http.statusCode, 401, "Expected 401 Unauthorized for unauthenticated GET \(path)")
            let errObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(errObj["error"] as? String, "unauthorized")
        }

        // 2. Pair via /api/pair to obtain sessionToken.
        let sessionToken = try await pairAndGetSessionToken(
            port: port,
            pairingToken: harness.security.pairingToken,
            session: session
        )

        var rawPayloadsForLeakCheck: [(context: String, data: Data)] = []
        let decoder = JSONDecoder()

        // 3. GET /api/library/home
        let homeURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/api/library/home"))
        let (homeData, homeHTTP) = try await performAuthenticatedGET(url: homeURL, sessionToken: sessionToken, session: session)
        XCTAssertEqual(homeHTTP.statusCode, 200)
        rawPayloadsForLeakCheck.append(("GET /api/library/home", homeData))

        let homeDTO = try decoder.decode(RemoteHomeResponseDTO.self, from: homeData)
        XCTAssertEqual(homeDTO.totals.tracks, 10_500)
        XCTAssertEqual(homeDTO.totals.albums, 300)
        XCTAssertEqual(homeDTO.totals.artists, 60)
        XCTAssertEqual(homeDTO.totals.playlists, 2)
        XCTAssertEqual(homeDTO.recentAlbums.map(\.title), ["Album 003", "Album 004"])
        XCTAssertEqual(homeDTO.quickPicks.count, 15)
        XCTAssertFalse(homeDTO.mostPlayedAlbums.isEmpty)

        // 4. GET /api/library/albums?limit=40&offset=40 and composite album detail
        let albumsPageURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/api/library/albums?limit=40&offset=40"))
        let (albumsPageData, albumsPageHTTP) = try await performAuthenticatedGET(url: albumsPageURL, sessionToken: sessionToken, session: session)
        XCTAssertEqual(albumsPageHTTP.statusCode, 200)
        rawPayloadsForLeakCheck.append(("GET /api/library/albums?limit=40&offset=40", albumsPageData))

        let albumsPage = try decoder.decode(RemotePagedAlbumsDTO.self, from: albumsPageData)
        XCTAssertEqual(albumsPage.items.count, 40)
        XCTAssertEqual(albumsPage.total, 300)
        XCTAssertEqual(albumsPage.offset, 40)
        XCTAssertEqual(albumsPage.limit, 40)
        XCTAssertTrue(albumsPage.hasMore)

        let compositeAlbumURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/api/library/albums/\(seed.compositeAlbumId)"))
        let (compositeAlbumData, compositeAlbumHTTP) = try await performAuthenticatedGET(url: compositeAlbumURL, sessionToken: sessionToken, session: session)
        XCTAssertEqual(compositeAlbumHTTP.statusCode, 200)
        rawPayloadsForLeakCheck.append(("GET /api/library/albums/\(seed.compositeAlbumId)", compositeAlbumData))

        let compositeDetail = try decoder.decode(RemoteAlbumDetailDTO.self, from: compositeAlbumData)
        XCTAssertEqual(compositeDetail.album.title, "Album 000 Composite")
        XCTAssertEqual(compositeDetail.album.trackCount, 35)
        XCTAssertEqual(compositeDetail.tracks.count, 35)
        XCTAssertEqual(compositeDetail.tracks.filter { $0.discNumber == 1 }.count, 20)
        XCTAssertEqual(compositeDetail.tracks.filter { $0.discNumber == 2 }.count, 15)

        // 5. GET /api/library/artists?limit=40&offset=0 and artist detail
        let artistsPageURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/api/library/artists?limit=40&offset=0"))
        let (artistsPageData, artistsPageHTTP) = try await performAuthenticatedGET(url: artistsPageURL, sessionToken: sessionToken, session: session)
        XCTAssertEqual(artistsPageHTTP.statusCode, 200)
        rawPayloadsForLeakCheck.append(("GET /api/library/artists?limit=40&offset=0", artistsPageData))

        let artistsPage = try decoder.decode(RemotePagedArtistsDTO.self, from: artistsPageData)
        XCTAssertEqual(artistsPage.items.count, 40)
        XCTAssertEqual(artistsPage.total, 60)
        XCTAssertEqual(artistsPage.offset, 0)
        XCTAssertEqual(artistsPage.limit, 40)
        XCTAssertTrue(artistsPage.hasMore)

        let artistDetailURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/api/library/artists/\(seed.targetArtistId)"))
        let (artistDetailData, artistDetailHTTP) = try await performAuthenticatedGET(url: artistDetailURL, sessionToken: sessionToken, session: session)
        XCTAssertEqual(artistDetailHTTP.statusCode, 200)
        rawPayloadsForLeakCheck.append(("GET /api/library/artists/\(seed.targetArtistId)", artistDetailData))

        let artistDetail = try decoder.decode(RemoteArtistDetailDTO.self, from: artistDetailData)
        XCTAssertEqual(artistDetail.artist.id, seed.targetArtistId)
        XCTAssertEqual(artistDetail.artist.albumCount, 5)
        XCTAssertEqual(artistDetail.artist.trackCount, 175)
        XCTAssertEqual(artistDetail.albums.count, 5)
        XCTAssertEqual(artistDetail.tracks.count, 175)

        // 6. GET /api/library/playlists, virtual Hi-Res playlist (-3), custom & smart playlists
        let playlistsURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/api/library/playlists"))
        let (playlistsData, playlistsHTTP) = try await performAuthenticatedGET(url: playlistsURL, sessionToken: sessionToken, session: session)
        XCTAssertEqual(playlistsHTTP.statusCode, 200)
        rawPayloadsForLeakCheck.append(("GET /api/library/playlists", playlistsData))

        let playlistsIndex = try decoder.decode(RemotePlaylistsResponseDTO.self, from: playlistsData)
        XCTAssertEqual(playlistsIndex.items.count, 2)
        let customSummary = try XCTUnwrap(playlistsIndex.items.first(where: { $0.id == seed.customPlaylistId }))
        XCTAssertFalse(customSummary.isSmart)
        XCTAssertEqual(customSummary.trackCount, seed.customPlaylistTrackIDs.count)
        let smartSummary = try XCTUnwrap(playlistsIndex.items.first(where: { $0.id == seed.smartPlaylistId }))
        XCTAssertTrue(smartSummary.isSmart)
        XCTAssertEqual(smartSummary.trackCount, seed.smartPlaylistTrackIDs.count)

        let hiResPlaylistURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/api/library/playlists/-3"))
        let (hiResPlaylistData, hiResPlaylistHTTP) = try await performAuthenticatedGET(url: hiResPlaylistURL, sessionToken: sessionToken, session: session)
        XCTAssertEqual(hiResPlaylistHTTP.statusCode, 200)
        rawPayloadsForLeakCheck.append(("GET /api/library/playlists/-3", hiResPlaylistData))

        let hiResDetail = try decoder.decode(RemotePlaylistDetailDTO.self, from: hiResPlaylistData)
        XCTAssertEqual(hiResDetail.playlist.id, -3)
        XCTAssertTrue(hiResDetail.playlist.isSmart)
        XCTAssertEqual(hiResDetail.playlist.trackCount, seed.hiResTrackCount)
        XCTAssertEqual(hiResDetail.tracks.count, seed.hiResTrackCount)
        XCTAssertTrue(hiResDetail.tracks.allSatisfy { $0.bitDepth >= 24 && $0.isHiRes })

        let customPlaylistURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/api/library/playlists/\(seed.customPlaylistId)"))
        let (customPlaylistData, customPlaylistHTTP) = try await performAuthenticatedGET(url: customPlaylistURL, sessionToken: sessionToken, session: session)
        XCTAssertEqual(customPlaylistHTTP.statusCode, 200)
        rawPayloadsForLeakCheck.append(("GET /api/library/playlists/\(seed.customPlaylistId)", customPlaylistData))

        let customDetail = try decoder.decode(RemotePlaylistDetailDTO.self, from: customPlaylistData)
        XCTAssertFalse(customDetail.playlist.isSmart)
        XCTAssertEqual(customDetail.tracks.map(\.id), seed.customPlaylistTrackIDs)

        let smartPlaylistURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/api/library/playlists/\(seed.smartPlaylistId)"))
        let (smartPlaylistData, smartPlaylistHTTP) = try await performAuthenticatedGET(url: smartPlaylistURL, sessionToken: sessionToken, session: session)
        XCTAssertEqual(smartPlaylistHTTP.statusCode, 200)
        rawPayloadsForLeakCheck.append(("GET /api/library/playlists/\(seed.smartPlaylistId)", smartPlaylistData))

        let smartDetail = try decoder.decode(RemotePlaylistDetailDTO.self, from: smartPlaylistData)
        XCTAssertTrue(smartDetail.playlist.isSmart)
        XCTAssertEqual(smartDetail.tracks.count, seed.smartPlaylistTrackIDs.count)
        XCTAssertEqual(Set(smartDetail.tracks.map(\.id)), Set(seed.smartPlaylistTrackIDs))

        // 7. GET /api/library/tracks?limit=50&offset=5000&sort=sampleRate
        let tracksPageURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/api/library/tracks?limit=50&offset=5000&sort=sampleRate"))
        let (tracksPageData, tracksPageHTTP) = try await performAuthenticatedGET(url: tracksPageURL, sessionToken: sessionToken, session: session)
        XCTAssertEqual(tracksPageHTTP.statusCode, 200)
        rawPayloadsForLeakCheck.append(("GET /api/library/tracks?limit=50&offset=5000&sort=sampleRate", tracksPageData))

        let tracksPage = try decoder.decode(RemotePagedTracksDTO.self, from: tracksPageData)
        XCTAssertEqual(tracksPage.items.count, 50)
        XCTAssertEqual(tracksPage.total, 10_500)
        XCTAssertEqual(tracksPage.offset, 5000)
        XCTAssertEqual(tracksPage.limit, 50)
        XCTAssertTrue(tracksPage.hasMore)
        XCTAssertEqual(tracksPage.sort, "sampleRate")
        XCTAssertTrue(zip(tracksPage.items, tracksPage.items.dropFirst()).allSatisfy { $0.sampleRateHz >= $1.sampleRateHz })
        XCTAssertTrue(tracksPage.items.prefix(40).allSatisfy { $0.sampleRateHz == 48_000 })
        XCTAssertTrue(tracksPage.items.suffix(10).allSatisfy { $0.sampleRateHz == 44_100 })

        // 8. FTS5 deep track search & SQL LIKE escaped album search (% and _)
        var ftsSearchComponents = URLComponents()
        ftsSearchComponents.scheme = "http"
        ftsSearchComponents.host = "127.0.0.1"
        ftsSearchComponents.port = Int(port)
        ftsSearchComponents.path = "/api/library/search"
        ftsSearchComponents.queryItems = [
            URLQueryItem(name: "q", value: seed.deepTrackToken),
            URLQueryItem(name: "filter", value: "all")
        ]
        let ftsSearchURL = try XCTUnwrap(ftsSearchComponents.url)
        let (ftsData, ftsHTTP) = try await performAuthenticatedGET(url: ftsSearchURL, sessionToken: sessionToken, session: session)
        XCTAssertEqual(ftsHTTP.statusCode, 200)
        rawPayloadsForLeakCheck.append(("GET /api/library/search (FTS5)", ftsData))

        let ftsResult = try decoder.decode(RemoteSearchResponseDTO.self, from: ftsData)
        XCTAssertTrue(
            ftsResult.tracks.contains(where: { $0.id == seed.deepTrackId && $0.title.contains(seed.deepTrackToken) }),
            "FTS5 search should find deep track #10450 across 10,500 tracks"
        )

        var likeSearchComponents = URLComponents()
        likeSearchComponents.scheme = "http"
        likeSearchComponents.host = "127.0.0.1"
        likeSearchComponents.port = Int(port)
        likeSearchComponents.path = "/api/library/search"
        likeSearchComponents.queryItems = [
            URLQueryItem(name: "q", value: "100% Pure_Vinyl"),
            URLQueryItem(name: "filter", value: "all")
        ]
        let likeSearchURL = try XCTUnwrap(likeSearchComponents.url)
        let (likeData, likeHTTP) = try await performAuthenticatedGET(url: likeSearchURL, sessionToken: sessionToken, session: session)
        XCTAssertEqual(likeHTTP.statusCode, 200)
        rawPayloadsForLeakCheck.append(("GET /api/library/search (LIKE escaping)", likeData))

        let likeResult = try decoder.decode(RemoteSearchResponseDTO.self, from: likeData)
        XCTAssertEqual(likeResult.albums.count, 1, "SQL LIKE escaping must not match decoy '100X PureAVinyl'")
        let matchedAlbum = try XCTUnwrap(likeResult.albums.first)
        XCTAssertEqual(matchedAlbum.id, seed.likeTargetAlbumId)
        XCTAssertEqual(matchedAlbum.title, "100% Pure_Vinyl")
        XCTAssertEqual(matchedAlbum.trackCount, 35)
        XCTAssertTrue(matchedAlbum.isHiRes)

        // 9. Assert zero filePath or local filesystem path leakage across all responses.
        let forbiddenMarkers = [
            "filePath",
            "SecretVault",
            harness.tempDir.path,
            harness.tempDir.lastPathComponent,
            FileManager.default.temporaryDirectory.path,
            "/Users/",
            "/var/",
            "/tmp/",
            ".flac",
            ".wav"
        ]
        for entry in rawPayloadsForLeakCheck {
            try assertNoFilePathLeak(in: entry.data, forbiddenSubstrings: forbiddenMarkers, context: entry.context)
        }
    }

    @MainActor
    func testWindowedQueueSyncAndQueuePaginationForTenThousandTracks() async throws {
        let harness = try await makeRunningServerHarness()
        defer { harness.tearDown() }

        let tracks = (0..<10_500).map { idx in
            TrackViewModel(
                id: Int64(idx + 1),
                filePath: "\(harness.tempDir.path)/missing_queue_audio/track_\(idx).flac",
                title: "Queue Track \(idx)",
                trackNumber: (idx % 35) + 1,
                discNumber: 1,
                duration: 200.0,
                sampleRate: 96_000,
                bitDepth: 24,
                artistName: "Queue Artist \(idx % 20)",
                albumTitle: "Queue Album \(idx / 35)",
                albumArtworkPath: "cover_\(idx % 300).jpg",
                lyrics: nil,
                fileSize: 25_000_000,
                bitrate: 2_300_000,
                channels: 2,
                playCount: 0,
                isFavorite: false
            )
        }

        harness.playbackVM.enqueue(tracks: tracks)
        XCTAssertEqual(harness.playbackVM.queue.count, 10_500)
        XCTAssertEqual(harness.playbackVM.queueIndex, 0)

        let directInitialSnapshot = RemoteStateSnapshot.from(playbackVM: harness.playbackVM)
        XCTAssertLessThanOrEqual(directInitialSnapshot.queue.count, RemoteStateSnapshot.maxQueueWindowCount)
        XCTAssertEqual(directInitialSnapshot.queue.count, 60)
        XCTAssertEqual(directInitialSnapshot.totalQueueCount, 10_500)
        XCTAssertEqual(directInitialSnapshot.queueWindowOffset, 0)
        XCTAssertEqual(directInitialSnapshot.queueIndex, 0)

        let port = harness.server.activePort
        let session = Self.makeEphemeralURLSession()
        defer { session.invalidateAndCancel() }
        let sessionToken = try await pairAndGetSessionToken(
            port: port,
            pairingToken: harness.security.pairingToken,
            session: session
        )

        let wsClient = WebSocketTestClient()
        defer { wsClient.close() }
        let wsURL = try XCTUnwrap(URL(string: "ws://127.0.0.1:\(port)/ws"))
        wsClient.connect(url: wsURL, protocols: [RemoteSecurityManager.webSocketAuthProtocolPrefix + sessionToken])

        let initialMsg = try await wsClient.receiveNextServerMessage()
        guard case .state(let wsInitialSnapshot) = initialMsg else {
            return XCTFail("Expected initial WebSocket state snapshot, got \(initialMsg)")
        }
        XCTAssertLessThanOrEqual(wsInitialSnapshot.queue.count, RemoteStateSnapshot.maxQueueWindowCount)
        XCTAssertEqual(wsInitialSnapshot.queue.count, 60)
        XCTAssertEqual(wsInitialSnapshot.totalQueueCount, 10_500)
        XCTAssertEqual(wsInitialSnapshot.queueWindowOffset, 0)
        XCTAssertEqual(wsInitialSnapshot.queueIndex, 0)
        XCTAssertEqual(wsInitialSnapshot.queue.first?.trackId, tracks[0].id)
        XCTAssertEqual(wsInitialSnapshot.queue.last?.trackId, tracks[59].id)

        // Jump to middle index 5000 and verify windowed queue slice centers cleanly with 10-row leading context.
        harness.playbackVM.jumpToQueueIndex(5000)
        XCTAssertEqual(harness.playbackVM.queueIndex, 5000)

        let expectedMidOffset = 5000 - RemoteStateSnapshot.queueWindowLeadingContext
        let midMsg = try await wsClient.receiveNextServerMessage { msg in
            if case .state(let snap) = msg {
                return snap.queueWindowOffset == expectedMidOffset && snap.currentTrack?.id == tracks[5000].id
            }
            return false
        }
        guard case .state(let wsMidSnapshot) = midMsg else {
            return XCTFail("Expected updated WebSocket snapshot after jumping to index 5000")
        }
        XCTAssertLessThanOrEqual(wsMidSnapshot.queue.count, RemoteStateSnapshot.maxQueueWindowCount)
        XCTAssertEqual(wsMidSnapshot.queue.count, 60)
        XCTAssertEqual(wsMidSnapshot.totalQueueCount, 10_500)
        XCTAssertEqual(wsMidSnapshot.queueWindowOffset, expectedMidOffset)
        XCTAssertEqual(wsMidSnapshot.queueIndex, RemoteStateSnapshot.queueWindowLeadingContext)
        XCTAssertEqual(wsMidSnapshot.queue[wsMidSnapshot.queueIndex].trackId, tracks[5000].id)
        XCTAssertEqual(wsMidSnapshot.queue.first?.trackId, tracks[4990].id)
        XCTAssertEqual(wsMidSnapshot.queue.last?.trackId, tracks[5049].id)

        let midSnapshotJSON = try JSONEncoder().encode(wsMidSnapshot)
        try assertNoFilePathLeak(
            in: midSnapshotJSON,
            forbiddenSubstrings: ["filePath", "missing_queue_audio", harness.tempDir.path, "/Users/", ".flac"],
            context: "WebSocket RemoteStateSnapshot (index 5000)"
        )

        // Verify tail clamping via WebSocket jumpToQueueIndex command at the end of a 10,500-item queue.
        try await wsClient.sendText(#"{"type":"command","action":"jumpToQueueIndex","index":10499}"#)
        try await waitUntil(message: "PlaybackViewModel queueIndex should jump to 10499") {
            harness.playbackVM.queueIndex == 10_499
        }
        let tailMsg = try await wsClient.receiveNextServerMessage { msg in
            if case .state(let snap) = msg {
                return snap.queueWindowOffset == 10_440 && snap.currentTrack?.id == tracks[10_499].id
            }
            return false
        }
        guard case .state(let tailSnapshot) = tailMsg else {
            return XCTFail("Expected tail WebSocket snapshot after jumping to index 10499")
        }
        XCTAssertEqual(tailSnapshot.queue.count, 60)
        XCTAssertEqual(tailSnapshot.totalQueueCount, 10_500)
        XCTAssertEqual(tailSnapshot.queueWindowOffset, 10_440)
        XCTAssertEqual(tailSnapshot.queueIndex, 59)
        XCTAssertEqual(tailSnapshot.queue.last?.trackId, tracks[10_499].id)

        // Verify GET /api/queue?offset=120&limit=50 returns exact slice and total.
        let queuePageURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/api/queue?offset=120&limit=50"))
        let (queuePageData, queuePageHTTP) = try await performAuthenticatedGET(
            url: queuePageURL,
            sessionToken: sessionToken,
            session: session
        )
        XCTAssertEqual(queuePageHTTP.statusCode, 200)
        try assertNoFilePathLeak(
            in: queuePageData,
            forbiddenSubstrings: ["filePath", "missing_queue_audio", harness.tempDir.path, "/Users/", ".flac"],
            context: "GET /api/queue?offset=120&limit=50"
        )

        let queuePage = try JSONDecoder().decode(RemoteQueuePageDTO.self, from: queuePageData)
        XCTAssertEqual(queuePage.total, 10_500)
        XCTAssertEqual(queuePage.offset, 120)
        XCTAssertEqual(queuePage.limit, 50)
        XCTAssertTrue(queuePage.hasMore)
        XCTAssertEqual(queuePage.queueIndex, 10_499)
        XCTAssertEqual(queuePage.items.count, 50)
        XCTAssertEqual(queuePage.items.map(\.trackId), tracks[120..<170].map(\.id))
    }

    @MainActor
    func testLibraryPlayExecutionGuardsAndHTTPKeepAlive() async throws {
        let (harness, fixture) = try await makeRunningServerHarness { db, _ in
            try Self.seedPlayFixture(in: db)
        }
        defer { harness.tearDown() }

        let port = harness.server.activePort
        let session = Self.makeEphemeralURLSession()
        defer { session.invalidateAndCancel() }

        let sessionToken = try await pairAndGetSessionToken(
            port: port,
            pairingToken: harness.security.pairingToken,
            session: session
        )

        let playURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/api/library/play"))
        let playAlbum1Body = try JSONEncoder().encode(
            RemoteLibraryPlayRequest(
                kind: .album,
                id: fixture.album1Id,
                startTrackId: fixture.album1TrackIDs[2],
                mode: .playNow
            )
        )

        // 1. Guards: unauthenticated -> 401, missing X-YMPro-Client -> 403, evil Origin -> 403
        let (unauthData, unauthHTTP) = try await performJSONRequest(
            url: playURL,
            method: "POST",
            headers: [
                "Content-Type": "application/json",
                "X-YMPro-Client": "1"
            ],
            body: playAlbum1Body,
            session: session
        )
        XCTAssertEqual(unauthHTTP.statusCode, 401)
        let unauthErr = try XCTUnwrap(try JSONSerialization.jsonObject(with: unauthData) as? [String: Any])
        XCTAssertEqual(unauthErr["error"] as? String, "unauthorized")

        let (noHeaderData, noHeaderHTTP) = try await performJSONRequest(
            url: playURL,
            method: "POST",
            headers: [
                "Content-Type": "application/json",
                "Authorization": "Bearer \(sessionToken)"
            ],
            body: playAlbum1Body,
            session: session
        )
        XCTAssertEqual(noHeaderHTTP.statusCode, 403)
        let noHeaderErr = try XCTUnwrap(try JSONSerialization.jsonObject(with: noHeaderData) as? [String: Any])
        XCTAssertEqual(noHeaderErr["error"] as? String, "forbidden")

        let evilOriginRawReq = """
            POST /api/library/play HTTP/1.1\r
            Host: 127.0.0.1:\(port)\r
            Origin: https://evil.com\r
            Authorization: Bearer \(sessionToken)\r
            X-YMPro-Client: 1\r
            Content-Type: application/json\r
            Content-Length: \(playAlbum1Body.count)\r
            Connection: close\r
            \r
            \(String(decoding: playAlbum1Body, as: UTF8.self))
            """
        let evilOriginResp = try await RawLoopbackHTTPClient.send(
            host: "127.0.0.1",
            port: port,
            rawRequest: evilOriginRawReq
        )
        XCTAssertEqual(evilOriginResp.statusCode, 403)
        let evilOriginErr = try XCTUnwrap(try JSONSerialization.jsonObject(with: evilOriginResp.body) as? [String: Any])
        XCTAssertEqual(evilOriginErr["error"] as? String, "invalid_origin")
        XCTAssertTrue(harness.playbackVM.queue.isEmpty)

        // 2. Valid POST /api/library/play: album playNow + startTrackId
        let authHeaders = [
            "Content-Type": "application/json",
            "X-YMPro-Client": "1",
            "Authorization": "Bearer \(sessionToken)"
        ]
        let (playNowData, playNowHTTP) = try await performJSONRequest(
            url: playURL,
            method: "POST",
            headers: authHeaders,
            body: playAlbum1Body,
            session: session
        )
        XCTAssertEqual(playNowHTTP.statusCode, 200)
        let playNowJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: playNowData) as? [String: Any])
        XCTAssertEqual(playNowJSON["ok"] as? Bool, true)
        XCTAssertEqual(playNowJSON["queuedCount"] as? Int, 5)
        XCTAssertFalse(harness.playbackVM.isShuffled)
        XCTAssertEqual(harness.playbackVM.queue.count, 5)
        XCTAssertEqual(harness.playbackVM.queueIndex, 2)
        XCTAssertEqual(harness.playbackVM.currentTrack?.id, fixture.album1TrackIDs[2])
        XCTAssertEqual(harness.playbackVM.queue.map(\.track.id), fixture.album1TrackIDs)

        // 3. Valid POST /api/library/play: album playNext
        let playNextBody = try JSONEncoder().encode(
            RemoteLibraryPlayRequest(kind: .album, id: fixture.album2Id, mode: .playNext)
        )
        let (playNextData, playNextHTTP) = try await performJSONRequest(
            url: playURL,
            method: "POST",
            headers: authHeaders,
            body: playNextBody,
            session: session
        )
        XCTAssertEqual(playNextHTTP.statusCode, 200)
        let playNextJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: playNextData) as? [String: Any])
        XCTAssertEqual(playNextJSON["ok"] as? Bool, true)
        XCTAssertEqual(playNextJSON["queuedCount"] as? Int, 4)
        XCTAssertEqual(harness.playbackVM.queue.count, 9)
        XCTAssertEqual(Array(harness.playbackVM.queue[3..<7].map(\.track.id)), fixture.album2TrackIDs)

        // 4. Valid POST /api/library/play: album addQueue
        let addQueueBody = try JSONEncoder().encode(
            RemoteLibraryPlayRequest(kind: .album, id: fixture.album3Id, mode: .addQueue)
        )
        let (addQueueData, addQueueHTTP) = try await performJSONRequest(
            url: playURL,
            method: "POST",
            headers: authHeaders,
            body: addQueueBody,
            session: session
        )
        XCTAssertEqual(addQueueHTTP.statusCode, 200)
        let addQueueJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: addQueueData) as? [String: Any])
        XCTAssertEqual(addQueueJSON["ok"] as? Bool, true)
        XCTAssertEqual(addQueueJSON["queuedCount"] as? Int, 3)
        XCTAssertEqual(harness.playbackVM.queue.count, 12)
        XCTAssertEqual(Array(harness.playbackVM.queue.suffix(3).map(\.track.id)), fixture.album3TrackIDs)

        // 5. Valid POST /api/library/play: album playNow + shuffle: true
        let shufflePlayBody = try JSONEncoder().encode(
            RemoteLibraryPlayRequest(kind: .album, id: fixture.album1Id, mode: .playNow, shuffle: true)
        )
        let (shuffleData, shuffleHTTP) = try await performJSONRequest(
            url: playURL,
            method: "POST",
            headers: authHeaders,
            body: shufflePlayBody,
            session: session
        )
        XCTAssertEqual(shuffleHTTP.statusCode, 200)
        let shuffleJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: shuffleData) as? [String: Any])
        XCTAssertEqual(shuffleJSON["ok"] as? Bool, true)
        XCTAssertEqual(shuffleJSON["queuedCount"] as? Int, 5)
        XCTAssertTrue(harness.playbackVM.isShuffled)
        XCTAssertEqual(harness.playbackVM.queue.count, 5)
        XCTAssertEqual(Set(harness.playbackVM.queue.map(\.track.id)), Set(fixture.album1TrackIDs))

        // 6. Single raw NWConnection TCP socket HTTP/1.1 keep-alive across 3 sequential requests
        let keepAliveConn = try RawKeepAliveHTTPConnection(host: "127.0.0.1", port: port)
        defer { keepAliveConn.close() }
        try await keepAliveConn.connect()

        let keepAliveTargets = [
            "/api/library/albums?limit=10&offset=0",
            "/api/library/artists?limit=10&offset=0",
            "/api/library/tracks?limit=10&offset=0"
        ]
        var responses: [RawHTTPResponse] = []
        for target in keepAliveTargets {
            let rawReq = "GET \(target) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(sessionToken)\r\nConnection: keep-alive\r\n\r\n"
            let resp = try await keepAliveConn.sendRequest(rawReq)
            XCTAssertEqual(resp.statusCode, 200, "Keep-alive request \(target) must return 200 OK")
            XCTAssertEqual(resp.headers["connection"]?.lowercased(), "keep-alive")
            responses.append(resp)
        }

        XCTAssertEqual(keepAliveConn.completedRequestCount, 3)
        XCTAssertFalse(keepAliveConn.didDropConnection, "All 3 requests must reuse the same TCP socket")

        let decoder = JSONDecoder()
        let albumsResp = try decoder.decode(RemotePagedAlbumsDTO.self, from: responses[0].body)
        XCTAssertEqual(albumsResp.total, 3)
        XCTAssertEqual(albumsResp.items.count, 3)

        let artistsResp = try decoder.decode(RemotePagedArtistsDTO.self, from: responses[1].body)
        XCTAssertEqual(artistsResp.total, 2)
        XCTAssertEqual(artistsResp.items.count, 2)

        let tracksResp = try decoder.decode(RemotePagedTracksDTO.self, from: responses[2].body)
        XCTAssertEqual(tracksResp.total, 12)
        XCTAssertEqual(tracksResp.items.count, 10)
    }

    // MARK: - Helpers

    nonisolated private static func makeTestDatabasePool(at path: String) throws -> DatabasePool {
        var config = Configuration()
        config.prepareDatabase { dbConn in
            try dbConn.execute(sql: "PRAGMA journal_mode = WAL")
            try dbConn.execute(sql: "PRAGMA foreign_keys = ON")
        }
        let db = try DatabasePool(path: path, configuration: config)
        try AppDatabase.migrate(db)
        return db
    }

    @MainActor
    private func makeRunningServerHarness(
        celebrationCooldownSeconds: TimeInterval = RemoteControlServer.defaultCelebrationCooldownSeconds,
        includeDatabase: Bool = true
    ) async throws -> ServerTestHarness {
        let (harness, _) = try await makeRunningServerHarness(
            celebrationCooldownSeconds: celebrationCooldownSeconds,
            includeDatabase: includeDatabase
        ) { _, _ in () }
        return harness
    }

    @MainActor
    private func makeRunningServerHarness<Seed>(
        celebrationCooldownSeconds: TimeInterval = RemoteControlServer.defaultCelebrationCooldownSeconds,
        includeDatabase: Bool = true,
        seedDatabase: (DatabasePool, URL) throws -> Seed
    ) async throws -> (harness: ServerTestHarness, seed: Seed) {
        let suiteName = "com.yonesh.ympro.tests.remote.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoteServerTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let db = try Self.makeTestDatabasePool(at: tempDir.appendingPathComponent("remote_test.db").path)
        let seed = try seedDatabase(db, tempDir)

        let halEngine = CoreAudioHALEngine()
        let playlistManager = PlaylistManager(db: db)
        let playbackVM = PlaybackViewModel(halEngine: halEngine, db: db)
        let security = RemoteSecurityManager.makeEphemeralForTesting()
        let server = RemoteControlServer(
            playbackVM: playbackVM,
            playlistManager: playlistManager,
            db: includeDatabase ? db : nil,
            security: security,
            port: 0,
            advertiseBonjour: false,
            celebrationCooldownSeconds: celebrationCooldownSeconds,
            userDefaults: defaults
        )

        server.setEnabled(true)
        try await waitUntil(message: "RemoteControlServer did not start on ephemeral port") {
            server.isRunning && server.activePort > 0
        }

        let harness = ServerTestHarness(
            server: server,
            playbackVM: playbackVM,
            playlistManager: playlistManager,
            db: db,
            halEngine: halEngine,
            security: security,
            defaults: defaults,
            suiteName: suiteName,
            tempDir: tempDir
        )
        return (harness, seed)
    }

    @MainActor
    private func pairAndGetSessionToken(
        port: UInt16,
        pairingToken: String,
        session: URLSession
    ) async throws -> String {
        let pairURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/api/pair"))
        let body = try JSONEncoder().encode(["token": pairingToken])
        let (data, httpResp) = try await performJSONRequest(
            url: pairURL,
            method: "POST",
            headers: [
                "Content-Type": "application/json",
                "X-YMPro-Client": "1"
            ],
            body: body,
            session: session
        )
        XCTAssertEqual(httpResp.statusCode, 200)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let token = try XCTUnwrap(json["sessionToken"] as? String)
        XCTAssertFalse(token.isEmpty)
        return token
    }

    @MainActor
    private func performAuthenticatedGET(
        url: URL,
        sessionToken: String,
        session: URLSession
    ) async throws -> (Data, HTTPURLResponse) {
        try await performJSONRequest(
            url: url,
            method: "GET",
            headers: ["Authorization": "Bearer \(sessionToken)"],
            body: nil,
            session: session
        )
    }

    @MainActor
    private func performJSONRequest(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        session: URLSession
    ) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: url)
        req.httpMethod = method
        for (name, value) in headers {
            req.setValue(value, forHTTPHeaderField: name)
        }
        req.httpBody = body
        let (data, resp) = try await session.data(for: req)
        let httpResp = try XCTUnwrap(resp as? HTTPURLResponse)
        return (data, httpResp)
    }

    private func assertNoFilePathLeak(
        in rawData: Data,
        forbiddenSubstrings: [String],
        context: String
    ) throws {
        let jsonText = try XCTUnwrap(String(data: rawData, encoding: .utf8), "Expected UTF-8 JSON for \(context)")
        for forbidden in forbiddenSubstrings where !forbidden.isEmpty {
            XCTAssertFalse(
                jsonText.contains(forbidden),
                "Leaked forbidden path/token '\(forbidden)' in response for \(context)"
            )
        }
    }

    nonisolated private static func seedLargeSyntheticLibrary(
        in db: DatabasePool,
        tempBasePath: String
    ) throws -> SeededLibrarySummary {
        let nowEpoch = Date().timeIntervalSince1970
        let smartDefinition = SmartPlaylistDefinition(
            matchMode: .all,
            rules: [SmartPlaylistRule(field: .genre, op: .equals, value: "AudiophileMaster")],
            sortBy: .title,
            sortAscending: true
        )
        let smartJSONData = try JSONEncoder().encode(smartDefinition)
        let smartJSON = String(data: smartJSONData, encoding: .utf8) ?? "{}"

        return try db.write { dbConn in
            var artistIDs: [Int64] = []
            artistIDs.reserveCapacity(60)
            let artistStmt = try dbConn.makeStatement(sql: "INSERT INTO artists (name) VALUES (?)")
            for idx in 0..<60 {
                try artistStmt.execute(arguments: [String(format: "Artist %03d", idx + 1)])
                artistIDs.append(dbConn.lastInsertedRowID)
            }

            var albumRowIDs: [Int64] = []
            albumRowIDs.reserveCapacity(300)
            var albumArtistIDs: [Int64] = []
            albumArtistIDs.reserveCapacity(300)

            let albumStmt = try dbConn.makeStatement(
                sql: "INSERT INTO albums (title, artistId, albumArtist, year, artworkCachePath) VALUES (?, ?, ?, ?, ?)"
            )

            // Album 0: Composite album represented by two album rows sharing the same title.
            try albumStmt.execute(arguments: ["Album 000 Composite", artistIDs[1], "Artist 002", 2020, "cover_000.jpg"])
            let compositePrimaryID = dbConn.lastInsertedRowID
            try albumStmt.execute(arguments: ["Album 000 Composite", artistIDs[2], "Artist 002", 2022, "cover_000.jpg"])
            let compositeSecondaryID = dbConn.lastInsertedRowID
            albumRowIDs.append(compositePrimaryID)
            albumArtistIDs.append(artistIDs[1])

            // Album 1: SQL LIKE special characters (% and _), Hi-Res 24-bit / 192 kHz.
            try albumStmt.execute(arguments: ["100% Pure_Vinyl", artistIDs[3], "Artist 004", 2021, "cover_001.jpg"])
            let likeTargetAlbumID = dbConn.lastInsertedRowID
            albumRowIDs.append(likeTargetAlbumID)
            albumArtistIDs.append(artistIDs[3])

            // Album 2: SQL LIKE decoy that would match unescaped "%100% Pure_Vinyl%".
            try albumStmt.execute(arguments: ["100X PureAVinyl", artistIDs[4], "Artist 005", 2019, "cover_002.jpg"])
            albumRowIDs.append(dbConn.lastInsertedRowID)
            albumArtistIDs.append(artistIDs[4])

            // Albums 3..<300: Albums 3...7 belong exclusively to artistIDs[0] (5 albums, 175 tracks).
            for albumIdx in 3..<300 {
                let ownerArtistID: Int64
                let ownerArtistName: String
                if (3...7).contains(albumIdx) {
                    ownerArtistID = artistIDs[0]
                    ownerArtistName = "Artist 001"
                } else {
                    let slot = 1 + ((albumIdx - 8) % 59)
                    ownerArtistID = artistIDs[slot]
                    ownerArtistName = String(format: "Artist %03d", slot + 1)
                }
                try albumStmt.execute(arguments: [
                    String(format: "Album %03d", albumIdx),
                    ownerArtistID,
                    ownerArtistName,
                    1990 + (albumIdx % 35),
                    String(format: "cover_%03d.jpg", albumIdx)
                ])
                albumRowIDs.append(dbConn.lastInsertedRowID)
                albumArtistIDs.append(ownerArtistID)
            }

            let trackStmt = try dbConn.makeStatement(sql: """
                INSERT INTO tracks (
                    filePath, title, albumId, artistId, trackNumber, discNumber,
                    duration, sampleRate, bitDepth, channels, fileSize, bitrate,
                    playCount, lastPlayedAt, isFavorite, genre, addedAt
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """)

            let deepToken = "DeepTokenQZ98765"
            var deepTrackId: Int64 = 0
            var hiResTrackCount = 0
            var customPlaylistTrackIDs: [Int64] = []
            var smartPlaylistTrackIDs: [Int64] = []
            var globalTrackIndex = 0

            for albumIdx in 0..<300 {
                let isHiResAlbum = (albumIdx == 1) || (10...18).contains(albumIdx)
                let sampleRate: Int
                let bitDepth: Int
                if isHiResAlbum {
                    sampleRate = 192_000
                    bitDepth = 24
                } else if (19...152).contains(albumIdx) {
                    sampleRate = 48_000
                    bitDepth = 16
                } else {
                    sampleRate = 44_100
                    bitDepth = 16
                }

                for trackPos in 0..<35 {
                    let targetAlbumID: Int64
                    let targetArtistID: Int64
                    let discNumber: Int
                    let trackNumber: Int

                    if albumIdx == 0 {
                        if trackPos < 20 {
                            targetAlbumID = compositePrimaryID
                            targetArtistID = artistIDs[1]
                            discNumber = 1
                            trackNumber = trackPos + 1
                        } else {
                            targetAlbumID = compositeSecondaryID
                            targetArtistID = artistIDs[2]
                            discNumber = 2
                            trackNumber = (trackPos - 20) + 1
                        }
                    } else {
                        targetAlbumID = albumRowIDs[albumIdx]
                        targetArtistID = albumArtistIDs[albumIdx]
                        discNumber = 1
                        trackNumber = trackPos + 1
                    }

                    let title: String
                    if globalTrackIndex == 10_450 {
                        title = "Midnight Resonance \(deepToken)"
                    } else {
                        title = String(format: "Track %05d", globalTrackIndex)
                    }

                    let playCount: Int
                    let lastPlayedAt: Double?
                    let isFavorite: Bool
                    if albumIdx == 3 && trackPos < 5 {
                        playCount = 10
                        lastPlayedAt = nowEpoch
                        isFavorite = true
                    } else if albumIdx == 4 && trackPos == 0 {
                        playCount = 4
                        lastPlayedAt = nowEpoch - 60.0
                        isFavorite = false
                    } else {
                        playCount = 0
                        lastPlayedAt = nil
                        isFavorite = false
                    }

                    let genre = (albumIdx == 10 && trackPos < 12) ? "AudiophileMaster" : "Jazz"
                    let filePath = "\(tempBasePath)/SecretVault/album_\(albumIdx)/track_\(globalTrackIndex).flac"

                    try trackStmt.execute(arguments: [
                        filePath,
                        title,
                        targetAlbumID,
                        targetArtistID,
                        trackNumber,
                        discNumber,
                        215.0,
                        sampleRate,
                        bitDepth,
                        2,
                        28_000_000,
                        2_400_000,
                        playCount,
                        lastPlayedAt,
                        isFavorite,
                        genre,
                        nowEpoch
                    ])

                    let insertedID = dbConn.lastInsertedRowID
                    if bitDepth >= 24 {
                        hiResTrackCount += 1
                    }
                    if globalTrackIndex == 10_450 {
                        deepTrackId = insertedID
                    }
                    if albumIdx == 3 && trackPos < 5 {
                        customPlaylistTrackIDs.append(insertedID)
                    }
                    if albumIdx == 10 && trackPos < 12 {
                        smartPlaylistTrackIDs.append(insertedID)
                    }

                    globalTrackIndex += 1
                }
            }

            try dbConn.execute(
                sql: "INSERT INTO playlists (name, createdAt, isSmart, smartRulesJSON) VALUES (?, ?, 0, NULL)",
                arguments: ["Late Night Listening", Date()]
            )
            let customPlaylistId = dbConn.lastInsertedRowID

            let ptStmt = try dbConn.makeStatement(
                sql: "INSERT INTO playlist_tracks (playlistId, trackId, orderIndex, addedAt) VALUES (?, ?, ?, ?)"
            )
            for (orderIndex, trackID) in customPlaylistTrackIDs.enumerated() {
                try ptStmt.execute(arguments: [customPlaylistId, trackID, orderIndex, Date()])
            }

            try dbConn.execute(
                sql: "INSERT INTO playlists (name, createdAt, isSmart, smartRulesJSON) VALUES (?, ?, 1, ?)",
                arguments: ["Audiophile Masters", Date(), smartJSON]
            )
            let smartPlaylistId = dbConn.lastInsertedRowID

            return SeededLibrarySummary(
                compositeAlbumId: compositePrimaryID,
                likeTargetAlbumId: likeTargetAlbumID,
                targetArtistId: artistIDs[0],
                customPlaylistId: customPlaylistId,
                smartPlaylistId: smartPlaylistId,
                deepTrackId: deepTrackId,
                deepTrackToken: deepToken,
                hiResTrackCount: hiResTrackCount,
                customPlaylistTrackIDs: customPlaylistTrackIDs,
                smartPlaylistTrackIDs: smartPlaylistTrackIDs
            )
        }
    }

    nonisolated private static func seedPlayFixture(in db: DatabasePool) throws -> SeededPlayFixture {
        let nowEpoch = Date().timeIntervalSince1970
        return try db.write { dbConn in
            try dbConn.execute(sql: "INSERT INTO artists (name) VALUES (?)", arguments: ["Play Artist 1"])
            let artist1Id = dbConn.lastInsertedRowID
            try dbConn.execute(sql: "INSERT INTO artists (name) VALUES (?)", arguments: ["Play Artist 2"])
            let artist2Id = dbConn.lastInsertedRowID

            try dbConn.execute(
                sql: "INSERT INTO albums (title, artistId, albumArtist, year, artworkCachePath) VALUES (?, ?, ?, ?, ?)",
                arguments: ["Play Album 1", artist1Id, "Play Artist 1", 2022, "play_cover_1.jpg"]
            )
            let album1Id = dbConn.lastInsertedRowID

            try dbConn.execute(
                sql: "INSERT INTO albums (title, artistId, albumArtist, year, artworkCachePath) VALUES (?, ?, ?, ?, ?)",
                arguments: ["Play Album 2", artist1Id, "Play Artist 1", 2023, "play_cover_2.jpg"]
            )
            let album2Id = dbConn.lastInsertedRowID

            try dbConn.execute(
                sql: "INSERT INTO albums (title, artistId, albumArtist, year, artworkCachePath) VALUES (?, ?, ?, ?, ?)",
                arguments: ["Play Album 3", artist2Id, "Play Artist 2", 2024, "play_cover_3.jpg"]
            )
            let album3Id = dbConn.lastInsertedRowID

            let trackStmt = try dbConn.makeStatement(sql: """
                INSERT INTO tracks (
                    filePath, title, albumId, artistId, trackNumber, discNumber,
                    duration, sampleRate, bitDepth, channels, addedAt
                ) VALUES (?, ?, ?, ?, ?, 1, 180.0, 96000, 24, 2, ?)
                """)

            func insertTracks(albumId: Int64, artistId: Int64, count: Int, prefix: String) throws -> [Int64] {
                var ids: [Int64] = []
                for idx in 1...count {
                    try trackStmt.execute(arguments: [
                        "/nonexistent/play_fixture/\(prefix)_\(idx).flac",
                        "\(prefix) Track \(idx)",
                        albumId,
                        artistId,
                        idx,
                        nowEpoch
                    ])
                    ids.append(dbConn.lastInsertedRowID)
                }
                return ids
            }

            let album1TrackIDs = try insertTracks(albumId: album1Id, artistId: artist1Id, count: 5, prefix: "A1")
            let album2TrackIDs = try insertTracks(albumId: album2Id, artistId: artist1Id, count: 4, prefix: "A2")
            let album3TrackIDs = try insertTracks(albumId: album3Id, artistId: artist2Id, count: 3, prefix: "A3")

            return SeededPlayFixture(
                album1Id: album1Id,
                album2Id: album2Id,
                album3Id: album3Id,
                album1TrackIDs: album1TrackIDs,
                album2TrackIDs: album2TrackIDs,
                album3TrackIDs: album3TrackIDs
            )
        }
    }

    @MainActor
    private func waitUntil(
        timeoutSeconds: Double = 5.0,
        message: String,
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if condition() {
                return
            }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTFail("Timed out waiting: \(message)")
    }

    private static func makeEphemeralURLSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return URLSession(configuration: config)
    }

    private static func makeTrack(
        id: Int64,
        title: String,
        artworkPath: String? = nil
    ) -> TrackViewModel {
        TrackViewModel(
            id: id,
            filePath: "/nonexistent/remote_test_\(id).flac",
            title: title,
            trackNumber: Int(id),
            discNumber: 1,
            duration: 210.0,
            sampleRate: 96_000,
            bitDepth: 24,
            artistName: "Test Artist",
            albumTitle: "Test Album",
            albumArtworkPath: artworkPath,
            lyrics: nil,
            fileSize: 30_000_000,
            bitrate: 2_300_000,
            channels: 2,
            playCount: 0,
            isFavorite: false
        )
    }
}

// MARK: - Test Support Types

private final class CelebrationCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(connectedCount: Int, maxRemotes: Int, isFreshPairing: Bool)] = []

    func append(_ entry: (connectedCount: Int, maxRemotes: Int, isFreshPairing: Bool)) {
        lock.lock()
        defer { lock.unlock() }
        items.append(entry)
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return items.count
    }

    var snapshot: [(connectedCount: Int, maxRemotes: Int, isFreshPairing: Bool)] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

@MainActor
private final class ServerTestHarness {
    let server: RemoteControlServer
    let playbackVM: PlaybackViewModel
    let playlistManager: PlaylistManager
    let db: DatabasePool
    let halEngine: CoreAudioHALEngine
    let security: RemoteSecurityManager
    let defaults: UserDefaults
    let suiteName: String
    let tempDir: URL

    init(
        server: RemoteControlServer,
        playbackVM: PlaybackViewModel,
        playlistManager: PlaylistManager,
        db: DatabasePool,
        halEngine: CoreAudioHALEngine,
        security: RemoteSecurityManager,
        defaults: UserDefaults,
        suiteName: String,
        tempDir: URL
    ) {
        self.server = server
        self.playbackVM = playbackVM
        self.playlistManager = playlistManager
        self.db = db
        self.halEngine = halEngine
        self.security = security
        self.defaults = defaults
        self.suiteName = suiteName
        self.tempDir = tempDir
    }

    func tearDown() {
        server.stop()
        playbackVM.clearQueue()
        playbackVM.isBitPerfect = false
        playbackVM.setHogMode(false)
        halEngine.stopPlayback()
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDir)
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(initial: Date) {
        self.current = initial
    }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        current = current.addingTimeInterval(seconds)
    }
}

private struct SeededLibrarySummary: Sendable {
    let compositeAlbumId: Int64
    let likeTargetAlbumId: Int64
    let targetArtistId: Int64
    let customPlaylistId: Int64
    let smartPlaylistId: Int64
    let deepTrackId: Int64
    let deepTrackToken: String
    let hiResTrackCount: Int
    let customPlaylistTrackIDs: [Int64]
    let smartPlaylistTrackIDs: [Int64]
}

private struct SeededPlayFixture: Sendable {
    let album1Id: Int64
    let album2Id: Int64
    let album3Id: Int64
    let album1TrackIDs: [Int64]
    let album2TrackIDs: [Int64]
    let album3TrackIDs: [Int64]
}

private struct RawHTTPResponse: Sendable {
    let statusCode: Int
    let headers: [String: String]
    let body: Data

    static func popNextResponse(from buffer: inout Data, isEOF: Bool) -> RawHTTPResponse? {
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let sepRange = buffer.range(of: separator) else {
            return nil
        }
        let headerData = buffer.subdata(in: 0..<sepRange.lowerBound)
        guard let headerString = String(data: headerData, encoding: .utf8) else {
            return nil
        }
        let lines = headerString.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else { return nil }
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, let statusCode = Int(parts[1]) else { return nil }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[name] = val
            }
        }

        let bodyStart = sepRange.upperBound
        let availableBodyBytes = buffer.count - bodyStart
        if let contentLengthStr = headers["content-length"], let contentLength = Int(contentLengthStr) {
            guard availableBodyBytes >= contentLength else {
                if isEOF {
                    let bodyData = buffer.subdata(in: bodyStart..<buffer.count)
                    buffer.removeAll()
                    return RawHTTPResponse(statusCode: statusCode, headers: headers, body: bodyData)
                }
                return nil
            }
            let bodyEnd = bodyStart + contentLength
            let bodyData = buffer.subdata(in: bodyStart..<bodyEnd)
            buffer.removeSubrange(0..<bodyEnd)
            return RawHTTPResponse(statusCode: statusCode, headers: headers, body: bodyData)
        }

        guard isEOF else { return nil }
        let bodyData = buffer.subdata(in: bodyStart..<buffer.count)
        buffer.removeAll()
        return RawHTTPResponse(statusCode: statusCode, headers: headers, body: bodyData)
    }
}

private final class RawKeepAliveHTTPConnection: @unchecked Sendable {
    private let lock = NSLock()
    private let connection: NWConnection
    private let queue: DispatchQueue
    private var buffer = Data()
    private var isConnected = false
    private var isClosed = false
    private var droppedAfterReady = false
    private var completedRequests = 0
    private var readyContinuation: CheckedContinuation<Void, Error>?
    private var pendingResponseContinuation: CheckedContinuation<RawHTTPResponse, Error>?
    private var timer: DispatchSourceTimer?

    init(host: String, port: UInt16) throws {
        let nwPort = try XCTUnwrap(NWEndpoint.Port(rawValue: port))
        self.connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        self.queue = DispatchQueue(label: "com.yonesh.ympro.tests.keepalive.\(UUID().uuidString)")
    }

    var completedRequestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return completedRequests
    }

    var didDropConnection: Bool {
        lock.lock()
        defer { lock.unlock() }
        return droppedAfterReady
    }

    func connect() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            beginConnect(continuation: continuation)
        }
    }

    func sendRequest(_ rawRequest: String) async throws -> RawHTTPResponse {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RawHTTPResponse, Error>) in
            beginSendRequest(rawRequest, continuation: continuation)
        }
    }

    private func beginConnect(continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        if isClosed {
            lock.unlock()
            continuation.resume(throwing: URLError(.cancelled))
            return
        }
        readyContinuation = continuation
        let connectTimer = makeTimeoutTimer(seconds: 5.0) { [weak self] in
            self?.failAndClose(URLError(.timedOut))
        }
        timer = connectTimer
        lock.unlock()
        connectTimer.resume()

        connection.stateUpdateHandler = { [weak self] state in
            self?.handleConnectionState(state)
        }
        connection.start(queue: queue)
    }

    private func handleConnectionState(_ state: NWConnection.State) {
        switch state {
        case .ready:
            lock.lock()
            let cont = readyContinuation
            readyContinuation = nil
            timer?.cancel()
            timer = nil
            isConnected = true
            let closed = isClosed
            lock.unlock()

            if !closed {
                receiveLoop()
                cont?.resume(returning: ())
            } else {
                cont?.resume(throwing: URLError(.cancelled))
            }
        case .failed(let err):
            failAndClose(err)
        case .cancelled:
            failAndClose(URLError(.cancelled))
        default:
            break
        }
    }

    private func beginSendRequest(
        _ rawRequest: String,
        continuation: CheckedContinuation<RawHTTPResponse, Error>
    ) {
        lock.lock()
        guard !isClosed, isConnected, pendingResponseContinuation == nil else {
            lock.unlock()
            continuation.resume(throwing: URLError(.badServerResponse))
            return
        }
        pendingResponseContinuation = continuation
        let responseTimer = makeTimeoutTimer(seconds: 5.0) { [weak self] in
            self?.failAndClose(URLError(.timedOut))
        }
        timer = responseTimer
        lock.unlock()
        responseTimer.resume()

        connection.send(content: Data(rawRequest.utf8), isComplete: false, completion: .contentProcessed { [weak self] sendErr in
            if let sendErr {
                self?.failAndClose(sendErr)
            }
        })
    }

    func close() {
        lock.lock()
        let wasClosed = isClosed
        isClosed = true
        let rCont = readyContinuation
        let pCont = pendingResponseContinuation
        readyContinuation = nil
        pendingResponseContinuation = nil
        timer?.cancel()
        timer = nil
        lock.unlock()

        if !wasClosed {
            connection.stateUpdateHandler = nil
            connection.cancel()
        }
        rCont?.resume(throwing: URLError(.cancelled))
        pCont?.resume(throwing: URLError(.cancelled))
    }

    private func makeTimeoutTimer(seconds: TimeInterval, handler: @escaping @Sendable () -> Void) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + seconds)
        timer.setEventHandler {
            handler()
        }
        return timer
    }

    private func receiveLoop() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            self.handleChunk(data: data, isComplete: isComplete, error: error)
        }
    }

    private func handleChunk(data: Data?, isComplete: Bool, error: NWError?) {
        lock.lock()
        if isClosed {
            lock.unlock()
            return
        }
        if let data, !data.isEmpty {
            buffer.append(data)
        }

        if let parsed = RawHTTPResponse.popNextResponse(from: &buffer, isEOF: isComplete || error != nil) {
            let cont = pendingResponseContinuation
            pendingResponseContinuation = nil
            timer?.cancel()
            timer = nil
            completedRequests += 1
            let shouldContinue = !isComplete && error == nil
            if !shouldContinue {
                if isConnected { droppedAfterReady = true }
                isClosed = true
            }
            lock.unlock()

            cont?.resume(returning: parsed)
            if shouldContinue {
                receiveLoop()
            } else {
                connection.stateUpdateHandler = nil
                connection.cancel()
            }
            return
        }

        if let error {
            if isConnected { droppedAfterReady = true }
            lock.unlock()
            failAndClose(error)
            return
        }

        if isComplete {
            if isConnected { droppedAfterReady = true }
            lock.unlock()
            failAndClose(URLError(.cannotParseResponse))
            return
        }

        lock.unlock()
        receiveLoop()
    }

    private func failAndClose(_ error: Error) {
        lock.lock()
        if isClosed {
            lock.unlock()
            return
        }
        if isConnected {
            droppedAfterReady = true
        }
        isClosed = true
        let rCont = readyContinuation
        let pCont = pendingResponseContinuation
        readyContinuation = nil
        pendingResponseContinuation = nil
        timer?.cancel()
        timer = nil
        lock.unlock()

        connection.stateUpdateHandler = nil
        connection.cancel()
        rCont?.resume(throwing: error)
        pCont?.resume(throwing: error)
    }
}

private enum RawLoopbackHTTPClient {
    private final class Transaction: @unchecked Sendable {
        private let lock = NSLock()
        private let connection: NWConnection
        private let queue: DispatchQueue
        private var buffer = Data()
        private var finished = false
        private var continuation: CheckedContinuation<RawHTTPResponse, Error>?
        private var timer: DispatchSourceTimer?

        init(host: String, port: NWEndpoint.Port) {
            self.connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
            self.queue = DispatchQueue(label: "com.yonesh.ympro.tests.rawhttp.\(UUID().uuidString)")
        }

        func start(rawRequest: String) async throws -> RawHTTPResponse {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                self.continuation = continuation
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + 5.0)
                timer.setEventHandler { [weak self] in
                    self?.finish(.failure(URLError(.timedOut)))
                }
                self.timer = timer
                lock.unlock()
                timer.resume()

                connection.stateUpdateHandler = { [weak self] connState in
                    guard let self else { return }
                    switch connState {
                    case .ready:
                        self.receiveLoop()
                        self.connection.send(content: Data(rawRequest.utf8), completion: .contentProcessed { [weak self] sendErr in
                            if let sendErr {
                                self?.finish(.failure(sendErr))
                            }
                        })
                    case .failed(let err):
                        self.finish(.failure(err))
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
            }
        }

        private func finish(_ result: Result<RawHTTPResponse, Error>) {
            lock.lock()
            if finished {
                lock.unlock()
                return
            }
            finished = true
            let cont = continuation
            continuation = nil
            timer?.cancel()
            timer = nil
            lock.unlock()

            connection.cancel()
            cont?.resume(with: result)
        }

        private func receiveLoop() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
                guard let self else { return }
                self.lock.lock()
                if let data, !data.isEmpty {
                    self.buffer.append(data)
                }
                let parsed = RawHTTPResponse.popNextResponse(from: &self.buffer, isEOF: isComplete || error != nil)
                self.lock.unlock()

                if let parsed {
                    self.finish(.success(parsed))
                    return
                }
                if let error {
                    self.finish(.failure(error))
                    return
                }
                if isComplete {
                    self.finish(.failure(URLError(.cannotParseResponse)))
                    return
                }
                self.receiveLoop()
            }
        }
    }

    static func send(host: String, port: UInt16, rawRequest: String) async throws -> RawHTTPResponse {
        let nwPort = try XCTUnwrap(NWEndpoint.Port(rawValue: port))
        let tx = Transaction(host: host, port: nwPort)
        return try await tx.start(rawRequest: rawRequest)
    }
}

private final class WebSocketTestClient: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var closeResult: (code: Int, reason: String?)?
    private var closeContinuation: CheckedContinuation<(code: Int, reason: String?), Error>?
    private var failureStatusCode: Int?
    private var failureContinuation: CheckedContinuation<Int, Error>?

    func connect(url: URL, protocols: [String]) {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        let sess = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        let wsTask = protocols.isEmpty
            ? sess.webSocketTask(with: url)
            : sess.webSocketTask(with: url, protocols: protocols)

        lock.lock()
        self.session = sess
        self.task = wsTask
        lock.unlock()

        wsTask.resume()
    }

    func sendText(_ text: String) async throws {
        let currentTask: URLSessionWebSocketTask? = {
            lock.lock()
            defer { lock.unlock() }
            return task
        }()
        guard let currentTask else {
            throw URLError(.badURL)
        }
        try await currentTask.send(.string(text))
    }

    func receiveNextServerMessage(
        timeoutSeconds: Double = 5.0,
        matching predicate: (@Sendable (RemoteServerMessage) -> Bool)? = nil
    ) async throws -> RemoteServerMessage {
        let currentTask: URLSessionWebSocketTask? = {
            lock.lock()
            defer { lock.unlock() }
            return task
        }()
        guard let currentTask else {
            throw URLError(.cancelled)
        }

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        let decoder = JSONDecoder()

        while Date() < deadline {
            let remaining = max(0.05, deadline.timeIntervalSinceNow)
            let message = try await withTimeout(seconds: remaining) {
                try await currentTask.receive()
            }
            let text: String
            switch message {
            case .string(let s):
                text = s
            case .data(let d):
                text = String(data: d, encoding: .utf8) ?? ""
            @unknown default:
                continue
            }

            let decoded = try decoder.decode(RemoteServerMessage.self, from: Data(text.utf8))
            if let predicate {
                if predicate(decoded) {
                    return decoded
                }
            } else {
                return decoded
            }
        }
        throw URLError(.timedOut)
    }

    func waitForClose(timeoutSeconds: Double = 5.0) async throws -> (code: Int, reason: String?) {
        // Drive receive so URLSessionWebSocketTask processes the incoming server Close frame
        let currentTask: URLSessionWebSocketTask? = {
            lock.lock()
            defer { lock.unlock() }
            return task
        }()

        let drainTask = Task {
            while !Task.isCancelled {
                guard let currentTask else { break }
                do {
                    _ = try await currentTask.receive()
                } catch {
                    break
                }
            }
        }
        defer { drainTask.cancel() }

        return try await withTimeout(seconds: timeoutSeconds) {
            try await withCheckedThrowingContinuation { continuation in
                self.lock.lock()
                if let existing = self.closeResult {
                    self.lock.unlock()
                    continuation.resume(returning: existing)
                    return
                }
                self.closeContinuation = continuation
                self.lock.unlock()
            }
        }
    }

    func waitForHTTPFailureStatus(timeoutSeconds: Double = 5.0) async throws -> Int {
        try await withTimeout(seconds: timeoutSeconds) {
            try await withCheckedThrowingContinuation { continuation in
                self.lock.lock()
                if let status = self.failureStatusCode {
                    self.lock.unlock()
                    continuation.resume(returning: status)
                    return
                }
                self.failureContinuation = continuation
                self.lock.unlock()
            }
        }
    }

    func close() {
        lock.lock()
        let currentTask = task
        let currentSession = session
        let pendingClose = closeContinuation
        let pendingFailure = failureContinuation
        closeContinuation = nil
        failureContinuation = nil
        task = nil
        session = nil
        lock.unlock()

        pendingClose?.resume(throwing: URLError(.cancelled))
        pendingFailure?.resume(throwing: URLError(.cancelled))
        currentTask?.cancel(with: .normalClosure, reason: nil)
        currentSession?.invalidateAndCancel()
    }

    // MARK: - URLSessionWebSocketDelegate

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        let reasonStr = reason.flatMap { String(data: $0, encoding: .utf8) }
        let result = (code: closeCode.rawValue, reason: reasonStr)

        lock.lock()
        closeResult = result
        let cont = closeContinuation
        closeContinuation = nil
        lock.unlock()

        cont?.resume(returning: result)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        lock.lock()
        if let httpResp = task.response as? HTTPURLResponse {
            failureStatusCode = httpResp.statusCode
            let fCont = failureContinuation
            failureContinuation = nil
            lock.unlock()
            fCont?.resume(returning: httpResp.statusCode)
            return
        }

        if let wsTask = task as? URLSessionWebSocketTask, wsTask.closeCode != .invalid, closeResult == nil {
            let reasonStr = wsTask.closeReason.flatMap { String(data: $0, encoding: .utf8) }
            let result = (code: wsTask.closeCode.rawValue, reason: reasonStr)
            closeResult = result
            let cCont = closeContinuation
            closeContinuation = nil
            lock.unlock()
            cCont?.resume(returning: result)
            return
        }

        let fCont = failureContinuation
        failureContinuation = nil
        lock.unlock()
        if let fCont, let error {
            fCont.resume(throwing: error)
        }
    }

    private func withTimeout<T: Sendable>(
        seconds: Double,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(0.05, seconds) * 1_000_000_000))
                throw URLError(.timedOut)
            }
            let first = try await group.next()!
            group.cancelAll()
            return first
        }
    }
}
