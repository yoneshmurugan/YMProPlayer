// EQPresetStore.swift
// ytsplayer
//
// Bundled AutoEq fixed-10-band preset catalog, custom user preset persistence,
// and EqualizerAPO .txt importer.

import Foundation
import Combine

enum EQPresetCategory: String, Codable, CaseIterable, Hashable {
    case headphone = "headphone"
    case iem = "iem"
    case genre = "genre"

    var displayName: String {
        switch self {
        case .headphone: return "Headphones"
        case .iem:       return "IEMs"
        case .genre:     return "Genre"
        }
    }
}

struct EQPreset: Identifiable, Codable, Equatable, Hashable {
    let id: String
    let brand: String
    let name: String
    let category: EQPresetCategory
    let preampDB: Float
    let gains: [Float]

    var displayTitle: String {
        if brand.isEmpty || brand == "YM Pro" || brand == "Custom" || brand == "Imported" {
            return name
        }
        return "\(brand) \(name)"
    }
}

enum EQPresetImportError: LocalizedError {
    case unreadableFile
    case invalidFormat

    var errorDescription: String? {
        switch self {
        case .unreadableFile:
            return "Could not read the selected EqualizerAPO preset file."
        case .invalidFormat:
            return "No valid Preamp, GraphicEQ, or Filter entries were found in the file."
        }
    }
}

@MainActor
final class EQPresetStore: ObservableObject {

    static let shared = EQPresetStore()

    static let bandFrequencies: [Float] = [31.5, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    static let bandLabels: [String] = ["31.5", "63", "125", "250", "500", "1K", "2K", "4K", "8K", "16K"]

    @Published private(set) var bundledPresets: [EQPreset] = []
    @Published private(set) var customPresets: [EQPreset] = []

    var allPresets: [EQPreset] {
        customPresets + bundledPresets
    }

    private let userDefaults: UserDefaults
    private let customPresetsKey = "dspCustomEQPresets"

    init(userDefaults: UserDefaults = .standard, bundle: Bundle = .main) {
        self.userDefaults = userDefaults
        self.bundledPresets = Self.loadBundledPresets(preferredBundle: bundle)
        self.customPresets = loadCustomPresets()
    }

    // MARK: - Search & Filtering

    func searchPresets(query: String, category: EQPresetCategory? = nil) -> [EQPreset] {
        let base = allPresets.filter { preset in
            guard let category else { return true }
            return preset.category == category
        }
        let tokens = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard !tokens.isEmpty else { return base }

        return base.filter { preset in
            tokens.allSatisfy { token in
                preset.brand.localizedCaseInsensitiveContains(token)
                    || preset.name.localizedCaseInsensitiveContains(token)
                    || preset.displayTitle.localizedCaseInsensitiveContains(token)
            }
        }
    }

    func isCustomPreset(_ preset: EQPreset) -> Bool {
        customPresets.contains(where: { $0.id == preset.id })
    }

    // MARK: - Custom Presets

    @discardableResult
    func saveCustomPreset(
        name: String,
        brand: String = "Custom",
        category: EQPresetCategory = .headphone,
        preampDB: Float,
        gains: [Float]
    ) -> EQPreset {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmedName.isEmpty ? "Custom EQ" : trimmedName
        let normalizedGains = Self.normalizeGains(gains)
        let clampedPreamp = Self.clampPreamp(preampDB)

        let preset = EQPreset(
            id: "custom-\(UUID().uuidString)",
            brand: brand,
            name: finalName,
            category: category,
            preampDB: clampedPreamp,
            gains: normalizedGains
        )
        customPresets.insert(preset, at: 0)
        persistCustomPresets()
        return preset
    }

    func deleteCustomPreset(id: String) {
        customPresets.removeAll { $0.id == id }
        persistCustomPresets()
    }

    private func loadCustomPresets() -> [EQPreset] {
        guard let data = userDefaults.data(forKey: customPresetsKey),
              let decoded = try? JSONDecoder().decode([EQPreset].self, from: data) else {
            return []
        }
        return decoded
    }

    private func persistCustomPresets() {
        if let data = try? JSONEncoder().encode(customPresets) {
            userDefaults.set(data, forKey: customPresetsKey)
        }
    }

    // MARK: - Preamp & Gain Helpers

    static func autoPreampDB(for gains: [Float]) -> Float {
        let maxBoost = max(0.0, gains.max() ?? 0.0)
        guard maxBoost > 0.05 else { return 0.0 }
        let rounded = (-maxBoost * 10.0).rounded() / 10.0
        return max(-15.0, min(0.0, rounded))
    }

    static func clampPreamp(_ preampDB: Float) -> Float {
        max(-15.0, min(6.0, preampDB))
    }

    static func normalizeGains(_ gains: [Float]) -> [Float] {
        var result = Array(repeating: Float(0.0), count: 10)
        for i in 0..<min(10, gains.count) {
            result[i] = max(-12.0, min(12.0, gains[i]))
        }
        return result
    }

    // MARK: - EqualizerAPO Import

    @discardableResult
    func importEqualizerAPO(from url: URL, saveToCustom: Bool = true) throws -> EQPreset {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }

        let rawText: String
        if let utf8 = try? String(contentsOf: url, encoding: .utf8) {
            rawText = utf8
        } else if let latin1 = try? String(contentsOf: url, encoding: .isoLatin1) {
            rawText = latin1
        } else {
            throw EQPresetImportError.unreadableFile
        }

        var parsedPreamp: Float?
        var graphicPoints: [(freq: Float, gain: Float)] = []
        var parametricFilters: [(type: String, freq: Float, gain: Float, q: Float)] = []

        let lines = rawText.components(separatedBy: .newlines)
        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }

            if let colonRange = line.range(of: ":") {
                let key = line[..<colonRange.lowerBound].trimmingCharacters(in: .whitespaces).lowercased()
                let value = String(line[colonRange.upperBound...]).trimmingCharacters(in: .whitespaces)

                if key == "preamp" {
                    let numericToken = value
                        .replacingOccurrences(of: "dB", with: "", options: .caseInsensitive)
                        .trimmingCharacters(in: .whitespaces)
                        .split(whereSeparator: { $0.isWhitespace })
                        .first
                    if let token = numericToken, let db = Float(token) {
                        parsedPreamp = db
                    }
                } else if key == "graphiceq" {
                    let entries = value.split(separator: ";")
                    for entry in entries {
                        let parts = entry.trimmingCharacters(in: .whitespaces)
                            .split(whereSeparator: { $0.isWhitespace })
                        if parts.count >= 2, let f = Float(parts[0]), let g = Float(parts[1]), f > 0 {
                            graphicPoints.append((freq: f, gain: g))
                        }
                    }
                } else if key.hasPrefix("filter") {
                    if let filter = Self.parseAPOFilter(value) {
                        parametricFilters.append(filter)
                    }
                }
            }
        }

        var bandGains = Array(repeating: Float(0.0), count: 10)
        if !graphicPoints.isEmpty {
            let sorted = graphicPoints.sorted { $0.freq < $1.freq }
            for i in 0..<10 {
                let targetFreq = Self.bandFrequencies[i]
                let interpolated = Self.interpolateLogFrequency(targetFreq, points: sorted)
                bandGains[i] = max(-12.0, min(12.0, (interpolated * 10.0).rounded() / 10.0))
            }
        } else if !parametricFilters.isEmpty {
            for i in 0..<10 {
                let targetFreq = Double(Self.bandFrequencies[i])
                var totalDB = 0.0
                for filter in parametricFilters {
                    totalDB += Self.filterResponseDB(
                        type: filter.type,
                        fc: Double(filter.freq),
                        gainDB: Double(filter.gain),
                        q: Double(filter.q),
                        atFreq: targetFreq
                    )
                }
                let rounded = Float((totalDB * 10.0).rounded() / 10.0)
                bandGains[i] = max(-12.0, min(12.0, rounded))
            }
        } else if parsedPreamp == nil {
            throw EQPresetImportError.invalidFormat
        }

        let finalPreamp = Self.clampPreamp(parsedPreamp ?? Self.autoPreampDB(for: bandGains))
        let baseName = url.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = baseName.isEmpty ? "Imported APO" : baseName

        if saveToCustom {
            return saveCustomPreset(
                name: displayName,
                brand: "Imported",
                category: .headphone,
                preampDB: finalPreamp,
                gains: bandGains
            )
        } else {
            return EQPreset(
                id: "apo-\(UUID().uuidString)",
                brand: "Imported",
                name: displayName,
                category: .headphone,
                preampDB: finalPreamp,
                gains: bandGains
            )
        }
    }

    private static func parseAPOFilter(_ spec: String) -> (type: String, freq: Float, gain: Float, q: Float)? {
        let tokens = spec.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard tokens.count >= 2 else { return nil }
        let state = tokens[0].uppercased()
        guard state == "ON" else { return nil }

        let type = tokens[1].uppercased()
        var freq: Float?
        var gain: Float = 0.0
        var q: Float = 1.41

        var i = 2
        while i < tokens.count {
            let token = tokens[i].uppercased()
            if token == "FC", i + 1 < tokens.count, let v = Float(tokens[i + 1]) {
                freq = v
                i += 2
            } else if token == "GAIN", i + 1 < tokens.count, let v = Float(tokens[i + 1]) {
                gain = v
                i += 2
            } else if token == "Q", i + 1 < tokens.count, let v = Float(tokens[i + 1]), v > 0 {
                q = v
                i += 2
            } else {
                i += 1
            }
        }

        guard let validFreq = freq, validFreq > 0 else { return nil }
        return (type: type, freq: validFreq, gain: gain, q: q)
    }

    private static func interpolateLogFrequency(_ targetFreq: Float, points: [(freq: Float, gain: Float)]) -> Float {
        guard let first = points.first, let last = points.last else { return 0.0 }
        if targetFreq <= first.freq { return first.gain }
        if targetFreq >= last.freq { return last.gain }

        let logTarget = log10(targetFreq)
        for idx in 0..<(points.count - 1) {
            let p0 = points[idx]
            let p1 = points[idx + 1]
            if targetFreq >= p0.freq && targetFreq <= p1.freq {
                let l0 = log10(p0.freq)
                let l1 = log10(p1.freq)
                let span = l1 - l0
                guard span > 1e-6 else { return p0.gain }
                let t = (logTarget - l0) / span
                return p0.gain + t * (p1.gain - p0.gain)
            }
        }
        return last.gain
    }

    private static func filterResponseDB(
        type: String,
        fc: Double,
        gainDB: Double,
        q: Double,
        atFreq f: Double,
        fs: Double = 48000.0
    ) -> Double {
        guard fc > 0, f > 0, fs > 0, abs(gainDB) > 1e-4 else { return 0.0 }
        let A = pow(10.0, gainDB / 40.0)
        let w0 = 2.0 * Double.pi * fc / fs
        let cosW0 = cos(w0)
        let sinW0 = sin(w0)
        let safeQ = max(0.05, q)
        let alpha = sinW0 / (2.0 * safeQ)

        var b0 = 1.0, b1 = 0.0, b2 = 0.0, a0 = 1.0, a1 = 0.0, a2 = 0.0
        switch type {
        case "LS", "LSC", "LOW_SHELF":
            let twoSqrtAAlpha = 2.0 * sqrt(A) * alpha
            b0 = A * ((A + 1.0) - (A - 1.0) * cosW0 + twoSqrtAAlpha)
            b1 = 2.0 * A * ((A - 1.0) - (A + 1.0) * cosW0)
            b2 = A * ((A + 1.0) - (A - 1.0) * cosW0 - twoSqrtAAlpha)
            a0 = (A + 1.0) + (A - 1.0) * cosW0 + twoSqrtAAlpha
            a1 = -2.0 * ((A - 1.0) + (A + 1.0) * cosW0)
            a2 = (A + 1.0) + (A - 1.0) * cosW0 - twoSqrtAAlpha
        case "HS", "HSC", "HIGH_SHELF":
            let twoSqrtAAlpha = 2.0 * sqrt(A) * alpha
            b0 = A * ((A + 1.0) + (A - 1.0) * cosW0 + twoSqrtAAlpha)
            b1 = -2.0 * A * ((A - 1.0) + (A + 1.0) * cosW0)
            b2 = A * ((A + 1.0) + (A - 1.0) * cosW0 - twoSqrtAAlpha)
            a0 = (A + 1.0) - (A - 1.0) * cosW0 + twoSqrtAAlpha
            a1 = 2.0 * ((A - 1.0) - (A + 1.0) * cosW0)
            a2 = (A + 1.0) - (A - 1.0) * cosW0 - twoSqrtAAlpha
        default: // PK / PEQ
            b0 = 1.0 + alpha * A
            b1 = -2.0 * cosW0
            b2 = 1.0 - alpha * A
            a0 = 1.0 + alpha / A
            a1 = -2.0 * cosW0
            a2 = 1.0 - alpha / A
        }

        let w = 2.0 * Double.pi * f / fs
        let cosW = cos(w)
        let cos2W = cos(2.0 * w)
        let sinW = sin(w)
        let sin2W = sin(2.0 * w)

        let numRe = b0 + b1 * cosW + b2 * cos2W
        let numIm = -b1 * sinW - b2 * sin2W
        let denRe = a0 + a1 * cosW + a2 * cos2W
        let denIm = -a1 * sinW - a2 * sin2W

        let magSq = (numRe * numRe + numIm * numIm) / max(1e-18, denRe * denRe + denIm * denIm)
        return 10.0 * log10(max(1e-12, magSq))
    }

    // MARK: - Bundled Resource Loading

    private static func loadBundledPresets(preferredBundle: Bundle) -> [EQPreset] {
        var candidateBundles: [Bundle] = [preferredBundle, Bundle.main, Bundle(for: EQPresetStore.self)]
        candidateBundles.append(contentsOf: Bundle.allBundles)

        var seenURLs = Set<URL>()
        for bundle in candidateBundles {
            let urls = [
                bundle.url(forResource: "AutoEQPresets", withExtension: "json"),
                bundle.url(forResource: "AutoEQPresets", withExtension: "json", subdirectory: "Resources")
            ].compactMap { $0 }

            for url in urls where !seenURLs.contains(url) {
                seenURLs.insert(url)
                if let data = try? Data(contentsOf: url),
                   let decoded = try? JSONDecoder().decode([EQPreset].self, from: data),
                   !decoded.isEmpty {
                    return decoded
                }
            }
        }
        return embeddedFallbackPresets
    }

    private static let embeddedFallbackPresets: [EQPreset] = [
        EQPreset(id: "genre-flat", brand: "YM Pro", name: "Flat (Reference)", category: .genre, preampDB: 0.0, gains: [0,0,0,0,0,0,0,0,0,0]),
        EQPreset(id: "genre-warm", brand: "YM Pro", name: "Warm", category: .genre, preampDB: -3.2, gains: [2.5,3.0,2.0,1.0,0.0,-0.5,-1.0,-1.5,-1.5,-1.0]),
        EQPreset(id: "genre-acoustic", brand: "YM Pro", name: "Acoustic", category: .genre, preampDB: -3.0, gains: [1.0,1.5,1.0,0.5,1.5,1.5,2.5,2.8,2.0,1.5]),
        EQPreset(id: "genre-vocal", brand: "YM Pro", name: "Vocal", category: .genre, preampDB: -4.0, gains: [-1.5,-1.0,-0.5,0.5,2.5,3.8,3.2,1.5,0.5,-0.5]),
        EQPreset(id: "genre-classical", brand: "YM Pro", name: "Classical", category: .genre, preampDB: -2.5, gains: [1.5,1.0,0.0,0.0,0.0,0.5,1.5,2.2,2.0,1.5]),
        EQPreset(id: "genre-bass-boost", brand: "YM Pro", name: "Bass Boost", category: .genre, preampDB: -6.0, gains: [5.8,5.0,3.2,1.2,0.0,0.0,0.0,0.0,0.0,0.0]),
        EQPreset(id: "genre-treble-boost", brand: "YM Pro", name: "Treble Boost", category: .genre, preampDB: -4.8, gains: [0.0,0.0,0.0,0.0,0.0,0.5,2.0,3.8,4.5,4.2]),
        EQPreset(id: "sennheiser-hd600", brand: "Sennheiser", name: "HD 600", category: .headphone, preampDB: -5.8, gains: [5.6,4.2,1.5,-1.2,-0.8,0.2,-0.5,-1.4,1.2,2.0]),
        EQPreset(id: "sennheiser-hd650", brand: "Sennheiser", name: "HD 650", category: .headphone, preampDB: -5.6, gains: [5.4,4.0,0.8,-1.8,-1.0,0.0,0.5,1.2,1.8,2.5]),
        EQPreset(id: "hifiman-sundara", brand: "HiFiMAN", name: "Sundara", category: .headphone, preampDB: -5.5, gains: [5.3,3.6,1.0,-0.6,-0.2,-0.8,2.2,-0.8,-2.2,0.8]),
        EQPreset(id: "apple-airpods-max", brand: "Apple", name: "AirPods Max", category: .headphone, preampDB: -4.4, gains: [0.2,-0.8,-1.2,0.2,1.2,1.4,2.8,4.0,1.2,1.5]),
        EQPreset(id: "moondrop-blessing-2", brand: "Moondrop", name: "Blessing 2", category: .iem, preampDB: -4.0, gains: [3.8,2.4,0.6,-0.4,-0.2,-0.5,0.4,1.2,-1.4,0.8])
    ]
}
