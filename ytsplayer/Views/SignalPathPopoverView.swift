// SignalPathPopoverView.swift
// ytsplayer
//
// Pro-studio live audiophile signal path inspector popover with schematic chain,
// tabular telemetry, output device switcher, and quick mode pills.

import SwiftUI
import CoreAudio

struct SignalPathPopoverView: View {
    @ObservedObject var playbackVM: PlaybackViewModel
    @AppStorage("outputDeviceUID") private var selectedDeviceUID: String = ""
    @AppStorage("replayGainMode") private var replayGainMode: String = "off"
    @AppStorage("isGaplessEnabled") private var isGaplessEnabled: Bool = true

    @State private var outputDevices: [AudioDevice] = CoreAudioController.shared.getAvailableOutputDevices()
    @State private var isSpatialDrawerExpanded = false
    @State private var didCopyCard = false
    @State private var copyFeedbackTask: Task<Void, Never>? = nil
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    var onOpenEqualizer: (() -> Void)? = nil

    private var details: SignalPathDetails {
        SignalPathDetails.from(
            playbackVM: playbackVM,
            replayGainMode: replayGainMode,
            isGaplessEnabled: isGaplessEnabled
        )
    }

    private var surfaceCardFill: Color {
        colorScheme == .light ? Color.black.opacity(0.035) : Color.white.opacity(0.035)
    }

    private var surfaceCardStroke: Color {
        colorScheme == .light ? Color.black.opacity(0.10) : Color.white.opacity(0.09)
    }

    private var hairlineColor: Color {
        colorScheme == .light ? Color.black.opacity(0.08) : Color.white.opacity(0.07)
    }

    private var spatialAccent: Color {
        ThemePalette.accentHighlightPurple(for: colorScheme)
    }

    private var lockGreen: Color {
        colorScheme == .light
            ? Color(red: 0.08, green: 0.56, blue: 0.30)
            : Color(red: 0.27, green: 0.84, blue: 0.50)
    }

    private var hogAmber: Color {
        colorScheme == .light
            ? Color(red: 0.78, green: 0.44, blue: 0.0)
            : Color(red: 0.96, green: 0.66, blue: 0.22)
    }

    private var isSpatialPillActive: Bool {
        playbackVM.isSpatialAudioEnabled || playbackVM.isSpatialActive || playbackVM.isAppleAtmosActive
    }

    var body: some View {
        let info = details
        VStack(alignment: .leading, spacing: 12) {
            // ── Title Header ─────────────────────────────────────────────
            HStack(alignment: .center) {
                Text("Audio Signal Path")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                Spacer()
                if playbackVM.currentTrack != nil, !info.isMultichannel {
                    Button {
                        dismiss()
                        if let onOpenEqualizer {
                            onOpenEqualizer()
                        } else {
                            NotificationCenter.default.post(name: .openEqualizerStudio, object: nil)
                        }
                    } label: {
                        Text("EQ Studio")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Open 10-Band Parametric EQ Studio")
                }
            }

            // ── Top Telemetry & Node Schematic Card ─────────────────────
            schematicSummaryCard(info)

            // ── Tight Monospaced Key-Value Spec Rows ────────────────────
            VStack(spacing: 0) {
                specRow("FORMAT", value: formatValue(info))
                rowDivider
                specRow("DECODER", value: decoderValue(info))
                rowDivider
                specRow("RESAMPLER", value: resamplerValue(info))
                rowDivider
                specRow("PROCESSING", value: processingValue(info))
                rowDivider
                specRow("BUFFER", value: bufferValue(info))
            }

            rowDivider

            // ── Output Device Row ────────────────────────────────────────
            HStack(spacing: 8) {
                Text("OUTPUT")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .tracking(0.4)
                    .foregroundStyle(.secondary)

                Spacer(minLength: 8)

                Picker("", selection: $selectedDeviceUID) {
                    let activeName = playbackVM.currentDeviceName
                    Text(activeName.isEmpty ? "System Default" : activeName).tag("")
                    Divider()
                    ForEach(outputDevices) { device in
                        Text(device.name).tag(device.uid)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .frame(maxWidth: 210)
                .onChange(of: selectedDeviceUID) { _, newUID in
                    if newUID.isEmpty || newUID == "system_default" {
                        playbackVM.halEngine.resetToSystemDefault()
                    } else if let dev = outputDevices.first(where: { $0.uid == newUID }) {
                        playbackVM.halEngine.setOutputDevice(to: dev.id, isManualOverride: true)
                    }
                }

                Button {
                    outputDevices = CoreAudioController.shared.getAvailableOutputDevices()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(surfaceCardFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(surfaceCardStroke, lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .help("Refresh Output Devices")
            }

            // ── 3 Horizontal Mode Toggle Pills ──────────────────────────
            HStack(spacing: 7) {
                modePill(
                    title: "BIT-PERFECT",
                    isActive: playbackVM.isBitPerfect,
                    activeColor: lockGreen,
                    help: "Bypass software volume & DSP for 1:1 DAC output"
                ) {
                    playbackVM.isBitPerfect.toggle()
                }

                modePill(
                    title: "HOG MODE",
                    isActive: playbackVM.isHogMode,
                    activeColor: hogAmber,
                    help: "Lock CoreAudio hardware exclusively for YM Pro"
                ) {
                    playbackVM.setHogMode(!playbackVM.isHogMode)
                }

                modePill(
                    title: "SPATIAL",
                    isActive: isSpatialPillActive,
                    activeColor: spatialAccent,
                    help: "Toggle binaural spatial rendering for multichannel tracks"
                ) {
                    let next = !playbackVM.isSpatialAudioEnabled
                    playbackVM.setSpatialAudioEnabled(next)
                    if !next {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            isSpatialDrawerExpanded = false
                        }
                    }
                }
            }

            rowDivider

            // ── Expandable Spatial Footer ───────────────────────────────
            spatialFooterSection
        }
        .padding(16)
        .frame(width: 416)
        .background(
            colorScheme == .light
                ? Color(NSColor.windowBackgroundColor)
                : Color(red: 0.10, green: 0.10, blue: 0.125)
        )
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

    // MARK: - Top Summary & Schematic Card

    private func schematicSummaryCard(_ info: SignalPathDetails) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(primarySampleRateText(info))
                        .font(.system(size: 14, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.primary)

                    if let bitText = primaryBitDepthText(info) {
                        Text(bitText)
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }

                    Text(primaryChannelText(info))
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(.primary.opacity(0.82))
                }
                .lineLimit(1)

                Spacer(minLength: 4)

                clockStatusIndicator(info)

                shareCardMenu
            }

            schematicNodeChain(info)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .background(surfaceCardFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(surfaceCardStroke, lineWidth: 0.9)
        )
    }

    private func clockStatusIndicator(_ info: SignalPathDetails) -> some View {
        let isIdle = playbackVM.currentTrack == nil && playbackVM.currentHardwareSampleRate <= 0
        let isResampling = !isIdle && (playbackVM.currentDownsampleRatio > 1 || (info.ratioBadge != nil && info.ratioBadge != "1:1"))
        let dotColor: Color = isIdle ? .secondary.opacity(0.45) : (isResampling ? hogAmber : lockGreen)
        let label: String = isIdle ? "STANDBY" : (isResampling ? "RESAMPLED" : "CLOCK LOCK")

        return HStack(spacing: 4.5) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
            Text(label)
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .tracking(0.35)
                .foregroundStyle(isIdle ? Color.secondary.opacity(0.7) : Color.primary.opacity(0.78))
                .lineLimit(1)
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
            HStack(spacing: 3) {
                Text(didCopyCard ? "COPIED" : "PNG")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                Image(systemName: didCopyCard ? "checkmark" : "arrow.up.right")
                    .font(.system(size: 8.5, weight: .semibold))
            }
            .foregroundStyle(didCopyCard ? lockGreen : Color.primary.opacity(0.78))
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(
                didCopyCard ? lockGreen.opacity(0.12) : surfaceCardFill,
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .stroke(didCopyCard ? lockGreen.opacity(0.35) : surfaceCardStroke, lineWidth: 0.75)
            )
            .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Export Audio Signal Path as PNG")
    }

    private func schematicNodeChain(_ info: SignalPathDetails) -> some View {
        let isIdle = playbackVM.currentTrack == nil
        let nodes: [(label: String, active: Bool, dashed: Bool, accent: Color?)] = [
            (codecNodeLabel(info), !isIdle, isIdle, nil),
            (ratioNodeLabel(info), !isIdle, isIdle, nil),
            (pipelineNodeLabel(info), !isIdle, isIdle, info.isMultichannel ? spatialAccent : (info.isBitPerfect ? lockGreen : nil)),
            (eqNodeLabel(info), !info.isMultichannel && (playbackVM.eqEnabled || playbackVM.crossfeedEnabled), info.isMultichannel || (!playbackVM.eqEnabled && !playbackVM.crossfeedEnabled), nil),
            (outputShortLabel(info), playbackVM.currentHardwareSampleRate > 0 || !isIdle, isIdle && playbackVM.currentHardwareSampleRate <= 0, nil)
        ]

        return HStack(spacing: 0) {
            ForEach(Array(nodes.enumerated()), id: \.offset) { idx, node in
                schematicNode(
                    node.label,
                    isActive: node.active,
                    isDashed: node.dashed,
                    accent: node.accent
                )
                if idx < nodes.count - 1 {
                    Rectangle()
                        .fill(hairlineColor.opacity(1.8))
                        .frame(height: 1)
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func schematicNode(_ text: String, isActive: Bool, isDashed: Bool, accent: Color?) -> some View {
        let borderColor: Color = {
            if isDashed {
                return colorScheme == .light ? Color.black.opacity(0.18) : Color.white.opacity(0.18)
            }
            if let accent {
                return accent.opacity(0.45)
            }
            return colorScheme == .light ? Color.black.opacity(0.24) : Color.white.opacity(0.26)
        }()

        let fillColor: Color = {
            if isDashed { return .clear }
            if let accent { return accent.opacity(0.10) }
            return colorScheme == .light ? Color.black.opacity(0.04) : Color.white.opacity(0.045)
        }()

        return Text(text)
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .tracking(0.2)
            .foregroundStyle(isDashed ? Color.secondary.opacity(0.65) : Color.primary.opacity(isActive ? 0.90 : 0.65))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: true)
            .padding(.horizontal, 7.5)
            .padding(.vertical, 4)
            .background(fillColor, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay {
                if isDashed {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(borderColor, style: StrokeStyle(lineWidth: 0.9, dash: [2.5, 2]))
                } else {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: 0.9)
                }
            }
    }

    // MARK: - Spec Table & Controls

    private var rowDivider: some View {
        Rectangle()
            .fill(hairlineColor)
            .frame(height: 0.75)
    }

    private func specRow(_ key: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(key)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .tracking(0.45)
                .foregroundStyle(.secondary.opacity(0.85))
                .fixedSize()

            Spacer(minLength: 8)

            Text(value)
                .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                .foregroundStyle(.primary.opacity(0.90))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.vertical, 6.5)
    }

    private func modePill(
        title: String,
        isActive: Bool,
        activeColor: Color,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5.5) {
                Circle()
                    .fill(isActive ? activeColor : Color.secondary.opacity(0.45))
                    .frame(width: 5.5, height: 5.5)
                Text(title)
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .tracking(0.35)
                    .foregroundStyle(isActive ? Color.primary : Color.secondary.opacity(0.80))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 29)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isActive ? activeColor.opacity(colorScheme == .light ? 0.12 : 0.14) : surfaceCardFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(
                        isActive ? activeColor.opacity(colorScheme == .light ? 0.42 : 0.36) : surfaceCardStroke,
                        lineWidth: 0.85
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help(help)
    }

    // MARK: - Expandable Spatial Footer

    private var spatialFooterSummary: String {
        let shortMode: String = {
            switch playbackVM.spatialMode {
            case .off: return "Off"
            case .default: return "Default"
            case .movie: return "Movie"
            case .dryStudio: return "Dry Studio"
            }
        }()
        if playbackVM.useAppleAtmosDecoder || playbackVM.isAppleAtmosActive {
            return "Spatial: \(shortMode) · System Atmos (Beta)"
        }
        return "Spatial: \(shortMode)"
    }

    private var spatialFooterSection: some View {
        VStack(alignment: .leading, spacing: isSpatialDrawerExpanded ? 10 : 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    isSpatialDrawerExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Text(spatialFooterSummary)
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Image(systemName: isSpatialDrawerExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.tertiary)

                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)

            if isSpatialDrawerExpanded {
                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 6) {
                        Text("RENDERER")
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .tracking(0.35)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            playbackVM.playSpatialChannelCheckAudio()
                        } label: {
                            HStack(spacing: 3.5) {
                                Image(systemName: "play.fill")
                                    .font(.system(size: 8))
                                Text("Test 5.1")
                                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            }
                            .foregroundStyle(spatialAccent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(spatialAccent.opacity(0.12), in: Capsule())
                            .overlay(Capsule().strokeBorder(spatialAccent.opacity(0.30), lineWidth: 0.7))
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        .help("Play YM Pro 5.1 Channel Check (E-AC-3)")
                    }

                    Picker("", selection: $playbackVM.spatialMode) {
                        ForEach([SpatialAudioMode.off, .default, .dryStudio, .movie], id: \.self) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, alignment: .leading)

                    HStack(spacing: 10) {
                        Text("TRIM")
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .tracking(0.35)
                            .foregroundStyle(.secondary)
                        Picker("", selection: $playbackVM.spatialGainTrim) {
                            ForEach(SpatialGainTrim.allCases, id: \.self) { trim in
                                Text(trim.displayName).tag(trim)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                    }

                    Toggle(isOn: $playbackVM.hdmiDiscreteSurroundEnabled) {
                        Text("Discrete HDMI 5.1/7.1 LPCM")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .toggleStyle(.switch)
                    .controlSize(.mini)

                    Toggle(isOn: $playbackVM.useAppleAtmosDecoder) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("System Spatial Engine (Beta)")
                                .font(.system(size: 11, weight: .medium))
                            Text("Atmos JOC tracks only; Renderer Mode still applies to 5.1/7.1.")
                                .font(.system(size: 9.5))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                }
                .padding(10)
                .background(surfaceCardFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(surfaceCardStroke, lineWidth: 0.75))
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    // MARK: - Formatting Helpers

    private func primarySampleRateText(_ info: SignalPathDetails) -> String {
        let hz = playbackVM.currentTrack != nil
            ? Double(playbackVM.activeSampleRateValue > 0 ? playbackVM.activeSampleRateValue : playbackVM.currentSampleRate)
            : playbackVM.currentHardwareSampleRate
        guard hz > 0 else { return "Standby" }
        return String(format: "%.1f kHz", hz / 1000.0)
    }

    private func primaryBitDepthText(_ info: SignalPathDetails) -> String? {
        guard let track = playbackVM.currentTrack else { return nil }
        let depth = playbackVM.currentBitDepth > 0 ? playbackVM.currentBitDepth : track.bitDepth
        return depth > 0 ? "\(depth)-BIT" : nil
    }

    private func primaryChannelText(_ info: SignalPathDetails) -> String {
        guard let track = playbackVM.currentTrack else { return "2.0 CH" }
        if info.isMultichannel, let layout = info.channelLayout, !layout.isEmpty {
            return "\(layout) CH"
        }
        return track.channels == 2 ? "2.0 CH" : "\(track.channels) CH"
    }

    private func codecNodeLabel(_ info: SignalPathDetails) -> String {
        guard let track = playbackVM.currentTrack else { return "IDLE" }
        if let codec = track.codecName?.trimmingCharacters(in: .whitespacesAndNewlines), !codec.isEmpty {
            return codec.uppercased()
        }
        let ext = (track.filePath as NSString).pathExtension.uppercased()
        return ext.isEmpty ? "PCM" : ext
    }

    private func ratioNodeLabel(_ info: SignalPathDetails) -> String {
        guard playbackVM.currentTrack != nil else { return "–" }
        if let badge = info.ratioBadge, !badge.isEmpty {
            return badge.replacingOccurrences(of: " kHz", with: "")
        }
        return "1:1"
    }

    private func pipelineNodeLabel(_ info: SignalPathDetails) -> String {
        guard playbackVM.currentTrack != nil else { return "STANDBY" }
        if info.isMultichannel {
            if playbackVM.isAppleAtmosActive { return "SPATIAL" }
            switch playbackVM.activeAudioPlaybackMode {
            case .spatialBinaural: return "SPATIAL"
            case .discreteSurround: return "LPCM"
            case .multichannelDownmix: return "DOWNMIX"
            case .stereoBitPerfect: return "DIRECT"
            }
        }
        if playbackVM.isBitPerfect { return "BIT-PERF" }
        if info.dspEngineActive { return "DSP 32F" }
        return "DIRECT"
    }

    private func eqNodeLabel(_ info: SignalPathDetails) -> String {
        if info.isMultichannel { return "EQ OFF" }
        if playbackVM.eqEnabled && playbackVM.crossfeedEnabled { return "EQ+CF" }
        if playbackVM.eqEnabled { return "EQ ON" }
        if playbackVM.crossfeedEnabled { return "XFEED" }
        return "EQ OFF"
    }

    private func outputShortLabel(_ info: SignalPathDetails) -> String {
        let lower = info.deviceName.lowercased()
        let transport = info.transportLabel.lowercased()
        if lower.contains("headphone") || lower.contains("airpod") || lower.contains("ear") {
            return "EXT HP"
        }
        if transport.contains("hdmi") || lower.contains("hdmi") { return "HDMI" }
        if transport.contains("bluetooth") { return "BT" }
        if transport.contains("usb") || lower.contains("dac") { return "USB DAC" }
        if lower.contains("speaker") { return "SPKR" }
        return "OUT"
    }

    private func formatValue(_ info: SignalPathDetails) -> String {
        guard let track = playbackVM.currentTrack else { return "No track loaded" }
        var parts: [String] = []
        if info.isAtmosJOC {
            parts.append("E-AC-3 JOC")
        } else if let codec = track.codecName?.trimmingCharacters(in: .whitespacesAndNewlines), !codec.isEmpty {
            parts.append(codec)
        } else {
            let ext = (track.filePath as NSString).pathExtension.uppercased()
            if !ext.isEmpty { parts.append(ext) }
        }
        if let br = SignalPathFormatting.formatBitrate(track.bitrate) {
            parts.append(br)
        } else if !info.isMultichannel && track.bitDepth > 0 {
            parts.append("\(track.bitDepth)-bit")
        }
        return parts.isEmpty ? info.sourceFormat : parts.joined(separator: " · ")
    }

    private func decoderValue(_ info: SignalPathDetails) -> String {
        if playbackVM.isAppleAtmosActive { return "AVPlayer System Spatial" }
        return info.decoderName
    }

    private func resamplerValue(_ info: SignalPathDetails) -> String {
        guard playbackVM.currentTrack != nil else { return "Standby" }
        if playbackVM.currentDownsampleRatio > 1 || (info.ratioBadge != nil && info.ratioBadge != "1:1") {
            return info.resamplerLabel
        }
        let hz = playbackVM.currentHardwareSampleRate > 0
            ? playbackVM.currentHardwareSampleRate
            : Double(playbackVM.activeSampleRateValue > 0 ? playbackVM.activeSampleRateValue : playbackVM.currentSampleRate)
        if hz > 0 {
            let rate = abs((hz / 1000.0) - (hz / 1000.0).rounded()) < 0.01
                ? "\(Int((hz / 1000.0).rounded())) kHz"
                : String(format: "%.1f kHz", hz / 1000.0)
            return "Disabled (Native \(rate))"
        }
        return "Disabled"
    }

    private func processingValue(_ info: SignalPathDetails) -> String {
        if info.isMultichannel { return "EQ / XFeed / RG Bypassed" }
        if playbackVM.isBitPerfect { return "EQ / XFeed / RG Bypassed" }
        var active: [String] = []
        if playbackVM.eqEnabled { active.append("EQ") }
        if playbackVM.crossfeedEnabled { active.append("XFeed") }
        if playbackVM.activeReplayGainDB != nil { active.append("RG") }
        if active.isEmpty { return "EQ / XFeed / RG Bypassed" }
        return "\(active.joined(separator: " · ")) (32-bit Float)"
    }

    private func bufferValue(_ info: SignalPathDetails) -> String {
        let hz = playbackVM.currentHardwareSampleRate > 0
            ? playbackVM.currentHardwareSampleRate
            : Double(playbackVM.activeSampleRateValue > 0 ? playbackVM.activeSampleRateValue : 48_000)
        let tel = playbackVM.halEngine.currentOutputTelemetry(sampleRateHz: hz > 0 ? hz : 48_000)
        if info.isMultichannel {
            let ms = playbackVM.spatialLatencySeconds > 0 ? playbackVM.spatialLatencySeconds * 1000.0 : tel.latencyMs
            let spl = tel.bufferFrameSize > 0 ? "\(tel.bufferFrameSize) spl" : "512 spl"
            if ms > 0 {
                return "\(spl) · \(String(format: "%.1f", ms)) ms total"
            }
            return "\(spl) · System Buffer"
        }
        if tel.bufferFrameSize > 0 && tel.latencyMs > 0 {
            return "\(tel.bufferFrameSize) spl · \(String(format: "%.1f", tel.latencyMs)) ms total"
        }
        if tel.bufferFrameSize > 0 {
            return "\(tel.bufferFrameSize) spl · \(String(format: "%.1f", tel.bufferMs)) ms"
        }
        return info.latencyLabel == "–" ? "Standby" : info.latencyLabel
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
}
