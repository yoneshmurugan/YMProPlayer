// SignalPathPopoverView.swift
// ytsplayer
//
// Live audiophile signal path inspector popover with quick output device switcher
// and Bit-Perfect / Hog Mode controls.

import SwiftUI
import CoreAudio

struct SignalPathPopoverView: View {
    @ObservedObject var playbackVM: PlaybackViewModel
    @AppStorage("outputDeviceUID") private var selectedDeviceUID: String = ""
    @AppStorage("replayGainMode") private var replayGainMode: String = "off"

    @State private var outputDevices: [AudioDevice] = CoreAudioController.shared.getAvailableOutputDevices()
    @State private var isDevicePickerExpanded = false
    @State private var didCopyCard = false
    @State private var copyFeedbackTask: Task<Void, Never>? = nil
    @Environment(\.dismiss) private var dismiss

    var onOpenEqualizer: (() -> Void)? = nil

    private enum SignalQuality {
        case idle
        case losslessBitPerfect
        case lossless
        case enhanced
        case downsampled

        var title: String {
            switch self {
            case .idle: return "Signal Path Idle"
            case .losslessBitPerfect: return "Lossless · Bit-Perfect"
            case .lossless: return "Lossless Signal Path"
            case .enhanced: return "Enhanced (DSP Active)"
            case .downsampled: return "Downsampled Output"
            }
        }

        var subtitle: String {
            switch self {
            case .idle: return "Play a track to inspect live audio routing"
            case .losslessBitPerfect: return "1:1 direct stream to DAC with zero software alteration"
            case .lossless: return "Bit-accurate decoding with clean system mixer routing"
            case .enhanced: return "Real-time 32-bit float DSP processing applied"
            case .downsampled: return "Integer sample rate division to match DAC capability"
            }
        }

        var color: Color {
            switch self {
            case .idle: return .secondary
            case .losslessBitPerfect: return Color(red: 0.78, green: 0.52, blue: 1.0)
            case .lossless: return .cyan
            case .enhanced: return .blue
            case .downsampled: return .orange
            }
        }

        var icon: String {
            switch self {
            case .idle: return "waveform"
            case .losslessBitPerfect: return "sparkles"
            case .lossless: return "checkmark.seal.fill"
            case .enhanced: return "slider.horizontal.3"
            case .downsampled: return "arrow.down.right.circle.fill"
            }
        }
    }

    private var overallQuality: SignalQuality {
        guard playbackVM.currentTrack != nil else { return .idle }
        if playbackVM.currentDownsampleRatio > 1 { return .downsampled }
        if playbackVM.eqEnabled || playbackVM.crossfeedEnabled || playbackVM.activeReplayGainDB != nil {
            return .enhanced
        }
        if playbackVM.isBitPerfect {
            return .losslessBitPerfect
        }
        if playbackVM.usesSoftwareVolume && playbackVM.volume < 0.999 {
            return .enhanced
        }
        return .lossless
    }

    private var dspActive: Bool {
        playbackVM.eqEnabled || playbackVM.crossfeedEnabled
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            qualityHeader

            Divider()
                .opacity(0.4)

            // ── Pipeline Stages ────────────────────────────────────────────
            VStack(alignment: .leading, spacing: 0) {
                stageRow(
                    icon: "music.note",
                    title: "Source Format",
                    detail: sourceFormatDetail,
                    badge: sourceFormatBadge,
                    accent: playbackVM.currentTrack != nil ? .purple : .secondary,
                    isLast: false
                )

                stageRow(
                    icon: "gauge.with.dots.needle.67percent",
                    title: "ReplayGain",
                    detail: replayGainDetail,
                    badge: replayGainBadge,
                    accent: playbackVM.activeReplayGainDB != nil ? .blue : .secondary,
                    isLast: false
                )

                stageRow(
                    icon: "dial.max",
                    title: "EQ & Preamp / Crossfeed",
                    detail: dspDetail,
                    badge: dspBadge,
                    accent: dspActive ? .blue : .secondary,
                    actionLabel: "Studio…",
                    action: {
                        dismiss()
                        if let onOpenEqualizer {
                            onOpenEqualizer()
                        } else {
                            NotificationCenter.default.post(name: .openEqualizerStudio, object: nil)
                        }
                    },
                    isLast: false
                )

                stageRow(
                    icon: "waveform.path",
                    title: "Sample Rate Conversion",
                    detail: sampleRateDetail,
                    badge: sampleRateBadge,
                    accent: playbackVM.currentDownsampleRatio > 1 ? .orange : (playbackVM.currentSampleRate > 0 ? .cyan : .secondary),
                    isLast: false
                )

                stageRow(
                    icon: playbackVM.isVolumeControlLocked ? "lock.fill" : "speaker.wave.2.fill",
                    title: "Volume Control",
                    detail: volumeDetail,
                    badge: volumeBadge,
                    accent: playbackVM.isBitPerfect ? Color(red: 0.78, green: 0.52, blue: 1.0) : (playbackVM.usesSoftwareVolume && playbackVM.volume < 0.999 ? .blue : .cyan),
                    isLast: false
                )

                stageRow(
                    icon: "hifispeaker.2.fill",
                    title: "CoreAudio HAL Output",
                    detail: playbackVM.currentDeviceName,
                    badge: playbackVM.isHogMode ? "Hog Exclusive" : "Shared HAL",
                    accent: playbackVM.isHogMode ? .orange : .purple,
                    isLast: true
                )
            }

            Divider()
                .opacity(0.4)

            // ── Quick Output Device Switcher ──────────────────────────────
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Output Device", systemImage: "speaker.badge.exclamationmark")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(action: {
                        outputDevices = CoreAudioController.shared.getAvailableOutputDevices()
                    }) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Refresh Output Devices")
                }

                Picker("", selection: $selectedDeviceUID) {
                    let activeName = playbackVM.currentDeviceName
                    Text("System Default (\(activeName))").tag("")
                    Divider()
                    ForEach(outputDevices) { device in
                        Text(device.name).tag(device.uid)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity)
                .onChange(of: selectedDeviceUID) { newUID in
                    if newUID.isEmpty || newUID == "system_default" {
                        playbackVM.halEngine.resetToSystemDefault()
                    } else if let dev = outputDevices.first(where: { $0.uid == newUID }) {
                        playbackVM.halEngine.setOutputDevice(to: dev.id, isManualOverride: true)
                    }
                }
            }

            // ── Bit-Perfect & Hog Mode Toggles ────────────────────────────
            VStack(spacing: 8) {
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Bit-Perfect Mode")
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                        Text("Bypass software volume for 1:1 DAC output")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { playbackVM.isBitPerfect },
                        set: { playbackVM.isBitPerfect = $0 }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(dspActive)
                }

                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Hog Mode (Exclusive)")
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                        Text("Lock CoreAudio hardware exclusively for YM Pro")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { playbackVM.isHogMode },
                        set: { playbackVM.setHogMode($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(dspActive)
                }

                if dspActive {
                    HStack(spacing: 6) {
                        Image(systemName: "info.circle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.blue)
                        Text("Bit-Perfect & Hog Mode are disabled while EQ or Crossfeed is active.")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(10)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .padding(16)
        .frame(width: 360)
        .onAppear {
            outputDevices = CoreAudioController.shared.getAvailableOutputDevices()
        }
        .onDisappear {
            copyFeedbackTask?.cancel()
            copyFeedbackTask = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: .audioDeviceDidChange)) { _ in
            outputDevices = CoreAudioController.shared.getAvailableOutputDevices()
        }
    }

    // MARK: - Subviews

    private var qualityHeader: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(overallQuality.color.opacity(0.18))
                    .frame(width: 38, height: 38)
                Circle()
                    .stroke(overallQuality.color.opacity(0.55), lineWidth: 1)
                    .frame(width: 38, height: 38)
                Image(systemName: overallQuality.icon)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(overallQuality.color)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(overallQuality.title)
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundStyle(.primary)
                Text(overallQuality.subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 4)

            shareCardMenu
        }
    }

    private var shareCardMenu: some View {
        Menu {
            Button {
                if SignalPathCardExporter.copyToPasteboard(playbackVM: playbackVM) {
                    showCopiedFeedback()
                }
            } label: {
                Label("Copy Setup Image", systemImage: "doc.on.doc")
            }

            Button {
                _ = SignalPathCardExporter.saveToFile(playbackVM: playbackVM)
            } label: {
                Label("Save Setup Image…", systemImage: "square.and.arrow.down")
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: didCopyCard ? "checkmark" : "square.and.arrow.up")
                    .font(.system(size: 10.5, weight: .semibold))
                Text(didCopyCard ? "Copied" : "Share Card")
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
            }
            .foregroundStyle(didCopyCard ? Color.green : Color.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                (didCopyCard ? Color.green : Color.primary).opacity(didCopyCard ? 0.14 : 0.06),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .stroke((didCopyCard ? Color.green : Color.primary).opacity(didCopyCard ? 0.35 : 0.10), lineWidth: 0.75)
            )
            .contentShape(Capsule())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Share Signal Path Setup Card")
    }

    private func showCopiedFeedback() {
        copyFeedbackTask?.cancel()
        withAnimation(.easeInOut(duration: 0.15)) {
            didCopyCard = true
        }
        copyFeedbackTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                didCopyCard = false
            }
        }
    }

    private func stageRow(
        icon: String,
        title: String,
        detail: String,
        badge: String?,
        accent: Color,
        actionLabel: String? = nil,
        action: (() -> Void)? = nil,
        isLast: Bool
    ) -> some View {
        HStack(alignment: .top, spacing: 10) {
            // Vertical pipeline rail
            VStack(spacing: 0) {
                ZStack {
                    Circle()
                        .fill(accent.opacity(0.2))
                        .frame(width: 24, height: 24)
                    Image(systemName: icon)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(accent)
                }

                if !isLast {
                    Rectangle()
                        .fill(
                            LinearGradient(
                                colors: [accent.opacity(0.45), Color.primary.opacity(0.12)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .frame(width: 1.5, height: 22)
                }
            }
            .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)

                    Spacer(minLength: 4)

                    if let actionLabel, let action {
                        Button(actionLabel, action: action)
                            .buttonStyle(.plain)
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color.accentColor)
                    }

                    if let badge, !badge.isEmpty {
                        Text(badge)
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(accent.opacity(0.14), in: Capsule())
                    }
                }

                Text(detail)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.top, 1)
        }
    }

    // MARK: - Stage Strings

    private var sourceFormatDetail: String {
        guard let track = playbackVM.currentTrack else { return "No track playing" }
        let ext = (track.filePath as NSString).pathExtension.uppercased()
        let rate = formatSampleRate(Double(track.sampleRate))
        let depth = track.bitDepth > 0 ? "\(track.bitDepth)-bit" : ""
        let ch = track.channels == 2 ? "Stereo" : "\(track.channels)ch"
        return [ext.isEmpty ? "AUDIO" : ext, rate, depth, ch]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    private var sourceFormatBadge: String? {
        guard let track = playbackVM.currentTrack else { return nil }
        return track.bitDepth >= 24 || track.sampleRate >= 96000 ? "HI-RES" : "LOSSLESS"
    }

    private var replayGainDetail: String {
        if let db = playbackVM.activeReplayGainDB {
            let modeLabel = replayGainMode == "album" ? "Album Gain" : "Track Gain"
            return "\(modeLabel) (\(String(format: "%+.2f dB", db)))"
        }
        return replayGainMode == "off" ? "Off (Bit-Transparent)" : "No ReplayGain Tag"
    }

    private var replayGainBadge: String? {
        playbackVM.activeReplayGainDB != nil ? "ACTIVE" : "BYPASS"
    }

    private var dspDetail: String {
        var parts: [String] = []
        if playbackVM.eqEnabled {
            let preampStr = abs(playbackVM.eqPreampDB) >= 0.05
                ? String(format: " %+.1f dB", playbackVM.eqPreampDB)
                : ""
            parts.append("EQ: \(playbackVM.activeEQPresetName)\(preampStr)")
        }
        if playbackVM.crossfeedEnabled {
            parts.append("Bauer Crossfeed")
        }
        return parts.isEmpty ? "Bypassed (Bit-Transparent)" : parts.joined(separator: " · ")
    }

    private var dspBadge: String? {
        dspActive ? "32-BIT FLOAT" : "BYPASS"
    }

    private var sampleRateDetail: String {
        guard playbackVM.currentSampleRate > 0 else { return "Waiting for stream" }
        let sourceRate = Double(playbackVM.currentSampleRate)
        let hwRate = playbackVM.currentHardwareSampleRate > 0 ? playbackVM.currentHardwareSampleRate : sourceRate
        if playbackVM.currentDownsampleRatio > 1 {
            return "\(formatSampleRate(sourceRate)) → \(formatSampleRate(hwRate))"
        }
        return "Native \(formatSampleRate(hwRate)) (No Resampling)"
    }

    private var sampleRateBadge: String? {
        guard playbackVM.currentSampleRate > 0 else { return nil }
        return playbackVM.currentDownsampleRatio > 1 ? "\(playbackVM.currentDownsampleRatio):1" : "1:1"
    }

    private var volumeDetail: String {
        let pct = Int((playbackVM.volume * 100).rounded())
        if playbackVM.isBitPerfect {
            if playbackVM.hasHardwareVolume && !playbackVM.isHogMode {
                return "Hardware DAC Volume (\(pct)%)"
            }
            return "Fixed 100% (Bit-Perfect Bypass)"
        }
        if playbackVM.usesSoftwareVolume {
            return "Software Gain (\(pct)%)"
        }
        return "Hardware Volume (\(pct)%)"
    }

    private var volumeBadge: String? {
        if playbackVM.isBitPerfect && (!playbackVM.hasHardwareVolume || playbackVM.isHogMode) {
            return "FIXED"
        }
        return playbackVM.usesSoftwareVolume ? "SW" : "HW"
    }

    private func formatSampleRate(_ hz: Double) -> String {
        SignalPathFormatting.formatSampleRate(hz)
    }
}
