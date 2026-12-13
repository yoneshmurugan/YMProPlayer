// AppStoreUpdateTests.swift
// ytsplayerTests
//
// Unit tests for App Store automatic launch update checking, iTunes lookup parsing,
// 24-hour throttling, and Skip This Version behavior.

import XCTest
@testable import YM_Pro

@MainActor
final class AppStoreUpdateTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "com.yonesh.ympro.tests.appstoreupdate.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDownWithError() throws {
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        try super.tearDownWithError()
    }

    func testAutoCheckDefaultsToEnabledAndRespects24HourThrottle() {
        var now = Date(timeIntervalSince1970: 1_765_000_000)
        let checker = AppStoreUpdateChecker(
            userDefaults: defaults,
            session: .ephemeralStubSession(),
            nowProvider: { now }
        )

        XCTAssertTrue(checker.isAutoCheckEnabled, "Check automatically on launch must default to enabled")
        XCTAssertTrue(checker.shouldRunAutomaticCheckOnLaunch(), "First launch should trigger automatic check")

        // Simulate a completed auto check now
        defaults.set(now.timeIntervalSince1970, forKey: AppStoreUpdateChecker.lastAutoCheckAtKey)
        XCTAssertFalse(checker.shouldRunAutomaticCheckOnLaunch(), "Should throttle within 24 hours")

        // Advance 24h -> eligible again
        now = now.addingTimeInterval(AppStoreUpdateChecker.autoCheckIntervalSeconds)
        XCTAssertTrue(checker.shouldRunAutomaticCheckOnLaunch())

        // User turns toggle off -> never auto checks
        checker.isAutoCheckEnabled = false
        XCTAssertFalse(checker.shouldRunAutomaticCheckOnLaunch())
    }

    func testParseLookupResponseDetectsNewerEqualOlderAndInvalidPayloads() {
        let newerJSON = Data(#"""
        {
          "resultCount": 1,
          "results": [{
            "version": "2.4.0",
            "releaseNotes": "Bug fixes and USB DAC enhancements.",
            "trackViewUrl": "https://apps.apple.com/us/app/ym-pro/id6804453207?mt=12"
          }]
        }
        """#.utf8)

        let newerResult = AppStoreUpdateChecker.parseLookupResponse(data: newerJSON, currentVersion: "2.3.2")
        guard case .updateAvailable(let info) = newerResult else {
            return XCTFail("Expected .updateAvailable for 2.4.0 > 2.3.2, got \(newerResult)")
        }
        XCTAssertEqual(info.version, "2.4.0")
        XCTAssertEqual(info.releaseNotes, "Bug fixes and USB DAC enhancements.")
        XCTAssertEqual(info.appStoreURL.scheme, "macappstore")

        let equalResult = AppStoreUpdateChecker.parseLookupResponse(data: newerJSON, currentVersion: "2.4.0")
        XCTAssertEqual(equalResult, .upToDate(version: "2.4.0"))

        let olderResult = AppStoreUpdateChecker.parseLookupResponse(data: newerJSON, currentVersion: "2.5.0")
        XCTAssertEqual(olderResult, .upToDate(version: "2.5.0"))

        let emptyJSON = Data(#"{"resultCount": 0, "results": []}"#.utf8)
        guard case .failed = AppStoreUpdateChecker.parseLookupResponse(data: emptyJSON, currentVersion: "2.3.2") else {
            return XCTFail("Expected .failed when results array is empty")
        }

        guard case .failed = AppStoreUpdateChecker.parseLookupResponse(data: Data("not json".utf8), currentVersion: "2.3.2") else {
            return XCTFail("Expected .failed for invalid JSON")
        }
    }

    func testAutomaticCheckShowsSheetOnceSkippedVersionSuppressesAutoUntilManualCheck() async {
        let payload = Data(#"""
        {
          "resultCount": 1,
          "results": [{
            "version": "2.4.0",
            "releaseNotes": "Automatic update check test notes.",
            "trackViewUrl": "https://apps.apple.com/app/id6804453207"
          }]
        }
        """#.utf8)

        MockURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, payload)
        }
        defer { MockURLProtocol.handler = nil }

        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let checker = AppStoreUpdateChecker(
            userDefaults: defaults,
            session: .mockedSession(),
            nowProvider: { now }
        )

        // 1. Automatic check on launch finds 2.4.0 > 2.3.2 and opens sheet
        let autoResult = await checker.checkForUpdates(manual: false, currentVersion: "2.3.2", regionCode: "us")
        if case .updateAvailable(let info) = autoResult {
            XCTAssertEqual(info.version, "2.4.0")
        } else {
            XCTFail("Expected .updateAvailable on first auto check")
        }
        XCTAssertTrue(checker.showUpdateSheet)

        // 2. Skip version 2.4.0 -> clear throttle timestamp to simulate next day launch -> sheet stays closed
        checker.skipVersion("2.4.0")
        XCTAssertFalse(checker.showUpdateSheet)
        defaults.removeObject(forKey: AppStoreUpdateChecker.lastAutoCheckAtKey)

        _ = await checker.checkForUpdates(manual: false, currentVersion: "2.3.2", regionCode: "us")
        XCTAssertFalse(checker.showUpdateSheet, "Skipped version must remain suppressed on automatic launch checks")

        // 3. Manual "Check for Updates" still surfaces the sheet even if previously skipped
        _ = await checker.checkForUpdates(manual: true, currentVersion: "2.3.2", regionCode: "us")
        XCTAssertTrue(checker.showUpdateSheet, "Manual update check must open update sheet even if version was skipped")
    }
}

private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private extension URLSession {
    static func ephemeralStubSession() -> URLSession {
        URLSession(configuration: .ephemeral)
    }

    static func mockedSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: config)
    }
}
