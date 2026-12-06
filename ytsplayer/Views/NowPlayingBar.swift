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
    @Environment(\.openWindow) var openWindow
    
    @State private var isFavoriteLocal = false
    @State private var isQueuePresented = false
    @State private var isDSPPresented = false
    @State private var isScrubberHovered = false
    @State private var isExternalDropTargeted = false
    @StateObject private var waveform = WaveformGenerator()
    var onArtworkTap: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 0) {
            
            // ── LEFT: Artwork + Track Info ────────────────────────────────
            HStack(spacing: 12) {
                Button(action: { onArtworkTap?() }) {
                    ZStack(alignment: .bottomTrailing) {
                        artworkView
                            .frame(width: 56, height: 56)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .shadow(color: .black.opacity(0.3), radius: 5, y: 2)
                        
                        if (vm.currentTrack?.bitDepth ?? 0) >= 24 {
                            if let nsImage = NSImage(named: "hires.png") {
                                Image(nsImage: nsImage)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(height: 16)
                                    .padding(4)
                            }
                        }
                    }
                }
                .buttonStyle(.plain)
                .focusable(false)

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
                    
                    // Badges (Moved from center to under artist)
                    if vm.currentSampleRate > 0 {
                        HStack(spacing: 4) {
                            if vm.currentBitDepth >= 24 {
                                badge(text: "Hi-Res", accent: Color(red: 0.9, green: 0.75, blue: 0.2))
                            }
                            let ext = (vm.currentTrack?.filePath as NSString?)?.pathExtension.uppercased() ?? ""
                            if !ext.isEmpty { badge(text: ext) }
                            let kHz = vm.currentSampleRate / 1000
                            let rateStr = "\(kHz)kHz"
                            badge(text: rateStr)
                            if vm.currentBitDepth > 0 {
                                badge(text: "\(vm.currentBitDepth)-bit")
                            }
                        }
                        .padding(.top, 2)
                    }
                }
                .frame(minWidth: 60, alignment: .leading)
                
                // Favorite Button
                if let track = vm.currentTrack {
                    Button(action: {
                        if let _ = try? playlistManager.toggleFavorite(forTrackId: track.id) {
                            isFavoriteLocal.toggle()
                            // Update the in-memory track so it persists if we pause/play
                            // But vm.currentTrack is a struct, we can just let UI refresh
                        }
                    }) {
                        Image(systemName: isFavoriteLocal ? "heart.fill" : "heart")
                            .font(.system(size: 16))
                            .foregroundStyle(isFavoriteLocal ? Color.red : Color.primary.opacity(0.5))
                    }
                    .buttonStyle(.plain)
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
            .onAppear {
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
                    HStack(spacing: 8) {
                    Text(vm.currentTimeString)
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .frame(width: 36, alignment: .trailing)

                    GeometryReader { geo in
                        let isExpanded = vm.isScrubbing || isScrubberHovered
                        Group {
                            if waveform.peaks.isEmpty {
                                ZStack(alignment: .leading) {
                                    Capsule()
                                        .fill(Color.primary.opacity(0.1))
                                        .frame(height: isExpanded ? 8 : 4)
                                    Capsule()
                                        .fill(
                                            LinearGradient(
                                                colors: [.purple, .indigo],
                                                startPoint: .leading, endPoint: .trailing
                                            )
                                        )
                                        .frame(
                                            width: geo.size.width * vm.playbackProgress,
                                            height: isExpanded ? 8 : 4
                                        )
                                        .shadow(color: .purple.opacity(isExpanded ? 0.8 : 0.5), radius: isExpanded ? 5 : 3, y: 0)
                                }
                                .animation(.spring(response: 0.3, dampingFraction: 0.6), value: isExpanded)
                            } else {
                                WaveformView(peaks: waveform.peaks, progress: vm.playbackProgress, isExpanded: isExpanded)
                            }
                        }
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { val in
                                    vm.isScrubbing = true
                                    vm.playbackProgress = max(0, min(1, val.location.x / geo.size.width))
                                }
                                .onEnded { val in
                                    let finalScrub = max(0, min(1, val.location.x / geo.size.width))
                                    vm.playbackProgress = finalScrub
                                    vm.seek(to: finalScrub)
                                    vm.isScrubbing = false
                                }
                        )
                        .onHover { hovering in
                            isScrubberHovered = hovering
                        }
                        .contentShape(Rectangle())
                        .frame(maxHeight: waveform.peaks.isEmpty ? (isExpanded ? 16 : 12) : (isExpanded ? 32 : 24))
                    }
                    .frame(height: 32)
                    .frame(maxWidth: 320)

                    Text("-" + vm.totalTimeString) // Mockup has negative remaining time usually, but we use total
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .frame(width: 36, alignment: .leading)
                }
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
                            .foregroundStyle(vm.isShuffled ? Color.accentColor : Color.primary.opacity(0.8))
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .help(vm.isShuffled ? "Shuffle: On" : "Shuffle: Off")
                        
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
                        DSPSettingsView()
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
                            .tint(vm.isVolumeControlLocked ? Color.gray : Color.white)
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
                
                if vm.isHogMode || vm.isBitPerfect {
                    HStack(spacing: 6) {
                        if vm.isHogMode {
                            modePill(title: "Hog Mode", color: .orange)
                        }
                        if vm.isBitPerfect {
                            modePill(title: "Bit-Perfect", color: Color(red: 0.78, green: 0.52, blue: 1.0))
                        }
                    }
                    .animation(.easeInOut(duration: 0.2), value: vm.isHogMode)
                    .animation(.easeInOut(duration: 0.2), value: vm.isBitPerfect)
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
                        .fill(LinearGradient(colors: [.purple, .indigo], startPoint: .top, endPoint: .bottom))
                        .mask(
                            Rectangle()
                                .frame(width: max(0, geo.size.width * progress))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        )
                )
                .shadow(color: .purple.opacity(isExpanded ? 0.4 : 0.0), radius: isExpanded ? 4 : 0, y: 0)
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

// MARK: - DSP Settings View
struct DSPSettingsView: View {
    @EnvironmentObject var playbackVM: PlaybackViewModel
    
    let eqLabels = ["31.5", "63", "125", "250", "500", "1K", "2K", "4K", "8K", "16K"]
    
    var body: some View {
        VStack(spacing: 20) {
            HStack {
                Text("DSP Settings")
                    .font(.headline)
                Spacer()
            }
            .padding(.bottom, 10)
            
            // Crossfeed Toggle
            Toggle(isOn: $playbackVM.crossfeedEnabled) {
                VStack(alignment: .leading) {
                    Text("Bauer Crossfeed")
                        .font(.subheadline)
                        .fontWeight(.medium)
                    Text("Reduces headphone listening fatigue by simulating stereo speaker crosstalk.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .toggleStyle(SwitchToggleStyle())
            
            Divider()
            
            // EQ Toggle
            HStack {
                Toggle(isOn: $playbackVM.eqEnabled) {
                    Text("10-Band Graphic Equalizer")
                        .font(.subheadline)
                        .fontWeight(.medium)
                }
                .toggleStyle(SwitchToggleStyle())
                
                Spacer()
                
                Button("Reset") {
                    playbackVM.eqGains = Array(repeating: 0.0, count: 10)
                }
                .font(.caption)
                .foregroundColor(.accentColor)
                .disabled(!playbackVM.eqEnabled)
            }
            
            // EQ Sliders
            HStack(spacing: 12) {
                ForEach(0..<10, id: \.self) { index in
                    VStack {
                        Text(String(format: "%+d", Int(playbackVM.eqGains[index])))
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundColor(.secondary)
                            .frame(height: 12)
                        
                        // Custom vertical slider approach
                        GeometryReader { proxy in
                            ZStack(alignment: .bottom) {
                                Rectangle()
                                    .fill(Color.gray.opacity(0.2))
                                    .frame(width: 4)
                                    .cornerRadius(2)
                                
                                let normalized = (playbackVM.eqGains[index] + 12.0) / 24.0
                                
                                Rectangle()
                                    .fill(playbackVM.eqEnabled ? Color.accentColor : Color.gray)
                                    .frame(width: 4, height: CGFloat(normalized) * proxy.size.height)
                                    .cornerRadius(2)
                                
                                Circle()
                                    .fill(Color.white)
                                    .shadow(radius: 1)
                                    .frame(width: 14, height: 14)
                                    .offset(y: -CGFloat(normalized) * proxy.size.height + 7)
                            }
                            .frame(maxWidth: .infinity)
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onChanged { value in
                                        guard playbackVM.eqEnabled else { return }
                                        let percent = 1.0 - (value.location.y / proxy.size.height)
                                        let clampedPercent = max(0.0, min(1.0, percent))
                                        let db = Float(clampedPercent * 24.0 - 12.0)
                                        // Snap to 0 if close
                                        playbackVM.eqGains[index] = abs(db) < 0.5 ? 0.0 : db
                                    }
                            )
                        }
                        
                        Text(eqLabels[index])
                            .font(.system(size: 9))
                            .foregroundColor(.secondary)
                            .padding(.top, 4)
                    }
                }
            }
            .frame(height: 150)
            .opacity(playbackVM.eqEnabled ? 1.0 : 0.5)
            
            if playbackVM.eqEnabled || playbackVM.crossfeedEnabled {
                HStack {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundColor(.yellow)
                    Text("DSP is active. Output is no longer Bit-Perfect.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                .padding(.top, 10)
            }
        }
        .padding()
        .frame(width: 380)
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
            // Real Liquid Glass — physically accurate refractions + specular rim lighting.
            // .interactive() adds a tactile specular highlight on user interaction.
            self.glassEffect(.regular.interactive(), in: shape)
        } else {
            // Fallback for macOS < 26: approximate with ultraThin material.
            self.background(shape.fill(Material.ultraThin))
                .overlay(shape.strokeBorder(Color.white.opacity(0.15), lineWidth: 1))
        }
    }
}
