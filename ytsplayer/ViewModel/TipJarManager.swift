// TipJarManager.swift
// ytsplayer
//
// StoreKit 2 voluntary Tip Jar manager for App Store builds.
// All features remain 100% free and unlocked; tips never gate functionality.

import Foundation
import StoreKit
import SwiftUI
import AppKit
import Combine

struct TipTierDescriptor: Identifiable, Equatable {
    let id: String
    let icon: String
    let fallbackTitle: String
    let fallbackSubtitle: String
}

#if DIRECT_DISTRIBUTION
struct DirectSponsorTierDescriptor: Identifiable, Equatable {
    let id: String
    let icon: String
    let title: String
    let amountLabel: String
    let subtitle: String
    let isFeatured: Bool
}

enum GitHubUpdateCheckResult: Equatable {
    case upToDate(version: String)
    case updateAvailable(version: String, url: URL)
    case failed(message: String)
}
#endif

@MainActor
final class TipJarManager: ObservableObject {
    static let shared = TipJarManager()

    static let tiers: [TipTierDescriptor] = [
        TipTierDescriptor(
            id: "com.yonesh.ympro.mac.tip.small",
            icon: "music.note",
            fallbackTitle: "Small Tip",
            fallbackSubtitle: "A simple gesture of appreciation to keep YM Pro free."
        ),
        TipTierDescriptor(
            id: "com.yonesh.ympro.mac.tip.coffee",
            icon: "cup.and.saucer",
            fallbackTitle: "Coffee",
            fallbackSubtitle: "A small gesture of encouragement for ongoing updates and fixes."
        ),
        TipTierDescriptor(
            id: "com.yonesh.ympro.mac.tip.dac",
            icon: "hifispeaker.2",
            fallbackTitle: "Hi-Res Supporter",
            fallbackSubtitle: "Helps cover annual Apple Developer fees and CoreAudio testing."
        ),
        TipTierDescriptor(
            id: "com.yonesh.ympro.mac.tip.patron",
            icon: "waveform.circle",
            fallbackTitle: "Audiophile Patron",
            fallbackSubtitle: "Directly funds USB DAC hardware testing and new engine features."
        )
    ]

    #if DIRECT_DISTRIBUTION
    /// Only compiled for direct GitHub release builds; omitted from Mac App Store builds per Guideline 3.1.1.
    static let directSponsorURL = URL(string: "https://github.com/sponsors/yoneshmurugan")!
    static let directRepoURL = URL(string: "https://github.com/yoneshmurugan/YMProPlayer")!
    static let directLatestReleaseURL = URL(string: "https://github.com/yoneshmurugan/YMProPlayer/releases/latest")!
    static let directLatestReleaseAPIEndpoint = URL(string: "https://api.github.com/repos/yoneshmurugan/YMProPlayer/releases/latest")!

    static let directSponsorTiers: [DirectSponsorTierDescriptor] = [
        DirectSponsorTierDescriptor(
            id: "small",
            icon: "music.note",
            title: "Small Tip",
            amountLabel: "$1",
            subtitle: "A modest contribution to show appreciation and help keep YM Pro free.",
            isFeatured: false
        ),
        DirectSponsorTierDescriptor(
            id: "coffee",
            icon: "cup.and.saucer",
            title: "Buy Me a Coffee",
            amountLabel: "$3",
            subtitle: "A small tip to help fuel bug fixes and maintenance for YM Pro.",
            isFeatured: false
        ),
        DirectSponsorTierDescriptor(
            id: "dac",
            icon: "hifispeaker.2",
            title: "Hi-Res Supporter",
            amountLabel: "$10",
            subtitle: "Support ongoing CoreAudio HAL engineering and new lossless audio features.",
            isFeatured: true
        ),
        DirectSponsorTierDescriptor(
            id: "patron",
            icon: "waveform.circle",
            title: "Audiophile Patron",
            amountLabel: "$25",
            subtitle: "Generous patronage helping fund test DAC hardware and open-source maintenance.",
            isFeatured: false
        )
    ]

    static func checkForLatestRelease(
        currentVersion: String,
        session: URLSession = .shared
    ) async -> GitHubUpdateCheckResult {
        var request = URLRequest(url: directLatestReleaseAPIEndpoint)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("YMPro/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 10

        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  (200...299).contains(httpResponse.statusCode) else {
                return .failed(message: "Could not reach GitHub Releases.")
            }
            guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tagName = payload["tag_name"] as? String else {
                return .failed(message: "Unexpected response from GitHub Releases.")
            }
            let normalized = normalizedVersionString(tagName)
            let releaseURL = (payload["html_url"] as? String).flatMap(URL.init(string:)) ?? directLatestReleaseURL
            if isVersion(normalized, newerThan: currentVersion) {
                return .updateAvailable(version: normalized, url: releaseURL)
            }
            return .upToDate(version: normalized)
        } catch {
            return .failed(message: "Could not check for updates right now.")
        }
    }
    #endif

    nonisolated static func normalizedVersionString(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            return String(trimmed.dropFirst())
        }
        return trimmed
    }

    nonisolated static func isVersion(_ remoteVersion: String, newerThan currentVersion: String) -> Bool {
        let remoteParts = normalizedVersionString(remoteVersion)
            .split(separator: ".")
            .map { Int($0.prefix(while: \.isNumber)) ?? 0 }
        let currentParts = normalizedVersionString(currentVersion)
            .split(separator: ".")
            .map { Int($0.prefix(while: \.isNumber)) ?? 0 }

        let count = max(remoteParts.count, currentParts.count)
        for index in 0..<count {
            let remotePart = index < remoteParts.count ? remoteParts[index] : 0
            let currentPart = index < currentParts.count ? currentParts[index] : 0
            if remotePart != currentPart {
                return remotePart > currentPart
            }
        }
        return false
    }

    private static let tipsCountKey = "ymproTotalTipsCount"

    @Published private(set) var productsByID: [String: Product] = [:]
    @Published private(set) var isLoadingProducts: Bool = false
    @Published private(set) var purchasingProductID: String? = nil
    @Published private(set) var statusMessage: String? = nil
    @Published private(set) var statusIsError: Bool = false
    @Published private(set) var totalTipsCount: Int

    private var transactionListenerTask: Task<Void, Never>? = nil

    private let userDefaults: UserDefaults

    init(userDefaults: UserDefaults = .standard, startTransactionListener: Bool = true) {
        self.userDefaults = userDefaults
        self.totalTipsCount = userDefaults.integer(forKey: Self.tipsCountKey)
        #if !DIRECT_DISTRIBUTION
        if startTransactionListener {
            self.transactionListenerTask = listenForTransactionUpdates()
        }
        #endif
    }

    deinit {
        transactionListenerTask?.cancel()
    }

    func product(for tier: TipTierDescriptor) -> Product? {
        productsByID[tier.id]
    }

    func loadProducts(force: Bool = false) async {
        #if DIRECT_DISTRIBUTION
        return
        #else
        if isLoadingProducts { return }
        if !force && !productsByID.isEmpty { return }

        isLoadingProducts = true
        defer { isLoadingProducts = false }

        do {
            let ids = Self.tiers.map(\.id)
            let fetched = try await Product.products(for: ids)
            var map: [String: Product] = [:]
            for product in fetched {
                map[product.id] = product
            }
            self.productsByID = map
            if map.isEmpty {
                self.statusMessage = "Tips will activate automatically once configured in App Store Connect."
                self.statusIsError = false
            } else if statusIsError {
                self.statusMessage = nil
                self.statusIsError = false
            }
        } catch {
            self.statusMessage = "Could not load App Store tip options right now."
            self.statusIsError = true
        }
        #endif
    }

    func purchase(_ tier: TipTierDescriptor, purchaseAction: PurchaseAction? = nil) async {
        guard purchasingProductID == nil else { return }

        if productsByID[tier.id] == nil {
            await loadProducts(force: true)
        }
        guard let product = productsByID[tier.id] else {
            statusMessage = "Tip option unavailable until products are active in App Store Connect."
            statusIsError = true
            return
        }

        purchasingProductID = tier.id
        statusMessage = nil
        statusIsError = false
        defer { purchasingProductID = nil }

        do {
            let result: Product.PurchaseResult
            if let purchaseAction {
                result = try await purchaseAction(product)
            } else if #available(macOS 15.2, *), let window = NSApp.keyWindow ?? NSApp.mainWindow {
                result = try await product.purchase(confirmIn: window)
            } else {
                result = try await product.purchase()
            }
            switch result {
            case .success(let verification):
                switch verification {
                case .verified(let transaction):
                    await transaction.finish()
                    recordSuccessfulTip(productName: product.displayName)
                case .unverified(_, let error):
                    statusMessage = "Tip verification failed: \(error.localizedDescription)"
                    statusIsError = true
                }
            case .userCancelled:
                break
            case .pending:
                statusMessage = "Your tip is pending approval."
                statusIsError = false
            @unknown default:
                break
            }
        } catch {
            statusMessage = "Tip could not be completed: \(error.localizedDescription)"
            statusIsError = true
        }
    }

    func recordSuccessfulTip(productName: String) {
        totalTipsCount += 1
        userDefaults.set(totalTipsCount, forKey: Self.tipsCountKey)
        statusMessage = "Thank you for backing YM Pro (\(productName)). Your support keeps this project free and independent."
        statusIsError = false
    }

    #if !DIRECT_DISTRIBUTION
    private func listenForTransactionUpdates() -> Task<Void, Never> {
        Task { [weak self] in
            for await result in Transaction.updates {
                guard let self else { break }
                if case .verified(let transaction) = result,
                   Self.tiers.contains(where: { $0.id == transaction.productID }) {
                    await transaction.finish()
                    self.recordSuccessfulTip(productName: transaction.productID)
                }
            }
        }
    }
    #endif
}
