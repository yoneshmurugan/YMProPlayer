// SignalPathCardRenderer.swift
// ytsplayer
//
// Renders and exports a Retina dark/glass share card summarizing the live
// CoreAudio HAL signal path for pasting or saving as a PNG image.

import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum SignalPathFormatting {
    static func formatSampleRate(_ hz: Double) -> String {
        guard hz > 0 else { return "–" }
        let kHz = hz / 1000.0
        if abs(kHz - kHz.rounded()) < 0.01 {
            return "\(Int(kHz.rounded())) kHz"
        }
        return String(format: "%.1f kHz", kHz)
    }

    static func loadCachedArtwork(path: String?) -> NSImage? {
        guard let path, !path.isEmpty,
              let cacheDir = ImageDownsampler.artworkCacheDirectory() else {
            return nil
        }
        let fileURL = cacheDir.appendingPathComponent(path)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return nil
        }
        return NSImage(contentsOf: fileURL)
    }
}

struct SignalPathCardSnapshot {
    let trackTitle: String
    let artistName: String
    let albumTitle: String?
    let artworkImage: NSImage?
    let statusTitle: String
    let statusIcon: String
    let statusColor: Color
    let isHiRes: Bool
    let isBitPerfect: Bool
    let isHogMode: Bool
    let sourceFormat: String
    let sourceBadge: String?
    let dspSummary: String
    let dspActive: Bool
    let halRateSummary: String
    let halRatioBadge: String?
    let outputDeviceName: String

    init(
        trackTitle: String,
        artistName: String,
        albumTitle: String? = nil,
        artworkImage: NSImage? = nil,
        statusTitle: String = "Lossless · Bit-Perfect",
        statusIcon: String = "checkmark.seal.fill",
        statusColor: Color = Color(red: 0.78, green: 0.52, blue: 1.0),
        isHiRes: Bool = false,
        isBitPerfect: Bool = true,
        isHogMode: Bool = false,
        sourceFormat: String = "FLAC · 96 kHz · 24-bit · Stereo",
        sourceBadge: String? = "HI-RES",
        dspSummary: String = "Bypassed (Bit-Transparent)",
        dspActive: Bool = false,
        halRateSummary: String = "Native 96 kHz",
        halRatioBadge: String? = "1:1",
        outputDeviceName: String = "MacBook Pro Speakers"
    ) {
        self.trackTitle = trackTitle
        self.artistName = artistName
        self.albumTitle = albumTitle
        self.artworkImage = artworkImage
        self.statusTitle = statusTitle
        self.statusIcon = statusIcon
        self.statusColor = statusColor
        self.isHiRes = isHiRes
        self.isBitPerfect = isBitPerfect
        self.isHogMode = isHogMode
        self.sourceFormat = sourceFormat
        self.sourceBadge = sourceBadge
        self.dspSummary = dspSummary
        self.dspActive = dspActive
        self.halRateSummary = halRateSummary
        self.halRatioBadge = halRatioBadge
        self.outputDeviceName = outputDeviceName
    }

    @MainActor
    static func from(
        playbackVM: PlaybackViewModel,
        replayGainMode: String = UserDefaults.standard.string(forKey: "replayGainMode") ?? "off"
    ) -> SignalPathCardSnapshot {
        let track = playbackVM.currentTrack
        let artwork = SignalPathFormatting.loadCachedArtwork(path: track?.albumArtworkPath)
        let dspEngineActive = playbackVM.eqEnabled || playbackVM.crossfeedEnabled
        let anyDSPActive = dspEngineActive
            || playbackVM.activeReplayGainDB != nil
            || (!playbackVM.isBitPerfect && playbackVM.usesSoftwareVolume && playbackVM.volume < 0.999)

        let status: (title: String, icon: String, color: Color) = {
            guard track != nil else {
                return ("Signal Path Idle", "waveform", .secondary)
            }
            if playbackVM.currentDownsampleRatio > 1 {
                return ("Downsampled Output", "arrow.down.right.circle.fill", .orange)
            }
            if dspEngineActive || playbackVM.activeReplayGainDB != nil {
                return ("Enhanced (DSP Active)", "slider.horizontal.3", .blue)
            }
            if playbackVM.isBitPerfect {
                return ("Lossless · Bit-Perfect", "checkmark.seal.fill", Color(red: 0.78, green: 0.52, blue: 1.0))
            }
            if playbackVM.usesSoftwareVolume && playbackVM.volume < 0.999 {
                return ("Enhanced (DSP Active)", "slider.horizontal.3", .blue)
            }
            return ("Lossless Signal Path", "checkmark.seal.fill", .cyan)
        }()

        let sourceFormat: String
        let sourceBadge: String?
        let isHiRes: Bool
        if let track {
            let ext = (track.filePath as NSString).pathExtension.uppercased()
            let rate = SignalPathFormatting.formatSampleRate(Double(track.sampleRate))
            let depth = track.bitDepth > 0 ? "\(track.bitDepth)-bit" : ""
            let channels = track.channels == 2 ? "Stereo" : "\(track.channels)ch"
            sourceFormat = [ext.isEmpty ? "AUDIO" : ext, rate, depth, channels]
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            isHiRes = track.bitDepth >= 24 || track.sampleRate >= 96000
            sourceBadge = isHiRes ? "HI-RES" : "LOSSLESS"
        } else {
            sourceFormat = "No track playing"
            sourceBadge = nil
            isHiRes = false
        }

        var dspParts: [String] = []
        if playbackVM.eqEnabled {
            let preampStr = abs(playbackVM.eqPreampDB) >= 0.05
                ? String(format: " %+.1f dB", playbackVM.eqPreampDB)
                : ""
            dspParts.append("EQ: \(playbackVM.activeEQPresetName)\(preampStr)")
        }
        if playbackVM.crossfeedEnabled {
            dspParts.append("Crossfeed")
        }
        if let rgDB = playbackVM.activeReplayGainDB {
            let rgPrefix = replayGainMode == "album" ? "Album" : "Track"
            dspParts.append("\(rgPrefix) \(String(format: "%+.1f dB", rgDB))")
        }
        if !playbackVM.isBitPerfect && playbackVM.usesSoftwareVolume && playbackVM.volume < 0.999 {
            let pct = Int((playbackVM.volume * 100).rounded())
            dspParts.append("SW Gain \(pct)%")
        }
        let dspSummary = dspParts.isEmpty ? "Bypassed (Bit-Transparent)" : dspParts.joined(separator: " · ")

        let halRateSummary: String
        let halRatioBadge: String?
        if playbackVM.currentSampleRate > 0 {
            let sourceRate = Double(playbackVM.currentSampleRate)
            let hwRate = playbackVM.currentHardwareSampleRate > 0 ? playbackVM.currentHardwareSampleRate : sourceRate
            if playbackVM.currentDownsampleRatio > 1 {
                halRateSummary = "\(SignalPathFormatting.formatSampleRate(sourceRate)) → \(SignalPathFormatting.formatSampleRate(hwRate))"
                halRatioBadge = "\(playbackVM.currentDownsampleRatio):1"
            } else {
                halRateSummary = "Native \(SignalPathFormatting.formatSampleRate(hwRate))"
                halRatioBadge = "1:1"
            }
        } else if playbackVM.currentHardwareSampleRate > 0 {
            halRateSummary = "\(SignalPathFormatting.formatSampleRate(playbackVM.currentHardwareSampleRate)) HAL"
            halRatioBadge = nil
        } else {
            halRateSummary = "Standby"
            halRatioBadge = nil
        }

        let deviceName = playbackVM.currentDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)

        return SignalPathCardSnapshot(
            trackTitle: track?.title ?? "YM Pro Audio Engine",
            artistName: track?.artistName ?? (track == nil ? "Ready for Bit-Perfect Playback" : "Unknown Artist"),
            albumTitle: track?.albumTitle,
            artworkImage: artwork,
            statusTitle: status.title,
            statusIcon: status.icon,
            statusColor: status.color,
            isHiRes: isHiRes,
            isBitPerfect: playbackVM.isBitPerfect,
            isHogMode: playbackVM.isHogMode,
            sourceFormat: sourceFormat,
            sourceBadge: sourceBadge,
            dspSummary: dspSummary,
            dspActive: anyDSPActive,
            halRateSummary: halRateSummary,
            halRatioBadge: halRatioBadge,
            outputDeviceName: deviceName.isEmpty ? "System Output" : deviceName
        )
    }
}

@MainActor
struct SignalPathCardView: View {
    let snapshot: SignalPathCardSnapshot

    private var effectiveAccent: Color {
        snapshot.statusColor == .secondary ? .cyan : snapshot.statusColor
    }

    var body: some View {
        ZStack {
            // Opaque deep dark backdrop so PNG exports have clean, edge-to-edge contrast
            LinearGradient(
                colors: [
                    Color(red: 0.055, green: 0.060, blue: 0.105),
                    Color(red: 0.030, green: 0.034, blue: 0.062)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            // Ambient lighting tuned to the active signal quality
            Circle()
                .fill(effectiveAccent.opacity(0.24))
                .frame(width: 340, height: 340)
                .blur(radius: 90)
                .offset(x: -180, y: -110)

            Circle()
                .fill(Color.cyan.opacity(0.14))
                .frame(width: 300, height: 300)
                .blur(radius: 95)
                .offset(x: 200, y: 120)

            // Frosted-glass inner card surface (explicit gradients/strokes for crisp ImageRenderer output)
            VStack(alignment: .leading, spacing: 14) {
                headerRow
                pipelineRow
                Spacer(minLength: 0)
                footerRow
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(
                LinearGradient(
                    colors: [
                        Color.white.opacity(0.085),
                        Color.white.opacity(0.035)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(cornerRadius: 20, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(0.24),
                                Color.white.opacity(0.06)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
            )
            .padding(16)
        }
        .frame(width: SignalPathCardExporter.cardSize.width, height: SignalPathCardExporter.cardSize.height)
    }

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 16) {
            artworkThumbnail

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 7) {
                    statusPill

                    if snapshot.isHiRes {
                        Text("HI-RES")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(Color(red: 0.90, green: 0.78, blue: 1.0))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color(red: 0.78, green: 0.52, blue: 1.0).opacity(0.18), in: Capsule())
                            .overlay(Capsule().stroke(Color(red: 0.78, green: 0.52, blue: 1.0).opacity(0.45), lineWidth: 0.75))
                    }

                    Spacer(minLength: 0)
                }

                Text(snapshot.trackTitle)
                    .font(.system(size: 19, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text(subtitleLine)
                    .font(.system(size: 13, weight: .medium, design: .rounded))
                    .foregroundStyle(Color.white.opacity(0.72))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }

    private var subtitleLine: String {
        if let album = snapshot.albumTitle, !album.isEmpty {
            return "\(snapshot.artistName) · \(album)"
        }
        return snapshot.artistName
    }

    private var artworkThumbnail: some View {
        Group {
            if let artworkImage = snapshot.artworkImage {
                Image(nsImage: artworkImage)
                    .resizable()
                    .scaledToFill()
            } else {
                Image("Logo")
                    .resizable()
                    .scaledToFit()
            }
        }
        .frame(width: 82, height: 82)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.white.opacity(0.16), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.45), radius: 10, y: 5)
    }

    private var statusPill: some View {
        HStack(spacing: 5) {
            Image(systemName: snapshot.statusIcon)
                .font(.system(size: 10, weight: .bold))
            Text(snapshot.statusTitle)
                .font(.system(size: 10.5, weight: .bold, design: .rounded))
        }
        .foregroundStyle(effectiveAccent)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(effectiveAccent.opacity(0.16), in: Capsule())
        .overlay(
            Capsule()
                .stroke(effectiveAccent.opacity(0.45), lineWidth: 0.85)
        )
    }

    private var pipelineRow: some View {
        HStack(spacing: 8) {
            pipelineStageCard(
                icon: "music.note",
                label: "SOURCE FORMAT",
                value: snapshot.sourceFormat,
                badge: snapshot.sourceBadge,
                accent: Color(red: 0.78, green: 0.52, blue: 1.0)
            )

            Image(systemName: "arrow.right")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Color.white.opacity(0.35))

            pipelineStageCard(
                icon: "slider.horizontal.3",
                label: "DSP",
                value: snapshot.dspSummary,
                badge: snapshot.dspActive ? "ACTIVE" : "BYPASS",
                accent: snapshot.dspActive ? .blue : .mint
            )

            Image(systemName: "arrow.right")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Color.white.opacity(0.35))

            pipelineStageCard(
                icon: "waveform.path",
                label: "COREAUDIO HAL",
                value: snapshot.halRateSummary,
                badge: snapshot.halRatioBadge,
                accent: .cyan
            )
        }
    }

    private func pipelineStageCard(
        icon: String,
        label: String,
        value: String,
        badge: String?,
        accent: Color
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(accent)

                Text(label)
                    .font(.system(size: 8.5, weight: .bold, design: .rounded))
                    .tracking(0.3)
                    .foregroundStyle(Color.white.opacity(0.60))
                    .lineLimit(1)

                Spacer(minLength: 2)

                if let badge, !badge.isEmpty {
                    Text(badge)
                        .font(.system(size: 8, weight: .bold, design: .monospaced))
                        .foregroundStyle(accent)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(accent.opacity(0.16), in: Capsule())
                        .fixedSize()
                }
            }

            Text(value)
                .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 78, maxHeight: 78, alignment: .topLeading)
        .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.white.opacity(0.10), lineWidth: 1)
        )
    }

    private var footerRow: some View {
        VStack(spacing: 10) {
            Rectangle()
                .fill(Color.white.opacity(0.10))
                .frame(height: 1)

            HStack(spacing: 10) {
                HStack(spacing: 7) {
                    Image(systemName: "hifispeaker.2.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(snapshot.isHogMode ? .orange : effectiveAccent)

                    Text(snapshot.outputDeviceName)
                        .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Text(snapshot.isHogMode ? "Hog Exclusive" : "Shared HAL")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(snapshot.isHogMode ? .orange : Color.white.opacity(0.70))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(
                            (snapshot.isHogMode ? Color.orange : Color.white).opacity(0.12),
                            in: Capsule()
                        )
                }

                Spacer(minLength: 8)

                HStack(spacing: 7) {
                    Image("Logo")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 20, height: 20)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .stroke(Color.white.opacity(0.16), lineWidth: 0.75)
                        )

                    VStack(alignment: .leading, spacing: 0) {
                        Text("YM Pro")
                            .font(.system(size: 11.5, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                        Text("Bit-Perfect CoreAudio")
                            .font(.system(size: 8.5, weight: .medium, design: .rounded))
                            .foregroundStyle(Color.white.opacity(0.55))
                    }
                }
            }
        }
    }
}

@MainActor
enum SignalPathCardExporter {
    static let cardSize = CGSize(width: 640, height: 340)
    static let renderScale: CGFloat = 2.0

    static func renderImage(snapshot: SignalPathCardSnapshot) -> NSImage? {
        let view = SignalPathCardView(snapshot: snapshot)
        let renderer = ImageRenderer(content: view)
        renderer.scale = renderScale
        renderer.isOpaque = true
        renderer.proposedSize = ProposedViewSize(cardSize)

        guard let cgImage = renderer.cgImage else { return nil }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        rep.size = cardSize
        let image = NSImage(size: cardSize)
        image.addRepresentation(rep)
        return image
    }

    static func renderImage(playbackVM: PlaybackViewModel) -> NSImage? {
        renderImage(snapshot: SignalPathCardSnapshot.from(playbackVM: playbackVM))
    }

    static func pngData(snapshot: SignalPathCardSnapshot) -> Data? {
        guard let image = renderImage(snapshot: snapshot) else { return nil }
        if let bitmap = image.representations.compactMap({ $0 as? NSBitmapImageRep }).first,
           let data = bitmap.representation(using: .png, properties: [:]) {
            return data
        }
        guard let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff) else {
            return nil
        }
        return bitmap.representation(using: .png, properties: [:])
    }

    static func pngData(playbackVM: PlaybackViewModel) -> Data? {
        pngData(snapshot: SignalPathCardSnapshot.from(playbackVM: playbackVM))
    }

    @discardableResult
    static func copyToPasteboard(
        snapshot: SignalPathCardSnapshot,
        pasteboard: NSPasteboard = .general
    ) -> Bool {
        guard let image = renderImage(snapshot: snapshot),
              let bitmap = image.representations.compactMap({ $0 as? NSBitmapImageRep }).first,
              let png = bitmap.representation(using: .png, properties: [:]) else {
            return false
        }

        let item = NSPasteboardItem()
        item.setData(png, forType: .png)
        if let tiff = image.tiffRepresentation {
            item.setData(tiff, forType: .tiff)
        }

        pasteboard.clearContents()
        return pasteboard.writeObjects([item])
    }

    @discardableResult
    static func copyToPasteboard(
        playbackVM: PlaybackViewModel,
        pasteboard: NSPasteboard = .general
    ) -> Bool {
        copyToPasteboard(
            snapshot: SignalPathCardSnapshot.from(playbackVM: playbackVM),
            pasteboard: pasteboard
        )
    }

    @discardableResult
    static func saveToFile(snapshot: SignalPathCardSnapshot) -> Bool {
        // Render PNG bytes upfront in case the transient popover closes when the save panel opens.
        guard let data = pngData(snapshot: snapshot) else { return false }

        let panel = NSSavePanel()
        panel.title = "Save Signal Path Card"
        panel.prompt = "Save"
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true

        let rawName = snapshot.trackTitle == "YM Pro Audio Engine"
            ? "YM Pro Signal Path"
            : "YM Pro - \(snapshot.trackTitle)"
        let sanitized = rawName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        panel.nameFieldStringValue = "\(sanitized.isEmpty ? "YM Pro Signal Path" : sanitized).png"

        guard panel.runModal() == .OK, let destinationURL = panel.url else {
            return false
        }

        do {
            try data.write(to: destinationURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    static func saveToFile(playbackVM: PlaybackViewModel) -> Bool {
        saveToFile(snapshot: SignalPathCardSnapshot.from(playbackVM: playbackVM))
    }
}
