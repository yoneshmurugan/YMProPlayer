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
    /// Only compiled for direct notarized GitHub DMG builds; omitted from Mac App Store builds per Guideline 3.1.1.
    static let directSponsorURL = URL(string: "https://github.com/sponsors/yoneshmurugan")!
    #endif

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
        if startTransactionListener {
            self.transactionListenerTask = listenForTransactionUpdates()
        }
    }

    deinit {
        transactionListenerTask?.cancel()
    }

    func product(for tier: TipTierDescriptor) -> Product? {
        productsByID[tier.id]
    }

    func loadProducts(force: Bool = false) async {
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
}
