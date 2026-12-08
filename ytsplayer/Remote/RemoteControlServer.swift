// RemoteControlServer.swift
// ytsplayer
//
// Pure Network.framework HTTP/1.1 + RFC 6455 WebSocket server for YM Pro Remote:
// serves the offline PWA, authenticated artwork, pairing API with rate limiting,
// Host/Origin DNS-rebinding guards, Bonjour (_ympro._tcp) advertising, live
// Combine state synchronization, 1s playback progress ticks, and remote command dispatch.

import AppKit
import Combine
import CryptoKit
import Foundation
import Network

extension Notification.Name {
    static let remoteClientConnectedCelebration = Notification.Name("ytsplayer.remoteClientConnectedCelebration")
}

struct RemoteConnectionCelebration: Equatable, Sendable {
    let id: UUID
    let connectedCount: Int
    let maxRemotes: Int
    let isFreshPairing: Bool
}

/// Local Wi-Fi HTTP + WebSocket remote control server bridging `PlaybackViewModel`
/// and `PlaylistManager` to paired mobile/tablet PWA clients over LAN.
@MainActor
final class RemoteControlServer: ObservableObject {
    nonisolated enum PersistenceKeys {
        static let remoteEnabled = "remoteControlEnabled"
        static let allowHardwareControl = "remoteAllowHardwareControl"
        static let keepAwakeWhileRemoteActive = "remoteKeepAwake"
        static let port = "remoteControlPort"
    }

    nonisolated static let defaultPort: UInt16 = 8848
    nonisolated static let maxConnectedRemotes = 4
    nonisolated static let defaultCelebrationCooldownSeconds: TimeInterval = 25.0

    @Published var isEnabled: Bool {
        didSet {
            guard !isSyncingPublished else { return }
            applyEnabledState(isEnabled)
        }
    }

    @Published var allowHardwareControl: Bool {
        didSet {
            guard !isSyncingPublished else { return }
            applyAllowHardwareControlState(allowHardwareControl)
        }
    }

    @Published var keepAwakeWhileRemoteActive: Bool {
        didSet {
            guard !isSyncingPublished else { return }
            applyKeepAwakeState(keepAwakeWhileRemoteActive)
        }
    }

    @Published private(set) var isRunning: Bool = false
    @Published private(set) var activePort: UInt16 = RemoteControlServer.defaultPort
    @Published private(set) var connectedClientsCount: Int = 0
    @Published private(set) var primaryIPAddress: String?
    @Published private(set) var pairingURLString: String?
    @Published private(set) var currentPINStatus: ManualPINStatus
    @Published private(set) var lastErrorMessage: String?
    @Published private(set) var lastConnectionCelebration: RemoteConnectionCelebration?

    private let playbackVM: PlaybackViewModel
    private let playlistManager: PlaylistManager
    private let security: RemoteSecurityManager
    private let requestedPort: UInt16
    private let advertiseBonjour: Bool
    private let userDefaults: UserDefaults
    private let celebrationCooldownSeconds: TimeInterval
    private let transport: RemoteTransport

    private var isSyncingPublished = false
    private var pairingEpoch: UInt64 = 0
    private var pendingFreshPairGeneration: UInt64?
    private var pendingFreshPairExpiresAt: Date?
    private var lastCelebrationAt: Date?
    private var activeWebSocketIDs: Set<UUID> = []
    private var cancellables: Set<AnyCancellable> = []
    private var progressTimer: DispatchSourceTimer?
    private var pinExpiryTimer: DispatchSourceTimer?
    private var stateCoalesceTask: Task<Void, Never>?
    private var waveformFollowUpTask: Task<Void, Never>?
    private var cachedLogoPNGData: Data?
    private var didAttemptLogoLoad = false

    init(
        playbackVM: PlaybackViewModel,
        playlistManager: PlaylistManager,
        security: RemoteSecurityManager = .shared,
        port: UInt16 = RemoteControlServer.defaultPort,
        advertiseBonjour: Bool = true,
        celebrationCooldownSeconds: TimeInterval = RemoteControlServer.defaultCelebrationCooldownSeconds,
        userDefaults: UserDefaults = .standard
    ) {
        self.playbackVM = playbackVM
        self.playlistManager = playlistManager
        self.security = security
        self.advertiseBonjour = advertiseBonjour
        self.celebrationCooldownSeconds = max(0, celebrationCooldownSeconds)
        self.userDefaults = userDefaults

        let resolvedPort: UInt16 = {
            if port == Self.defaultPort,
               let saved = (userDefaults.object(forKey: PersistenceKeys.port) as? NSNumber)?.intValue,
               (1...Int(UInt16.max)).contains(saved) {
                return UInt16(saved)
            }
            return port
        }()
        self.requestedPort = resolvedPort

        let initialEnabled = userDefaults.object(forKey: PersistenceKeys.remoteEnabled) as? Bool ?? false
        let initialAllowHardware = userDefaults.object(forKey: PersistenceKeys.allowHardwareControl) as? Bool ?? true
        let initialKeepAwake = userDefaults.object(forKey: PersistenceKeys.keepAwakeWhileRemoteActive) as? Bool ?? true

        self.isEnabled = initialEnabled
        self.allowHardwareControl = initialAllowHardware
        self.keepAwakeWhileRemoteActive = initialKeepAwake
        self.activePort = resolvedPort
        self.currentPINStatus = security.currentManualPIN()
        self.transport = RemoteTransport(security: security, advertiseBonjour: advertiseBonjour)

        configureTransportCallbacks()
        observePlaybackChanges()
        refreshNetworkInfo()
        syncSleepAssertion()
    }

    deinit {
        transport.shutdown()
        progressTimer?.cancel()
        pinExpiryTimer?.cancel()
        stateCoalesceTask?.cancel()
        waveformFollowUpTask?.cancel()
        Task { @MainActor [weak playbackVM] in
            playbackVM?.updateRemoteSleepAssertion(remoteEnabled: false, keepAwake: false)
        }
    }

    func startIfEnabled() {
        guard isEnabled else {
            syncSleepAssertion()
            return
        }
        startListenerIfNeeded()
    }

    func setEnabled(_ enabled: Bool) {
        isSyncingPublished = true
        isEnabled = enabled
        isSyncingPublished = false
        applyEnabledState(enabled)
    }

    func setAllowHardwareControl(_ allowed: Bool) {
        isSyncingPublished = true
        allowHardwareControl = allowed
        isSyncingPublished = false
        applyAllowHardwareControlState(allowed)
    }

    func setKeepAwakeWhileRemoteActive(_ keepAwake: Bool) {
        isSyncingPublished = true
        keepAwakeWhileRemoteActive = keepAwake
        isSyncingPublished = false
        applyKeepAwakeState(keepAwake)
    }

    func stop() {
        cancelRuntimeTasksAndTimers()
        pendingFreshPairGeneration = nil
        pendingFreshPairExpiresAt = nil
        activeWebSocketIDs.removeAll()
        connectedClientsCount = 0
        isRunning = false
        activePort = requestedPort
        transport.stop()
        refreshNetworkInfo()
        syncSleepAssertion()
    }

    func regeneratePairingAndDisconnectAll() {
        pairingEpoch &+= 1
        pendingFreshPairGeneration = nil
        pendingFreshPairExpiresAt = nil
        lastCelebrationAt = nil
        _ = security.regeneratePairingToken()
        currentPINStatus = security.currentManualPIN()
        activeWebSocketIDs.removeAll()
        connectedClientsCount = 0
        updateProgressTimerState()
        transport.disconnectAllWebSockets(code: 4001, reason: "Pairing reset")
        refreshNetworkInfo()
        schedulePINExpiryRefresh()
    }

    func rotateManualPIN() {
        currentPINStatus = security.regenerateManualPIN()
        schedulePINExpiryRefresh()
    }

    func refreshNetworkInfo() {
        let addresses = RemoteSecurityManager.activeIPv4Addresses()
        let primary = addresses.first
        primaryIPAddress = primary
        currentPINStatus = security.currentManualPIN()

        if let primary, activePort > 0 {
            pairingURLString = security.pairingURL(host: primary, port: activePort)?.absoluteString
        } else {
            pairingURLString = nil
        }
    }

    // MARK: - Persistence & Lifecycle Helpers

    private func applyEnabledState(_ enabled: Bool) {
        userDefaults.set(enabled, forKey: PersistenceKeys.remoteEnabled)
        if enabled {
            startListenerIfNeeded()
        } else {
            lastErrorMessage = nil
            stop()
        }
    }

    private func applyAllowHardwareControlState(_ allowed: Bool) {
        userDefaults.set(allowed, forKey: PersistenceKeys.allowHardwareControl)
        scheduleStateBroadcast()
    }

    private func applyKeepAwakeState(_ keepAwake: Bool) {
        userDefaults.set(keepAwake, forKey: PersistenceKeys.keepAwakeWhileRemoteActive)
        syncSleepAssertion()
    }

    private func startListenerIfNeeded() {
        guard !isRunning else { return }
        lastErrorMessage = nil
        let hostDisplay = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let serviceName = (hostDisplay?.isEmpty == false) ? "YM Pro (\(hostDisplay!))" : "YM Pro"
        transport.start(requestedPort: requestedPort, bonjourServiceName: serviceName)
    }

    private func syncSleepAssertion() {
        playbackVM.updateRemoteSleepAssertion(remoteEnabled: isRunning, keepAwake: keepAwakeWhileRemoteActive)
    }

    private func cancelRuntimeTasksAndTimers() {
        progressTimer?.cancel()
        progressTimer = nil
        pinExpiryTimer?.cancel()
        pinExpiryTimer = nil
        stateCoalesceTask?.cancel()
        stateCoalesceTask = nil
        waveformFollowUpTask?.cancel()
        waveformFollowUpTask = nil
    }

    // MARK: - Transport Wiring

    private func configureTransportCallbacks() {
        transport.onListenerReady = { [weak self] boundPort in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.isEnabled else { return }
                    self.activePort = boundPort
                    self.isRunning = true
                    self.lastErrorMessage = nil
                    self.refreshNetworkInfo()
                    self.syncSleepAssertion()
                    self.updateProgressTimerState()
                    self.schedulePINExpiryRefresh()
                }
            }
        }

        transport.onListenerFailed = { [weak self] message in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.cancelRuntimeTasksAndTimers()
                    self.activeWebSocketIDs.removeAll()
                    self.connectedClientsCount = 0
                    self.isRunning = false
                    self.activePort = self.requestedPort
                    self.lastErrorMessage = message
                    self.refreshNetworkInfo()
                    self.syncSleepAssertion()
                }
            }
        }

        transport.onPairSucceeded = { [weak self] generation in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.isRunning, generation == self.transport.currentPairingGeneration else { return }
                    self.pendingFreshPairGeneration = generation
                    self.pendingFreshPairExpiresAt = Date().addingTimeInterval(20.0)
                }
            }
        }

        transport.onWebSocketConnected = { [weak self] clientID, generation in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.isRunning, generation == self.transport.currentPairingGeneration else { return }
                    let previousCount = self.activeWebSocketIDs.count
                    self.activeWebSocketIDs.insert(clientID)
                    self.connectedClientsCount = self.activeWebSocketIDs.count
                    self.updateProgressTimerState()
                    self.sendServerMessage(.state(self.makeSnapshot()), to: clientID)
                    self.triggerConnectionCelebrationIfEligible(
                        previousCount: previousCount,
                        connectedCount: self.connectedClientsCount,
                        generation: generation
                    )
                }
            }
        }

        transport.onWebSocketDisconnected = { [weak self] clientID in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if self.activeWebSocketIDs.remove(clientID) != nil {
                        self.connectedClientsCount = self.activeWebSocketIDs.count
                        self.updateProgressTimerState()
                    }
                }
            }
        }

        transport.onWebSocketTextMessage = { [weak self] clientID, text in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.handleIncomingTextMessage(text, from: clientID)
                }
            }
        }

        transport.onPairAttemptProcessed = { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.currentPINStatus = self.security.currentManualPIN()
                    if self.isRunning {
                        self.schedulePINExpiryRefresh()
                    }
                }
            }
        }

        transport.logoDataProvider = { [weak self] in
            guard let server = self else { return nil }
            return await server.resolveLogoPNGData()
        }
    }

    private func triggerConnectionCelebrationIfEligible(
        previousCount: Int,
        connectedCount: Int,
        generation: UInt64
    ) {
        let now = Date()
        let isFirstConnect = (previousCount == 0)
        let hasFreshPair: Bool
        if pendingFreshPairGeneration == generation,
           let expiresAt = pendingFreshPairExpiresAt,
           now <= expiresAt {
            hasFreshPair = true
            pendingFreshPairGeneration = nil
            pendingFreshPairExpiresAt = nil
        } else {
            hasFreshPair = false
        }

        guard isFirstConnect || hasFreshPair else { return }
        if let lastCelebrationAt, now.timeIntervalSince(lastCelebrationAt) < celebrationCooldownSeconds {
            return
        }

        lastCelebrationAt = now
        let celebration = RemoteConnectionCelebration(
            id: UUID(),
            connectedCount: connectedCount,
            maxRemotes: Self.maxConnectedRemotes,
            isFreshPairing: hasFreshPair
        )
        lastConnectionCelebration = celebration
        NotificationCenter.default.post(
            name: .remoteClientConnectedCelebration,
            object: nil,
            userInfo: [
                "connectedCount": connectedCount,
                "maxRemotes": Self.maxConnectedRemotes,
                "isFreshPairing": hasFreshPair
            ]
        )
    }

    private func resolveLogoPNGData() -> Data? {
        if didAttemptLogoLoad {
            return cachedLogoPNGData
        }
        didAttemptLogoLoad = true

        let image = NSImage(named: NSImage.Name("Logo")) ?? NSApp?.applicationIconImage
        guard let image,
              let tiffData = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiffData),
              let pngData = bitmap.representation(using: .png, properties: [:]) else {
            cachedLogoPNGData = nil
            return nil
        }
        cachedLogoPNGData = pngData
        return pngData
    }

    // MARK: - Combine Observation & Sync

    private func observePlaybackChanges() {
        let trigger: () -> Void = { [weak self] in
            self?.scheduleStateBroadcast()
        }

        playbackVM.$isPlaying
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.updateProgressTimerState()
                    self?.scheduleStateBroadcast()
                }
            }
            .store(in: &cancellables)

        playbackVM.$currentTrack
            .sink { _ in trigger() }
            .store(in: &cancellables)
        playbackVM.$queue
            .sink { _ in trigger() }
            .store(in: &cancellables)
        playbackVM.$queueIndex
            .sink { _ in trigger() }
            .store(in: &cancellables)
        playbackVM.$isShuffled
            .sink { _ in trigger() }
            .store(in: &cancellables)
        playbackVM.$repeatMode
            .sink { _ in trigger() }
            .store(in: &cancellables)
        playbackVM.$isBitPerfect
            .sink { _ in trigger() }
            .store(in: &cancellables)
        playbackVM.$isHogMode
            .sink { _ in trigger() }
            .store(in: &cancellables)
        playbackVM.$volume
            .sink { _ in trigger() }
            .store(in: &cancellables)
        playbackVM.$hasHardwareVolume
            .sink { _ in trigger() }
            .store(in: &cancellables)
        playbackVM.$isBuffering
            .sink { _ in trigger() }
            .store(in: &cancellables)
        playbackVM.$currentSampleRate
            .sink { _ in trigger() }
            .store(in: &cancellables)
        playbackVM.$currentBitDepth
            .sink { _ in trigger() }
            .store(in: &cancellables)
        playbackVM.$eqEnabled
            .sink { _ in trigger() }
            .store(in: &cancellables)
        playbackVM.$crossfeedEnabled
            .sink { _ in trigger() }
            .store(in: &cancellables)
        playbackVM.$eqPreampDB
            .sink { _ in trigger() }
            .store(in: &cancellables)
        playbackVM.$activeEQPresetName
            .sink { _ in trigger() }
            .store(in: &cancellables)
        playbackVM.$activeReplayGainDB
            .sink { _ in trigger() }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .audioDeviceDidChange)
            .receive(on: DispatchQueue.main)
            .sink { _ in trigger() }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .hogModeDidChange)
            .receive(on: DispatchQueue.main)
            .sink { _ in trigger() }
            .store(in: &cancellables)
    }

    private func scheduleStateBroadcast() {
        guard isRunning, !activeWebSocketIDs.isEmpty else { return }
        guard stateCoalesceTask == nil else { return }

        stateCoalesceTask = Task { @MainActor [weak self] in
            // Coalesce burst property transitions onto the next tick after willSet completes.
            try? await Task.sleep(nanoseconds: 30_000_000)
            guard let self, !Task.isCancelled else { return }
            self.stateCoalesceTask = nil
            guard self.isRunning, !self.activeWebSocketIDs.isEmpty else { return }
            let snapshot = self.makeSnapshot()
            self.broadcastServerMessage(.state(snapshot))
            self.scheduleWaveformFollowUpIfPlaceholder(snapshot: snapshot)
        }
    }

    private func scheduleWaveformFollowUpIfPlaceholder(snapshot: RemoteStateSnapshot) {
        waveformFollowUpTask?.cancel()
        waveformFollowUpTask = nil

        guard let track = snapshot.currentTrack else { return }
        let peaks = track.waveformPeaks
        let isUniformPlaceholder = Set(peaks).count <= 1
        guard isUniformPlaceholder else { return }

        let trackedID = track.id
        waveformFollowUpTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self, !Task.isCancelled, self.isRunning, !self.activeWebSocketIDs.isEmpty else { return }
            self.waveformFollowUpTask = nil
            guard self.playbackVM.currentTrack?.id == trackedID else { return }
            let updatedPeaks = self.playbackVM.currentWaveformPeaks(count: RemoteTrackDTO.waveformBarCount)
            if Set(updatedPeaks).count > 1 {
                self.broadcastServerMessage(.state(self.makeSnapshot()))
            }
        }
    }

    private func updateProgressTimerState() {
        let shouldTick = isRunning && connectedClientsCount > 0 && playbackVM.isPlaying
        if shouldTick {
            guard progressTimer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + 1.0, repeating: 1.0, leeway: .milliseconds(50))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                guard self.isRunning, self.connectedClientsCount > 0, self.playbackVM.isPlaying else {
                    self.updateProgressTimerState()
                    return
                }
                self.broadcastServerMessage(self.makeProgressMessage())
            }
            progressTimer = timer
            timer.resume()
        } else {
            progressTimer?.cancel()
            progressTimer = nil
        }
    }

    private func schedulePINExpiryRefresh() {
        pinExpiryTimer?.cancel()
        pinExpiryTimer = nil
        guard isRunning else { return }

        let delay = max(0.5, currentPINStatus.expiresAt.timeIntervalSinceNow + 0.1)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + delay, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self, self.isRunning else { return }
            self.currentPINStatus = self.security.currentManualPIN()
            self.schedulePINExpiryRefresh()
        }
        pinExpiryTimer = timer
        timer.resume()
    }

    private func makeSnapshot() -> RemoteStateSnapshot {
        let peaks = playbackVM.currentTrack != nil
            ? playbackVM.currentWaveformPeaks(count: RemoteTrackDTO.waveformBarCount)
            : nil
        return RemoteStateSnapshot.from(
            playbackVM: playbackVM,
            allowHardwareControl: allowHardwareControl,
            waveformPeaks: peaks
        )
    }

    private func makeProgressMessage() -> RemoteServerMessage {
        let timing = currentPlaybackTiming()
        return .progress(
            isPlaying: playbackVM.isPlaying,
            elapsedSeconds: timing.elapsedSeconds,
            durationSeconds: timing.durationSeconds,
            progress: timing.progress
        )
    }

    private func currentPlaybackTiming() -> (elapsedSeconds: Double, durationSeconds: Double, progress: Double) {
        let halEngine = playbackVM.halEngine
        let engineSampleRate = Int(halEngine.context.pointee.sampleRate)
        let activeSampleRate = Double(max(1, engineSampleRate > 0 ? engineSampleRate : playbackVM.currentSampleRate))
        let totalFrames = halEngine.totalFramesValue
        let currentFrame = halEngine.currentFrameValue

        if totalFrames > 0 {
            let duration = RemoteStateSnapshot.nonNegativeFinite(Double(totalFrames) / activeSampleRate)
            let elapsed = min(duration, RemoteStateSnapshot.nonNegativeFinite(Double(currentFrame) / activeSampleRate))
            let progress = duration > 0 ? RemoteStateSnapshot.clampUnit(elapsed / duration) : 0.0
            return (elapsed, duration, progress)
        }

        if let track = playbackVM.currentTrack, track.duration.isFinite, track.duration > 0 {
            let duration = RemoteStateSnapshot.nonNegativeFinite(track.duration)
            let progress = RemoteStateSnapshot.clampUnit(playbackVM.playbackProgress)
            return (duration * progress, duration, progress)
        }

        return (0.0, 0.0, 0.0)
    }

    // MARK: - Command Dispatch

    private func handleIncomingTextMessage(_ text: String, from clientID: UUID) {
        guard isRunning, activeWebSocketIDs.contains(clientID) else { return }
        guard let data = text.data(using: .utf8) else {
            sendError(to: clientID, code: "invalid_command", message: "Command must be valid UTF-8 JSON.")
            return
        }

        do {
            let command = try JSONDecoder().decode(RemoteCommand.self, from: data)
            executeCommand(command, from: clientID)
        } catch {
            sendError(to: clientID, code: "invalid_command", message: "Unsupported or malformed remote command.")
        }
    }

    private func executeCommand(_ command: RemoteCommand, from clientID: UUID) {
        switch command.action {
        case .togglePlay:
            playbackVM.togglePlayPause()

        case .next:
            playbackVM.skipNext()

        case .previous:
            playbackVM.skipPrevious()

        case .seek(let fraction):
            let clamped = RemoteStateSnapshot.clampUnit(fraction)
            playbackVM.seek(to: clamped)
            broadcastServerMessage(makeProgressMessage())

        case .setVolume(let value):
            guard requireHardwareControl(for: clientID) else { return }
            guard !playbackVM.isVolumeControlLocked else {
                sendError(to: clientID, code: "volume_locked", message: "Volume is locked in Bit-Perfect mode.")
                return
            }
            playbackVM.volume = RemoteStateSnapshot.clampUnit(value)

        case .toggleMute:
            guard requireHardwareControl(for: clientID) else { return }
            guard !playbackVM.isVolumeControlLocked else {
                sendError(to: clientID, code: "volume_locked", message: "Volume is locked in Bit-Perfect mode.")
                return
            }
            playbackVM.toggleHardwareMute()

        case .setShuffle(let enabled):
            if let enabled {
                if playbackVM.isShuffled != enabled {
                    playbackVM.toggleShuffle()
                }
            } else {
                playbackVM.toggleShuffle()
            }

        case .cycleRepeat:
            playbackVM.cycleRepeatMode()

        case .toggleFavorite:
            playbackVM.toggleCurrentTrackFavorite(using: playlistManager)

        case .jumpToQueueIndex(let index):
            guard playbackVM.queue.indices.contains(index) else {
                sendError(to: clientID, code: "invalid_index", message: "Queue index out of range.")
                return
            }
            playbackVM.jumpToQueueIndex(index)

        case .moveQueueItem(let from, let to):
            guard playbackVM.queue.indices.contains(from),
                  (0...playbackVM.queue.count).contains(to) else {
                sendError(to: clientID, code: "invalid_index", message: "Queue move indices out of range.")
                return
            }
            playbackVM.moveInQueue(from: IndexSet(integer: from), to: to)

        case .removeQueueItem(let id):
            guard let uuid = UUID(uuidString: id) else {
                sendError(to: clientID, code: "invalid_id", message: "Invalid queue item identifier.")
                return
            }
            guard playbackVM.queue.contains(where: { $0.id == uuid }) else {
                sendError(to: clientID, code: "not_found", message: "Queue item not found.")
                return
            }
            playbackVM.removeFromQueue(itemId: uuid)

        case .clearQueue:
            playbackVM.clearQueue()

        case .setOutputDevice(let uid):
            guard requireHardwareControl(for: clientID) else { return }
            let isDefault = uid == "system_default" || uid.isEmpty
            if !isDefault && !playbackVM.availableOutputDevices().contains(where: { $0.uid == uid }) {
                sendError(to: clientID, code: "unknown_device", message: "Requested audio output device is unavailable.")
                return
            }
            playbackVM.setOutputDevice(uid: uid)

        case .setBitPerfect(let enabled):
            guard requireHardwareControl(for: clientID) else { return }
            if enabled && (playbackVM.eqEnabled || playbackVM.crossfeedEnabled) {
                sendError(to: clientID, code: "dsp_active", message: "Disable EQ and Crossfeed before enabling Bit-Perfect mode.")
                return
            }
            playbackVM.isBitPerfect = enabled

        case .setHogMode(let enabled):
            guard requireHardwareControl(for: clientID) else { return }
            if enabled && (playbackVM.eqEnabled || playbackVM.crossfeedEnabled) {
                sendError(to: clientID, code: "dsp_active", message: "Disable EQ and Crossfeed before enabling Hog Mode.")
                return
            }
            playbackVM.setHogMode(enabled)
            if enabled && !playbackVM.isHogMode {
                sendError(to: clientID, code: "hog_failed", message: "Could not acquire exclusive Hog Mode on the current audio device.")
                scheduleStateBroadcast()
            }
        }
    }

    private func requireHardwareControl(for clientID: UUID) -> Bool {
        guard allowHardwareControl else {
            sendError(
                to: clientID,
                code: "hardware_disabled",
                message: "Hardware DAC, Bit-Perfect, and Volume control is disabled in YM Pro Settings."
            )
            return false
        }
        return true
    }

    private func sendError(to clientID: UUID, code: String, message: String) {
        sendServerMessage(.error(code: code, message: message), to: clientID)
    }

    private func sendServerMessage(_ message: RemoteServerMessage, to clientID: UUID) {
        guard let text = encodeServerMessage(message) else { return }
        transport.sendWebSocketText(text, to: clientID)
    }

    private func broadcastServerMessage(_ message: RemoteServerMessage) {
        guard !activeWebSocketIDs.isEmpty, let text = encodeServerMessage(message) else { return }
        transport.broadcastWebSocketText(text)
    }

    private func encodeServerMessage(_ message: RemoteServerMessage) -> String? {
        guard let data = try? JSONEncoder().encode(message) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - HTTP Parsing & Response Construction

private struct RemoteHTTPRequest: Sendable {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data

    func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }
}

private enum HTTPParseOutcome {
    case incomplete
    case parsed(RemoteHTTPRequest)
    case error(status: Int, reason: String, message: String)
}

private enum HTTPRequestParser {
    static let maxHeaderBytes = 8 * 1024
    static let maxBodyBytes = 16 * 1024
    private static let headerTerminator = Data([0x0D, 0x0A, 0x0D, 0x0A])

    static func parse(
        buffer: inout Data,
        parsedHeader: inout ParsedHeaderState?
    ) -> HTTPParseOutcome {
        if parsedHeader == nil {
            guard let terminatorRange = buffer.range(of: headerTerminator) else {
                if buffer.count > maxHeaderBytes {
                    return .error(status: 431, reason: "Request Header Fields Too Large", message: "HTTP headers exceed 8 KB limit.")
                }
                return .incomplete
            }

            let headerByteCount = terminatorRange.lowerBound
            if headerByteCount > maxHeaderBytes {
                return .error(status: 431, reason: "Request Header Fields Too Large", message: "HTTP headers exceed 8 KB limit.")
            }

            let headerData = buffer.subdata(in: 0..<headerByteCount)
            buffer.removeSubrange(0..<terminatorRange.upperBound)

            switch parseHeaders(headerData) {
            case .success(let state):
                if state.contentLength > maxBodyBytes {
                    return .error(status: 413, reason: "Payload Too Large", message: "HTTP body exceeds 16 KB limit.")
                }
                parsedHeader = state
            case .failure(let parseError):
                return .error(status: parseError.status, reason: parseError.reason, message: parseError.message)
            }
        }

        guard let headerState = parsedHeader else {
            return .incomplete
        }

        if buffer.count > maxBodyBytes && headerState.contentLength == 0 {
            return .error(status: 413, reason: "Payload Too Large", message: "HTTP body exceeds 16 KB limit.")
        }

        guard buffer.count >= headerState.contentLength else {
            if buffer.count > maxBodyBytes {
                return .error(status: 413, reason: "Payload Too Large", message: "HTTP body exceeds 16 KB limit.")
            }
            return .incomplete
        }

        let body = headerState.contentLength > 0 ? buffer.subdata(in: 0..<headerState.contentLength) : Data()
        buffer.removeSubrange(0..<headerState.contentLength)
        parsedHeader = nil

        return .parsed(RemoteHTTPRequest(
            method: headerState.method,
            path: headerState.path,
            headers: headerState.headers,
            body: body
        ))
    }

    struct ParsedHeaderState {
        let method: String
        let path: String
        let headers: [String: String]
        let contentLength: Int
    }

    private struct HeaderParseFailure: Error {
        let status: Int
        let reason: String
        let message: String
    }

    private static func parseHeaders(_ data: Data) -> Result<ParsedHeaderState, HeaderParseFailure> {
        guard let rawString = String(data: data, encoding: .utf8) else {
            return .failure(HeaderParseFailure(status: 400, reason: "Bad Request", message: "Malformed HTTP header encoding."))
        }

        let lines = rawString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            return .failure(HeaderParseFailure(status: 400, reason: "Bad Request", message: "Empty HTTP request line."))
        }

        let requestParts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard requestParts.count == 3 else {
            return .failure(HeaderParseFailure(status: 400, reason: "Bad Request", message: "Malformed HTTP request line."))
        }

        let method = String(requestParts[0]).uppercased()
        let rawTarget = String(requestParts[1])
        let version = String(requestParts[2]).uppercased()

        guard !method.isEmpty,
              method.allSatisfy(\.isASCII),
              version == "HTTP/1.1" || version == "HTTP/1.0",
              rawTarget.hasPrefix("/") else {
            return .failure(HeaderParseFailure(status: 400, reason: "Bad Request", message: "Invalid HTTP method, target, or version."))
        }

        let cleanPath = stripQueryAndFragment(from: rawTarget)
        var headers: [String: String] = [:]
        var contentLength: Int?
        var hostSeen = false

        for line in lines.dropFirst() {
            guard let colonIndex = line.firstIndex(of: ":") else {
                return .failure(HeaderParseFailure(status: 400, reason: "Bad Request", message: "Malformed HTTP header field."))
            }
            let rawName = line[..<colonIndex]
            guard !rawName.isEmpty,
                  rawName.allSatisfy({ $0.isASCII && !$0.isWhitespace && !$0.isNewline }) else {
                return .failure(HeaderParseFailure(status: 400, reason: "Bad Request", message: "Invalid HTTP header name."))
            }

            let name = rawName.lowercased()
            let value = String(line[line.index(after: colonIndex)...]).trimmingCharacters(in: CharacterSet(charactersIn: " \t"))

            if name == "host" {
                if hostSeen {
                    return .failure(HeaderParseFailure(status: 400, reason: "Bad Request", message: "Duplicate Host header."))
                }
                hostSeen = true
                headers[name] = value
            } else if name == "transfer-encoding" {
                return .failure(HeaderParseFailure(status: 400, reason: "Bad Request", message: "Transfer-Encoding is not supported."))
            } else if name == "content-length" {
                guard contentLength == nil,
                      !value.isEmpty,
                      value.allSatisfy({ $0.isASCII && $0.isNumber }),
                      let parsedLength = Int(value),
                      parsedLength >= 0 else {
                    return .failure(HeaderParseFailure(status: 400, reason: "Bad Request", message: "Invalid Content-Length header."))
                }
                contentLength = parsedLength
                headers[name] = value
            } else if name == "cookie" {
                if let existing = headers[name], !existing.isEmpty {
                    headers[name] = "\(existing); \(value)"
                } else {
                    headers[name] = value
                }
            } else if name == "sec-websocket-protocol" {
                if let existing = headers[name], !existing.isEmpty {
                    headers[name] = "\(existing), \(value)"
                } else {
                    headers[name] = value
                }
            } else {
                headers[name] = value
            }
        }

        return .success(ParsedHeaderState(
            method: method,
            path: cleanPath,
            headers: headers,
            contentLength: contentLength ?? 0
        ))
    }

    private static func stripQueryAndFragment(from target: String) -> String {
        var end = target.endIndex
        if let qIdx = target.firstIndex(of: "?") {
            end = min(end, qIdx)
        }
        if let fIdx = target.firstIndex(of: "#") {
            end = min(end, fIdx)
        }
        return String(target[..<end])
    }
}

private enum HTTPResponseBuilder {
    static func build(
        status: Int,
        reason: String,
        headers: [(String, String)] = [],
        body: Data = Data(),
        includeBody: Bool = true
    ) -> Data {
        var raw = "HTTP/1.1 \(status) \(reason)\r\n"
        var hasContentLength = false
        var hasConnection = false
        for (name, value) in headers {
            let lower = name.lowercased()
            if lower == "content-length" { hasContentLength = true }
            if lower == "connection" { hasConnection = true }
            raw += "\(name): \(value)\r\n"
        }
        if !hasContentLength {
            raw += "Content-Length: \(body.count)\r\n"
        }
        if !hasConnection {
            raw += "Connection: close\r\n"
        }
        raw += "\r\n"

        var output = Data(raw.utf8)
        if includeBody && !body.isEmpty {
            output.append(body)
        }
        return output
    }

    static func jsonError(
        status: Int,
        reason: String,
        code: String,
        message: String,
        extraHeaders: [(String, String)] = []
    ) -> Data {
        struct ErrorBody: Encodable {
            let error: String
            let message: String
        }
        let body = (try? JSONEncoder().encode(ErrorBody(error: code, message: message))) ?? Data("{\"error\":\"error\"}".utf8)
        var headers = [
            ("Content-Type", "application/json; charset=utf-8"),
            ("Cache-Control", "no-store"),
            ("X-Content-Type-Options", "nosniff")
        ]
        headers.append(contentsOf: extraHeaders)
        return build(status: status, reason: reason, headers: headers, body: body)
    }

    static func reasonPhrase(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 413: return "Payload Too Large"
        case 429: return "Too Many Requests"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        default: return "Error"
        }
    }
}

// MARK: - RFC 6455 WebSocket Framing Codec

private enum WebSocketFrameCodec {
    static let maxFramePayloadBytes = 16 * 1024
    private static let websocketGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    enum DecodedEvent {
        case text(String)
        case ping(Data)
        case pong(Data)
        case close(code: UInt16?, reason: String)
        case protocolError(code: UInt16, reason: String)
    }

    struct FragmentAssembler {
        private var activeTextBuffer: Data?

        mutating func nextEvents(from buffer: inout Data) -> [DecodedEvent] {
            var events: [DecodedEvent] = []

            while true {
                guard let firstTwo = buffer.prefixBytes(count: 2) else { break }
                let b0 = firstTwo[0]
                let b1 = firstTwo[1]

                let fin = (b0 & 0x80) != 0
                let rsv = b0 & 0x70
                let opcode = b0 & 0x0F
                let isMasked = (b1 & 0x80) != 0
                let len7 = Int(b1 & 0x7F)

                guard rsv == 0 else {
                    events.append(.protocolError(code: 1002, reason: "Unsupported reserved bits"))
                    break
                }
                guard isMasked else {
                    events.append(.protocolError(code: 1002, reason: "Client frames must be masked"))
                    break
                }

                var headerLength = 2
                let payloadLength: UInt64
                if len7 <= 125 {
                    payloadLength = UInt64(len7)
                } else if len7 == 126 {
                    guard let ext = buffer.prefixBytes(count: 4) else { break }
                    payloadLength = UInt64(UInt16(ext[2]) << 8 | UInt16(ext[3]))
                    headerLength = 4
                } else {
                    guard let ext = buffer.prefixBytes(count: 10) else { break }
                    guard (ext[2] & 0x80) == 0 else {
                        events.append(.protocolError(code: 1002, reason: "Invalid 64-bit payload length"))
                        break
                    }
                    var len64: UInt64 = 0
                    for idx in 2..<10 {
                        len64 = (len64 << 8) | UInt64(ext[idx])
                    }
                    payloadLength = len64
                    headerLength = 10
                }

                let isControl = (opcode & 0x08) != 0
                if isControl {
                    if !fin || payloadLength > 125 {
                        events.append(.protocolError(code: 1002, reason: "Invalid control frame"))
                        break
                    }
                } else if payloadLength > UInt64(maxFramePayloadBytes) {
                    events.append(.protocolError(code: 1009, reason: "Frame exceeds 16 KB limit"))
                    break
                }

                let payloadCount = Int(payloadLength)
                let totalFrameBytes = headerLength + 4 + payloadCount
                guard buffer.count >= totalFrameBytes else { break }

                let frameData = buffer.subdata(in: 0..<totalFrameBytes)
                buffer.removeSubrange(0..<totalFrameBytes)

                let maskStart = headerLength
                let payloadStart = headerLength + 4
                var unmasked = Data(count: payloadCount)
                frameData.withUnsafeBytes { rawBuf in
                    guard let src = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    unmasked.withUnsafeMutableBytes { dstBuf in
                        guard let dst = dstBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        for i in 0..<payloadCount {
                            dst[i] = src[payloadStart + i] ^ src[maskStart + (i & 3)]
                        }
                    }
                }

                switch opcode {
                case 0x8: // Close
                    let closeCode: UInt16?
                    let closeReason: String
                    if unmasked.count >= 2 {
                        closeCode = UInt16(unmasked[0]) << 8 | UInt16(unmasked[1])
                        closeReason = String(data: unmasked.dropFirst(2), encoding: .utf8) ?? ""
                    } else {
                        closeCode = nil
                        closeReason = ""
                    }
                    events.append(.close(code: closeCode, reason: closeReason))
                    return events

                case 0x9: // Ping
                    events.append(.ping(unmasked))

                case 0xA: // Pong
                    events.append(.pong(unmasked))

                case 0x1: // Text
                    guard activeTextBuffer == nil else {
                        events.append(.protocolError(code: 1002, reason: "Unexpected new frame during fragmentation"))
                        return events
                    }
                    if fin {
                        guard let text = String(data: unmasked, encoding: .utf8) else {
                            events.append(.protocolError(code: 1007, reason: "Invalid UTF-8 text frame"))
                            return events
                        }
                        events.append(.text(text))
                    } else {
                        activeTextBuffer = unmasked
                    }

                case 0x0: // Continuation
                    guard var accumulated = activeTextBuffer else {
                        events.append(.protocolError(code: 1002, reason: "Unexpected continuation frame"))
                        return events
                    }
                    guard accumulated.count + unmasked.count <= maxFramePayloadBytes else {
                        events.append(.protocolError(code: 1009, reason: "Message exceeds 16 KB limit"))
                        return events
                    }
                    accumulated.append(unmasked)
                    if fin {
                        activeTextBuffer = nil
                        guard let text = String(data: accumulated, encoding: .utf8) else {
                            events.append(.protocolError(code: 1007, reason: "Invalid UTF-8 text message"))
                            return events
                        }
                        events.append(.text(text))
                    } else {
                        activeTextBuffer = accumulated
                    }

                case 0x2: // Binary
                    events.append(.protocolError(code: 1003, reason: "Binary frames are not supported"))
                    return events

                default:
                    events.append(.protocolError(code: 1002, reason: "Unknown WebSocket opcode"))
                    return events
                }
            }

            return events
        }
    }

    static func acceptHeader(for key: String) -> String {
        let combined = key.trimmingCharacters(in: .whitespacesAndNewlines) + websocketGUID
        let digest = Data(Insecure.SHA1.hash(data: Data(combined.utf8)))
        return digest.base64EncodedString()
    }

    static func encodeTextFrame(_ text: String) -> Data {
        encodeFrame(opcode: 0x1, payload: Data(text.utf8))
    }

    static func encodePongFrame(_ payload: Data) -> Data {
        encodeFrame(opcode: 0xA, payload: Data(payload.prefix(125)))
    }

    static func encodeCloseFrame(code: UInt16, reason: String) -> Data {
        var payload = Data()
        payload.append(UInt8((code >> 8) & 0xFF))
        payload.append(UInt8(code & 0xFF))
        let reasonBytes = Data(reason.utf8.prefix(123))
        payload.append(reasonBytes)
        return encodeFrame(opcode: 0x8, payload: payload)
    }

    static func encodeFrame(opcode: UInt8, payload: Data) -> Data {
        var frame = Data()
        frame.append(0x80 | (opcode & 0x0F))

        let count = payload.count
        if count <= 125 {
            frame.append(UInt8(count))
        } else if count <= Int(UInt16.max) {
            frame.append(126)
            let len16 = UInt16(count)
            frame.append(UInt8((len16 >> 8) & 0xFF))
            frame.append(UInt8(len16 & 0xFF))
        } else {
            frame.append(127)
            let len64 = UInt64(count)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((len64 >> shift) & 0xFF))
            }
        }

        frame.append(payload)
        return frame
    }
}

private extension Data {
    func prefixBytes(count: Int) -> [UInt8]? {
        guard self.count >= count else { return nil }
        return Array(self.prefix(count))
    }
}

// MARK: - Network.framework Transport Core

private final class RemoteTransport: @unchecked Sendable {
    private static let maxConcurrentConnections = 16
    private static let maxConnectedRemotes = RemoteControlServer.maxConnectedRemotes
    private static let idleHeaderTimeoutSeconds: TimeInterval = 5.0
    private static let portRetrySpan = 10
    private static let contentSecurityPolicy = "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; connect-src 'self' ws: wss:; base-uri 'none'; frame-ancestors 'none'"

    private final class ConnectionContext {
        enum Mode {
            case http
            case webSocket
            case closing
        }

        let id = UUID()
        let connection: NWConnection
        var mode: Mode = .http
        var receiveBuffer = Data()
        var parsedHeader: HTTPRequestParser.ParsedHeaderState?
        var wsAssembler = WebSocketFrameCodec.FragmentAssembler()
        var idleTimer: DispatchSourceTimer?

        init(connection: NWConnection) {
            self.connection = connection
        }
    }

    private struct PairRequestPayload: Decodable {
        let token: String?
        let pin: String?
    }

    private struct PairSuccessPayload: Encodable {
        let sessionToken: String
        let deviceName: String
    }

    private struct PairInvalidPayload: Encodable {
        let error: String
        let message: String
        let remainingAttempts: Int
    }

    private struct PairRateLimitedPayload: Encodable {
        let error: String
        let retryAfterSeconds: Int
        let message: String
    }

    private let security: RemoteSecurityManager
    private let advertiseBonjour: Bool
    private let networkQueue = DispatchQueue(label: "com.yonesh.ympro.remote.network", qos: .userInitiated)
    private let pairingLock = NSLock()
    private var _pairingGeneration: UInt64 = 0

    var currentPairingGeneration: UInt64 {
        pairingLock.lock()
        defer { pairingLock.unlock() }
        return _pairingGeneration
    }

    private var listener: NWListener?
    private var listenerGeneration: UInt64 = 0
    private var boundPort: UInt16 = 0
    private var connections: [UUID: ConnectionContext] = [:]
    private var cachedHTMLData: Data?
    private var cachedManifestData: Data?

    var onListenerReady: (@Sendable (UInt16) -> Void)?
    var onListenerFailed: (@Sendable (String) -> Void)?
    var onPairSucceeded: (@Sendable (UInt64) -> Void)?
    var onWebSocketConnected: (@Sendable (UUID, UInt64) -> Void)?
    var onWebSocketDisconnected: (@Sendable (UUID) -> Void)?
    var onWebSocketTextMessage: (@Sendable (UUID, String) -> Void)?
    var onPairAttemptProcessed: (@Sendable () -> Void)?
    var logoDataProvider: (@Sendable () async -> Data?)?

    init(security: RemoteSecurityManager, advertiseBonjour: Bool) {
        self.security = security
        self.advertiseBonjour = advertiseBonjour
    }

    func start(requestedPort: UInt16, bonjourServiceName: String) {
        networkQueue.async { [weak self] in
            guard let self else { return }
            self.teardownListenerAndConnectionsLocked(sendWSClose: false)
            self.listenerGeneration &+= 1
            let generation = self.listenerGeneration

            if requestedPort == 0 {
                self.attemptStartListenerLocked(
                    candidatePort: 0,
                    maxPort: 0,
                    bonjourServiceName: bonjourServiceName,
                    generation: generation
                )
            } else {
                let maxPort = UInt16(min(Int(UInt16.max), Int(requestedPort) + Self.portRetrySpan - 1))
                self.attemptStartListenerLocked(
                    candidatePort: requestedPort,
                    maxPort: maxPort,
                    bonjourServiceName: bonjourServiceName,
                    generation: generation
                )
            }
        }
    }

    func stop() {
        networkQueue.async { [weak self] in
            guard let self else { return }
            self.listenerGeneration &+= 1
            self.teardownListenerAndConnectionsLocked(sendWSClose: true)
        }
    }

    func shutdown() {
        networkQueue.async { [weak self] in
            guard let self else { return }
            self.listenerGeneration &+= 1
            self.teardownListenerAndConnectionsLocked(sendWSClose: false)
        }
    }

    func disconnectAllWebSockets(code: UInt16, reason: String) {
        pairingLock.lock()
        _pairingGeneration &+= 1
        pairingLock.unlock()
        networkQueue.async { [weak self] in
            guard let self else { return }
            let closeFrame = WebSocketFrameCodec.encodeCloseFrame(code: code, reason: reason)
            for context in self.connections.values where context.mode == .webSocket {
                self.closeWebSocket(context: context, frameData: closeFrame)
            }
        }
    }

    func sendWebSocketText(_ text: String, to clientID: UUID) {
        let frame = WebSocketFrameCodec.encodeTextFrame(text)
        networkQueue.async { [weak self] in
            guard let self, let context = self.connections[clientID], context.mode == .webSocket else { return }
            context.connection.send(content: frame, completion: .contentProcessed { [weak self] error in
                if error != nil {
                    self?.closeConnection(id: clientID)
                }
            })
        }
    }

    func broadcastWebSocketText(_ text: String) {
        let frame = WebSocketFrameCodec.encodeTextFrame(text)
        networkQueue.async { [weak self] in
            guard let self else { return }
            for (clientID, context) in self.connections where context.mode == .webSocket {
                context.connection.send(content: frame, completion: .contentProcessed { [weak self] error in
                    if error != nil {
                        self?.closeConnection(id: clientID)
                    }
                })
            }
        }
    }

    // MARK: - Listener Binding & Port Retry

    private func attemptStartListenerLocked(
        candidatePort: UInt16,
        maxPort: UInt16,
        bonjourServiceName: String,
        generation: UInt64
    ) {
        guard generation == listenerGeneration else { return }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true

        let nwPort: NWEndpoint.Port
        if candidatePort == 0 {
            nwPort = .any
        } else if let explicitPort = NWEndpoint.Port(rawValue: candidatePort) {
            nwPort = explicitPort
        } else {
            onListenerFailed?("Invalid port configuration (\(candidatePort)).")
            return
        }

        do {
            let newListener = try NWListener(using: params, on: nwPort)
            if advertiseBonjour {
                newListener.service = NWListener.Service(name: bonjourServiceName, type: "_ympro._tcp")
            }

            var didBecomeReady = false
            var didAdvancePort = false

            newListener.stateUpdateHandler = { [weak self] state in
                guard let self, generation == self.listenerGeneration else { return }

                switch state {
                case .ready:
                    didBecomeReady = true
                    let resolvedPort = newListener.port?.rawValue ?? candidatePort
                    self.boundPort = resolvedPort
                    self.onListenerReady?(resolvedPort)

                case .waiting(let error):
                    if !didBecomeReady, !didAdvancePort,
                       Self.isAddressInUse(error),
                       candidatePort > 0, candidatePort < maxPort {
                        didAdvancePort = true
                        self.advanceToNextPortLocked(
                            failedListener: newListener,
                            nextPort: candidatePort + 1,
                            maxPort: maxPort,
                            bonjourServiceName: bonjourServiceName,
                            generation: generation
                        )
                    }

                case .failed(let error):
                    if !didBecomeReady, !didAdvancePort,
                       Self.isAddressInUse(error),
                       candidatePort > 0, candidatePort < maxPort {
                        didAdvancePort = true
                        self.advanceToNextPortLocked(
                            failedListener: newListener,
                            nextPort: candidatePort + 1,
                            maxPort: maxPort,
                            bonjourServiceName: bonjourServiceName,
                            generation: generation
                        )
                        return
                    }
                    newListener.stateUpdateHandler = nil
                    newListener.newConnectionHandler = nil
                    newListener.cancel()
                    if self.listener === newListener {
                        self.listener = nil
                    }
                    self.teardownConnectionsOnlyLocked(sendWSClose: false)
                    self.onListenerFailed?("Remote server failed: \(error.localizedDescription)")

                case .cancelled:
                    break

                default:
                    break
                }
            }

            newListener.newConnectionHandler = { [weak self] connection in
                guard let self, generation == self.listenerGeneration else {
                    connection.cancel()
                    return
                }
                self.acceptConnectionLocked(connection)
            }

            self.listener = newListener
            newListener.start(queue: networkQueue)
        } catch {
            if candidatePort > 0, candidatePort < maxPort {
                attemptStartListenerLocked(
                    candidatePort: candidatePort + 1,
                    maxPort: maxPort,
                    bonjourServiceName: bonjourServiceName,
                    generation: generation
                )
            } else {
                onListenerFailed?("Could not start remote server: \(error.localizedDescription)")
            }
        }
    }

    private func advanceToNextPortLocked(
        failedListener: NWListener,
        nextPort: UInt16,
        maxPort: UInt16,
        bonjourServiceName: String,
        generation: UInt64
    ) {
        failedListener.stateUpdateHandler = nil
        failedListener.newConnectionHandler = nil
        failedListener.cancel()
        if listener === failedListener {
            listener = nil
        }
        attemptStartListenerLocked(
            candidatePort: nextPort,
            maxPort: maxPort,
            bonjourServiceName: bonjourServiceName,
            generation: generation
        )
    }

    private static func isAddressInUse(_ error: NWError) -> Bool {
        if case .posix(let code) = error, code == .EADDRINUSE {
            return true
        }
        return false
    }

    private func teardownListenerAndConnectionsLocked(sendWSClose: Bool) {
        if let activeListener = listener {
            activeListener.stateUpdateHandler = nil
            activeListener.newConnectionHandler = nil
            activeListener.cancel()
            listener = nil
        }
        boundPort = 0
        teardownConnectionsOnlyLocked(sendWSClose: sendWSClose)
    }

    private func teardownConnectionsOnlyLocked(sendWSClose: Bool) {
        let current = Array(connections.values)
        connections.removeAll()
        let goingAway = sendWSClose ? WebSocketFrameCodec.encodeCloseFrame(code: 1001, reason: "Server stopped") : nil

        for context in current {
            context.idleTimer?.cancel()
            context.idleTimer = nil
            let wasWS = context.mode == .webSocket
            context.mode = .closing
            let conn = context.connection
            conn.stateUpdateHandler = nil
            if let goingAway, wasWS {
                conn.send(content: goingAway, completion: .contentProcessed { _ in
                    conn.cancel()
                })
            } else {
                conn.cancel()
            }
        }
    }

    // MARK: - Connection Lifecycle

    private func acceptConnectionLocked(_ connection: NWConnection) {
        guard connections.count < Self.maxConcurrentConnections else {
            let busyResponse = HTTPResponseBuilder.jsonError(
                status: 503,
                reason: "Service Unavailable",
                code: "server_busy",
                message: "Maximum concurrent remote connections reached."
            )
            connection.start(queue: networkQueue)
            connection.send(content: busyResponse, isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
            })
            return
        }

        let context = ConnectionContext(connection: connection)
        let clientID = context.id
        connections[clientID] = context

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed, .cancelled:
                self.cleanupClosedConnectionLocked(id: clientID)
            default:
                break
            }
        }

        armIdleHeaderDeadlineLocked(for: context)
        connection.start(queue: networkQueue)
        receiveNextChunkLocked(for: context)
    }

    private func armIdleHeaderDeadlineLocked(for context: ConnectionContext) {
        let clientID = context.id
        context.idleTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: networkQueue)
        timer.schedule(deadline: .now() + Self.idleHeaderTimeoutSeconds)
        timer.setEventHandler { [weak self] in
            guard let self,
                  let current = self.connections[clientID],
                  current.mode == .http else {
                return
            }
            self.cleanupClosedConnectionLocked(id: clientID)
            current.connection.cancel()
        }
        context.idleTimer = timer
        timer.resume()
    }

    private func closeConnection(id: UUID) {
        networkQueue.async { [weak self] in
            guard let self else { return }
            guard let context = self.connections[id] else { return }
            self.cleanupClosedConnectionLocked(id: id)
            context.connection.cancel()
        }
    }

    private func cleanupClosedConnectionLocked(id: UUID) {
        guard let context = connections.removeValue(forKey: id) else { return }
        context.idleTimer?.cancel()
        context.idleTimer = nil
        let wasWebSocket = context.mode == .webSocket
        context.mode = .closing
        context.connection.stateUpdateHandler = nil
        if wasWebSocket {
            onWebSocketDisconnected?(id)
        }
    }

    private func receiveNextChunkLocked(for context: ConnectionContext) {
        let clientID = context.id
        guard connections[clientID] != nil, context.mode != .closing else { return }

        context.connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self, let current = self.connections[clientID], current.mode != .closing else { return }

            if let data, !data.isEmpty {
                current.receiveBuffer.append(data)
                self.processBufferedInputLocked(for: current)
            }

            if error != nil || isComplete {
                self.cleanupClosedConnectionLocked(id: clientID)
                current.connection.cancel()
                return
            }

            if self.connections[clientID] != nil && current.mode != .closing {
                self.receiveNextChunkLocked(for: current)
            }
        }
    }

    private func processBufferedInputLocked(for context: ConnectionContext) {
        switch context.mode {
        case .http:
            switch HTTPRequestParser.parse(buffer: &context.receiveBuffer, parsedHeader: &context.parsedHeader) {
            case .incomplete:
                return
            case .error(let status, let reason, let message):
                sendHTTPAndClose(
                    context: context,
                    data: HTTPResponseBuilder.jsonError(
                        status: status,
                        reason: reason,
                        code: "http_error",
                        message: message
                    )
                )
            case .parsed(let request):
                handleHTTPRequestLocked(request, on: context)
            }

        case .webSocket:
            let events = context.wsAssembler.nextEvents(from: &context.receiveBuffer)
            for event in events {
                guard context.mode == .webSocket else { break }
                switch event {
                case .text(let text):
                    onWebSocketTextMessage?(context.id, text)
                case .ping(let payload):
                    let clientID = context.id
                    let pong = WebSocketFrameCodec.encodePongFrame(payload)
                    context.connection.send(content: pong, completion: .contentProcessed { [weak self] error in
                        if error != nil {
                            self?.closeConnection(id: clientID)
                        }
                    })
                case .pong:
                    break
                case .close(let code, let reason):
                    let replyCode: UInt16 = (code != nil && code! >= 1000) ? code! : 1000
                    let closeFrame = WebSocketFrameCodec.encodeCloseFrame(code: replyCode, reason: reason)
                    closeWebSocket(context: context, frameData: closeFrame)
                    return
                case .protocolError(let code, let reason):
                    let closeFrame = WebSocketFrameCodec.encodeCloseFrame(code: code, reason: reason)
                    closeWebSocket(context: context, frameData: closeFrame)
                    return
                }
            }

        case .closing:
            break
        }
    }

    // MARK: - HTTP Routing

    private func handleHTTPRequestLocked(_ request: RemoteHTTPRequest, on context: ConnectionContext) {
        let lanAddresses = RemoteSecurityManager.activeIPv4Addresses()
        let activePort = boundPort

        guard RemoteSecurityManager.isValidHostHeader(
            request.header("host"),
            activePort: activePort,
            lanAddresses: lanAddresses
        ) else {
            sendHTTPAndClose(
                context: context,
                data: HTTPResponseBuilder.jsonError(
                    status: 403,
                    reason: "Forbidden",
                    code: "invalid_host",
                    message: "Host header rejected."
                )
            )
            return
        }

        guard RemoteSecurityManager.isValidOriginHeader(
            request.header("origin"),
            activePort: activePort,
            lanAddresses: lanAddresses
        ) else {
            sendHTTPAndClose(
                context: context,
                data: HTTPResponseBuilder.jsonError(
                    status: 403,
                    reason: "Forbidden",
                    code: "invalid_origin",
                    message: "Origin header rejected."
                )
            )
            return
        }

        switch request.path {
        case "/", "/index.html":
            guard request.method == "GET" || request.method == "HEAD" else {
                sendMethodNotAllowed(on: context, allowed: "GET, HEAD")
                return
            }
            serveWebUI(on: context, includeBody: request.method != "HEAD")

        case "/manifest.webmanifest":
            guard request.method == "GET" || request.method == "HEAD" else {
                sendMethodNotAllowed(on: context, allowed: "GET, HEAD")
                return
            }
            serveManifest(on: context, includeBody: request.method != "HEAD")

        case "/api/logo.png":
            guard request.method == "GET" || request.method == "HEAD" else {
                sendMethodNotAllowed(on: context, allowed: "GET, HEAD")
                return
            }
            serveLogo(on: context, includeBody: request.method != "HEAD")

        case "/api/pair":
            guard request.method == "POST" else {
                sendMethodNotAllowed(on: context, allowed: "POST")
                return
            }
            handlePairRequestLocked(request, on: context)

        case "/ws":
            guard request.method == "GET" else {
                sendMethodNotAllowed(on: context, allowed: "GET")
                return
            }
            handleWebSocketUpgradeLocked(request, on: context)

        default:
            if request.path.hasPrefix("/api/artwork/") {
                guard request.method == "GET" || request.method == "HEAD" else {
                    sendMethodNotAllowed(on: context, allowed: "GET, HEAD")
                    return
                }
                serveArtworkLocked(request, on: context, includeBody: request.method != "HEAD")
                return
            }

            sendHTTPAndClose(
                context: context,
                data: HTTPResponseBuilder.jsonError(
                    status: 404,
                    reason: "Not Found",
                    code: "not_found",
                    message: "Endpoint not found."
                )
            )
        }
    }

    private func serveWebUI(on context: ConnectionContext, includeBody: Bool) {
        let htmlHeaders = [
            ("Content-Type", "text/html; charset=utf-8"),
            ("Content-Security-Policy", Self.contentSecurityPolicy),
            ("X-Content-Type-Options", "nosniff"),
            ("X-Frame-Options", "DENY"),
            ("Referrer-Policy", "no-referrer"),
            ("Cache-Control", "no-store")
        ]

        if let htmlData = loadCachedBundleResource(name: "RemoteWebUI", ext: "html", cache: &cachedHTMLData) {
            let response = HTTPResponseBuilder.build(
                status: 200,
                reason: "OK",
                headers: htmlHeaders,
                body: htmlData,
                includeBody: includeBody
            )
            sendHTTPAndClose(context: context, data: response)
        } else {
            let fallbackHTML = Data("<!DOCTYPE html><html lang=\"en\"><head><meta charset=\"utf-8\"><title>YM Pro Remote</title></head><body><h1>YM Pro Remote UI Missing</h1></body></html>".utf8)
            let response = HTTPResponseBuilder.build(
                status: 500,
                reason: "Internal Server Error",
                headers: htmlHeaders,
                body: fallbackHTML,
                includeBody: includeBody
            )
            sendHTTPAndClose(context: context, data: response)
        }
    }

    private func serveManifest(on context: ConnectionContext, includeBody: Bool) {
        guard let manifestData = loadCachedBundleResource(
            name: "RemoteManifest",
            ext: "webmanifest",
            cache: &cachedManifestData
        ) else {
            sendHTTPAndClose(
                context: context,
                data: HTTPResponseBuilder.jsonError(
                    status: 404,
                    reason: "Not Found",
                    code: "manifest_not_found",
                    message: "Manifest resource not found."
                )
            )
            return
        }

        let response = HTTPResponseBuilder.build(
            status: 200,
            reason: "OK",
            headers: [
                ("Content-Type", "application/manifest+json"),
                ("X-Content-Type-Options", "nosniff"),
                ("Cache-Control", "no-store")
            ],
            body: manifestData,
            includeBody: includeBody
        )
        sendHTTPAndClose(context: context, data: response)
    }

    private func serveLogo(on context: ConnectionContext, includeBody: Bool) {
        context.idleTimer?.cancel()
        context.idleTimer = nil

        guard let logoDataProvider else {
            sendHTTPAndClose(
                context: context,
                data: HTTPResponseBuilder.jsonError(
                    status: 404,
                    reason: "Not Found",
                    code: "logo_not_found",
                    message: "Logo image unavailable."
                )
            )
            return
        }

        let clientID = context.id
        Task { [weak self] in
            let pngData = await logoDataProvider()
            self?.networkQueue.async { [weak self] in
                guard let self, let current = self.connections[clientID], current.mode != .closing else { return }
                guard let pngData else {
                    self.sendHTTPAndClose(
                        context: current,
                        data: HTTPResponseBuilder.jsonError(
                            status: 404,
                            reason: "Not Found",
                            code: "logo_not_found",
                            message: "Logo image unavailable."
                        )
                    )
                    return
                }

                let response = HTTPResponseBuilder.build(
                    status: 200,
                    reason: "OK",
                    headers: [
                        ("Content-Type", "image/png"),
                        ("X-Content-Type-Options", "nosniff"),
                        ("Cache-Control", "public, max-age=86400")
                    ],
                    body: pngData,
                    includeBody: includeBody
                )
                self.sendHTTPAndClose(context: current, data: response)
            }
        }
    }

    private func serveArtworkLocked(_ request: RemoteHTTPRequest, on context: ConnectionContext, includeBody: Bool) {
        guard security.validateRequest(headers: request.headers) != nil else {
            sendHTTPAndClose(
                context: context,
                data: HTTPResponseBuilder.jsonError(
                    status: 401,
                    reason: "Unauthorized",
                    code: "unauthorized",
                    message: "Authentication required."
                )
            )
            return
        }

        let filename = String(request.path.dropFirst("/api/artwork/".count))
        guard !filename.isEmpty,
              !filename.contains("/"),
              let fileURL = RemoteSecurityManager.resolvedArtworkFileURL(
                  for: filename,
                  cacheDirectory: ImageDownsampler.artworkCacheDirectory()
              ) else {
            sendHTTPAndClose(
                context: context,
                data: HTTPResponseBuilder.jsonError(
                    status: 404,
                    reason: "Not Found",
                    code: "artwork_not_found",
                    message: "Artwork not found."
                )
            )
            return
        }

        context.idleTimer?.cancel()
        context.idleTimer = nil

        let clientID = context.id
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fileData = try? Data(contentsOf: fileURL)
            let contentType = fileURL.pathExtension.lowercased() == "png" ? "image/png" : "image/jpeg"

            self?.networkQueue.async { [weak self] in
                guard let self, let current = self.connections[clientID], current.mode != .closing else { return }
                guard let fileData else {
                    self.sendHTTPAndClose(
                        context: current,
                        data: HTTPResponseBuilder.jsonError(
                            status: 404,
                            reason: "Not Found",
                            code: "artwork_not_found",
                            message: "Artwork not found."
                        )
                    )
                    return
                }

                let response = HTTPResponseBuilder.build(
                    status: 200,
                    reason: "OK",
                    headers: [
                        ("Content-Type", contentType),
                        ("X-Content-Type-Options", "nosniff"),
                        ("Cache-Control", "public, max-age=86400")
                    ],
                    body: fileData,
                    includeBody: includeBody
                )
                self.sendHTTPAndClose(context: current, data: response)
            }
        }
    }

    private func handlePairRequestLocked(_ request: RemoteHTTPRequest, on context: ConnectionContext) {
        guard request.header("x-ympro-client")?.trimmingCharacters(in: .whitespacesAndNewlines) == "1" else {
            sendHTTPAndClose(
                context: context,
                data: HTTPResponseBuilder.jsonError(
                    status: 403,
                    reason: "Forbidden",
                    code: "forbidden",
                    message: "Missing or invalid X-YMPro-Client header."
                )
            )
            return
        }

        guard let payload = try? JSONDecoder().decode(PairRequestPayload.self, from: request.body) else {
            sendHTTPAndClose(
                context: context,
                data: HTTPResponseBuilder.jsonError(
                    status: 400,
                    reason: "Bad Request",
                    code: "bad_request",
                    message: "Invalid JSON pairing payload."
                )
            )
            return
        }

        let clientKey = RemoteSecurityManager.normalizedClientKey(from: context.connection.endpoint)
        let authResult = security.authenticatePairing(
            token: payload.token,
            pin: payload.pin,
            clientKey: clientKey
        )
        onPairAttemptProcessed?()

        switch authResult {
        case .authenticated(let sessionToken):
            onPairSucceeded?(currentPairingGeneration)
            let rawHostName = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let deviceName = rawHostName.isEmpty ? ProcessInfo.processInfo.hostName : rawHostName
            let body = (try? JSONEncoder().encode(PairSuccessPayload(sessionToken: sessionToken, deviceName: deviceName))) ?? Data()
            let response = HTTPResponseBuilder.build(
                status: 200,
                reason: "OK",
                headers: [
                    ("Content-Type", "application/json; charset=utf-8"),
                    ("Cache-Control", "no-store"),
                    ("X-Content-Type-Options", "nosniff"),
                    ("Set-Cookie", security.sessionCookieHeaderValue(for: sessionToken))
                ],
                body: body
            )
            sendHTTPAndClose(context: context, data: response)

        case .invalidCredentials(let remainingAttempts):
            let body = (try? JSONEncoder().encode(PairInvalidPayload(
                error: "invalid_credentials",
                message: "Invalid or expired pairing code.",
                remainingAttempts: remainingAttempts
            ))) ?? Data()
            let response = HTTPResponseBuilder.build(
                status: 401,
                reason: "Unauthorized",
                headers: [
                    ("Content-Type", "application/json; charset=utf-8"),
                    ("Cache-Control", "no-store"),
                    ("X-Content-Type-Options", "nosniff")
                ],
                body: body
            )
            sendHTTPAndClose(context: context, data: response)

        case .rateLimited(let retryAfterSeconds):
            let body = (try? JSONEncoder().encode(PairRateLimitedPayload(
                error: "rate_limited",
                retryAfterSeconds: retryAfterSeconds,
                message: "Too many failed pairing attempts. Try again in \(retryAfterSeconds)s."
            ))) ?? Data()
            let response = HTTPResponseBuilder.build(
                status: 429,
                reason: "Too Many Requests",
                headers: [
                    ("Content-Type", "application/json; charset=utf-8"),
                    ("Retry-After", "\(retryAfterSeconds)"),
                    ("Cache-Control", "no-store"),
                    ("X-Content-Type-Options", "nosniff")
                ],
                body: body
            )
            sendHTTPAndClose(context: context, data: response)
        }
    }

    private func handleWebSocketUpgradeLocked(_ request: RemoteHTTPRequest, on context: ConnectionContext) {
        let upgradeToken = request.header("upgrade")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let connectionTokens = (request.header("connection") ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

        guard upgradeToken == "websocket",
              connectionTokens.contains("upgrade"),
              let wsKey = request.header("sec-websocket-key")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !wsKey.isEmpty else {
            sendHTTPAndClose(
                context: context,
                data: HTTPResponseBuilder.jsonError(
                    status: 400,
                    reason: "Bad Request",
                    code: "invalid_upgrade",
                    message: "Valid WebSocket upgrade headers required."
                )
            )
            return
        }

        if let wsVersion = request.header("sec-websocket-version")?.trimmingCharacters(in: .whitespacesAndNewlines),
           wsVersion != "13" {
            sendHTTPAndClose(
                context: context,
                data: HTTPResponseBuilder.jsonError(
                    status: 400,
                    reason: "Bad Request",
                    code: "unsupported_ws_version",
                    message: "Only WebSocket version 13 is supported."
                )
            )
            return
        }

        guard let credential = security.validateRequest(headers: request.headers) else {
            sendHTTPAndClose(
                context: context,
                data: HTTPResponseBuilder.jsonError(
                    status: 401,
                    reason: "Unauthorized",
                    code: "unauthorized",
                    message: "Valid remote session required."
                )
            )
            return
        }

        let activeWebSockets = connections.values.reduce(into: 0) { count, item in
            if item.mode == .webSocket { count += 1 }
        }
        guard activeWebSockets < Self.maxConnectedRemotes else {
            sendHTTPAndClose(
                context: context,
                data: HTTPResponseBuilder.jsonError(
                    status: 503,
                    reason: "Service Unavailable",
                    code: "remote_limit_reached",
                    message: "Maximum of \(Self.maxConnectedRemotes) concurrent remotes already connected."
                )
            )
            return
        }

        let acceptValue = WebSocketFrameCodec.acceptHeader(for: wsKey)
        var handshake = "HTTP/1.1 101 Switching Protocols\r\n"
        handshake += "Upgrade: websocket\r\n"
        handshake += "Connection: Upgrade\r\n"
        handshake += "Sec-WebSocket-Accept: \(acceptValue)\r\n"
        if credential.source == .webSocketProtocol,
           let matchedSubprotocol = credential.matchedSubprotocol,
           !matchedSubprotocol.isEmpty {
            handshake += "Sec-WebSocket-Protocol: \(matchedSubprotocol)\r\n"
        }
        handshake += "\r\n"

        context.idleTimer?.cancel()
        context.idleTimer = nil
        context.mode = .webSocket

        let clientID = context.id
        let pairingGeneration = currentPairingGeneration
        let responseData = Data(handshake.utf8)
        context.connection.send(content: responseData, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            guard error == nil else {
                self.closeConnection(id: clientID)
                return
            }
            self.onWebSocketConnected?(clientID, pairingGeneration)
            self.networkQueue.async { [weak self] in
                guard let self, let current = self.connections[clientID], current.mode == .webSocket else { return }
                if !current.receiveBuffer.isEmpty {
                    self.processBufferedInputLocked(for: current)
                }
            }
        })
    }

    // MARK: - HTTP & WS Response Helpers

    private func sendMethodNotAllowed(on context: ConnectionContext, allowed: String) {
        sendHTTPAndClose(
            context: context,
            data: HTTPResponseBuilder.jsonError(
                status: 405,
                reason: "Method Not Allowed",
                code: "method_not_allowed",
                message: "Method not allowed for this endpoint.",
                extraHeaders: [("Allow", allowed)]
            )
        )
    }

    private func sendHTTPAndClose(context: ConnectionContext, data: Data) {
        context.idleTimer?.cancel()
        context.idleTimer = nil
        context.mode = .closing
        connections.removeValue(forKey: context.id)
        let conn = context.connection
        conn.stateUpdateHandler = nil
        conn.send(content: data, isComplete: true, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    private func closeWebSocket(context: ConnectionContext, frameData: Data) {
        let clientID = context.id
        let wasWS = context.mode == .webSocket
        context.idleTimer?.cancel()
        context.idleTimer = nil
        context.mode = .closing
        connections.removeValue(forKey: clientID)
        let conn = context.connection
        conn.stateUpdateHandler = nil
        if wasWS {
            onWebSocketDisconnected?(clientID)
        }
        conn.send(content: frameData, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    private func loadCachedBundleResource(name: String, ext: String, cache: inout Data?) -> Data? {
        if let cache {
            return cache
        }
        let url = Bundle.main.url(forResource: name, withExtension: ext)
            ?? Bundle(for: RemoteControlServer.self).url(forResource: name, withExtension: ext)
        guard let url, let loaded = try? Data(contentsOf: url) else {
            return nil
        }
        cache = loaded
        return loaded
    }
}
