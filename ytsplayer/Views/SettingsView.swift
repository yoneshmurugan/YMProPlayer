// SettingsView.swift
// ytsplayer

import SwiftUI
import CoreAudio
import StoreKit

struct SettingsView: View {
    @ObservedObject var libraryVM: LibraryViewModel
    // NOTE: playbackVM is passed as a plain `let` here, NOT @ObservedObject.
    // Using @ObservedObject caused SettingsView to re-render on every
    // playback timer tick (~4x/sec), which made the Picker tab bar flicker.
    // The DSP-dependent sub-expressions are isolated in AudioTabDSPControls.
    let playbackVM: PlaybackViewModel
    let halEngine: CoreAudioHALEngine

    @State private var showFolderPicker = false
    @State private var availableRates: [Double] = []
    @AppStorage("allowDownsampling") private var allowDownsampling = false
    @AppStorage("isGaplessEnabled") private var isGaplessEnabled = false
    @AppStorage("isBitPerfect") private var isBitPerfect = false
    @AppStorage("sampleRatePreRollMs") private var sampleRatePreRollMs = 0
    @State private var hogModeEnabled = false
    @AppStorage("replayGainMode") private var replayGainMode = "off"
    @AppStorage("autoFetchArtistMetadata") private var autoFetchArtistMetadata = true
    @AppStorage(ScanThrottleMode.userDefaultsKey) private var scanThrottleModeRaw: String = ScanThrottleMode.auto.rawValue
    @AppStorage(ScanThrottleMode.lightweightCloudScanDefaultsKey) private var lightweightCloudScan = false
    @State private var isRefreshingArtistMetadata = false
    @Environment(\.dismiss) var dismiss
    
    @State private var outputDevices: [AudioDevice] = CoreAudioController.shared.getAvailableOutputDevices()
    @AppStorage("outputDeviceUID") private var selectedDeviceUID: String = ""
    @AppStorage("outputDeviceID") private var selectedDeviceID: String = ""
    @EnvironmentObject var themeManager: ThemeManager

    @State private var selectedTab: String
    @State private var showWhatsNew = false
    @State private var showClearDatabaseSheet = false
    #if DIRECT_DISTRIBUTION
    @State private var isCheckingUpdates = false
    @State private var updateCheckResult: GitHubUpdateCheckResult? = nil
    #else
    @ObservedObject private var updateChecker = AppStoreUpdateChecker.shared
    @AppStorage(AppStoreUpdateChecker.autoCheckDefaultsKey) private var autoCheckAppStoreUpdates = true
    #endif

    private var currentAppVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.3.2"
    }

    init(
        libraryVM: LibraryViewModel,
        playbackVM: PlaybackViewModel,
        halEngine: CoreAudioHALEngine,
        initialTab: String = "appearance"
    ) {
        self.libraryVM = libraryVM
        self.playbackVM = playbackVM
        self.halEngine = halEngine
        self._selectedTab = State(initialValue: initialTab)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            ZStack {
                Text("Settings")
                    .font(.headline)
                
                HStack {
                    Spacer()
                    Button(action: { dismiss() }) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Close Settings")
                }
            }
            .padding()
            
            Picker("", selection: $selectedTab) {
                Text("Appearance").tag("appearance")
                Text("Library").tag("library")
                Text("Audio").tag("audio")
                Text("Remote").tag("remote")
                Text("Support").tag("support")
                Text("About").tag("about")
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 36)
            .padding(.bottom, 16)
            
            Divider()
            
            Group {
                switch selectedTab {
                case "appearance": appearanceTab
                case "library": libraryTab
                case "audio": audioTab
                case "remote": remoteTab
                case "support": supportTab
                case "about": aboutTab
                default: appearanceTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(NSColor.windowBackgroundColor))
        .onAppear {
            hogModeEnabled  = playbackVM.isHogMode
            if isBitPerfect != playbackVM.isBitPerfect {
                isBitPerfect = playbackVM.isBitPerfect
            }
            let normalizedPreRoll = CoreAudioHALEngine.normalizeSampleRatePreRollMs(sampleRatePreRollMs)
            if sampleRatePreRollMs != normalizedPreRoll {
                sampleRatePreRollMs = normalizedPreRoll
            }
            availableRates  = halEngine.availableSampleRates()
            
            outputDevices = CoreAudioController.shared.getAvailableOutputDevices()
            // Normalize any legacy built-in speaker/headphone selections to Auto-Switch
            if selectedDeviceUID == "BuiltInSpeakerDevice" || selectedDeviceUID == "BuiltInHeadphoneOutputDevice" || selectedDeviceUID == "system_default" {
                selectedDeviceUID = ""
                UserDefaults.standard.set("", forKey: "outputDeviceUID")
            }
            selectedDeviceID = String(halEngine.currentDeviceID)

            // Restore saved library paths only if not already loaded (avoids restarting FSEvents watcher)
            if libraryVM.libraryFolders.isEmpty {
                libraryVM.loadFoldersFromUserDefaults()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .audioDeviceDidChange)) { _ in
            outputDevices = CoreAudioController.shared.getAvailableOutputDevices()
            availableRates = halEngine.availableSampleRates()
            selectedDeviceID = String(halEngine.currentDeviceID)
            hogModeEnabled = halEngine.isHogMode
            DispatchQueue.main.async {
                hogModeEnabled = playbackVM.isHogMode
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .hogModeDidChange)) { _ in
            hogModeEnabled = halEngine.isHogMode
            DispatchQueue.main.async {
                hogModeEnabled = playbackVM.isHogMode
            }
        }
        .fileImporter(
            isPresented: $showFolderPicker,
            allowedContentTypes: [.folder]
        ) { result in
            if case .success(let url) = result {
                _ = url.startAccessingSecurityScopedResource()
                libraryVM.addFolder(url: url)
                libraryVM.startScan()
            }
        }
        .sheet(isPresented: $showWhatsNew) {
            WhatsNewSheetView(
                version: currentAppVersion,
                onContinue: {
                    showWhatsNew = false
                },
                onSupport: {
                    showWhatsNew = false
                    selectedTab = "support"
                }
            )
        }
        .sheet(isPresented: $showClearDatabaseSheet) {
            ClearDatabaseSheetView(
                libraryVM: libraryVM,
                playbackVM: playbackVM
            )
        }
    }
    
    // MARK: - Tabs
    
    private var appearanceTab: some View {
        Form {
            Section("UI & Theming") {
                Picker("Theme Mode", selection: $themeManager.themeMode) {
                    ForEach(AppThemeMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                
                Picker("Accent Color", selection: $themeManager.accentColor) {
                    ForEach(AppAccentColor.allCases) { color in
                        HStack {
                            Circle()
                                .fill(color.color)
                                .frame(width: 12, height: 12)
                            Text(color.rawValue)
                        }.tag(color)
                    }
                }
                
                Picker("Glassmorphism Blur", selection: $themeManager.glassIntensity) {
                    ForEach(GlassIntensity.allCases) { intensity in
                        Text(intensity.rawValue).tag(intensity)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
    
    private var libraryTab: some View {
        Form {
            Section("Library Folders") {
                if libraryVM.libraryFolders.isEmpty {
                    Text("No folders selected")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(libraryVM.libraryFolders, id: \.self) { url in
                        HStack(spacing: 8) {
                            let isCloud = LibraryScanner.isRemoteOrCloudVolume(url)
                            Image(systemName: isCloud ? "icloud" : "folder")
                                .font(.system(size: 12))
                                .foregroundStyle(isCloud ? .cyan : .secondary)
                            Text(url.path)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if isCloud {
                                Text("Cloud")
                                    .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                                    .foregroundStyle(.cyan)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(Color.cyan.opacity(0.12), in: Capsule())
                            }
                            Spacer(minLength: 6)
                            Button {
                                libraryVM.startScan(folder: url)
                            } label: {
                                Label("Scan", systemImage: "arrow.clockwise")
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(libraryVM.isScanning)
                            .help("Re-scan this folder only")
                            Button {
                                libraryVM.removeFolder(url: url)
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundStyle(.red)
                            }
                            .buttonStyle(.plain)
                            .help("Remove folder from library")
                        }
                    }
                }
                
                Button("Add Folder…") { showFolderPicker = true }
                
                HStack {
                    Button("Re-scan All") {
                        libraryVM.startScan()
                    }
                    .disabled(libraryVM.libraryFolders.isEmpty || libraryVM.isScanning)

                    if libraryVM.isScanPaused {
                        Button("Resume Scan") {
                            libraryVM.resumeScan()
                        }
                        .buttonStyle(.borderedProminent)
                    } else if libraryVM.isScanning {
                        Button("Pause") {
                            libraryVM.pauseScan()
                        }
                    }
                    
                    Spacer()
                    
                    Button(role: .destructive) {
                        showClearDatabaseSheet = true
                    } label: {
                        Text("Reset / Clear Database…")
                            .foregroundStyle(.red)
                    }
                }

                if libraryVM.isScanning {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Scanning \(libraryVM.scanner.scannedCount) / \(libraryVM.scanner.totalCount) tracks…")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                            if libraryVM.isCloudSafeScanActive {
                                Text("Cloud-Safe 1x")
                                    .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                                    .foregroundStyle(.cyan)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(Color.cyan.opacity(0.12), in: Capsule())
                            }
                            Spacer()
                            Button("Cancel", role: .destructive) {
                                libraryVM.cancelScan()
                            }
                            .font(.system(size: 11))
                            .buttonStyle(.plain)
                        }
                        ProgressView(value: libraryVM.scanProgress)
                    }
                } else if libraryVM.isScanPaused {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Image(systemName: "pause.circle.fill")
                                .foregroundStyle(.orange)
                            Text(libraryVM.scanPauseReason ?? "Scan paused — click Resume to continue")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                        }
                        ProgressView(value: libraryVM.scanProgress)
                        HStack(spacing: 8) {
                            Text("\(libraryVM.scanner.scannedCount) / \(libraryVM.scanner.totalCount) saved")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Discard") {
                                libraryVM.cancelScan()
                            }
                            .controlSize(.small)
                            Button("Resume") {
                                libraryVM.resumeScan()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }
                    .padding(10)
                    .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else if let error = libraryVM.scanner.lastError, !error.isEmpty {
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                }
                
                Toggle(isOn: $libraryVM.isFSEventsEnabled) {
                    HStack {
                        Text("Auto-Watch Folders for Changes (FSEvents)")
                        InfoButton(
                            title: "Auto-Watch Folders",
                            description: "Automatically watches your local library folders for newly added or deleted audio files in the background using macOS FSEvents API.\n\nCloud/FUSE drives (such as pCloud Drive, SMB, and WebDAV) are automatically skipped so mounting or syncing never triggers scan storms."
                        )
                    }
                }
            }

            Section("Scan Speed & Cloud Safety") {
                Picker(selection: $scanThrottleModeRaw) {
                    ForEach(ScanThrottleMode.allCases, id: \.rawValue) { mode in
                        Text(mode.displayName).tag(mode.rawValue)
                    }
                } label: {
                    HStack {
                        Text("Scan Throttle")
                        InfoButton(
                            title: "Scan Throttle Mode",
                            description: "Controls how aggressively YM Pro reads files during library scans.\n\n• Auto (Recommended): Automatically switches to Cloud Safe (1x sequential, 100 ms cool-down, 12-track SQLite saves) whenever a remote or FUSE drive (like pCloud Drive) is detected.\n• Local Fast (5x): Maximum parallel speed for local SSDs.\n• Cloud Safe (1x): Always scans sequentially with gentle throttling."
                        )
                    }
                }

                Toggle(isOn: $lightweightCloudScan) {
                    HStack {
                        Text("Lightweight / Header-Safe Cloud Scan")
                        InfoButton(
                            title: "Lightweight Cloud Scan",
                            description: "When scanning cloud or remote folders, trusts TagLib's header read and skips extra AVFoundation/AudioToolbox container re-probes and sidecar .lrc checks whenever basic audio properties are already found.\n\nMinimizes FUSE downloads and pCloud cache growth."
                        )
                    }
                }
            }

            Section("Artist Photos & Biographies") {
                Toggle(isOn: $autoFetchArtistMetadata) {
                    HStack {
                        Text("Automatically fetch artist photos & biographies online")
                        InfoButton(
                            title: "Online Artist Photos & Biographies",
                            description: "Automatically fetches artist portraits, biographies, origins, active years, and genres online using Deezer, MusicBrainz, and Wikipedia (no API key required).\n\nIf an artist is unavailable online, YM Pro automatically falls back to artwork from their albums or embedded song tags."
                        )
                    }
                }
                .onChange(of: autoFetchArtistMetadata) { enabled in
                    if enabled {
                        Task {
                            await ArtistMetadataService.shared.enrichMissingArtistsInBackground()
                        }
                    }
                }

                HStack {
                    Button(isRefreshingArtistMetadata ? "Refreshing Artist Photos & Info…" : "Refresh Artist Photos & Info") {
                        guard !isRefreshingArtistMetadata else { return }
                        isRefreshingArtistMetadata = true
                        Task {
                            await ArtistMetadataService.shared.enrichMissingArtistsInBackground(limit: 100, force: true)
                            await MainActor.run {
                                isRefreshingArtistMetadata = false
                            }
                        }
                    }
                    .disabled(isRefreshingArtistMetadata)

                    if isRefreshingArtistMetadata {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.leading, 6)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
    
    private var audioTab: some View {
        Form {
            Section("Audio Engine & Devices") {
                Picker("Output Device", selection: $selectedDeviceUID) {
                    let activeDeviceName = outputDevices.first(where: { $0.id == halEngine.currentDeviceID })?.name ?? "Auto"
                    Text("System Default (\(activeDeviceName))").tag("")
                    Divider()
                    ForEach(outputDevices) { device in
                        Text(device.name).tag(device.uid)
                    }
                }
                .onChange(of: selectedDeviceUID) { newUID in
                    if newUID.isEmpty || newUID == "system_default" {
                        halEngine.resetToSystemDefault()
                        selectedDeviceID = String(halEngine.currentDeviceID)
                    } else if let dev = outputDevices.first(where: { $0.uid == newUID }) {
                        selectedDeviceID = String(dev.id)
                        halEngine.setOutputDevice(to: dev.id, isManualOverride: true)
                    }
                    hogModeEnabled = halEngine.isHogMode // refresh toggle
                    DispatchQueue.main.async {
                        hogModeEnabled = playbackVM.isHogMode
                    }
                    availableRates = halEngine.availableSampleRates()
                }
                
                LabeledContent("Supported Sample Rates") {
                    Text(formattedSampleRates(availableRates))
                        .foregroundStyle(.secondary)
                        .font(.system(size: 11))
                        .multilineTextAlignment(.trailing)
                }

                // ISOLATED: Hog Mode & Bit-Perfect toggles read playbackVM.eqEnabled/crossfeedEnabled.
                // These live in AudioTabDSPControls (@ObservedObject) so only THEY re-render
                // on playback ticks — the rest of audioTab (and the Picker tab bar) stays stable.
                AudioTabDSPControls(
                    playbackVM: playbackVM,
                    halEngine: halEngine,
                    hogModeEnabled: $hogModeEnabled,
                    isBitPerfect: $isBitPerfect
                )

                Toggle(isOn: $isGaplessEnabled) {
                    HStack {
                        Text("Gapless Playback")
                        InfoButton(
                            title: "Gapless Playback",
                            description: "Seamlessly transitions between consecutive tracks by enqueueing the next track's buffer before the current one finishes.\n\nNote: For a perfectly seamless transition, the consecutive tracks must have the same sample rate."
                        )
                    }
                }
                
                Toggle(isOn: $allowDownsampling) {
                    HStack {
                        Text("Auto-Downsample Unsupported Hi-Res")
                        InfoButton(
                            title: "Auto-Downsample",
                            description: "If your DAC does not natively support a very high sample rate (like 192kHz or 176.4kHz), the engine will gracefully drop half the samples to play the file at exactly half the rate (96kHz or 88.2kHz) instead of failing to play.\n\nNote: This is an integer-ratio downsample, avoiding complex math artifacts."
                        )
                    }
                }
                
                Picker(selection: $sampleRatePreRollMs) {
                    Text("Off (0 ms)").tag(0)
                    Text("100 ms").tag(100)
                    Text("250 ms").tag(250)
                    Text("500 ms").tag(500)
                    Text("1000 ms").tag(1000)
                } label: {
                    HStack {
                        Text("DAC Sample-Rate Pre-Roll")
                        InfoButton(
                            title: "DAC Sample-Rate Pre-Roll",
                            description: "After switching your DAC's hardware sample rate, waits the selected duration while outputting silence before starting playback.\n\nHelpful for slow USB DAC analog relays that mute or clip the first beat after a rate change."
                        )
                    }
                }

                Picker(selection: $replayGainMode) {
                    Text("Off").tag("off")
                    Text("Track Gain").tag("track")
                    Text("Album Gain").tag("album")
                } label: {
                    HStack {
                        Text("ReplayGain")
                        InfoButton(
                            title: "ReplayGain",
                            description: "Uses embedded REPLAYGAIN_TRACK_GAIN or REPLAYGAIN_ALBUM_GAIN tags (if present in the file's metadata) to normalize playback volume evenly across tracks or albums.\n\nNote: If a file does not contain these tags, it will play at its original volume."
                        )
                    }
                }
            }

            Section("Multichannel & Spatial") {
                SpatialAudioControlsSection(vm: playbackVM, isCompact: false, initiallyExpanded: true)
            }
        }
        .formStyle(.grouped)
    }
    
    private var remoteTab: some View {
        RemoteSettingsView(
            remoteServer: AppEnvironment.shared.remoteServer,
            accent: themeManager.accentColor.color
        )
    }

    private var supportTab: some View {
        SupportSettingsView(accent: themeManager.accentColor.color)
    }

    private var aboutTab: some View {
        ScrollView {
            VStack(spacing: 0) {
                
                // ── Hero ──────────────────────────────────────────────────
                ZStack {
                    LinearGradient(
                        colors: [
                            themeManager.accentColor.color.opacity(0.3),
                            themeManager.accentColor.color.opacity(0.05),
                            Color.clear
                        ],
                        startPoint: .top, endPoint: .bottom
                    )
                    .frame(height: 220)
                    
                    VStack(spacing: 14) {
                        if let icon = NSImage(named: "AppIcon") {
                            Image(nsImage: icon)
                                .resizable()
                                .frame(width: 96, height: 96)
                                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                                .shadow(color: themeManager.accentColor.color.opacity(0.5), radius: 20, x: 0, y: 8)
                        }
                        
                        VStack(spacing: 4) {
                            Text("YM Pro")
                                .font(.system(size: 26, weight: .black, design: .rounded))
                                .foregroundStyle(
                                    LinearGradient(
                                        colors: [.primary, .primary.opacity(0.7)],
                                        startPoint: .leading,
                                        endPoint: .trailing
                                    )
                                )
                            
                            let buildNumber = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "16"
                            Text("Version \(currentAppVersion)  ·  Build \(buildNumber)")
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 4)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                    }
                    .padding(.top, 24)
                }
                
                // ── Tagline ───────────────────────────────────────────────
                Text("Bit-Perfect Audio. No Compromises.")
                    .font(.system(size: 15, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                    .padding(.top, 12)
                    .padding(.bottom, 24)
                
                // ── Feature Cards ─────────────────────────────────────────
                VStack(spacing: 10) {
                    Text("What's Under the Hood")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 24)
                    
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                        AboutFeatureCard(icon: "waveform",                         title: "CoreAudio HAL",    subtitle: "Direct hardware I/O",    accent: themeManager.accentColor.color)
                        AboutFeatureCard(icon: "music.note",                       title: "FLAC + ALAC",      subtitle: "Lossless decoding",        accent: themeManager.accentColor.color)
                        AboutFeatureCard(icon: "infinity",                         title: "Gapless Playback", subtitle: "Zero-gap transitions",     accent: themeManager.accentColor.color)
                        AboutFeatureCard(icon: "slider.horizontal.3",              title: "Parametric EQ",    subtitle: "10-band precision",        accent: themeManager.accentColor.color)
                        AboutFeatureCard(icon: "gauge.with.dots.needle.67percent", title: "ReplayGain",       subtitle: "Album & track gain",       accent: themeManager.accentColor.color)
                        AboutFeatureCard(icon: "sparkles",                         title: "Liquid Glass UI",  subtitle: "Native macOS design",      accent: themeManager.accentColor.color)
                    }
                    .padding(.horizontal, 16)
                }
                
                Divider()
                    .padding(.horizontal, 24)
                    .padding(.vertical, 20)
                
                // ── Tech Stack ────────────────────────────────────────────
                VStack(spacing: 10) {
                    Text("Technologies")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 24)
                    
                    HStack(spacing: 8) {
                        ForEach(["Swift 5", "SwiftUI", "CoreAudio", "GRDB", "libFLAC"], id: \.self) { tech in
                            Text(tech)
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(themeManager.accentColor.color)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(themeManager.accentColor.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                    }
                    .padding(.horizontal, 24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                
                Divider()
                    .padding(.horizontal, 24)
                    .padding(.vertical, 20)
                
                // ── Feedback & Support ────────────────────────────────────
                HStack(spacing: 12) {
                    Button(action: {
                        showWhatsNew = true
                    }) {
                        HStack(spacing: 8) {
                            Image(systemName: "doc.text")
                            Text("What's New")
                        }
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered)

                    #if DIRECT_DISTRIBUTION
                    Button(action: {
                        guard !isCheckingUpdates else { return }
                        isCheckingUpdates = true
                        let version = currentAppVersion
                        Task {
                            let result = await TipJarManager.checkForLatestRelease(currentVersion: version)
                            updateCheckResult = result
                            isCheckingUpdates = false
                        }
                    }) {
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.triangle.2.circlepath")
                            Text(isCheckingUpdates ? "Checking…" : "Check for Updates")
                        }
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(themeManager.accentColor.color)
                    .disabled(isCheckingUpdates)

                    Button(action: {
                        NSWorkspace.shared.open(TipJarManager.directRepoURL)
                    }) {
                        HStack(spacing: 8) {
                            Image(systemName: "star.fill")
                            Text("Star on GitHub")
                        }
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered)
                    #else
                    Button(action: {
                        Task {
                            await updateChecker.checkForUpdates(manual: true, currentVersion: currentAppVersion)
                        }
                    }) {
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.triangle.2.circlepath")
                            Text(updateChecker.isChecking ? "Checking…" : "Check for Updates")
                        }
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(themeManager.accentColor.color)
                    .disabled(updateChecker.isChecking)

                    Button(action: {
                        if let url = URL(string: "macappstore://apps.apple.com/app/id6804453207?action=write-review") {
                            NSWorkspace.shared.open(url)
                        }
                    }) {
                        HStack(spacing: 8) {
                            Image(systemName: "star.bubble.fill")
                            Text("Rate on App Store")
                        }
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered)
                    #endif
                    
                    Button(action: {
                        if let url = URL(string: "https://github.com/yoneshmurugan/YMProPlayer/issues/new") {
                            NSWorkspace.shared.open(url)
                        }
                    }) {
                        HStack(spacing: 8) {
                            Image(systemName: "ladybug.fill")
                            Text("Report Bug / Feedback")
                        }
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.secondary)
                }

                #if !DIRECT_DISTRIBUTION
                VStack(spacing: 10) {
                    Toggle("Check automatically on launch", isOn: $autoCheckAppStoreUpdates)
                        .toggleStyle(.switch)
                        .font(.system(size: 12.5, weight: .medium, design: .rounded))

                    if let result = updateChecker.lastResult {
                        HStack(spacing: 10) {
                            switch result {
                            case .upToDate(let version):
                                Label("You're up to date (v\(version))", systemImage: "checkmark.circle.fill")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(.secondary)
                            case .updateAvailable(let info):
                                Label("YM Pro v\(info.version) is available", systemImage: "arrow.down.circle.fill")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(themeManager.accentColor.color)
                                Button("View Update") {
                                    updateChecker.showUpdateSheet = true
                                }
                                .buttonStyle(.link)
                                .font(.system(size: 12, weight: .semibold))
                            case .failed(let message):
                                Label(message, systemImage: "exclamationmark.triangle")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.orange)
                                Button("Open App Store") {
                                    NSWorkspace.shared.open(AppStoreUpdateChecker.macAppStoreURL)
                                }
                                .buttonStyle(.link)
                                .font(.system(size: 12, weight: .semibold))
                            }
                        }
                    }
                }
                .padding(.top, 12)
                #endif

                #if DIRECT_DISTRIBUTION
                if let updateCheckResult {
                    HStack(spacing: 10) {
                        switch updateCheckResult {
                        case .upToDate(let version):
                            Label("You're up to date (v\(version))", systemImage: "checkmark.circle.fill")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                        case .updateAvailable(let version, let url):
                            Label("YM Pro v\(version) is available on GitHub", systemImage: "arrow.down.circle.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(themeManager.accentColor.color)
                            Button("Download Release") {
                                NSWorkspace.shared.open(url)
                            }
                            .buttonStyle(.link)
                            .font(.system(size: 12, weight: .semibold))
                        case .failed(let message):
                            Label(message, systemImage: "exclamationmark.triangle")
                                .font(.system(size: 12))
                                .foregroundStyle(.orange)
                            Button("Open Releases") {
                                NSWorkspace.shared.open(TipJarManager.directLatestReleaseURL)
                            }
                            .buttonStyle(.link)
                            .font(.system(size: 12, weight: .semibold))
                        }
                    }
                    .padding(.top, 10)
                }
                #endif
                
                Divider()
                    .padding(.horizontal, 24)
                    .padding(.vertical, 20)
                
                // ── Footer ────────────────────────────────────────────────
                VStack(spacing: 6) {
                    Text("Crafted with love ♥")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                    Text("© 2026 YM Pro. All rights reserved.")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                    Text("Made for audiophiles, by an audiophile.")
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .foregroundStyle(.quaternary)
                        .padding(.top, 2)
                }
                .padding(.bottom, 28)
            }
        }
    }




    private func formattedSampleRates(_ rates: [Double]) -> String {
        let uniqueSorted = Array(Set(rates.filter { $0 > 0 })).sorted()
        guard !uniqueSorted.isEmpty else { return "Unavailable" }
        return uniqueSorted.map { rate in
            let kHz = rate / 1000.0
            if abs(kHz - kHz.rounded()) < 0.01 {
                return "\(Int(kHz.rounded()))kHz"
            } else {
                return String(format: "%.1fkHz", kHz)
            }
        }.joined(separator: ", ")
    }

}

// MARK: - DSP Controls (isolated @ObservedObject subscription)
// Hog Mode and Bit-Perfect toggles read playbackVM.eqEnabled / crossfeedEnabled.
// Wrapping them here means only this tiny view re-renders on every playback tick,
// not the entire SettingsView (which would flicker the tab bar Picker).
struct AudioTabDSPControls: View {
    @ObservedObject var playbackVM: PlaybackViewModel
    let halEngine: CoreAudioHALEngine
    @Binding var hogModeEnabled: Bool
    @Binding var isBitPerfect: Bool

    var body: some View {
        let dspActive = playbackVM.eqEnabled || playbackVM.crossfeedEnabled

        Toggle(isOn: Binding(
            get: { playbackVM.isHogMode },
            set: { enabled in
                playbackVM.setHogMode(enabled)
                hogModeEnabled = playbackVM.isHogMode
            }
        )) {
            HStack {
                Text("Hog Mode (Exclusive Access)")
                InfoButton(
                    title: "Hog Mode (Exclusive Access)",
                    description: "Grants the player exclusive access to the audio device hardware, preventing the macOS system mixer from intercepting or modifying the signal.\n\nWarning: When enabled, all other applications (YouTube, system alerts, etc.) will be muted and cannot use this audio device until Hog Mode is turned off. Some built-in devices (like MacBook speakers) may not support Hog Mode."
                )
            }
        }
        .onChange(of: playbackVM.isHogMode) { _, newValue in
            if hogModeEnabled != newValue {
                hogModeEnabled = newValue
            }
        }

        Toggle(isOn: Binding(
            get: { playbackVM.isBitPerfect },
            set: { enabled in
                playbackVM.isBitPerfect = enabled
                isBitPerfect = playbackVM.isBitPerfect
            }
        )) {
            HStack {
                Text("Bit-Perfect Mode")
                InfoButton(
                    title: "Bit-Perfect Mode",
                    description: "Bit-Perfect mode bypasses the software volume control, delivering the audio stream exactly as it was decoded (1:1) to your DAC without any mathematical alterations.\n\nUse this to ensure the highest possible fidelity. (Requires you to control volume via your external amplifier or DAC)."
                )
            }
        }
        .onChange(of: playbackVM.isBitPerfect) { _, newValue in
            if isBitPerfect != newValue {
                isBitPerfect = newValue
            }
        }
        .onAppear {
            if hogModeEnabled != playbackVM.isHogMode {
                hogModeEnabled = playbackVM.isHogMode
            }
            if isBitPerfect != playbackVM.isBitPerfect {
                isBitPerfect = playbackVM.isBitPerfect
            }
        }

        if dspActive {
            HStack(spacing: 6) {
                Image(systemName: "info.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.blue)
                Text("EQ or Crossfeed is active — enabling Bit-Perfect or Hog Mode will turn them off.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }

        VStack(alignment: .leading, spacing: 3) {
            Toggle(isOn: $playbackVM.perOutputEQLockEnabled) {
                HStack {
                    Text("Per-Output Auto-EQ Lock")
                    InfoButton(
                        title: "Per-Output Auto-EQ Lock",
                        description: "Automatically remembers and restores your EQ preset, 10-band gains, preamp, and crossfeed settings independently for each audio output device."
                    )
                }
            }
            Text("Saves and recalls EQ & crossfeed profiles per output device (active: \(playbackVM.currentDeviceName)).")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Granular Reset / Clear Database Sheet

private struct ClearDatabaseSheetView: View {
    @ObservedObject var libraryVM: LibraryViewModel
    let playbackVM: PlaybackViewModel
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var themeManager: ThemeManager

    @State private var options: ClearDatabaseOptions = .diagnosticsPreserveUserData

    private var selectedCount: Int {
        [
            options.clearLibraryIndex,
            options.clearPlayCounts,
            options.clearFavorites,
            options.clearManualPlaylists,
            options.clearSmartPlaylists,
            options.clearAlbumArtworkCache,
            options.clearArtistPhotoCache,
            options.clearOnlineAlbumMetadata,
            options.clearArtistMetadata,
            options.clearCachedLyrics,
            options.resetEQAndOutputLockPrefs,
            options.resetAudioAndSpatialPrefs
        ]
        .filter { $0 }
        .count
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Reset / Clear Database")
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                    Text("Select only the records, caches, or preferences you want to reset.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: { dismiss() }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Close")
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 12)

            // Quick Presets
            VStack(alignment: .leading, spacing: 6) {
                Text("QUICK PRESETS")
                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                    .foregroundStyle(.secondary)
                    .tracking(0.6)

                HStack(spacing: 8) {
                    presetButton(title: "Diagnostics", target: .diagnosticsPreserveUserData, isDestructive: false)
                    presetButton(title: "Artwork Only", target: .artworkCacheOnly, isDestructive: false)
                    presetButton(title: "Stats Only", target: .statsOnly, isDestructive: false)
                    presetButton(title: "Full Wipe", target: .fullWipe, isDestructive: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.bottom, 12)

            Divider()

            // Hierarchical Option Toggles
            Form {
                Section("Library Index") {
                    optionRow(
                        title: "Tracks & Albums Index",
                        subtitle: "Removes indexed tracks, albums, and artists from the database.",
                        isOn: $options.clearLibraryIndex
                    )

                    if options.clearLibraryIndex {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "info.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.cyan)
                                .padding(.top, 1)
                            Text("Preserved playlists, favorites, and play counts are saved by file path and restored on re-scan.")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.leading, 12)
                    }
                }

                Section("User Data (Kept Safe by Default)") {
                    optionRow(
                        title: "Play Counts & History",
                        subtitle: "Clears listen counts and recently played timestamps.",
                        isOn: $options.clearPlayCounts
                    )
                    optionRow(
                        title: "Favorites (Tracks & Albums)",
                        subtitle: "Removes hearted status from tracks and albums.",
                        isOn: $options.clearFavorites
                    )
                    optionRow(
                        title: "Manual Playlists",
                        subtitle: "Deletes user-created playlists and their track lists.",
                        isOn: $options.clearManualPlaylists
                    )
                    optionRow(
                        title: "Smart Playlists",
                        subtitle: "Deletes rule-based smart playlists.",
                        isOn: $options.clearSmartPlaylists
                    )
                }

                Section("Online Metadata & Caches") {
                    optionRow(
                        title: "Album Artwork Cache",
                        subtitle: "Deletes cached cover thumbnails on disk (rebuilt on scan).",
                        isOn: $options.clearAlbumArtworkCache
                    )
                    optionRow(
                        title: "Artist Photo Cache",
                        subtitle: "Deletes downloaded artist portraits on disk.",
                        isOn: $options.clearArtistPhotoCache
                    )
                    optionRow(
                        title: "Online Album Metadata",
                        subtitle: "Clears release dates, labels, and album summaries.",
                        isOn: $options.clearOnlineAlbumMetadata
                    )
                    optionRow(
                        title: "Artist Bios & Info",
                        subtitle: "Clears biographies, origins, active years, and overrides.",
                        isOn: $options.clearArtistMetadata
                    )
                    optionRow(
                        title: "Cached Lyrics",
                        subtitle: "Clears stored lyrics from tracks so they can be re-fetched.",
                        isOn: $options.clearCachedLyrics
                    )
                }

                Section("App Preferences") {
                    optionRow(
                        title: "EQ & Per-Output Lock",
                        subtitle: "Resets 10-band EQ, preamp, crossfeed, and per-device EQ profiles.",
                        isOn: $options.resetEQAndOutputLockPrefs
                    )
                    optionRow(
                        title: "Spatial & Audio Settings",
                        subtitle: "Resets Spatial mode, HDMI discrete, Bit-Perfect, and gapless prefs.",
                        isOn: $options.resetAudioAndSpatialPrefs
                    )
                }
            }
            .formStyle(.grouped)

            Divider()

            // Footer Actions
            HStack(spacing: 12) {
                Text(footerSummaryText)
                    .font(.system(size: 11))
                    .foregroundStyle(options.clearLibraryIndex ? .orange : .secondary)
                    .lineLimit(1)

                Spacer()

                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(role: .destructive) {
                    applyClear()
                } label: {
                    Text("Clear Selected")
                        .fontWeight(.semibold)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(selectedCount == 0)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .frame(width: 500, height: 560)
        .background(Color(NSColor.windowBackgroundColor))
    }

    private var footerSummaryText: String {
        if selectedCount == 0 {
            return "No items selected"
        }
        let playbackNote = options.clearLibraryIndex
            ? "Playback will stop"
            : "Playback continues"
        return "\(selectedCount) selected · \(playbackNote)"
    }

    private func presetButton(
        title: String,
        target: ClearDatabaseOptions,
        isDestructive: Bool
    ) -> some View {
        let isActive = options == target
        let tint: Color = isDestructive ? .red : themeManager.accentColor.color

        return Button {
            withAnimation(.easeInOut(duration: 0.16)) {
                options = target
            }
        } label: {
            Text(title)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(isActive ? Color.white : (isDestructive ? Color.red : Color.primary))
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(
                    Capsule().fill(
                        isActive
                            ? tint
                            : (isDestructive ? Color.red.opacity(0.10) : Color.primary.opacity(0.07))
                    )
                )
                .overlay(
                    Capsule().stroke(
                        isActive
                            ? tint
                            : (isDestructive ? Color.red.opacity(0.32) : Color.primary.opacity(0.12)),
                        lineWidth: 0.75
                    )
                )
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    private func optionRow(
        title: String,
        subtitle: String,
        isOn: Binding<Bool>
    ) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 12.5, weight: .medium, design: .rounded))
                        .foregroundStyle(.primary)

                    Text(isOn.wrappedValue ? "Cleared" : "Preserved")
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                        .textCase(.uppercase)
                        .tracking(0.3)
                        .foregroundStyle(isOn.wrappedValue ? Color.red : Color.green)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(
                            Capsule().fill((isOn.wrappedValue ? Color.red : Color.green).opacity(0.12))
                        )
                }

                Text(subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 6)

            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }

    private func applyClear() {
        let selectedOptions = options
        if selectedOptions.clearLibraryIndex {
            playbackVM.clearQueueAndStop()
        }
        libraryVM.clearDatabase(options: selectedOptions)
        dismiss()
    }
}

struct InfoButton: View {
    let title: String
    let description: String
    @State private var showingPopover = false
    
    var body: some View {
        Button {
            showingPopover.toggle()
        } label: {
            Image(systemName: "info.circle")
                .foregroundColor(.secondary)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .popover(isPresented: $showingPopover) {
            VStack(alignment: .leading, spacing: 8) {
                Text(title)
                    .font(.headline)
                Text(description)
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding()
            .frame(width: 320)
        }
    }
}

// MARK: - About Feature Card

struct AboutFeatureCard: View {
    let icon: String
    let title: String
    let subtitle: String
    let accent: Color
    
    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(accent.opacity(0.15))
                    .frame(width: 38, height: 38)
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(accent)
            }
            
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(accent.opacity(0.2), lineWidth: 1)
        )
    }
}

// MARK: - Editorial Support & Tip Jar Tab (StoreKit 2 + Direct-Distribution Guard)

private struct SupportSettingsView: View {
    let accent: Color
    @ObservedObject private var tipJar = TipJarManager.shared
    #if !DIRECT_DISTRIBUTION
    @Environment(\.purchase) private var purchaseAction
    #endif
    @State private var totalTracksPlayed: Int = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                // Editorial Story Card
                HStack(alignment: .top, spacing: 18) {
                    if let icon = NSImage(named: "AppIcon") {
                        Image(nsImage: icon)
                            .resizable()
                            .frame(width: 60, height: 60)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .shadow(color: accent.opacity(0.25), radius: 10, y: 4)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .center, spacing: 10) {
                            Text("Independent software, built for the love of sound.")
                                .font(.system(size: 19, weight: .bold, design: .rounded))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)

                            Spacer(minLength: 8)

                            #if !DIRECT_DISTRIBUTION
                            if tipJar.totalTipsCount > 0 {
                                Text("Active Supporter · Backed \(tipJar.totalTipsCount)x")
                                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 3.5)
                                    .background(accent.opacity(0.14), in: Capsule())
                                    .foregroundStyle(accent)
                            }
                            #endif
                        }

                        Text("YM Pro is engineered solo without venture funding, telemetry, or subscriptions — just direct CoreAudio HAL access so your collection sounds the way it was mastered.")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .lineSpacing(3)
                            .fixedSize(horizontal: false, vertical: true)

                        Text("Bit-Perfect mode, Hog Mode, AutoEq, and future updates will always remain completely free. Optional contributions directly fund the annual $99 Apple Developer membership, physical USB DACs for hardware testing, and the time needed to keep improving YM Pro.")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .lineSpacing(3)
                            .fixedSize(horizontal: false, vertical: true)

                        Text("— Yonesh")
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .foregroundStyle(.primary.opacity(0.8))
                            .padding(.top, 2)
                    }
                }
                .padding(18)
                .background(
                    LinearGradient(
                        colors: [accent.opacity(0.11), Color.primary.opacity(0.03)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Color.primary.opacity(0.1), lineWidth: 1)
                )

                // Where Support Goes (3-pillar transparency strip)
                VStack(alignment: .leading, spacing: 10) {
                    Text("WHERE SUPPORT GOES")
                        .font(.system(size: 10.5, weight: .bold, design: .rounded))
                        .tracking(0.8)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 12) {
                        supportPillarCard(
                            icon: "person.badge.shield.checkmark",
                            title: "Apple Developer",
                            subtitle: "$99/yr Store & Notarization"
                        )
                        supportPillarCard(
                            icon: "hifispeaker.2",
                            title: "DAC Hardware",
                            subtitle: "Real USB & Headphone Testing"
                        )
                        supportPillarCard(
                            icon: "chevron.left.forwardslash.chevron.right",
                            title: "Open Source",
                            subtitle: "Ongoing Maintenance"
                        )
                    }
                }

                // Contribution Tiers (App Store StoreKit 2 vs Direct GitHub Sponsors)
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("CONTRIBUTION TIERS")
                            .font(.system(size: 10.5, weight: .bold, design: .rounded))
                            .tracking(0.8)
                            .foregroundStyle(.secondary)
                        Spacer()
                        #if DIRECT_DISTRIBUTION
                        Text("0% platform fees · One-time or monthly via GitHub Sponsors")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                        #else
                        Text("One-time via Mac App Store · No subscription")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                        #endif
                    }

                    if totalTracksPlayed > 0 {
                        Text("You've played \(totalTracksPlayed) tracks in YM Pro")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }

                    LazyVGrid(
                        columns: [
                            GridItem(.flexible(), spacing: 12),
                            GridItem(.flexible(), spacing: 12)
                        ],
                        spacing: 12
                    ) {
                        #if DIRECT_DISTRIBUTION
                        ForEach(TipJarManager.directSponsorTiers) { tier in
                            directSponsorTierCard(tier: tier)
                        }
                        #else
                        ForEach(TipJarManager.tiers) { tier in
                            supportTierCard(tier: tier, isFeatured: tier.id == "com.yonesh.ympro.mac.tip.dac")
                        }
                        #endif
                    }
                }

                #if !DIRECT_DISTRIBUTION
                if let message = tipJar.statusMessage {
                    HStack(spacing: 8) {
                        Image(systemName: tipJar.statusIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .font(.system(size: 12))
                        Text(message)
                            .font(.system(size: 12))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        if tipJar.productsByID.isEmpty && !tipJar.isLoadingProducts {
                            Button("Retry") {
                                Task { await tipJar.loadProducts(force: true) }
                            }
                            .font(.system(size: 11.5, weight: .semibold))
                            .buttonStyle(.link)
                        }
                    }
                    .padding(12)
                    .background(
                        (tipJar.statusIsError ? Color.orange : accent).opacity(0.1),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                    .foregroundStyle(tipJar.statusIsError ? Color.orange : accent)
                }
                #endif

                // Zero-pressure goodwill footer
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Cannot contribute financially right now?")
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                        #if DIRECT_DISTRIBUTION
                        Text("Starring YM Pro on GitHub or sharing your Signal Path card helps more listeners find the project.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        #else
                        Text("Sharing YM Pro with another listener or leaving an honest rating helps the project reach more people.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        #endif
                    }

                    Spacer(minLength: 10)

                    #if DIRECT_DISTRIBUTION
                    Button {
                        NSWorkspace.shared.open(TipJarManager.directRepoURL)
                    } label: {
                        Text("Star on GitHub")
                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        NSWorkspace.shared.open(TipJarManager.directSponsorURL)
                    } label: {
                        Text("Open GitHub Sponsors")
                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(accent)
                    #else
                    Button {
                        if let url = URL(string: "macappstore://apps.apple.com/app/id6804453207?action=write-review") {
                            NSWorkspace.shared.open(url)
                        }
                    } label: {
                        Text("Rate App")
                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered)
                    #endif
                }
                .padding(14)
                .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                )
            }
            .padding(24)
        }
        .task {
            #if DIRECT_DISTRIBUTION
            totalTracksPlayed = await Task.detached(priority: .utility) {
                (try? AppDatabase.shared.fetchTotalPlayCount()) ?? 0
            }.value
            #else
            async let productsLoad: Void = tipJar.loadProducts()
            async let playCountLoad: Int = Task.detached(priority: .utility) {
                (try? AppDatabase.shared.fetchTotalPlayCount()) ?? 0
            }.value

            totalTracksPlayed = await playCountLoad
            _ = await productsLoad
            #endif
        }
    }

    private func supportPillarCard(icon: String, title: String, subtitle: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(accent)
                .frame(width: 28, height: 28)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }

            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    #if DIRECT_DISTRIBUTION
    private func directSponsorTierCard(tier: DirectSponsorTierDescriptor) -> some View {
        tierCardChrome(
            icon: tier.icon,
            title: tier.title,
            subtitle: tier.subtitle,
            isFeatured: tier.isFeatured,
            isEnabled: true
        ) {
            Button {
                NSWorkspace.shared.open(TipJarManager.directSponsorURL)
            } label: {
                Text("Sponsor \(tier.amountLabel)")
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(
                        tier.isFeatured ? accent : Color.primary.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .foregroundStyle(tier.isFeatured ? Color.white : Color.primary)
            }
            .buttonStyle(.plain)
        }
    }
    #else
    private func supportTierCard(tier: TipTierDescriptor, isFeatured: Bool) -> some View {
        let product = tipJar.product(for: tier)
        let isPurchasing = tipJar.purchasingProductID == tier.id

        return tierCardChrome(
            icon: tier.icon,
            title: product?.displayName ?? tier.fallbackTitle,
            subtitle: product?.description ?? tier.fallbackSubtitle,
            isFeatured: isFeatured,
            isEnabled: product != nil
        ) {
            Button {
                Task {
                    await tipJar.purchase(tier, purchaseAction: purchaseAction)
                }
            } label: {
                Group {
                    if isPurchasing {
                        ProgressView()
                            .controlSize(.small)
                    } else if let product {
                        Text("Contribute \(product.displayPrice)")
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                    } else {
                        Text(tipJar.isLoadingProducts ? "Loading…" : "Unavailable")
                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(
                    product != nil
                        ? (isFeatured ? accent : Color.primary.opacity(0.12))
                        : Color.primary.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .foregroundStyle(
                    product != nil
                        ? (isFeatured ? Color.white : Color.primary)
                        : Color.secondary
                )
            }
            .buttonStyle(.plain)
            .disabled(product == nil || tipJar.purchasingProductID != nil)
        }
    }
    #endif

    private func tierCardChrome<ActionButton: View>(
        icon: String,
        title: String,
        subtitle: String,
        isFeatured: Bool,
        isEnabled: Bool,
        @ViewBuilder actionButton: () -> ActionButton
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(isFeatured ? accent : .primary.opacity(0.8))
                    .frame(width: 30, height: 30)
                    .background((isFeatured ? accent : Color.primary).opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                Spacer()

                if isFeatured {
                    Text("Most Chosen")
                        .font(.system(size: 9.5, weight: .bold, design: .rounded))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(accent.opacity(0.16), in: Capsule())
                        .foregroundStyle(accent)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 13.5, weight: .bold, design: .rounded))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: 30, alignment: .topLeading)
            }

            Spacer(minLength: 4)

            actionButton()
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 150, alignment: .topLeading)
        .background(
            isFeatured ? accent.opacity(0.07) : Color.primary.opacity(0.035),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(
                    isFeatured ? accent.opacity(isEnabled ? 0.45 : 0.30) : Color.primary.opacity(0.1),
                    lineWidth: isFeatured ? 1.25 : 1
                )
        )
    }
}
