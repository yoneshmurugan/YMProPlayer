// AppStoreUpdateChecker.swift
// ytsplayer
//
// Automatic and manual App Store version checker using Apple's iTunes Lookup API.
// Active in Mac App Store builds (#if !DIRECT_DISTRIBUTION).

import Foundation
import AppKit
import Combine

struct AppStoreUpdateInfo: Equatable, Sendable {
    let version: String
    let releaseNotes: String?
    let appStoreURL: URL
}

enum AppStoreUpdateCheckResult: Equatable, Sendable {
    case upToDate(version: String)
    case updateAvailable(AppStoreUpdateInfo)
    case failed(message: String)
}

@MainActor
final class AppStoreUpdateChecker: ObservableObject {
    static let shared = AppStoreUpdateChecker()

    nonisolated static let appStoreID = "6804453207"
    nonisolated static let bundleIdentifier = "com.yonesh.ympro.mac"
    static let autoCheckDefaultsKey = "appStoreAutoCheckUpdatesEnabled"
    static let lastAutoCheckAtKey = "appStoreLastUpdateCheckTimestamp"
    static let skippedVersionKey = "appStoreSkippedUpdateVersion"
    static let autoCheckIntervalSeconds: TimeInterval = 24 * 60 * 60

    nonisolated static var macAppStoreURL: URL {
        URL(string: "macappstore://apps.apple.com/app/id\(appStoreID)")!
    }

    @Published private(set) var isChecking: Bool = false
    @Published private(set) var availableUpdate: AppStoreUpdateInfo? = nil
    @Published private(set) var lastResult: AppStoreUpdateCheckResult? = nil
    @Published var showUpdateSheet: Bool = false

    private let userDefaults: UserDefaults
    private let session: URLSession
    private let nowProvider: () -> Date

    init(
        userDefaults: UserDefaults = .standard,
        session: URLSession = .shared,
        nowProvider: @escaping () -> Date = Date.init
    ) {
        self.userDefaults = userDefaults
        self.session = session
        self.nowProvider = nowProvider
    }

    var isAutoCheckEnabled: Bool {
        get {
            userDefaults.object(forKey: Self.autoCheckDefaultsKey) as? Bool ?? true
        }
        set {
            userDefaults.set(newValue, forKey: Self.autoCheckDefaultsKey)
            objectWillChange.send()
        }
    }

    var skippedVersion: String? {
        userDefaults.string(forKey: Self.skippedVersionKey)
    }

    func skipVersion(_ version: String) {
        let normalized = TipJarManager.normalizedVersionString(version)
        userDefaults.set(normalized, forKey: Self.skippedVersionKey)
        showUpdateSheet = false
    }

    func clearSkippedVersion() {
        userDefaults.removeObject(forKey: Self.skippedVersionKey)
    }

    func shouldRunAutomaticCheckOnLaunch() -> Bool {
        guard isAutoCheckEnabled else { return false }
        let lastTimestamp = userDefaults.double(forKey: Self.lastAutoCheckAtKey)
        guard lastTimestamp > 0 else { return true }
        return nowProvider().timeIntervalSince1970 - lastTimestamp >= Self.autoCheckIntervalSeconds
    }

    @discardableResult
    func checkForUpdates(
        manual: Bool,
        currentVersion rawCurrentVersion: String? = nil,
        regionCode rawRegionCode: String? = Locale.current.region?.identifier
    ) async -> AppStoreUpdateCheckResult? {
        #if DIRECT_DISTRIBUTION
        return nil
        #else
        if isChecking { return lastResult }
        if !manual && !shouldRunAutomaticCheckOnLaunch() {
            return lastResult
        }

        let currentVersion = TipJarManager.normalizedVersionString(
            rawCurrentVersion ?? (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.3.2")
        )

        isChecking = true
        defer { isChecking = false }

        let result = await performLookup(currentVersion: currentVersion, regionCode: rawRegionCode)
        lastResult = result

        if !manual {
            userDefaults.set(nowProvider().timeIntervalSince1970, forKey: Self.lastAutoCheckAtKey)
        }

        switch result {
        case .updateAvailable(let info):
            availableUpdate = info
            let isSkipped = !manual && skippedVersion == TipJarManager.normalizedVersionString(info.version)
            if !isSkipped {
                showUpdateSheet = true
            }
        case .upToDate:
            availableUpdate = nil
        case .failed:
            break
        }

        return result
        #endif
    }

    func openAppStoreForUpdate() {
        let targetURL = availableUpdate?.appStoreURL ?? Self.macAppStoreURL
        NSWorkspace.shared.open(targetURL)
    }

    // MARK: - Lookup & Parsing

    nonisolated static func lookupURL(regionCode: String?) -> URL {
        var components = URLComponents(string: "https://itunes.apple.com/lookup")!
        var items = [
            URLQueryItem(name: "id", value: appStoreID),
            URLQueryItem(name: "t", value: String(Int(Date().timeIntervalSince1970)))
        ]
        if let regionCode = regionCode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           regionCode.count == 2,
           regionCode.allSatisfy(\.isLetter) {
            items.append(URLQueryItem(name: "country", value: regionCode))
        }
        components.queryItems = items
        return components.url!
    }

    nonisolated static func parseLookupResponse(
        data: Data,
        currentVersion rawCurrentVersion: String
    ) -> AppStoreUpdateCheckResult {
        struct LookupEnvelope: Decodable {
            struct Entry: Decodable {
                let version: String?
                let releaseNotes: String?
                let trackViewUrl: String?
            }
            let resultCount: Int?
            let results: [Entry]?
        }

        let currentVersion = TipJarManager.normalizedVersionString(rawCurrentVersion)
        guard let envelope = try? JSONDecoder().decode(LookupEnvelope.self, from: data) else {
            return .failed(message: "Unexpected response from the App Store.")
        }

        guard let entry = envelope.results?.first,
              let rawRemoteVersion = entry.version?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawRemoteVersion.isEmpty else {
            return .failed(message: "App Store listing is temporarily unavailable.")
        }

        let remoteVersion = TipJarManager.normalizedVersionString(rawRemoteVersion)
        let notes = entry.releaseNotes?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNotes = (notes?.isEmpty == false) ? notes : nil

        let updateURL: URL = {
            if let rawTrackURL = entry.trackViewUrl,
               let parsed = URL(string: rawTrackURL),
               var comps = URLComponents(url: parsed, resolvingAgainstBaseURL: false) {
                comps.scheme = "macappstore"
                if let nativeURL = comps.url {
                    return nativeURL
                }
            }
            return macAppStoreURL
        }()

        if TipJarManager.isVersion(remoteVersion, newerThan: currentVersion) {
            return .updateAvailable(
                AppStoreUpdateInfo(
                    version: remoteVersion,
                    releaseNotes: cleanNotes,
                    appStoreURL: updateURL
                )
            )
        }

        return .upToDate(version: currentVersion)
    }

    private func performLookup(currentVersion: String, regionCode: String?) async -> AppStoreUpdateCheckResult {
        if let regionalResult = await fetchLookup(url: Self.lookupURL(regionCode: regionCode), currentVersion: currentVersion) {
            if case .failed = regionalResult, regionCode != nil {
                // Retry global storefront when regional App Store CDN has not synced yet.
                if let globalResult = await fetchLookup(url: Self.lookupURL(regionCode: nil), currentVersion: currentVersion) {
                    return globalResult
                }
            }
            return regionalResult
        }
        return .failed(message: "Could not reach the Mac App Store right now.")
    }

    private func fetchLookup(url: URL, currentVersion: String) async -> AppStoreUpdateCheckResult? {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return .failed(message: "Could not reach the Mac App Store right now.")
            }
            return Self.parseLookupResponse(data: data, currentVersion: currentVersion)
        } catch {
            return nil
        }
    }
}
