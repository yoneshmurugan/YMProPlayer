// AppleAtmosPlayerEngine.swift
// ytsplayer
//
// Experimental opt-in AVPlayer wrapper for macOS system Dolby Atmos (E-AC-3 JOC) playback.
// Uses only native AVFoundation APIs with zero external libraries or restricted entitlements.

import AVFoundation
import CoreMedia
import Foundation

@MainActor
final class AppleAtmosPlayerEngine {

    // MARK: Public State

    private(set) var isPlaying: Bool = false
    private(set) var isLoaded: Bool = false
    private(set) var lastError: String?

    var onPlaybackEnded: (() -> Void)?

    var currentTimeSeconds: Double {
        if let pending = pendingSeekTarget {
            return pending
        }
        guard let player = player else { return 0.0 }
        let seconds = CMTimeGetSeconds(player.currentTime())
        return (seconds.isFinite && seconds > 0.0) ? seconds : 0.0
    }

    var durationSeconds: Double {
        guard let item = playerItem else { return 0.0 }
        let seconds = CMTimeGetSeconds(item.duration)
        return (seconds.isFinite && seconds > 0.0) ? seconds : 0.0
    }

    // MARK: Private Members

    private var player: AVPlayer?
    private var playerItem: AVPlayerItem?
    private var masterVolume: Float = 1.0
    private var isMasterMuted: Bool = false
    private var pendingSeekTarget: Double?
    private var seekGeneration: UInt64 = 0

    private var statusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var failedObserver: NSObjectProtocol?

    deinit {
        statusObservation?.invalidate()
        timeControlObservation?.invalidate()
        if let token = endObserver {
            NotificationCenter.default.removeObserver(token)
        }
        if let token = failedObserver {
            NotificationCenter.default.removeObserver(token)
        }
        player?.pause()
    }

    // MARK: - Loading & Transport

    @discardableResult
    func loadTrack(filePath: String, deviceUID: String?) -> Bool {
        stop()
        lastError = nil

        let url = URL(fileURLWithPath: filePath)
        guard FileManager.default.fileExists(atPath: filePath) else {
            lastError = "Audio file not found: \(url.lastPathComponent)"
            return false
        }

        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        let avPlayer = AVPlayer(playerItem: item)
        avPlayer.volume = masterVolume
        avPlayer.isMuted = isMasterMuted
        if let uid = deviceUID, !uid.isEmpty {
            avPlayer.audioOutputDeviceUniqueID = uid
        }

        statusObservation = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            Task { @MainActor [weak self] in
                guard let self = self, self.playerItem === observedItem else { return }
                if observedItem.status == .failed {
                    self.lastError = observedItem.error?.localizedDescription ?? "System Spatial playback failed."
                    self.isPlaying = false
                }
            }
        }

        timeControlObservation = avPlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] observedPlayer, _ in
            Task { @MainActor [weak self] in
                guard let self = self, self.player === observedPlayer else { return }
                switch observedPlayer.timeControlStatus {
                case .playing:
                    self.isPlaying = true
                case .paused:
                    self.isPlaying = false
                case .waitingToPlayAtSpecifiedRate:
                    break
                @unknown default:
                    break
                }
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, self.playerItem === item else { return }
                self.isPlaying = false
                self.onPlaybackEnded?()
            }
        }

        failedObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] notification in
            let err = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            Task { @MainActor [weak self] in
                guard let self = self, self.playerItem === item else { return }
                self.lastError = err?.localizedDescription ?? "System Spatial playback ended with an error."
                self.isPlaying = false
            }
        }

        playerItem = item
        player = avPlayer
        isLoaded = true
        isPlaying = false
        return true
    }

    func play() {
        guard isLoaded, let player = player, playerItem?.status != .failed else {
            isPlaying = false
            return
        }
        player.play()
        isPlaying = true
    }

    func pause() {
        guard let player = player else { return }
        player.pause()
        isPlaying = false
    }

    func stop() {
        removeObservers()
        seekGeneration &+= 1
        pendingSeekTarget = nil
        if let p = player {
            p.pause()
            p.isMuted = true
            p.replaceCurrentItem(with: nil)
            p.audioOutputDeviceUniqueID = nil
        }
        player = nil
        playerItem = nil
        isPlaying = false
        isLoaded = false
    }

    func seek(to seconds: Double) {
        guard let player = player else { return }
        let clamped = seconds.isFinite ? max(0.0, seconds) : 0.0
        seekGeneration &+= 1
        let gen = seekGeneration
        pendingSeekTarget = clamped
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, self.seekGeneration == gen else { return }
                self.pendingSeekTarget = nil
            }
        }
    }

    func setVolume(_ linearGain: Float) {
        let clamped = linearGain.isFinite ? max(0.0, min(1.0, linearGain)) : 0.0
        masterVolume = clamped
        player?.volume = clamped
    }

    func setMuted(_ muted: Bool) {
        isMasterMuted = muted
        player?.isMuted = muted
    }

    func updateOutputDeviceUID(_ deviceUID: String?) {
        if let uid = deviceUID, !uid.isEmpty {
            player?.audioOutputDeviceUniqueID = uid
        } else {
            player?.audioOutputDeviceUniqueID = nil
        }
    }

    // MARK: - Private Cleanup

    private func removeObservers() {
        statusObservation?.invalidate()
        statusObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        if let token = endObserver {
            NotificationCenter.default.removeObserver(token)
            endObserver = nil
        }
        if let token = failedObserver {
            NotificationCenter.default.removeObserver(token)
            failedObserver = nil
        }
    }
}
