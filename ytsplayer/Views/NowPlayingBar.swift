// NowPlayingBar.swift
// ytsplayer
//
// Glassmorphic transport bar pinned to the bottom of the window.
// Reads purely from PlaybackViewModel — zero audio thread interaction.

import SwiftUI
import AVFoundation
import UniformTypeIdentifiers

struct NowPlayingBar: View {
    @ObservedObject var vm: PlaybackViewModel
    @EnvironmentObject var playlistManager: PlaylistManager
    @EnvironmentObject var themeManager: ThemeManager
    @Environment(\.openWindow) var openWindow
    
    @State private var isFavoriteLocal = false
    @State private var isArtworkHovered = false
    @State private var isQueuePresented = false
    @State private var isDSPPresented = false
    @State private var isSpatialPresented = false
    @State private var isFormatSignalPathPresented = false
    @State private var isModeSignalPathPresented = false
    @State private var isEQModalPresented = false
    @State private var isScrubberHovered = false
    @State private var isExternalDropTargeted = false
    @StateObject private var waveform = WaveformGenerator()
    var onArtworkTap: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 0) {
            
            // ── LEFT: Artwork + Track Info ────────────────────────────────
            HStack(spacing: 12) {
                Button(action: { onArtworkTap?() }) {
                    ZStack {
                        artworkView
                            .frame(width: 56, height: 56)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .shadow(color: .black.opacity(0.3), radius: 5, y: 2)

                        if isArtworkHovered && vm.currentTrack != nil {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.black.opacity(0.48))
                                .frame(width: 56, height: 56)
                                .overlay(
                                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundStyle(.white)
                                )
                                .transition(.opacity)
                        }
                    }
                    .frame(width: 56, height: 56)
                    .overlay(alignment: .bottomTrailing) {
                        if !isArtworkHovered, let track = vm.currentTrack {
                            if MultichannelBadgeHelper.isMultichannel(track) {
                                DolbyMarkChip(height: 11)
                                    .padding(4)
                            } else if track.bitDepth >= 24, let nsImage = NSImage(named: "hires.png") {
                                Image(nsImage: nsImage)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(height: 15)
                                    .padding(4)
                            }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .focusable(false)
                .onHover { hovering in
                    withAnimation(.easeInOut(duration: 0.15)) {
                        isArtworkHovered = hovering
                    }
                }
                .help(vm.currentTrack != nil ? "Open Full-Screen Player" : "")

                VStack(alignment: .leading, spacing: 2) {
                    Text(vm.currentTrack?.title ?? "Nothing Playing")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    if let artist = vm.currentTrack?.artistName, !artist.isEmpty {
                        Text(artist)
                            .font(.system(size: 12, design: .rounded))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    
                    // Minimal format indicator — clickable to inspect full Signal Path
                    if vm.currentSampleRate > 0 {
                        Button(action: { isFormatSignalPathPresented.toggle() }) {
                            HStack(spacing: 5) {
                                if let track = vm.currentTrack, MultichannelBadgeHelper.isMultichannel(track) {
                                    // Sleek minimal Dolby/Spatial badge only (full rate/codec details live in Signal Path popover)
                                    DolbyDoubleDLogo()
                                        .fill(Color.primary.opacity(0.88))
                                        .frame(width: 18, height: 9)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 3)
                                        .background(Capsule().fill(Color.primary.opacity(0.10)))
                                        .overlay(Capsule().stroke(Color.primary.opacity(0.22), lineWidth: 0.7))
                                    if track.isAtmosJOC {
                                        Text("Atmos")
                                            .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                                            .foregroundStyle(Color.primary.opacity(0.85))
                                    } else if let layout = MultichannelBadgeHelper.channelBadgeText(for: track),
                                              MultichannelBadgeHelper.codecBadgeText(for: track.codecName) == nil {
                                        Text(layout)
                                            .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                                            .foregroundStyle(Color.primary.opacity(0.75))
                                    }
                                } else {
                                    if vm.currentBitDepth >= 24 {
                                        badge(text: "Hi-Res", accent: Color(red: 0.9, green: 0.75, blue: 0.2))
                                    }
                                    let ext = (vm.currentTrack?.filePath as NSString?)?.pathExtension.uppercased() ?? ""
                                    if !ext.isEmpty { badge(text: ext) }
                                    let kHz = vm.currentSampleRate / 1000
                                    badge(text: "\(kHz)kHz")
                                    if vm.currentBitDepth > 0 {
                                        badge(text: "\(vm.currentBitDepth)-bit")
                                    }
                                }
                            }
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: true)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        .help("Inspect Live Signal Path & Output Device")
                        .popover(isPresented: $isFormatSignalPathPresented, arrowEdge: .top) {
                            SignalPathPopoverView(
                                playbackVM: vm,
                                onOpenEqualizer: { isEQModalPresented = true }
                            )
                        }
                        .padding(.top, 2)
                    }
                }
                .frame(minWidth: 60, alignment: .leading)
                
                // Favorite Button
                if let track = vm.currentTrack {
                    Button(action: {
                        if let newState = try? playlistManager.toggleFavorite(forTrackId: track.id) {
                            isFavoriteLocal = newState
                            vm.setCurrentTrackFavorite(newState)
                            NotificationCenter.default.post(name: .libraryDidUpdate, object: nil)
                        }
                    }) {
                        Image(systemName: isFavoriteLocal ? "heart.fill" : "heart")
                            .font(.system(size: 16))
                            .foregroundStyle(isFavoriteLocal ? Color.red : Color.primary.opacity(0.5))
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .help(isFavoriteLocal ? "Remove from Favorites" : "Add to Favorites")
                    .padding(.leading, 8)
                }
            }
            .frame(minWidth: 100, idealWidth: 200, maxWidth: 280, alignment: .leading)
            .padding(.leading, 20)
            .onChange(of: vm.currentTrack?.id) { _ in
                isFavoriteLocal = vm.currentTrack?.isFavorite ?? false
                if let path = vm.currentTrack?.filePath {
                    waveform.generatePeaks(for: path)
                } else {
                    waveform.peaks = []
                }
            }
            .onChange(of: vm.currentTrack?.isFavorite) { newValue in
                isFavoriteLocal = newValue ?? false
            }
            .onAppear {
                isFavoriteLocal = vm.currentTrack?.isFavorite ?? false
                if let path = vm.currentTrack?.filePath {
                    waveform.generatePeaks(for: path)
                }
            }

            Spacer()

            // ── CENTER: Transport, Progress, Badges ─────────────────────────
            VStack(spacing: 8) {
                // 1. Controls
                HStack(spacing: 24) {
                    transportButton(systemImage: "backward.fill", size: 16) { vm.skipPrevious() }
                    playPauseButton
                    transportButton(systemImage: "forward.fill", size: 16) { vm.skipNext() }
                }
                
                // 2. Progress Scrubber OR Error Message
                if let err = vm.errorMessage {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.primary)
                        Text(err)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                    .background(Color.red.opacity(0.85))
                    .clipShape(Capsule())
                    .frame(height: 32)
                } else {
                    NowPlayingScrubberRow(
                        vm: vm,
                        progressState: vm.progressState,
                        peaks: waveform.peaks,
                        accent: themeManager.accentColor.color,
                        isScrubberHovered: $isScrubberHovered
                    )
                } // End of if-else for errorMessage
            }

            Spacer()

            // ── RIGHT: Volume & Aux ───────────────────────────────────────
            VStack(alignment: .trailing, spacing: 5) {
                HStack(spacing: 12) {

                    // Shuffle Toggle
                    Button(action: { vm.toggleShuffle() }) {
                        Image(systemName: "shuffle")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(vm.isShuffled ? themeManager.accentColor.color : Color.primary.opacity(0.8))
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .help(vm.isShuffled ? "Shuffle: On" : "Shuffle: Off")

                    // Repeat Toggle
                    Button(action: { vm.cycleRepeatMode() }) {
                        Image(systemName: vm.repeatMode.systemImage)
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(vm.repeatMode != .off ? themeManager.accentColor.color : Color.primary.opacity(0.8))
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .help(vm.repeatMode.helpText)
                        
                    // DSP Button
                    Button(action: { isDSPPresented.toggle() }) {
                        Image(systemName: "dial.max")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle((vm.eqEnabled || vm.crossfeedEnabled) ? Color.accentColor : Color.primary.opacity(0.8))
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .help("DSP Settings (EQ & Crossfeed)")
                    .popover(isPresented: $isDSPPresented, arrowEdge: .top) {
                        DSPSettingsView(onOpenStudio: {
                            isDSPPresented = false
                            isEQModalPresented = true
                        })
                        .environmentObject(vm)
                    }
                    
                    // Mini-Player Toggle
                    Button(action: { openWindow(id: "MiniPlayer") }) {
                        Image(systemName: "pip.enter")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.primary.opacity(0.8))
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .help("Open Mini-Player")
                    
                    // Queue Button
                    Button(action: { isQueuePresented.toggle() }) {
                        Image(systemName: "list.bullet")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(isQueuePresented ? Color.accentColor : Color.primary.opacity(0.8))
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .popover(isPresented: $isQueuePresented, arrowEdge: .top) {
                        QueueView()
                            .environmentObject(vm)
                    }
                    
                    HStack(spacing: 8) {
                        Image(systemName: "speaker.fill")
                            .font(.system(size: 10))
                            .foregroundColor(.primary.opacity(0.5))
                        
                        Slider(value: $vm.volume, in: 0...1)
                            .tint(vm.isVolumeControlLocked ? Color.gray : Color.primary)
                            .frame(minWidth: 40, idealWidth: 80, maxWidth: 100)
                        
                        Image(systemName: "speaker.wave.3.fill")
                            .font(.system(size: 12))
                            .foregroundColor(.primary.opacity(0.8))
                    }
                    .frame(minWidth: 70, idealWidth: 130, maxWidth: 130)
                    .disabled(vm.isVolumeControlLocked)
                    .opacity(vm.isVolumeControlLocked ? 0.35 : 1.0)
                    .grayscale(vm.isVolumeControlLocked ? 1.0 : 0.0)
                }
                
                let showSpatialButton = vm.isMultichannelTrack
                let showHogPill = vm.isHogMode && !vm.isSpatialActive
                let showBitPerfectPill = vm.isBitPerfect && !vm.isSpatialActive && vm.activeAudioPlaybackMode == .stereoBitPerfect
                if showSpatialButton || showHogPill || showBitPerfectPill {
                    HStack(spacing: 6) {
                        if showSpatialButton {
                            Button(action: { isSpatialPresented.toggle() }) {
                                let spatialColor: Color = vm.isAppleAtmosActive
                                    ? MultichannelBadgeHelper.atmosGold
                                    : (vm.isDiscreteSurroundActive
                                        ? .green
                                        : (vm.spatialMode == .off ? .cyan : Color(red: 0.56, green: 0.78, blue: 1.0)))
                                let spatialTitle: String = {
                                    if vm.isAppleAtmosActive {
                                        return "System Spatial"
                                    }
                                    if vm.isDiscreteSurroundActive {
                                        return "Discrete \(vm.spatialChannelLayoutLabel ?? "LPCM")"
                                    }
                                    switch vm.spatialMode {
                                    case .off: return "Downmix"
                                    case .default: return "Spatial"
                                    case .movie: return "Spatial · Movie"
                                    case .dryStudio: return "Spatial · Dry"
                                    }
                                }()
                                HStack(spacing: 4) {
                                    Image(systemName: vm.spatialMode == .off ? "speaker.wave.2.fill" : "headphones")
                                        .font(.system(size: 8.5, weight: .bold))
                                        .foregroundStyle(spatialColor.opacity(0.95))
                                    Text(spatialTitle)
                                        .font(.system(size: 9, weight: .semibold, design: .rounded))
                                        .foregroundStyle(spatialColor.opacity(0.95))
                                }
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: true)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(Capsule().fill(spatialColor.opacity(0.14)))
                                .overlay(Capsule().stroke(spatialColor.opacity(0.45), lineWidth: 0.8))
                                .shadow(color: spatialColor.opacity(0.45), radius: 5, x: 0, y: 0)
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .focusable(false)
                            .help("Spatial Audio & Downmix Controls")
                            .popover(isPresented: $isSpatialPresented, arrowEdge: .top) {
                                SpatialAudioPopoverView(vm: vm)
                            }
                        }

                        if showHogPill || showBitPerfectPill {
                            Button(action: { isModeSignalPathPresented.toggle() }) {
                                HStack(spacing: 6) {
                                    if showHogPill {
                                        modePill(title: "Hog Mode", color: .orange)
                                    }
                                    if showBitPerfectPill {
                                        modePill(title: "Bit-Perfect", color: themeManager.accentColor.color)
                                    }
                                }
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .focusable(false)
                            .help("Inspect Live Signal Path & Output Settings")
                            .popover(isPresented: $isModeSignalPathPresented, arrowEdge: .top) {
                                SignalPathPopoverView(
                                    playbackVM: vm,
                                    onOpenEqualizer: { isEQModalPresented = true }
                                )
                            }
                        }
                    }
                    .animation(.easeInOut(duration: 0.2), value: vm.isHogMode)
                    .animation(.easeInOut(duration: 0.2), value: vm.isBitPerfect)
                    .animation(.easeInOut(duration: 0.2), value: vm.isSpatialActive)
                    .animation(.easeInOut(duration: 0.2), value: vm.spatialMode)
                }
            }
            .frame(minWidth: 280, maxWidth: 360, alignment: .trailing)
            .padding(.trailing, 24)
        }
        .frame(height: 88)
        .liquidGlassPill(cornerRadius: 44)
        .overlay(
            RoundedRectangle(cornerRadius: 44, style: .continuous)
                .strokeBorder(Color.accentColor, lineWidth: isExternalDropTargeted ? 2.5 : 0)
                .background(
                    RoundedRectangle(cornerRadius: 44, style: .continuous)
                        .fill(Color.accentColor.opacity(isExternalDropTargeted ? 0.12 : 0))
                )
                .allowsHitTesting(false)
        )
        .onDrop(of: [UTType.fileURL], isTargeted: $isExternalDropTargeted) { providers in
            ExternalDropHelper.handleExternalAudioDrop(providers: providers, playbackVM: vm)
        }
        .shadow(color: Color.black.opacity(0.2), radius: 30, x: 0, y: 12)
        .padding(.horizontal, 32)
        .padding(.bottom, 32)
        .sheet(isPresented: $isEQModalPresented) {
            EQModalView(playbackVM: vm)
        }
        .onReceive(NotificationCenter.default.publisher(for: .openEqualizerStudio)) { _ in
            isEQModalPresented = true
        }
    }

    // MARK: - Sub-views

    @ViewBuilder
    private var artworkView: some View {
        if let path = vm.currentTrack?.albumArtworkPath,
           let cacheDir = ImageDownsampler.artworkCacheDirectory() {
            let url = cacheDir.appendingPathComponent(path)
            CachedAsyncImage(url: url) {
                placeholderArt
            }
            .scaledToFill()
        } else {
            placeholderArt
        }
    }

    private var placeholderArt: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(
                LinearGradient(
                    colors: [Color(hue: 0.7, saturation: 0.8, brightness: 0.4),
                             Color(hue: 0.6, saturation: 0.6, brightness: 0.2)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .overlay(
                Image(systemName: "music.note")
                    .font(.system(size: 20))
                    .foregroundStyle(.primary.opacity(0.5)) // Keep white for overlay on the dark placeholder gradient
            )
    }

    private var playPauseButton: some View {
        Button(action: { vm.togglePlayPause() }) {
            Image(systemName: vm.isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: 18))
                .foregroundStyle(.primary)
                .frame(width: 36, height: 36)
                .background(
                    Circle().fill(Color.primary.opacity(0.12))
                )
                .scaleEffect(vm.isPlaying ? 0.95 : 1.0)
                .animation(.spring(response: 0.25, dampingFraction: 0.6), value: vm.isPlaying)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(vm.currentTrack == nil)
    }

    private func transportButton(systemImage: String, size: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: size + 2))
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(vm.currentTrack == nil)
    }

    private func badge(text: String, accent: Color = .primary) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .semibold, design: .rounded))
            .textCase(.uppercase)
            .tracking(0.5)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: true)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .foregroundStyle(accent.opacity(0.9))
            .background(
                Capsule()
                    .stroke(accent.opacity(0.3), lineWidth: 1)
            )
    }

    private func modePill(title: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 5, height: 5)
                .shadow(color: color.opacity(0.95), radius: 3)
            Text(title)
                .font(.system(size: 9, weight: .semibold, design: .rounded))
                .foregroundStyle(color.opacity(0.95))
        }
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: true)
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(
            Capsule()
                .fill(color.opacity(0.14))
        )
        .overlay(
            Capsule()
                .stroke(color.opacity(0.45), lineWidth: 0.8)
        )
        .shadow(color: color.opacity(0.45), radius: 5, x: 0, y: 0)
    }
}

struct WaveformView: View {
    let peaks: [Float]
    let progress: Double
    let isExpanded: Bool
    let accentColor: Color
    
    var body: some View {
        GeometryReader { geo in
            let shape = WaveformShape(peaks: peaks)
            
            // Highly optimized rendering:
            // Draw all bars as a single path, then overlay a single masked gradient.
            // Eliminates 100x SwiftUI redraws on every progress tick.
            shape
                .fill(Color.primary.opacity(0.15))
                .overlay(
                    shape
                        .fill(LinearGradient(colors: [accentColor, accentColor.opacity(0.75)], startPoint: .top, endPoint: .bottom))
                        .mask(
                            Rectangle()
                                .frame(width: max(0, geo.size.width * progress))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        )
                )
                .shadow(color: accentColor.opacity(isExpanded ? 0.4 : 0.0), radius: isExpanded ? 4 : 0, y: 0)
                .scaleEffect(y: isExpanded ? 1.2 : 1.0)
                .animation(.spring(response: 0.3, dampingFraction: 0.6), value: isExpanded)
                .frame(maxHeight: .infinity, alignment: .center)
        }
    }
}

struct WaveformShape: Shape {
    let peaks: [Float]
    
    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard !peaks.isEmpty else { return path }
        
        let barWidth = rect.width / CGFloat(peaks.count)
        let cornerRadius = barWidth / 2
        let spacing: CGFloat = 0.5
        let barActualWidth = max(1.0, barWidth - 1.0)
        
        for i in 0..<peaks.count {
            let peakHeight = max(3.0, CGFloat(peaks[i]) * rect.height)
            let yOffset = (rect.height - peakHeight) / 2
            let xOffset = (CGFloat(i) * barWidth) + spacing
            
            let barRect = CGRect(x: xOffset, y: yOffset, width: barActualWidth, height: peakHeight)
            path.addRoundedRect(in: barRect, cornerSize: CGSize(width: cornerRadius, height: cornerRadius))
        }
        return path
    }
}

final class WaveformGenerator: ObservableObject {
    @Published var peaks: [Float] = []
    
    func generatePeaks(for filePath: String) {
        self.peaks = []
        let url = URL(fileURLWithPath: filePath)
        DispatchQueue.global(qos: .userInitiated).async {
            guard let file = try? AVAudioFile(forReading: url) else { return }
            
            let format = file.processingFormat
            let frameCount = AVAudioFrameCount(file.length)
            // Instead of fully decoding the file, read small sparse chunks for the waveform
            let targetPeakCount = 100
            let stride = Int(frameCount) / targetPeakCount
            let framesToReadPerPeak = AVAudioFrameCount(min(stride, 1024))
            
            guard stride > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: framesToReadPerPeak) else { return }
            
            var newPeaks: [Float] = []
            for i in 0..<targetPeakCount {
                do {
                    file.framePosition = AVAudioFramePosition(i * stride)
                    try file.read(into: buffer, frameCount: framesToReadPerPeak)
                    guard let channelData = buffer.floatChannelData else { continue }
                    
                    let length = Int(buffer.frameLength)
                    if length == 0 {
                        newPeaks.append(0)
                        continue
                    }
                    var sumSquare: Float = 0.0
                    for j in 0..<length {
                        let sample = channelData[0][j]
                        sumSquare += sample * sample
                    }
                    let rms = sqrt(sumSquare / Float(length))
                    newPeaks.append(pow(rms, 0.45)) // Enhance lower amplitudes
                } catch {
                    newPeaks.append(0)
                }
            }
            
            let maxPeak = newPeaks.max() ?? 1.0
            let safeMax = maxPeak > 0 ? maxPeak : 1.0
            let normalized = newPeaks.map { $0 / safeMax }
            
            DispatchQueue.main.async {
                self.peaks = normalized
            }
        }
    }
}

// MARK: - Multichannel Badge Helper

enum MultichannelBadgeHelper {
    struct Badge: Identifiable, Equatable {
        let text: String
        let accent: Color
        var id: String { text }
    }

    static let atmosGold = Color(red: 0.9, green: 0.75, blue: 0.2)
    static let dolbyIndigo = Color(red: 0.68, green: 0.54, blue: 1.0)
    static let channelCyan = Color(red: 0.36, green: 0.80, blue: 0.98)

    static func codecBadgeText(for codecName: String?) -> String? {
        switch codecName?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case "AC-3": return "DD"
        case "E-AC-3": return "DD+"
        default: return nil
        }
    }

    static func channelBadgeText(for track: TrackViewModel) -> String? {
        guard track.channels > 2 else { return nil }
        if let layout = track.channelLayout?.trimmingCharacters(in: .whitespacesAndNewlines),
           !layout.isEmpty {
            return layout
        }
        return MultichannelMediaProber.channelLayoutLabel(layoutTag: nil, channelCount: track.channels)
            ?? "\(track.channels)ch"
    }

    static func isMultichannel(_ track: TrackViewModel) -> Bool {
        track.channels > 2 || track.isAtmosJOC || codecBadgeText(for: track.codecName) != nil
    }

    static func badges(for track: TrackViewModel) -> [Badge] {
        var result: [Badge] = []
        if let ch = channelBadgeText(for: track) {
            result.append(Badge(text: ch, accent: channelCyan))
        }
        if let codec = codecBadgeText(for: track.codecName) {
            result.append(Badge(text: codec, accent: dolbyIndigo))
        }
        if track.isAtmosJOC {
            result.append(Badge(text: "ATMOS", accent: atmosGold))
        }
        return result
    }
}

struct CompactTrackBadgePill: View {
    let text: String
    let accent: Color

    var body: some View {
        Text(text)
            .font(.system(size: 8.5, weight: .bold, design: .rounded))
            .textCase(.uppercase)
            .tracking(0.4)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: true)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .foregroundStyle(accent.opacity(0.95))
            .background(Capsule().fill(accent.opacity(0.12)))
            .overlay(Capsule().stroke(accent.opacity(0.42), lineWidth: 0.75))
    }
}

// MARK: - Vector Double-D Badge Logo (Zero Image Decoding, Resolution-Independent)

/// Clean facing-semicircle vector mark rendered natively by SwiftUI.
struct DolbyDoubleDLogo: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let r = rect.height * 0.5
        let cy = rect.midY
        // Left D: flat vertical outer edge on minX, curved arc facing right
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addArc(
            center: CGPoint(x: rect.minX, y: cy),
            radius: r,
            startAngle: .degrees(-90),
            endAngle: .degrees(90),
            clockwise: false
        )
        path.closeSubpath()

        // Right D: flat vertical outer edge on maxX, curved arc facing left
        path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addArc(
            center: CGPoint(x: rect.maxX, y: cy),
            radius: r,
            startAngle: .degrees(-90),
            endAngle: .degrees(90),
            clockwise: true
        )
        path.closeSubpath()
        return path
    }
}

/// Minimal inline Double-D icon for track lists and compact rows.
struct DolbyInlineIcon: View {
    var height: CGFloat = 8.5
    var color: Color = .primary.opacity(0.65)

    var body: some View {
        DolbyDoubleDLogo()
            .fill(color)
            .frame(width: height * 2.15, height: height)
            .accessibilityLabel("Dolby / Multichannel")
    }
}

/// Frosted dark chip used over album/artwork corners so the vector mark stays crisp on any cover.
struct DolbyMarkChip: View {
    var height: CGFloat = 14

    var body: some View {
        let iconH = height * 0.62
        DolbyDoubleDLogo()
            .fill(Color.white.opacity(0.95))
            .frame(width: iconH * 2.15, height: iconH)
            .padding(.horizontal, height * 0.42)
            .frame(height: height)
            .background(
                RoundedRectangle(cornerRadius: height * 0.28, style: .continuous)
                    .fill(Color.black.opacity(0.62))
            )
            .overlay(
                RoundedRectangle(cornerRadius: height * 0.28, style: .continuous)
                    .stroke(Color.white.opacity(0.20), lineWidth: 0.5)
            )
            .accessibilityLabel("Dolby / Spatial Audio")
    }
}

/// Shared format badge overlay for album cards & album detail covers (Hi-Res, Dolby, or both).
struct AlbumCornerFormatBadges: View {
    let isHiRes: Bool
    let hasDolby: Bool
    var badgeHeight: CGFloat = 18

    private static let hiResBadgeImage = NSImage(named: "hires.png")

    var body: some View {
        if isHiRes || hasDolby {
            HStack(spacing: 4) {
                if hasDolby {
                    DolbyMarkChip(height: badgeHeight)
                }
                if isHiRes, let nsImage = Self.hiResBadgeImage {
                    Image(nsImage: nsImage)
                        .resizable()
                        .scaledToFit()
                        .frame(height: badgeHeight)
                }
            }
        }
    }
}

// MARK: - Spatial Audio Popover View

struct SpatialAudioPopoverView: View {
    @ObservedObject var vm: PlaybackViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 6) {
                DolbyInlineIcon(height: 11, color: .primary.opacity(0.9))
                Text("Spatial Audio")
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                Spacer()
                if vm.currentTrack?.isAtmosJOC == true {
                    CompactTrackBadgePill(text: "ATMOS", accent: MultichannelBadgeHelper.atmosGold)
                } else if let layout = vm.spatialChannelLayoutLabel {
                    CompactTrackBadgePill(text: layout, accent: MultichannelBadgeHelper.channelCyan)
                }
            }

            // Auto-detected Output Label
            HStack(spacing: 6) {
                Image(systemName: vm.spatialOutputTypeLabel.localizedCaseInsensitiveContains("Speaker") ? "hifispeaker.fill" : "headphones")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.cyan)
                Text(vm.spatialOutputTypeLabel)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary.opacity(0.9))
                Spacer()
                if vm.spatialLatencySeconds > 0 {
                    Text(String(format: "%.1f ms", vm.spatialLatencySeconds * 1000.0))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            let isSystemSpatialLocked = vm.isAppleAtmosActive || (vm.useAppleAtmosDecoder && vm.currentTrack?.isAtmosJOC == true)

            if vm.isDiscreteSurroundActive {
                CompactTrackBadgePill(
                    text: "Discrete HDMI · \(vm.spatialChannelLayoutLabel ?? "5.1") LPCM",
                    accent: .green
                )
            } else if vm.isAppleAtmosActive {
                CompactTrackBadgePill(
                    text: "System Spatial (AVPlayer)",
                    accent: MultichannelBadgeHelper.atmosGold
                )
            }

            if vm.currentTrack?.isAtmosJOC == true {
                Toggle("System Spatial Engine (Beta)", isOn: $vm.useAppleAtmosDecoder)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
            }

            // Mode Picker (greyed out when System Spatial AVPlayer route is active)
            VStack(alignment: .leading, spacing: 6) {
                Text("Renderer Mode")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                Picker("", selection: $vm.spatialMode) {
                    ForEach(SpatialAudioMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.radioGroup)
            }
            .disabled(isSystemSpatialLocked)
            .opacity(isSystemSpatialLocked ? 0.42 : 1.0)

            // Gain Trim Toggle (greyed out when System Spatial AVPlayer route is active)
            VStack(alignment: .leading, spacing: 6) {
                Text("Gain Trim")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                Picker("", selection: $vm.spatialGainTrim) {
                    ForEach(SpatialGainTrim.allCases, id: \.self) { trim in
                        Text(trim.displayName).tag(trim)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }
            .disabled(isSystemSpatialLocked)
            .opacity(isSystemSpatialLocked ? 0.42 : 1.0)

            Divider().opacity(0.35)

            HStack(spacing: 6) {
                Image(systemName: "info.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(.cyan)
                Text(isSystemSpatialLocked
                     ? "System Spatial controls rendering, height cues, and loudness automatically. Turn it off to switch renderer modes."
                     : "EQ, Crossfeed, ReplayGain, and Bit-Perfect are bypassed for multichannel playback.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(width: 280)
    }
}

// MARK: - DSP Quick Popover View
struct DSPSettingsView: View {
    @EnvironmentObject var playbackVM: PlaybackViewModel
    var onOpenStudio: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("DSP Quick Controls", systemImage: "dial.max")
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                Spacer()
                if playbackVM.eqEnabled || playbackVM.crossfeedEnabled {
                    Text("ACTIVE")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                }
            }

            Divider().opacity(0.4)

            // Master EQ Quick Toggle + Active Preset Summary
            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: $playbackVM.eqEnabled) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("10-Band Graphic Equalizer")
                            .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                        Text("Preset: \(playbackVM.activeEQPresetName) · Preamp \(String(format: "%+.1f dB", playbackVM.eqPreampDB))")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.small)

                // Compact 10-band mini sparkline preview
                HStack(alignment: .center, spacing: 6) {
                    HStack(spacing: 4) {
                        ForEach(0..<10, id: \.self) { index in
                            let gain = index < playbackVM.eqGains.count ? playbackVM.eqGains[index] : 0.0
                            let norm = CGFloat((max(-12, min(12, gain)) + 12.0) / 24.0)
                            ZStack(alignment: .bottom) {
                                Capsule()
                                    .fill(Color.primary.opacity(0.12))
                                    .frame(width: 4, height: 26)
                                Capsule()
                                    .fill(playbackVM.eqEnabled ? Color.accentColor : Color.gray.opacity(0.6))
                                    .frame(width: 4, height: max(4, norm * 26))
                            }
                        }
                    }

                    Spacer()

                    Button("Flat") {
                        playbackVM.resetEQToFlat()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(playbackVM.activeEQPresetName == "Flat" && abs(playbackVM.eqPreampDB) < 0.05 && playbackVM.eqGains.allSatisfy { abs($0) < 0.05 })
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            // Crossfeed Quick Toggle
            Toggle(isOn: $playbackVM.crossfeedEnabled) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Bauer Crossfeed")
                        .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                    Text("Simulates stereo speaker crosstalk for headphones")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            Button(action: onOpenStudio) {
                HStack {
                    Image(systemName: "slider.vertical.3")
                    Text("Open Equalizer Studio…")
                        .fontWeight(.semibold)
                    Spacer()
                    Text("⌘E")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)

            if playbackVM.eqEnabled || playbackVM.crossfeedEnabled {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(.blue)
                    Text("DSP active — Bit-Perfect & Hog Mode bypassed.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .frame(width: 300)
    }
}

private struct NowPlayingScrubberRow: View {
    let vm: PlaybackViewModel
    @ObservedObject var progressState: PlaybackProgressState
    let peaks: [Float]
    let accent: Color
    @Binding var isScrubberHovered: Bool

    var body: some View {
        HStack(spacing: 8) {
            Text(progressState.currentTimeString)
                .font(.system(size: 10, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .frame(width: 36, alignment: .trailing)

            GeometryReader { geo in
                let isExpanded = vm.isScrubbing || isScrubberHovered
                let width = max(1, geo.size.width)
                Group {
                    if peaks.isEmpty {
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.primary.opacity(0.1))
                                .frame(height: isExpanded ? 8 : 4)
                            Capsule()
                                .fill(
                                    LinearGradient(
                                        colors: [accent, accent.opacity(0.75)],
                                        startPoint: .leading, endPoint: .trailing
                                    )
                                )
                                .frame(
                                    width: geo.size.width * progressState.playbackProgress,
                                    height: isExpanded ? 8 : 4
                                )
                                .shadow(color: accent.opacity(isExpanded ? 0.8 : 0.5), radius: isExpanded ? 5 : 3, y: 0)
                        }
                        .animation(.spring(response: 0.3, dampingFraction: 0.6), value: isExpanded)
                    } else {
                        WaveformView(peaks: peaks, progress: progressState.playbackProgress, isExpanded: isExpanded, accentColor: accent)
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { val in
                            vm.isScrubbing = true
                            progressState.playbackProgress = max(0, min(1, val.location.x / width))
                        }
                        .onEnded { val in
                            let finalScrub = max(0, min(1, val.location.x / width))
                            progressState.playbackProgress = finalScrub
                            vm.seek(to: finalScrub)
                            vm.isScrubbing = false
                        }
                )
                .onHover { hovering in
                    isScrubberHovered = hovering
                }
                .contentShape(Rectangle())
                .frame(maxHeight: peaks.isEmpty ? (isExpanded ? 16 : 12) : (isExpanded ? 32 : 24))
            }
            .frame(height: 32)
            .frame(maxWidth: 320)

            Text("-" + progressState.totalTimeString) // Mockup has negative remaining time usually, but we use total
                .font(.system(size: 10, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .frame(width: 36, alignment: .leading)
        }
    }
}

// MARK: - Liquid Glass helper
// Uses Apple's native .glassEffect() API on macOS 26+ (Liquid Glass),
// and falls back to Material.ultraThin on older deployment targets so the
// Universal Binary still works on Intel Macs running macOS 13/14.
private extension View {
    @ViewBuilder
    func liquidGlassPill(cornerRadius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(macOS 26.0, *) {
            // Native Liquid Glass without `.interactive()` avoids _NSGlassEffectWindow CA fence churn during scrolling.
            self.glassEffect(.regular, in: shape)
        } else {
            // Fallback for macOS < 26: approximate with ultraThin material.
            self.background(shape.fill(Material.ultraThin))
                .overlay(shape.strokeBorder(Color.white.opacity(0.15), lineWidth: 1))
        }
    }
}
