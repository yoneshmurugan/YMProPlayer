// FullScreenPlayerView.swift
// ytsplayer
//
// Full-screen Now Playing experience with centered artwork, live transport
// controls, interactive scrubber, clickable links, and synced Lyrics / Metadata.

import SwiftUI
import GRDB

struct FullScreenPlayerView: View {
    @ObservedObject var vm: PlaybackViewModel
    let database: DatabasePool
    @Binding var isPresented: Bool

    var body: some View {
        FullScreenPlayerContent(
            playbackVM: vm,
            database: database,
            onDismiss: {
                withAnimation(.spring(response: 0.38, dampingFraction: 0.84)) {
                    isPresented = false
                }
            }
        )
        .environmentObject(vm)
    }
}

struct FullScreenPlayerContent: View {
    @ObservedObject var playbackVM: PlaybackViewModel
    let database: DatabasePool
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var themeManager: ThemeManager

    @State private var selectedRightTab: Int = 0 // 0 = Lyrics, 1 = Metadata
    @State private var albumYear: Int? = nil
    @State private var isArtistHovered = false
    @State private var isAlbumHovered = false

    private var track: TrackViewModel? { playbackVM.currentTrack }
    private var accentColor: Color { themeManager.accentColor.color }

    private var albumSubtitleText: String {
        let base = track?.albumTitle ?? "Unknown Album"
        if let albumYear, albumYear > 0 {
            return "\(base) • \(albumYear)"
        }
        return base
    }

    var body: some View {
        GeometryReader { geo in
            let isCompactWidth = geo.size.width < 900
            let maxSafeArtHeight = max(220, geo.size.height - 405)
            let desiredArtSize = min(geo.size.height * 0.45, geo.size.width * 0.28, maxSafeArtHeight)
            let artSize = min(max(desiredArtSize, 230), isCompactWidth ? 285 : 370)
            let controlWidth = max(270, min(artSize, 360))
            let leftColumnWidth = max(artSize + 44, isCompactWidth ? 300 : 380)

            VStack(spacing: 0) {
                topBar

                HStack(alignment: .center, spacing: isCompactWidth ? 32 : 58) {
                    // LEFT: Artwork, Track Info, Badges, Scrubber & Transport
                    VStack(spacing: 0) {
                        artworkView(size: artSize)
                            .contextMenu { showInFinderMenuItems }

                        Spacer().frame(height: 22)

                        // Centered Track Metadata & Clickable Links
                        VStack(spacing: 5) {
                            Text(track?.title ?? "Nothing Playing")
                                .font(.system(size: 22, weight: .bold, design: .rounded))
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.center)
                                .lineLimit(2)

                            Button {
                                guard let track else { return }
                                onDismiss()
                                playbackVM.navigateToArtist(for: track)
                            } label: {
                                Text(track?.artistName ?? "Unknown Artist")
                                    .font(.system(size: 14.5, weight: .medium))
                                    .foregroundStyle(isArtistHovered ? Color.primary : Color.primary.opacity(0.68))
                                    .underline(isArtistHovered)
                                    .lineLimit(1)
                            }
                            .buttonStyle(.plain)
                            .focusable(false)
                            .disabled(track == nil)
                            .onHover { isArtistHovered = $0 }

                            Button {
                                guard let track else { return }
                                onDismiss()
                                playbackVM.navigateToAlbum(for: track)
                            } label: {
                                Text(albumSubtitleText)
                                    .font(.system(size: 12.5, weight: .regular))
                                    .foregroundStyle(isAlbumHovered ? Color.primary.opacity(0.88) : Color.primary.opacity(0.46))
                                    .underline(isAlbumHovered)
                                    .lineLimit(1)
                            }
                            .buttonStyle(.plain)
                            .focusable(false)
                            .disabled(track == nil)
                            .onHover { isAlbumHovered = $0 }
                        }
                        .frame(maxWidth: leftColumnWidth)
                        .contentShape(Rectangle())
                        .contextMenu { showInFinderMenuItems }

                        Spacer().frame(height: 15)

                        audioSpecBadges

                        Spacer().frame(height: 24)

                        FullScreenScrubberControl(
                            playbackVM: playbackVM,
                            progressState: playbackVM.progressState,
                            accent: accentColor
                        )
                        .frame(width: controlWidth)

                        Spacer().frame(height: 16)

                        transportBar
                            .frame(width: controlWidth)
                    }
                    .frame(width: leftColumnWidth)

                    // RIGHT: Centered Pill Switcher + Lyrics / Metadata
                    VStack(spacing: 14) {
                        rightTabPill

                        LyricsOverlayView(
                            database: database,
                            externalSelectedTab: $selectedRightTab,
                            showEmbeddedPicker: false,
                            alignLeading: true
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .padding(.horizontal, isCompactWidth ? 30 : 54)
                .padding(.bottom, 30)
                .padding(.top, 6)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(backgroundLayer)
        .onAppear { loadAlbumYear() }
        .onChange(of: track?.id) { _, _ in loadAlbumYear() }
        .onKeyPress(.escape) {
            onDismiss()
            return .handled
        }
    }

    // MARK: - Top Bar

    private var topBar: some View {
        ZStack {
            VStack(spacing: 1) {
                Text("YM Pro")
                    .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary.opacity(0.9))
                Text("Now Playing")
                    .font(.system(size: 10.5, weight: .regular))
                    .foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary.opacity(0.85))
                        .frame(width: 30, height: 30)
                        .background(
                            colorScheme == .light ? Color.black.opacity(0.06) : Color.white.opacity(0.08),
                            in: Circle()
                        )
                        .overlay(
                            Circle()
                                .stroke(
                                    colorScheme == .light ? Color.black.opacity(0.10) : Color.white.opacity(0.16),
                                    lineWidth: 0.8
                                )
                        )
                }
                .buttonStyle(.plain)
                .focusable(false)
                .keyboardShortcut(.escape, modifiers: [])
                .help("Close Full-Screen Player")
            }
        }
        .padding(.horizontal, 26)
        .padding(.top, 18)
        .padding(.bottom, 10)
    }

    // MARK: - Background

    private var backgroundLayer: some View {
        let colors = ThemePalette.canvasGradientColors(for: colorScheme)
        return ZStack {
            LinearGradient(
                colors: colors,
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            // Subtle ambient top-left glow behind artwork
            RadialGradient(
                colors: [
                    accentColor.opacity(colorScheme == .light ? 0.14 : 0.24),
                    Color.clear
                ],
                center: UnitPoint(x: 0.24, y: 0.34),
                startRadius: 20,
                endRadius: 460
            )

            // Subtle secondary atmospheric glow behind lyrics
            RadialGradient(
                colors: [
                    ThemePalette.primaryGlowColor(for: colorScheme).opacity(colorScheme == .light ? 0.8 : 0.75),
                    Color.clear
                ],
                center: UnitPoint(x: 0.78, y: 0.22),
                startRadius: 40,
                endRadius: 520
            )
        }
        .ignoresSafeArea()
    }

    // MARK: - Artwork

    private func artworkView(size: CGFloat) -> some View {
        ZStack(alignment: .bottomTrailing) {
            if let path = track?.albumArtworkPath,
               let cacheDir = ImageDownsampler.artworkCacheDirectory() {
                CachedAsyncImage(url: cacheDir.appendingPathComponent(path)) {
                    artworkPlaceholder(size: size)
                }
                .scaledToFill()
            } else {
                artworkPlaceholder(size: size)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(
                    colorScheme == .light ? Color.black.opacity(0.10) : Color.white.opacity(0.22),
                    lineWidth: 1.0
                )
        )
        .shadow(
            color: colorScheme == .light
                ? Color.black.opacity(0.16)
                : accentColor.opacity(0.22),
            radius: 34,
            y: 16
        )
        .shadow(color: Color.black.opacity(colorScheme == .light ? 0.08 : 0.48), radius: 22, y: 12)
    }

    private func artworkPlaceholder(size: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(Color.primary.opacity(0.08))
            .frame(width: size, height: size)
            .overlay(
                Image(systemName: "music.note")
                    .font(.system(size: size * 0.26, weight: .light))
                    .foregroundStyle(.primary.opacity(0.28))
            )
    }

    // MARK: - Spec Badges Row

    @ViewBuilder
    private var audioSpecBadges: some View {
        if let err = playbackVM.errorMessage {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                Text(err)
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.red.opacity(0.82), in: Capsule())
        } else if let track, playbackVM.currentSampleRate > 0 {
            let ext = (track.filePath as NSString).pathExtension.uppercased()
            let rate = formatSampleRateShort(playbackVM.currentSampleRate)
            let depth = playbackVM.currentBitDepth > 0 ? playbackVM.currentBitDepth : track.bitDepth
            let isMulti = MultichannelBadgeHelper.isMultichannel(track)

            HStack(spacing: 6) {
                if !ext.isEmpty {
                    specPill(ext)
                }

                if isMulti {
                    if playbackVM.isSpatialActive || playbackVM.isAppleAtmosActive {
                        specPill("SPATIAL", icon: "person.wave.2.fill")
                    } else if let layout = MultichannelBadgeHelper.channelBadgeText(for: track) {
                        specPill(layout)
                    }

                    if track.isAtmosJOC {
                        atmosPill
                    } else {
                        HStack(spacing: 0) {
                            DolbyDoubleDLogo()
                                .fill(colorScheme == .light ? Color.primary.opacity(0.85) : Color.white.opacity(0.9))
                                .frame(width: 19, height: 8.5)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4.5)
                        .background(pillFill(tint: nil), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(pillStroke(tint: nil), lineWidth: 0.75))
                    }
                } else if depth >= 24 || playbackVM.currentSampleRate >= 96_000 {
                    specPill("HI-RES", tint: MultichannelBadgeHelper.atmosGold)
                }

                if depth > 0 {
                    specPill("\(rate) · \(depth)-bit")
                } else {
                    specPill(rate)
                }
            }
        }
    }

    private func specPill(_ text: String, icon: String? = nil, tint: Color? = nil) -> some View {
        HStack(spacing: 4) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 8.5, weight: .semibold))
            }
            Text(text)
                .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                .tracking(0.3)
        }
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: true)
        .foregroundStyle(tint?.opacity(0.95) ?? Color.primary.opacity(0.84))
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(pillFill(tint: tint), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(pillStroke(tint: tint), lineWidth: 0.75))
    }

    private var atmosPill: some View {
        let gold = MultichannelBadgeHelper.atmosGold
        return HStack(spacing: 4) {
            DolbyDoubleDLogo()
                .fill(gold)
                .frame(width: 15, height: 7)
            Text("ATMOS")
                .font(.system(size: 9.5, weight: .bold, design: .rounded))
                .tracking(0.35)
                .foregroundStyle(gold)
        }
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: true)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(pillFill(tint: gold), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(pillStroke(tint: gold), lineWidth: 0.75))
    }

    private func pillFill(tint: Color?) -> Color {
        if let tint {
            return tint.opacity(colorScheme == .light ? 0.14 : 0.16)
        }
        return colorScheme == .light ? Color.black.opacity(0.055) : Color.white.opacity(0.08)
    }

    private func pillStroke(tint: Color?) -> Color {
        if let tint {
            return tint.opacity(colorScheme == .light ? 0.42 : 0.36)
        }
        return colorScheme == .light ? Color.black.opacity(0.11) : Color.white.opacity(0.16)
    }

    // MARK: - Transport Row

    private var transportBar: some View {
        HStack(spacing: 0) {
            Button { playbackVM.toggleShuffle() } label: {
                Image(systemName: "shuffle")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(playbackVM.isShuffled ? accentColor : Color.primary.opacity(0.68))
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help("Shuffle")

            Spacer(minLength: 4)

            HStack(spacing: 18) {
                Button { playbackVM.skipPrevious() } label: {
                    Image(systemName: "backward.end.fill")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.92))
                }
                .buttonStyle(.plain)
                .focusable(false)
                .disabled(track == nil)
                .help("Previous Track")

                Button { playbackVM.togglePlayPause() } label: {
                    ZStack {
                        Circle()
                            .fill(colorScheme == .light ? Color.primary : Color.white)
                            .frame(width: 50, height: 50)
                            .shadow(
                                color: (colorScheme == .light ? Color.black : Color.white).opacity(0.24),
                                radius: 14,
                                y: 2
                            )
                        Image(systemName: playbackVM.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 19, weight: .bold))
                            .foregroundStyle(colorScheme == .light ? Color.white : Color(red: 0.08, green: 0.06, blue: 0.14))
                            .offset(x: playbackVM.isPlaying ? 0 : 1.5)
                    }
                }
                .buttonStyle(.plain)
                .focusable(false)
                .disabled(track == nil)
                .help(playbackVM.isPlaying ? "Pause" : "Play")

                Button { playbackVM.skipNext() } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.92))
                }
                .buttonStyle(.plain)
                .focusable(false)
                .disabled(track == nil)
                .help("Next Track")
            }

            Spacer(minLength: 4)

            HStack(spacing: 12) {
                Button { playbackVM.cycleRepeatMode() } label: {
                    Image(systemName: playbackVM.repeatMode == .one ? "repeat.1" : "repeat")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(playbackVM.repeatMode == .off ? Color.primary.opacity(0.68) : accentColor)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .focusable(false)
                .help("Repeat Mode")

                Button {
                    guard let track else { return }
                    playbackVM.toggleFavorite(for: track)
                } label: {
                    let isFav = track?.isFavorite == true
                    Image(systemName: isFav ? "heart.fill" : "heart")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(isFav ? accentColor : Color.primary.opacity(0.68))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .focusable(false)
                .disabled(track == nil)
                .help(track?.isFavorite == true ? "Remove Favorite" : "Favorite")
            }
        }
    }

    // MARK: - Right Pill Switcher

    private var rightTabPill: some View {
        HStack(spacing: 4) {
            tabPillButton("Lyrics", tag: 0)
            tabPillButton("Metadata", tag: 1)
        }
        .padding(3.5)
        .background(
            colorScheme == .light ? Color.black.opacity(0.06) : Color.white.opacity(0.07),
            in: Capsule()
        )
        .overlay(
            Capsule()
                .stroke(
                    colorScheme == .light ? Color.black.opacity(0.09) : Color.white.opacity(0.14),
                    lineWidth: 0.75
                )
        )
        .padding(.top, 10)
    }

    private func tabPillButton(_ title: String, tag: Int) -> some View {
        let isSelected = selectedRightTab == tag
        return Button {
            withAnimation(.easeInOut(duration: 0.18)) {
                selectedRightTab = tag
            }
        } label: {
            Text(title)
                .font(.system(size: 12, weight: isSelected ? .semibold : .medium, design: .rounded))
                .foregroundStyle(isSelected ? Color.white : Color.primary.opacity(0.70))
                .padding(.horizontal, 18)
                .padding(.vertical, 5.5)
                .background {
                    if isSelected {
                        Capsule()
                            .fill(accentColor)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    // MARK: - Context Menu & Helpers

    @ViewBuilder
    private var showInFinderMenuItems: some View {
        if let track {
            TrackLocationMenuItems(track: track, playbackVM: playbackVM)
        }
        if let artPath = track?.albumArtworkPath,
           let cacheDir = ImageDownsampler.artworkCacheDirectory() {
            Button {
                NSWorkspace.shared.open(cacheDir.appendingPathComponent(artPath))
            } label: {
                Label("Open Artwork", systemImage: "photo")
            }
        }
    }

    private func loadAlbumYear() {
        guard let currentTrack = track, currentTrack.id > 0 else {
            albumYear = nil
            return
        }
        let trackId = currentTrack.id
        let fetchedYear: Int? = (try? database.read { conn -> Int? in
            try Int.fetchOne(
                conn,
                sql: """
                    SELECT albums.year
                    FROM tracks
                    LEFT JOIN albums ON albums.id = tracks.albumId
                    WHERE tracks.id = ?
                    LIMIT 1
                    """,
                arguments: [trackId]
            )
        }) ?? nil
        albumYear = fetchedYear
    }

    private func formatSampleRateShort(_ hz: Int) -> String {
        let kHz = hz / 1000
        let rem = hz % 1000
        return rem == 0 ? "\(kHz) kHz" : "\(kHz).\(rem / 100) kHz"
    }
}

// MARK: - Isolated Full-Screen Scrubber Control

private struct FullScreenScrubberControl: View {
    @ObservedObject var playbackVM: PlaybackViewModel
    @ObservedObject var progressState: PlaybackProgressState
    let accent: Color

    @Environment(\.colorScheme) private var colorScheme
    @State private var isDragging = false
    @State private var dragFraction: Double = 0.0

    private var displayedProgress: Double {
        let raw = isDragging ? dragFraction : progressState.playbackProgress
        return min(1.0, max(0.0, raw.isFinite ? raw : 0.0))
    }

    private var duration: Double {
        if let dur = playbackVM.currentTrack?.duration, dur.isFinite, dur > 0 {
            return dur
        }
        return 0
    }

    private var elapsedLabel: String {
        if isDragging, duration > 0 {
            return formatTime(duration * displayedProgress)
        }
        return progressState.currentTimeString
    }

    private var remainingLabel: String {
        guard duration > 0 else { return "-0:00" }
        let remaining = max(0, duration * (1.0 - displayedProgress))
        return "-\(formatTime(remaining))"
    }

    var body: some View {
        VStack(spacing: 7) {
            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let fillWidth = width * displayedProgress
                let knobSize: CGFloat = isDragging ? 13 : 10.5

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(colorScheme == .light ? Color.black.opacity(0.12) : Color.white.opacity(0.16))
                        .frame(height: 4)

                    if progressState.bufferProgress < 0.999 && progressState.bufferProgress > 0 {
                        Capsule()
                            .fill(colorScheme == .light ? Color.black.opacity(0.22) : Color.white.opacity(0.28))
                            .frame(width: max(0, width * min(1.0, progressState.bufferProgress)), height: 4)
                            .animation(.easeOut(duration: 0.18), value: progressState.bufferProgress)
                    }

                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [accent.opacity(0.85), accent],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: max(0, fillWidth), height: 4)

                    Circle()
                        .fill(colorScheme == .light ? accent : Color.white)
                        .frame(width: knobSize, height: knobSize)
                        .shadow(color: Color.black.opacity(0.32), radius: 4, y: 1)
                        .offset(x: min(max(0, fillWidth - knobSize / 2), width - knobSize))
                }
                .frame(height: 18)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard playbackVM.currentTrack != nil else { return }
                            isDragging = true
                            dragFraction = min(1.0, max(0.0, Double(value.location.x / width)))
                        }
                        .onEnded { value in
                            guard playbackVM.currentTrack != nil else { return }
                            let target = min(1.0, max(0.0, Double(value.location.x / width)))
                            isDragging = false
                            playbackVM.seek(to: target)
                        }
                )
            }
            .frame(height: 18)

            HStack {
                Text(elapsedLabel)
                    .font(.system(size: 11, weight: .regular, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(remainingLabel)
                    .font(.system(size: 11, weight: .regular, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }
}
