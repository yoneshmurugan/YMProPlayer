// SpatialAudioTypes.swift
// ytsplayer
//
// Shared types, modes, gain trim settings, and probe result model for
// multichannel and Apple AUSpatialMixer spatial audio playback.

import Foundation

public enum AudioPlaybackMode: String, Codable, Equatable, Sendable {
    case stereoBitPerfect
    case multichannelDownmix
    case spatialBinaural
    case discreteSurround

    public var displayName: String {
        switch self {
        case .stereoBitPerfect:
            return "Bit-Perfect Stereo"
        case .multichannelDownmix:
            return "Multichannel Downmix"
        case .spatialBinaural:
            return "Spatial Audio (Binaural)"
        case .discreteSurround:
            return "Discrete Surround (LPCM)"
        }
    }
}

public enum SpatialAudioMode: String, CaseIterable, Codable, Equatable, Sendable {
    case off
    case `default`
    case movie
    case dryStudio

    public static let userDefaultsKey = "spatialAudioMode"
    public static let defaultMode: SpatialAudioMode = .default

    public static let hdmiDiscreteSurroundKey = "hdmiDiscreteSurroundEnabled"
    public static let defaultHDMIDiscreteSurround: Bool = true

    public static let useAppleAtmosDecoderKey = "useAppleAtmosDecoder"
    public static let defaultUseAppleAtmosDecoder: Bool = false

    public var displayName: String {
        switch self {
        case .off:
            return "Off (Clean Downmix)"
        case .default:
            return "Spatial (Default)"
        case .movie:
            return "Spatial (Movie)"
        case .dryStudio:
            return "Spatial (Dry Studio)"
        }
    }

    public static func load(from defaults: UserDefaults = .standard) -> SpatialAudioMode {
        guard let raw = defaults.string(forKey: userDefaultsKey),
              let mode = SpatialAudioMode(rawValue: raw) else {
            return defaultMode
        }
        return mode
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.userDefaultsKey)
    }

    public static func loadHDMIDiscreteSurround(from defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: hdmiDiscreteSurroundKey) != nil else {
            return defaultHDMIDiscreteSurround
        }
        return defaults.bool(forKey: hdmiDiscreteSurroundKey)
    }

    public static func loadUseAppleAtmosDecoder(from defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: useAppleAtmosDecoderKey) != nil else {
            return defaultUseAppleAtmosDecoder
        }
        return defaults.bool(forKey: useAppleAtmosDecoderKey)
    }
}

public enum SpatialGainTrim: String, CaseIterable, Codable, Equatable, Sendable {
    case unity
    case plus6dB

    public static let userDefaultsKey = "spatialGainTrim"
    public static let defaultTrim: SpatialGainTrim = .unity

    public var displayName: String {
        switch self {
        case .unity:
            return "0 dB"
        case .plus6dB:
            return "+6 dB"
        }
    }

    public var decibels: Float {
        switch self {
        case .unity:
            return 0.0
        case .plus6dB:
            return 6.0
        }
    }

    public var linearGain: Float {
        switch self {
        case .unity:
            return 1.0
        case .plus6dB:
            return powf(10.0, 6.0 / 20.0)
        }
    }

    public static func load(from defaults: UserDefaults = .standard) -> SpatialGainTrim {
        guard let raw = defaults.string(forKey: userDefaultsKey),
              let trim = SpatialGainTrim(rawValue: raw) else {
            return defaultTrim
        }
        return trim
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.userDefaultsKey)
    }
}

public struct AudioStreamProbeResult: Equatable, Sendable {
    public let codecName: String?
    public let channelCount: Int
    public let channelLayoutLabel: String?
    public let sampleRate: Int
    public let bitDepth: Int
    public let bitrate: Int?
    public let isAtmosJOC: Bool
    public let hasVideoTrack: Bool
    public let duration: Double

    public init(
        codecName: String?,
        channelCount: Int,
        channelLayoutLabel: String?,
        sampleRate: Int,
        bitDepth: Int,
        bitrate: Int?,
        isAtmosJOC: Bool,
        hasVideoTrack: Bool,
        duration: Double
    ) {
        self.codecName = codecName
        self.channelCount = channelCount
        self.channelLayoutLabel = channelLayoutLabel
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
        self.bitrate = bitrate
        self.isAtmosJOC = isAtmosJOC
        self.hasVideoTrack = hasVideoTrack
        self.duration = duration
    }
}
