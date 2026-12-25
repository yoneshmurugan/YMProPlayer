// OutputEQProfileStore.swift
// ytsplayer
//
// Standalone UserDefaults-backed persistence for per-output-device Auto-EQ profiles.

import Foundation

struct OutputEQProfile: Codable, Equatable {
    static let bandCount = 10
    static let minBandGainDB: Float = -12.0
    static let maxBandGainDB: Float = 12.0
    static let minPreampDB: Float = -15.0
    static let maxPreampDB: Float = 6.0

    var deviceUID: String
    var deviceName: String
    var eqEnabled: Bool
    var presetName: String
    var gains: [Float]
    var preampDB: Float
    var crossfeedEnabled: Bool
    var updatedAt: Date

    init(
        deviceUID: String,
        deviceName: String,
        eqEnabled: Bool,
        presetName: String,
        gains: [Float],
        preampDB: Float,
        crossfeedEnabled: Bool,
        updatedAt: Date = Date()
    ) {
        self.deviceUID = deviceUID
        self.deviceName = deviceName
        self.eqEnabled = eqEnabled
        self.presetName = presetName
        self.gains = Self.normalizedGains(gains)
        self.preampDB = Self.clampPreamp(preampDB)
        self.crossfeedEnabled = crossfeedEnabled
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.deviceUID = try container.decode(String.self, forKey: .deviceUID)
        self.deviceName = try container.decode(String.self, forKey: .deviceName)
        self.eqEnabled = try container.decode(Bool.self, forKey: .eqEnabled)
        self.presetName = try container.decode(String.self, forKey: .presetName)
        let decodedGains = try container.decode([Float].self, forKey: .gains)
        self.gains = Self.normalizedGains(decodedGains)
        let decodedPreamp = try container.decode(Float.self, forKey: .preampDB)
        self.preampDB = Self.clampPreamp(decodedPreamp)
        self.crossfeedEnabled = try container.decode(Bool.self, forKey: .crossfeedEnabled)
        self.updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    }

    static func normalizedGains(_ gains: [Float]) -> [Float] {
        var result = Array(repeating: Float(0.0), count: bandCount)
        for index in 0..<min(bandCount, gains.count) {
            let value = gains[index]
            result[index] = value.isFinite
                ? max(minBandGainDB, min(maxBandGainDB, value))
                : 0.0
        }
        return result
    }

    static func clampPreamp(_ preampDB: Float) -> Float {
        guard preampDB.isFinite else { return 0.0 }
        return max(minPreampDB, min(maxPreampDB, preampDB))
    }
}

final class OutputEQProfileStore {
    static let enabledDefaultsKey = "perOutputEQLockEnabled"
    static let profilesDefaultsKey = "perOutputEQProfilesJSON"

    private let defaults: UserDefaults
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var isEnabled: Bool {
        get { defaults.bool(forKey: Self.enabledDefaultsKey) }
        set { defaults.set(newValue, forKey: Self.enabledDefaultsKey) }
    }

    func profile(for deviceUID: String) -> OutputEQProfile? {
        guard !deviceUID.isEmpty else { return nil }
        return loadProfileDictionary()[deviceUID]
    }

    func save(_ profile: OutputEQProfile) {
        guard !profile.deviceUID.isEmpty else { return }
        var profiles = loadProfileDictionary()
        profiles[profile.deviceUID] = OutputEQProfile(
            deviceUID: profile.deviceUID,
            deviceName: profile.deviceName,
            eqEnabled: profile.eqEnabled,
            presetName: profile.presetName,
            gains: profile.gains,
            preampDB: profile.preampDB,
            crossfeedEnabled: profile.crossfeedEnabled,
            updatedAt: profile.updatedAt
        )
        persistProfileDictionary(profiles)
    }

    func removeProfile(for deviceUID: String) {
        guard !deviceUID.isEmpty else { return }
        var profiles = loadProfileDictionary()
        guard profiles.removeValue(forKey: deviceUID) != nil else { return }
        persistProfileDictionary(profiles)
    }

    func allProfiles() -> [OutputEQProfile] {
        loadProfileDictionary().values.sorted { lhs, rhs in
            let nameOrder = lhs.deviceName.localizedCaseInsensitiveCompare(rhs.deviceName)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }
            return lhs.deviceUID < rhs.deviceUID
        }
    }

    // MARK: - Persistence

    private func loadProfileDictionary() -> [String: OutputEQProfile] {
        let rawData: Data?
        if let data = defaults.data(forKey: Self.profilesDefaultsKey) {
            rawData = data
        } else if let jsonString = defaults.string(forKey: Self.profilesDefaultsKey) {
            rawData = jsonString.data(using: .utf8)
        } else {
            rawData = nil
        }

        guard let rawData,
              let decoded = try? decoder.decode([String: OutputEQProfile].self, from: rawData) else {
            return [:]
        }
        return decoded
    }

    private func persistProfileDictionary(_ profiles: [String: OutputEQProfile]) {
        guard let data = try? encoder.encode(profiles) else { return }
        defaults.set(data, forKey: Self.profilesDefaultsKey)
    }
}
