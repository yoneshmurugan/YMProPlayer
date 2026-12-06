import XCTest
@testable import YM_Pro

@MainActor
final class TipJarTests: XCTestCase {

    func testTipTierIdentifiersMatchBundlePrefixAndAreUnique() {
        let tiers = TipJarManager.tiers
        XCTAssertEqual(tiers.count, 3)

        let ids = tiers.map(\.id)
        XCTAssertEqual(Set(ids).count, tiers.count, "Tip tier product IDs must be unique")
        for id in ids {
            XCTAssertTrue(id.hasPrefix("com.yonesh.ympro.mac.tip."), "Unexpected product ID prefix: \(id)")
        }
    }

    func testStoreKitConfigurationContainsAllTipProducts() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let storekitURL = projectRoot.appendingPathComponent("YMPro.storekit")
        XCTAssertTrue(FileManager.default.fileExists(atPath: storekitURL.path), "YMPro.storekit should exist at project root")

        let data = try Data(contentsOf: storekitURL)
        let json = try XCTSerializationHelper.decodeStoreKitJSON(from: data)
        let products = json["products"] as? [[String: Any]] ?? []
        let configuredIDs = Set(products.compactMap { $0["productID"] as? String })

        for tier in TipJarManager.tiers {
            XCTAssertTrue(configuredIDs.contains(tier.id), "YMPro.storekit missing product \(tier.id)")
        }
        for product in products {
            XCTAssertEqual(product["type"] as? String, "Consumable")
        }
    }

    func testRecordSuccessfulTipPersistsTipCountAndThankYouMessage() {
        let suiteName = "com.yonesh.ympro.tests.tipjar.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = TipJarManager(userDefaults: defaults, startTransactionListener: false)
        XCTAssertEqual(manager.totalTipsCount, 0)

        manager.recordSuccessfulTip(productName: "Buy Me a Coffee")
        XCTAssertEqual(manager.totalTipsCount, 1)
        XCTAssertFalse(manager.statusIsError)
        XCTAssertTrue(manager.statusMessage?.contains("Buy Me a Coffee") == true)

        let reloaded = TipJarManager(userDefaults: defaults, startTransactionListener: false)
        XCTAssertEqual(reloaded.totalTipsCount, 1)
    }
}

private enum XCTSerializationHelper {
    static func decodeStoreKitJSON(from data: Data) throws -> [String: Any] {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "TipJarTests", code: 1)
        }
        return obj
    }
}
