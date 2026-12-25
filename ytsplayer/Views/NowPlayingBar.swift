// NowPlayingBar.swift
// ytsplayer
//
// Apple Music macOS-inspired floating glass transport pill bar.
// Reads purely from PlaybackViewModel — zero audio thread interaction.

import SwiftUI
import UniformTypeIdentifiers

struct NowPlayingBar: View {
    @ObservedObject var vm: PlaybackViewModel
    @EnvironmentObject var playlistManager: PlaylistManager
    @EnvironmentObject var themeManager: ThemeManager
    @Environment(\.openWindow) var openWindow
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("showNowPlayingInspector") private var showInspector = false

    @State private var isFavoriteLocal = false
    @State private var isDSPPresented = false
    @State private var isSpatialPresented = false
    @State private var isFormatSignalPathPresented = false
    @State private var isModeSignalPathPresented = false
    @State private var isVolumePopoverPresented = false
    @State private var isEQModalPresented = false
    @State private var isExternalDropTargeted = false

    var onArtworkTap: (() -> Void)? = nil

    private var accentColor: Color {
        themeManager.accentColor.color
    }

    private var barHeight: CGFloat { 70 }
    private var barCornerRadius: CGFloat { 35 }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let isUltraNarrow = width < 540
            let showInlineVolume = width >= 560
            let showAlbumName = width >= 820
            let transportSpacing: CGFloat = width >= 720 ? 5 : 2
            let utilitySpacing: CGFloat = width >= 720 ? 5 : 2
            let volumeSliderWidth: CGFloat = width >= 900 ? 82 : (width >= 720 ? 64 : 46)
            let horizontalInset: CGFloat = width >= 720 ? 16 : (isUltraNarrow ? 8 : 10)
            let clusterSpacing: CGFloat = width >= 720 ? 14 : (isUltraNarrow ? 6 : 8)
            let rightControlWidth: CGFloat = width >= 720 ? 26 : 24

            HStack(spacing: clusterSpacing) {
                // ── LEFT: Transport Cluster (Shuffle, Prev, Play/Pause, Next, Repeat) ──
                leftTransportCluster(spacing: transportSpacing, isCompact: width < 720)
                    .fixedSize(horizontal: true, vertical: false)

                Spacer(minLength: 0)

                // ── CENTER: Translucent Track Info / Hover Scrubber Capsule ──
                NowPlayingCenterCapsule(
                    vm: vm,
                    progressState: vm.progressState,
                    accent: accentColor,
                    isFavoriteLocal: isFavoriteLocal,
                    showAlbumName: showAlbumName,
                    isUltraNarrow: isUltraNarrow,
                    availableBarWidth: width,
                    isFormatSignalPathPresented: $isFormatSignalPathPresented,
                    onArtworkTap: onArtworkTap,
                    onToggleFavorite: toggleFavorite,
                    onOpenEqualizer: { isEQModalPresented = true }
                )
                .frame(minWidth: isUltraNarrow ? 110 : 140, maxWidth: 490)
                .frame(height: 54)
                .layoutPriority(1)

                Spacer(minLength: 0)

                // ── RIGHT: Utility Cluster + Status Pill ──
                rightUtilityCluster(
                    spacing: utilitySpacing,
                    controlSize: rightControlWidth,
                    showInlineVolume: showInlineVolume,
                    volumeSliderWidth: volumeSliderWidth
                )
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, horizontalInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(height: barHeight)
        .liquidGlassPill(cornerRadius: barCornerRadius)
        .overlay(
            RoundedRectangle(cornerRadius: barCornerRadius, style: .continuous)
                .strokeBorder(accentColor, lineWidth: isExternalDropTargeted ? 2.5 : 0)
                .background(
                    RoundedRectangle(cornerRadius: barCornerRadius, style: .continuous)
                        .fill(accentColor.opacity(isExternalDropTargeted ? 0.12 : 0))
                )
                .allowsHitTesting(false)
        )
        .onDrop(of: [UTType.fileURL], isTargeted: $isExternalDropTargeted) { providers in
            ExternalDropHelper.handleExternalAudioDrop(providers: providers, playbackVM: vm)
        }
        .shadow(
            color: Color.black.opacity(colorScheme == .light ? 0.12 : 0.28),
            radius: 24,
            x: 0,
            y: 10
        )
        .padding(.horizontal, 20)
        .padding(.bottom, 22)
        .onAppear {
            isFavoriteLocal = vm.currentTrack?.isFavorite ?? false
        }
        .onChange(of: vm.currentTrack?.id) { _, _ in
            isFavoriteLocal = vm.currentTrack?.isFavorite ?? false
        }
        .onChange(of: vm.currentTrack?.isFavorite) { _, newValue in
            isFavoriteLocal = newValue ?? false
        }
        .onChange(of: vm.isEQDisabledForSpatial) { _, isDisabled in
            if isDisabled && isDSPPresented {
                isDSPPresented = false
            }
        }
        .sheet(isPresented: $isEQModalPresented) {
            EQModalView(playbackVM: vm)
        }
        .onReceive(NotificationCenter.default.publisher(for: .openEqualizerStudio)) { _ in
            isEQModalPresented = true
        }
    }

    // MARK: - Left Transport Cluster

    private func leftTransportCluster(spacing: CGFloat, isCompact: Bool) -> some View {
        HStack(spacing: spacing) {
            toggleIconButton(
                systemImage: "shuffle",
                isActive: vm.isShuffled,
                size: isCompact ? 11.5 : 12.5,
                frameSize: isCompact ? 24 : 26,
                helpText: vm.isShuffled ? "Shuffle: On" : "Shuffle: Off"
            ) {
                vm.toggleShuffle()
            }

            transportButton(
                systemImage: "backward.fill",
                size: isCompact ? 13 : 14.5,
                frameSize: isCompact ? 24 : 26,
                helpText: "Previous Track"
            ) {
                vm.skipPrevious()
            }

            playPauseButton(diameter: isCompact ? 32 : 34)

            transportButton(
                systemImage: "forward.fill",
                size: isCompact ? 13 : 14.5,
                frameSize: isCompact ? 24 : 26,
                helpText: "Next Track"
            ) {
                vm.skipNext()
            }

            toggleIconButton(
                systemImage: vm.repeatMode.systemImage,
                isActive: vm.repeatMode != .off,
                size: isCompact ? 11.5 : 12.5,
                frameSize: isCompact ? 24 : 26,
                helpText: vm.repeatMode.helpText
            ) {
                vm.cycleRepeatMode()
            }
        }
    }

    // MARK: - Right Utility Cluster

    private func rightUtilityCluster(
        spacing: CGFloat,
        controlSize: CGFloat,
        showInlineVolume: Bool,
        volumeSliderWidth: CGFloat
    ) -> some View {
        let isLyricsActive = showInspector && vm.inspectorTab == .lyrics
        let isQueueActive = showInspector && vm.inspectorTab == .queue
        let isEQDisabled = vm.isEQDisabledForSpatial
        let isEQActive = !isEQDisabled && (vm.eqEnabled || vm.crossfeedEnabled)

        let showSpatialButton = vm.isMultichannelTrack
        let showHogPill = vm.isHogMode && !vm.isSpatialActive
        let showBitPerfectPill = vm.isBitPerfect && !vm.isSpatialActive && vm.activeAudioPlaybackMode == .stereoBitPerfect
        let hasStatusPills = showSpatialButton || showHogPill || showBitPerfectPill

        return VStack(alignment: .trailing, spacing: 3) {
            HStack(spacing: spacing) {
                // Lyrics Toggle
                toggleIconButton(
                    systemImage: "quote.bubble",
                    isActive: isLyricsActive,
                    size: 13,
                    frameSize: controlSize,
                    helpText: isLyricsActive ? "Hide Lyrics" : "Lyrics"
                ) {
                    toggleInspectorTab(.lyrics)
                }

                // Queue Toggle
                toggleIconButton(
                    systemImage: "list.bullet",
                    isActive: isQueueActive,
                    size: 13,
                    frameSize: controlSize,
                    helpText: isQueueActive ? "Hide Up Next" : "Up Next"
                ) {
                    toggleInspectorTab(.queue)
                }

                // EQ / DSP Popover Button
                Button(action: { isDSPPresented.toggle() }) {
                    Image(systemName: "dial.max")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(isEQActive ? accentColor : Color.primary.opacity(0.78))
                        .frame(width: controlSize, height: controlSize)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(isEQActive ? accentColor.opacity(0.16) : Color.clear)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .focusable(false)
                .disabled(isEQDisabled)
                .grayscale(isEQDisabled ? 1.0 : 0.0)
                .opacity(isEQDisabled ? 0.38 : 1.0)
                .help(
                    isEQDisabled
                        ? "EQ is bypassed during multichannel / Spatial Audio playback"
                        : "DSP Settings (EQ & Crossfeed)"
                )
                .popover(isPresented: $isDSPPresented, arrowEdge: .top) {
                    DSPSettingsView(onOpenStudio: {
                        isDSPPresented = false
                        isEQModalPresented = true
                    })
                    .environmentObject(vm)
                }

                // Mini-Player Button
                Button(action: { openWindow(id: "MiniPlayer") }) {
                    Image(systemName: "pip.enter")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.primary.opacity(0.78))
                        .frame(width: controlSize, height: controlSize)
                        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .focusable(false)
                .help("Open Mini-Player")

                // Volume Control
                if showInlineVolume {
                    HStack(spacing: 5) {
                        Image(systemName: volumeSymbolName)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.primary.opacity(0.65))
                            .frame(width: 14, alignment: .center)

                        Slider(value: $vm.volume, in: 0...1)
                            .controlSize(.mini)
                            .tint(vm.isVolumeControlLocked ? Color.gray : accentColor)
                            .frame(width: volumeSliderWidth)
                    }
                    .padding(.leading, 3)
                    .disabled(vm.isVolumeControlLocked)
                    .opacity(vm.isVolumeControlLocked ? 0.35 : 1.0)
                    .grayscale(vm.isVolumeControlLocked ? 1.0 : 0.0)
                    .help(vm.isVolumeControlLocked ? "Volume locked during Bit-Perfect output" : "Volume")
                } else {
                    Button(action: { isVolumePopoverPresented.toggle() }) {
                        Image(systemName: volumeSymbolName)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Color.primary.opacity(0.78))
                            .frame(width: controlSize, height: controlSize)
                            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .disabled(vm.isVolumeControlLocked)
                    .opacity(vm.isVolumeControlLocked ? 0.35 : 1.0)
                    .grayscale(vm.isVolumeControlLocked ? 1.0 : 0.0)
                    .help(vm.isVolumeControlLocked ? "Volume locked during Bit-Perfect output" : "Volume")
                    .popover(isPresented: $isVolumePopoverPresented, arrowEdge: .top) {
                        HStack(spacing: 8) {
                            Image(systemName: "speaker.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                            Slider(value: $vm.volume, in: 0...1)
                                .tint(accentColor)
                                .frame(width: 120)
                            Image(systemName: "speaker.wave.3.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                    }
                }
            }

            if hasStatusPills {
                HStack(spacing: 5) {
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
                                    .font(.system(size: 8, weight: .bold))
                                    .foregroundStyle(spatialColor.opacity(0.95))
                                Text(spatialTitle)
                                    .font(.system(size: 8.5, weight: .semibold, design: .rounded))
                                    .foregroundStyle(spatialColor.opacity(0.95))
                            }
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: true)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(spatialColor.opacity(0.14)))
                            .overlay(Capsule().stroke(spatialColor.opacity(0.45), lineWidth: 0.75))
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
                            HStack(spacing: 5) {
                                if showHogPill {
                                    modePill(title: "Hog Mode", color: .orange)
                                }
                                if showBitPerfectPill {
                                    modePill(title: "Bit-Perfect", color: accentColor)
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
    }

    // MARK: - Actions

    private func toggleInspectorTab(_ tab: InspectorPanelTab) {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            if showInspector && vm.inspectorTab == tab {
                showInspector = false
            } else {
                vm.inspectorTab = tab
                showInspector = true
            }
        }
    }

    private func toggleFavorite() {
        guard let track = vm.currentTrack else { return }
        if let newState = try? playlistManager.toggleFavorite(forTrackId: track.id) {
            isFavoriteLocal = newState
            vm.setCurrentTrackFavorite(newState)
            NotificationCenter.default.post(name: .libraryDidUpdate, object: nil)
        }
    }

    // MARK: - Sub-views

    private var volumeSymbolName: String {
        if vm.volume <= 0.001 {
            return "speaker.slash.fill"
        } else if vm.volume < 0.34 {
            return "speaker.wave.1.fill"
        } else if vm.volume < 0.67 {
            return "speaker.wave.2.fill"
        } else {
            return "speaker.wave.3.fill"
        }
    }

    private func playPauseButton(diameter: CGFloat) -> some View {
        Button(action: { vm.togglePlayPause() }) {
            Image(systemName: vm.isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: diameter * 0.44, weight: .semibold))
                .foregroundStyle(.primary)
                .offset(x: vm.isPlaying ? 0 : 1)
                .frame(width: diameter, height: diameter)
                .background(
                    Circle().fill(Color.primary.opacity(colorScheme == .light ? 0.08 : 0.14))
                )
                .scaleEffect(vm.isPlaying ? 0.96 : 1.0)
                .animation(.spring(response: 0.25, dampingFraction: 0.65), value: vm.isPlaying)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(vm.currentTrack == nil)
        .opacity(vm.currentTrack == nil ? 0.45 : 1.0)
        .help(vm.isPlaying ? "Pause" : "Play")
    }

    private func transportButton(
        systemImage: String,
        size: CGFloat,
        frameSize: CGFloat,
        helpText: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(Color.primary.opacity(0.86))
                .frame(width: frameSize, height: frameSize)
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(vm.currentTrack == nil)
        .opacity(vm.currentTrack == nil ? 0.42 : 1.0)
        .help(helpText)
    }

    private func toggleIconButton(
        systemImage: String,
        isActive: Bool,
        size: CGFloat,
        frameSize: CGFloat,
        helpText: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(isActive ? accentColor : Color.primary.opacity(0.72))
                .frame(width: frameSize, height: frameSize)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isActive ? accentColor.opacity(0.16) : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help(helpText)
    }

    private func modePill(title: String, color: Color) -> some View {
        HStack(spacing: 3.5) {
            Circle()
                .fill(color)
                .frame(width: 4.5, height: 4.5)
                .shadow(color: color.opacity(0.9), radius: 2.5)
            Text(title)
                .font(.system(size: 8.5, weight: .semibold, design: .rounded))
                .foregroundStyle(color.opacity(0.95))
        }
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: true)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(
            Capsule().fill(color.opacity(0.14))
        )
        .overlay(
            Capsule().stroke(color.opacity(0.45), lineWidth: 0.75)
        )
    }
}

// MARK: - Center Translucent Track Info / Interactive Scrubber Capsule

/// Isolated child view observing `PlaybackProgressState` so timer ticks only
/// re-evaluate the center capsule rather than the whole transport bar.
private struct NowPlayingCenterCapsule: View {
    @ObservedObject var vm: PlaybackViewModel
    @ObservedObject var progressState: PlaybackProgressState
    let accent: Color
    let isFavoriteLocal: Bool
    let showAlbumName: Bool
    let isUltraNarrow: Bool
    let availableBarWidth: CGFloat
    @Binding var isFormatSignalPathPresented: Bool
    var onArtworkTap: (() -> Void)?
    let onToggleFavorite: () -> Void
    let onOpenEqualizer: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isArtworkHovered = false
    @State private var isInfoHovered = false
    @State private var isDraggingScrubber = false
    @State private var dragFraction: Double = 0.0

    private var capsuleShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
    }

    private var isScrubberVisible: Bool {
        vm.currentTrack != nil
            && vm.errorMessage == nil
            && !isFormatSignalPathPresented
            && (isInfoHovered || isDraggingScrubber)
    }

    private var displayedProgress: Double {
        let raw = isDraggingScrubber ? dragFraction : progressState.playbackProgress
        return min(1.0, max(0.0, raw.isFinite ? raw : 0.0))
    }

    private var resolvedDuration: Double {
        if let dur = vm.currentTrack?.duration, dur.isFinite, dur > 0 {
            return dur
        }
        return Self.parseTimeString(progressState.totalTimeString) ?? 0
    }

    private var elapsedLabel: String {
        if isDraggingScrubber {
            return Self.formatTime(resolvedDuration * displayedProgress)
        }
        return progressState.currentTimeString
    }

    private var remainingLabel: String {
        let total = resolvedDuration
        if isDraggingScrubber {
            let rem = max(0, total - (total * displayedProgress))
            return "-\(Self.formatTime(rem))"
        }
        let elapsed = Self.parseTimeString(progressState.currentTimeString) ?? (total * displayedProgress)
        if total > 0 {
            return "-\(Self.formatTime(max(0, total - elapsed)))"
        }
        return "-\(progressState.totalTimeString)"
    }

    private var artworkDimension: CGFloat {
        isUltraNarrow ? 34 : 40
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            HStack(spacing: isUltraNarrow ? 7 : 9) {
                // Album Artwork (hover shows centered expand icon; click opens Full-Screen Player)
                artworkButton

                // Center Content: Error OR Default Info crossfaded with Interactive Scrubber
                if let err = vm.errorMessage {
                    errorBanner(err)
                } else {
                    ZStack {
                        // Default Info Layer
                        defaultInfoContent
                            .opacity(isScrubberVisible ? 0 : 1)
                            .allowsHitTesting(!isScrubberVisible)

                        // Hover / Scrubbing Layer
                        if vm.currentTrack != nil {
                            interactiveScrubberLayer
                                .opacity(isScrubberVisible ? 1 : 0)
                                .allowsHitTesting(isScrubberVisible)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        withAnimation(.easeInOut(duration: 0.16)) {
                            isInfoHovered = hovering
                        }
                    }
                }

                // Persistent Favorite Heart Button (stays clickable even while hovering info strip)
                if vm.currentTrack != nil && !isUltraNarrow {
                    Button(action: onToggleFavorite) {
                        Image(systemName: isFavoriteLocal ? "heart.fill" : "heart")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(isFavoriteLocal ? Color.red : Color.primary.opacity(0.48))
                            .frame(width: 24, height: 24)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .help(isFavoriteLocal ? "Remove from Favorites" : "Add to Favorites")
                }
            }
            .padding(.leading, isUltraNarrow ? 6 : 7)
            .padding(.trailing, isUltraNarrow ? 8 : 9)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Flush Subtle Hairline Progress Bar along the bottom edge (default state)
            if vm.currentTrack != nil && vm.errorMessage == nil {
                GeometryReader { barGeo in
                    ZStack(alignment: .leading) {
                        Rectangle()
                            .fill(Color.primary.opacity(0.10))
                        Rectangle()
                            .fill(
                                LinearGradient(
                                    colors: [accent, accent.opacity(0.78)],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .frame(width: max(0, barGeo.size.width * displayedProgress))
                    }
                }
                .frame(height: 2.5)
                .opacity(isScrubberVisible ? 0 : 1)
                .animation(.easeInOut(duration: 0.16), value: isScrubberVisible)
                .allowsHitTesting(false)
            }
        }
        .background(
            capsuleShape.fill(
                colorScheme == .light
                    ? Color.black.opacity(0.045)
                    : Color.white.opacity(0.06)
            )
        )
        .overlay(
            capsuleShape.strokeBorder(
                colorScheme == .light
                    ? Color.black.opacity(0.09)
                    : Color.white.opacity(0.13),
                lineWidth: 0.75
            )
        )
        .clipShape(capsuleShape)
        .contentShape(capsuleShape)
        .modifier(TrackShowInFinderContextMenu(track: vm.currentTrack))
        .onChange(of: vm.currentTrack?.id) { _, _ in
            if isDraggingScrubber {
                isDraggingScrubber = false
            }
        }
    }

    // MARK: - Artwork

    private var artworkButton: some View {
        Button(action: { onArtworkTap?() }) {
            ZStack {
                artworkView
                    .frame(width: artworkDimension, height: artworkDimension)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .shadow(color: .black.opacity(0.24), radius: 3, y: 1)

                if isArtworkHovered && vm.currentTrack != nil {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.black.opacity(0.50))
                        .frame(width: artworkDimension, height: artworkDimension)
                        .overlay(
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                        )
                        .transition(.opacity)
                }
            }
            .frame(width: artworkDimension, height: artworkDimension)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.14)) {
                isArtworkHovered = hovering
            }
        }
        .help(vm.currentTrack != nil ? "Open Full-Screen Player" : "")
        .modifier(TrackShowInFinderContextMenu(track: vm.currentTrack))
    }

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
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(
                LinearGradient(
                    colors: [
                        Color(hue: 0.72, saturation: 0.72, brightness: 0.42),
                        Color(hue: 0.62, saturation: 0.58, brightness: 0.22)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .overlay(
                Image(systemName: "music.note")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.white.opacity(0.65))
            )
    }

    // MARK: - Default Info Layer

    private var defaultInfoContent: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let track = vm.currentTrack {
                Text(track.title)
                    .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                HStack(spacing: 6) {
                    Text(subtitleText(for: track))
                        .font(.system(size: 11, design: .rounded))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(0)

                    if !isUltraNarrow && (vm.currentSampleRate > 0 || MultichannelBadgeHelper.isMultichannel(track)) {
                        Spacer(minLength: 4)
                        formatBadgesView(for: track)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
            } else {
                Text("Nothing Playing")
                    .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text("Select a track to begin")
                    .font(.system(size: 10.5, design: .rounded))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 2)
        .popover(isPresented: $isFormatSignalPathPresented, arrowEdge: .top) {
            SignalPathPopoverView(
                playbackVM: vm,
                onOpenEqualizer: onOpenEqualizer
            )
        }
    }

    private func subtitleText(for track: TrackViewModel) -> String {
        let artist = track.artistName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let album = track.albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if showAlbumName && !artist.isEmpty && !album.isEmpty {
            return "\(artist) — \(album)"
        }
        if !artist.isEmpty {
            return artist
        }
        return album
    }

    @ViewBuilder
    private func formatBadgesView(for track: TrackViewModel) -> some View {
        let ext = (track.filePath as NSString).pathExtension
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()

        Button(action: { isFormatSignalPathPresented.toggle() }) {
            if MultichannelBadgeHelper.isMultichannel(track) {
                HStack(spacing: 4) {
                    dolbyLogoChip
                    if availableBarWidth >= 660 {
                        dolbyQualifierLabel(for: track)
                    }
                    if !ext.isEmpty {
                        compactBadge(text: ext, accent: .primary)
                    }
                }
            } else {
                let kHzText = Self.formatSampleRate(vm.currentSampleRate)
                let bitDepth = vm.currentBitDepth
                let isHiRes = bitDepth >= 24

                HStack(spacing: 3.5) {
                    if isHiRes && availableBarWidth >= 740 {
                        compactBadge(text: "Hi-Res", accent: Color(red: 0.9, green: 0.75, blue: 0.2))
                    }
                    if !ext.isEmpty {
                        compactBadge(text: ext, accent: .primary)
                    }
                    if availableBarWidth >= 620 && !kHzText.isEmpty {
                        compactBadge(text: kHzText, accent: .primary)
                    }
                    if availableBarWidth >= 680 && bitDepth > 0 {
                        compactBadge(text: "\(bitDepth)-bit", accent: .primary)
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .focusable(false)
        .lineLimit(1)
        .help("Inspect Live Signal Path & Output Device")
    }

    private var dolbyLogoChip: some View {
        DolbyDoubleDLogo()
            .fill(Color.primary.opacity(0.88))
            .frame(width: 15, height: 7.5)
            .padding(.horizontal, 4.5)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(Color.primary.opacity(0.10)))
            .overlay(Capsule().stroke(Color.primary.opacity(0.22), lineWidth: 0.7))
    }

    @ViewBuilder
    private func dolbyQualifierLabel(for track: TrackViewModel) -> some View {
        if track.isAtmosJOC {
            Text("Atmos")
                .font(.system(size: 9, weight: .semibold, design: .rounded))
                .foregroundStyle(MultichannelBadgeHelper.atmosGold)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: true)
        } else if let layout = MultichannelBadgeHelper.channelBadgeText(for: track) {
            Text(layout)
                .font(.system(size: 9, weight: .semibold, design: .rounded))
                .foregroundStyle(MultichannelBadgeHelper.channelCyan.opacity(0.92))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: true)
        }
    }

    private func compactBadge(text: String, accent: Color) -> some View {
        Text(text)
            .font(.system(size: 8.5, weight: .semibold, design: .rounded))
            .textCase(.uppercase)
            .tracking(0.35)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: true)
            .padding(.horizontal, 4.5)
            .padding(.vertical, 1.5)
            .foregroundStyle(accent.opacity(0.88))
            .background(
                Capsule()
                    .fill(accent == .primary ? Color.primary.opacity(0.06) : accent.opacity(0.10))
            )
            .overlay(
                Capsule()
                    .stroke(accent.opacity(accent == .primary ? 0.24 : 0.40), lineWidth: 0.7)
            )
    }

    // MARK: - Interactive Pill Scrubber Layer (Hover / Scrubbing)

    private var interactiveScrubberLayer: some View {
        HStack(spacing: isUltraNarrow ? 4 : 8) {
            Text(elapsedLabel)
                .font(.system(size: isUltraNarrow ? 9 : 10, weight: .medium, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(minWidth: isUltraNarrow ? 0 : 28, alignment: .trailing)

            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let trackHeight: CGFloat = isDraggingScrubber ? 8 : 6
                let filledWidth = max(0, min(width, width * displayedProgress))

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(colorScheme == .light ? 0.14 : 0.18))
                        .frame(height: trackHeight)

                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [accent, accent.opacity(0.78)],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: filledWidth, height: trackHeight)
                        .shadow(color: accent.opacity(isDraggingScrubber ? 0.55 : 0.28), radius: isDraggingScrubber ? 4 : 2, y: 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .animation(.spring(response: 0.22, dampingFraction: 0.75), value: isDraggingScrubber)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { val in
                            let fraction = max(0.0, min(1.0, val.location.x / width))
                            if !isDraggingScrubber {
                                isDraggingScrubber = true
                            }
                            if !vm.isScrubbing {
                                vm.isScrubbing = true
                            }
                            dragFraction = fraction
                        }
                        .onEnded { val in
                            let finalFraction = max(0.0, min(1.0, val.location.x / width))
                            dragFraction = finalFraction
                            progressState.playbackProgress = finalFraction
                            vm.isScrubbing = false
                            vm.seek(to: finalFraction)
                            isDraggingScrubber = false
                        }
                )
            }
            .frame(height: 28)

            Text(remainingLabel)
                .font(.system(size: isUltraNarrow ? 9 : 10, weight: .medium, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(minWidth: isUltraNarrow ? 0 : 32, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Error Banner

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(.white)
            Text(message)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity)
        .background(Color.red.opacity(0.84), in: Capsule())
        .help(message)
    }

    // MARK: - Formatting Helpers

    private static func formatSampleRate(_ hz: Int) -> String {
        guard hz > 0 else { return "" }
        let kHz = Double(hz) / 1000.0
        if abs(kHz - kHz.rounded()) < 0.01 {
            return "\(Int(kHz.rounded()))kHz"
        }
        return String(format: "%.1fkHz", kHz)
    }

    private static func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds > 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }

    private static func parseTimeString(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: ":").compactMap { Int($0) }
        guard !parts.isEmpty else { return nil }
        if parts.count == 2 {
            return Double(parts[0] * 60 + parts[1])
        } else if parts.count == 3 {
            return Double(parts[0] * 3600 + parts[1] * 60 + parts[2])
        }
        return nil
    }
}

private struct TrackShowInFinderContextMenu: ViewModifier {
    let track: TrackViewModel?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let track {
            content.contextMenu {
                Button {
                    PlaybackViewModel.showInFinder(path: track.filePath)
                } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
            }
        } else {
            content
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

// MARK: - Shared Spatial Audio Controls Section

/// Reusable master Spatial Audio toggle + collapsible configuration dropdown.
/// Shared across Settings → Audio, SignalPathPopoverView, and NowPlayingBar's Spatial popover.
struct SpatialAudioControlsSection: View {
    @ObservedObject var vm: PlaybackViewModel
    var isCompact: Bool = false
    var initiallyExpanded: Bool = true
    @State private var isExpanded: Bool

    private static let orderedModes: [SpatialAudioMode] = [.off, .default, .dryStudio, .movie]

    init(vm: PlaybackViewModel, isCompact: Bool = false, initiallyExpanded: Bool = true) {
        self.vm = vm
        self.isCompact = isCompact
        self.initiallyExpanded = initiallyExpanded
        self._isExpanded = State(initialValue: vm.isSpatialAudioEnabled && initiallyExpanded)
    }

    private var isSystemSpatialLocked: Bool {
        vm.useAppleAtmosDecoder || vm.isAppleAtmosActive
    }

    private var masterSubtitle: String {
        guard vm.isSpatialAudioEnabled else {
            return "Binaural spatial rendering for multichannel tracks"
        }
        if isSystemSpatialLocked {
            return "System Spatial Engine (Beta)"
        }
        return vm.spatialMode.displayName
    }

    var body: some View {
        VStack(alignment: .leading, spacing: isExpanded && vm.isSpatialAudioEnabled ? 10 : 0) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1.5) {
                    Text("Spatial Audio")
                        .font(.system(size: isCompact ? 12 : 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)
                    Text(masterSubtitle)
                        .font(.system(size: isCompact ? 10 : 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if vm.isSpatialAudioEnabled {
                    Button(action: {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isExpanded.toggle()
                        }
                    }) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .help(isExpanded ? "Hide Spatial Audio options" : "Show Spatial Audio options")
                }

                Toggle("", isOn: Binding(
                    get: { vm.isSpatialAudioEnabled },
                    set: { enabled in
                        withAnimation(.easeInOut(duration: 0.2)) {
                            vm.setSpatialAudioEnabled(enabled)
                            isExpanded = enabled
                        }
                    }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            if vm.isSpatialAudioEnabled && isExpanded {
                VStack(alignment: .leading, spacing: 10) {
                    Divider().opacity(0.35)

                    // Renderer Mode Dropdown
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Renderer Mode")
                            .font(.system(size: isCompact ? 10.5 : 11.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(.secondary)
                        Picker("", selection: $vm.spatialMode) {
                            ForEach(Self.orderedModes, id: \.self) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .disabled(isSystemSpatialLocked)
                    .opacity(isSystemSpatialLocked ? 0.42 : 1.0)

                    // Gain Trim
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Gain Trim")
                            .font(.system(size: isCompact ? 10.5 : 11.5, weight: .semibold, design: .rounded))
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

                    Divider().opacity(0.25)

                    // Discrete HDMI 5.1/7.1 LPCM Toggle
                    HStack(alignment: .center, spacing: 8) {
                        VStack(alignment: .leading, spacing: 1.5) {
                            Text("Discrete HDMI 5.1/7.1 LPCM")
                                .font(.system(size: isCompact ? 11.5 : 12.5, weight: .semibold, design: .rounded))
                            Text("Applies on >2ch outputs; stereo falls back to Spatial / downmix.")
                                .font(.system(size: isCompact ? 9.5 : 10.5))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 4)
                        Toggle("", isOn: $vm.hdmiDiscreteSurroundEnabled)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }

                    // System Spatial Engine (Beta) Toggle
                    HStack(alignment: .center, spacing: 8) {
                        VStack(alignment: .leading, spacing: 1.5) {
                            Text("System Spatial Engine (Beta)")
                                .font(.system(size: isCompact ? 11.5 : 12.5, weight: .semibold, design: .rounded))
                            Text("Overrides Renderer Mode & Gain Trim on Atmos JOC tracks using macOS AVPlayer.")
                                .font(.system(size: isCompact ? 9.5 : 10.5))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 4)
                        Toggle("", isOn: $vm.useAppleAtmosDecoder)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(isCompact ? 10 : 0)
        .background {
            if isCompact {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
            }
        }
        .onChange(of: vm.isSpatialAudioEnabled) { _, enabled in
            withAnimation(.easeInOut(duration: 0.2)) {
                isExpanded = enabled
            }
        }
    }
}

// MARK: - Spatial Audio Popover View

struct SpatialAudioPopoverView: View {
    @ObservedObject var vm: PlaybackViewModel

    var body: some View {
        let isSystemSpatialLocked = vm.useAppleAtmosDecoder || vm.isAppleAtmosActive

        VStack(alignment: .leading, spacing: 12) {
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

            SpatialAudioControlsSection(vm: vm, isCompact: true, initiallyExpanded: true)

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
        .frame(width: 296)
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
