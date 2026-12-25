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
    @AppStorage("isGaplessEnabled") private var isGaplessEnabled: Bool = true

    @State private var outputDevices: [AudioDevice] = CoreAudioController.shared.getAvailableOutputDevices()
    @State private var isDevicePickerExpanded = false
    @State private var didCopyCard = false
    @State private var copyFeedbackTask: Task<Void, Never>? = nil
    @Environment(\.dismiss) private var dismiss

    var onOpenEqualizer: (() -> Void)? = nil

    private var details: SignalPathDetails {
        SignalPathDetails.from(
            playbackVM: playbackVM,
            replayGainMode: replayGainMode,
            isGaplessEnabled: isGaplessEnabled
        )
    }

    private var qualityAccent: Color {
        guard playbackVM.currentTrack != nil else { return .secondary }
        if details.isMultichannel {
            return playbackVM.activeAudioPlaybackMode == .spatialBinaural
                ? Color(red: 0.56, green: 0.78, blue: 1.0)
                : .cyan
        }
        if playbackVM.currentDownsampleRatio > 1 { return .orange }
        if details.dspActive { return .blue }
        if details.isBitPerfect { return Color(red: 0.78, green: 0.52, blue: 1.0) }
        return .cyan
    }

    private var qualityIcon: String {
        guard playbackVM.currentTrack != nil else { return "waveform" }
        if details.isMultichannel {
            return playbackVM.activeAudioPlaybackMode == .spatialBinaural ? "headphones" : "hifispeaker.2.fill"
        }
        if playbackVM.currentDownsampleRatio > 1 { return "arrow.down.right.circle.fill" }
        if details.dspActive { return "slider.horizontal.3" }
        if details.isBitPerfect { return "sparkles" }
        return "checkmark.seal.fill"
    }

    private var dspActive: Bool {
        details.dspEngineActive
    }

    var body: some View {
        let info = details
        VStack(alignment: .leading, spacing: 12) {
            qualityHeader(info)

            Divider()
                .opacity(0.35)

            // ── Pipeline Stages (Track → Decoder → Resampler → DSP Tree → Output → Device) ──
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    signalStageNode(
                        icon: "music.note",
                        title: "Track",
                        accent: playbackVM.currentTrack != nil ? Color(red: 0.78, green: 0.52, blue: 1.0) : .secondary,
                        badge: playbackVM.currentTrack == nil ? nil : (info.isAtmosJOC ? "ATMOS" : (info.isMultichannel ? info.channelLayout : (info.isHiRes ? "HI-RES" : "LOSSLESS"))),
                        lines: playbackVM.currentTrack != nil
                            ? [info.trackDetail, info.gaplessLabel]
                            : [info.trackDetail],
                        showArrowAfter: true
                    )

                    signalStageNode(
                        icon: "cpu",
                        title: "Decoder",
                        accent: playbackVM.currentTrack != nil ? Color(red: 0.65, green: 0.55, blue: 1.0) : .secondary,
                        badge: nil,
                        lines: [info.decoderName],
                        showArrowAfter: true
                    )

                    signalStageNode(
                        icon: "waveform.path",
                        title: "Resampler",
                        accent: playbackVM.currentDownsampleRatio > 1 ? .orange : (playbackVM.currentSampleRate > 0 ? .cyan : .secondary),
                        badge: info.ratioBadge,
                        lines: [info.resamplerLabel],
                        showArrowAfter: true
                    )

                    dspStageTree(info)

                    signalStageNode(
                        icon: "dot.radiowaves.left.and.right",
                        title: "Output",
                        accent: info.isHogMode ? .orange : .cyan,
                        badge: info.isMultichannel
                            ? (playbackVM.activeAudioPlaybackMode == .discreteSurround ? (info.channelLayout ?? "LPCM") : "STEREO")
                            : (info.isHogMode ? "EXCLUSIVE" : "SHARED HAL"),
                        lines: [
                            info.outputModeLabel,
                            info.outputFormatLabel,
                            info.latencyLabel == "–" ? nil : "Latency: \(info.latencyLabel)"
                        ].compactMap { $0 },
                        showArrowAfter: true
                    )

                    signalStageNode(
                        icon: "hifispeaker.2.fill",
                        title: "Output Device",
                        accent: info.isHogMode ? .orange : Color(red: 0.78, green: 0.52, blue: 1.0),
                        badge: info.transportLabel,
                        lines: [info.deviceName],
                        showArrowAfter: false
                    )
                }
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 280)

            Divider()
                .opacity(0.35)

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

                if dspActive || info.isMultichannel {
                    HStack(spacing: 6) {
                        Image(systemName: "info.circle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(info.isMultichannel ? .cyan : .blue)
                        Text(info.isMultichannel
                             ? "Bit-Perfect & Hog Mode are bypassed during multichannel spatial playback."
                             : "Bit-Perfect & Hog Mode are disabled while EQ or Crossfeed is active.")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(10)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            // ── Master Spatial Audio Toggle & Collapsible Controls ────────
            SpatialAudioControlsSection(vm: playbackVM, isCompact: true, initiallyExpanded: false)
        }
        .padding(16)
        .frame(width: 392)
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

    private func qualityHeader(_ info: SignalPathDetails) -> some View {
        let accent = qualityAccent
        return HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(accent.opacity(0.18))
                    .frame(width: 36, height: 36)
                Circle()
                    .stroke(accent.opacity(0.55), lineWidth: 1)
                    .frame(width: 36, height: 36)
                Image(systemName: qualityIcon)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(accent)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(info.qualityTitle)
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundStyle(.primary)
                Text(info.qualitySubtitle)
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

    private func signalStageNode(
        icon: String,
        title: String,
        accent: Color,
        badge: String?,
        lines: [String],
        showArrowAfter: Bool
    ) -> some View {
        HStack(alignment: .top, spacing: 11) {
            VStack(spacing: 0) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(accent.opacity(0.16))
                        .frame(width: 24, height: 24)
                    Image(systemName: icon)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(accent)
                }

                if showArrowAfter {
                    arrowConnector(height: 18)
                }
            }
            .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .foregroundStyle(.primary)

                    if let badge, !badge.isEmpty {
                        Text(badge)
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(accent.opacity(0.14), in: Capsule())
                    }

                    Spacer(minLength: 0)
                }

                ForEach(Array(lines.enumerated()), id: \.offset) { idx, line in
                    Text(line)
                        .font(.system(size: 11, weight: idx == 0 ? .medium : .regular, design: .monospaced))
                        .foregroundStyle(idx == 0 ? Color.primary.opacity(0.90) : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.bottom, showArrowAfter ? 8 : 2)
        }
    }

    private func dspStageTree(_ info: SignalPathDetails) -> some View {
        let accent: Color = info.dspActive ? .blue : .secondary
        return HStack(alignment: .top, spacing: 11) {
            VStack(spacing: 0) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(accent.opacity(0.16))
                        .frame(width: 24, height: 24)
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(accent)
                }

                // Continuous vertical rail spanning the DSP sub-parameters ending in a directional arrow
                Rectangle()
                    .fill(Color.primary.opacity(0.22))
                    .frame(width: 1.5)
                    .frame(maxHeight: .infinity)
                    .padding(.vertical, 2)

                Image(systemName: "arrowtriangle.down.fill")
                    .font(.system(size: 6.5))
                    .foregroundStyle(Color.primary.opacity(0.38))
                    .padding(.bottom, 2)
            }
            .frame(width: 24)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(info.isMultichannel ? "Renderer" : "DSP")
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .foregroundStyle(.primary)

                    Text(info.isMultichannel ? (info.dspActive ? "SPATIAL" : "DOWNMIX") : (info.dspActive ? "FLOAT32" : "BYPASS"))
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(accent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(accent.opacity(0.14), in: Capsule())

                    Spacer(minLength: 4)

                    if !info.isMultichannel {
                        Button("Studio…") {
                            dismiss()
                            if let onOpenEqualizer {
                                onOpenEqualizer()
                            } else {
                                NotificationCenter.default.post(name: .openEqualizerStudio, object: nil)
                            }
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color.accentColor)
                    }
                }

                Text(info.dspFormatLabel)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.primary.opacity(0.9))

                dspSubParam("Equalizer", value: info.equalizerDetail)
                dspSubParam("Crossfeed", value: info.crossfeedDetail)
                dspSubParam("ReplayGain", value: info.replayGainDetail)
                dspSubParam("Volume Control", value: info.volumeDetail)
                dspSubParam("Buffers", value: info.buffersLabel)
            }
            .padding(.bottom, 8)
        }
    }

    private func dspSubParam(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 10, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 11, weight: .regular, design: .monospaced))
                .foregroundStyle(.primary.opacity(0.92))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func arrowConnector(height: CGFloat) -> some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(Color.primary.opacity(0.22))
                .frame(width: 1.5, height: max(6, height - 6))
            Image(systemName: "arrowtriangle.down.fill")
                .font(.system(size: 6.5))
                .foregroundStyle(Color.primary.opacity(0.38))
        }
        .padding(.top, 2)
    }
}
