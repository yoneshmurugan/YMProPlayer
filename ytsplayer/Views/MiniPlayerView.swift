import SwiftUI

struct MiniPlayerView: View {
    @EnvironmentObject var vm: PlaybackViewModel
    @EnvironmentObject var playlistManager: PlaylistManager
    @EnvironmentObject var themeManager: ThemeManager
    @State private var isHovered = false
    @State private var showQueue = false
    @State private var isScrubberHovered = false
    @Environment(\.dismiss) var dismiss
    
    private var artworkURL: URL? {
        guard let path = vm.currentTrack?.albumArtworkPath,
              let cacheDir = ImageDownsampler.artworkCacheDirectory() else { return nil }
        return cacheDir.appendingPathComponent(path)
    }
    
    var body: some View {
        ZStack {
            // Background Artwork (Full Bleed)
            if let url = artworkURL {
                CachedAsyncImage(url: url) {
                    LinearGradient(colors: [themeManager.accentColor.color.opacity(0.8), Color.blue.opacity(0.4)], startPoint: .topLeading, endPoint: .bottomTrailing)
                }
                .scaledToFill()
            } else {
                LinearGradient(colors: [Color.black, Color.gray.opacity(0.2)], startPoint: .top, endPoint: .bottom)
            }
            
            // Interactive Glass Overlay
            if isHovered || !vm.isPlaying || showQueue {
                ZStack {
                    Rectangle()
                        .fill(.ultraThinMaterial)
                        .environment(\.colorScheme, .dark)
                    LinearGradient(
                        colors: [
                            Color.black.opacity(0.62),
                            Color.black.opacity(0.38),
                            Color.black.opacity(0.78)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
                .transition(.opacity)
                
                VStack(spacing: 0) {
                    // Top Bar: Close, Favorite & Queue
                    HStack(spacing: 8) {
                        Button(action: { dismiss() }) {
                            Image(systemName: "xmark")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(.white.opacity(0.9))
                                .frame(width: 28, height: 28)
                                .background(Color.black.opacity(0.45))
                                .overlay(Circle().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        .help("Close Mini-Player")
                        
                        Spacer()

                        if let track = vm.currentTrack {
                            let isFav = track.isFavorite
                            Button(action: {
                                if let newState = try? playlistManager.toggleFavorite(forTrackId: track.id) {
                                    vm.setCurrentTrackFavorite(newState)
                                    NotificationCenter.default.post(name: .libraryDidUpdate, object: nil)
                                }
                            }) {
                                Image(systemName: isFav ? "heart.fill" : "heart")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(isFav ? .red : .white.opacity(0.9))
                                    .frame(width: 28, height: 28)
                                    .background(Color.black.opacity(0.45))
                                    .overlay(Circle().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75))
                                    .clipShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .focusable(false)
                            .help(isFav ? "Remove from Favorites" : "Add to Favorites")
                        }
                        
                        Button(action: { showQueue.toggle() }) {
                            Image(systemName: "list.bullet")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(showQueue ? themeManager.accentColor.color : .white.opacity(0.9))
                                .frame(width: 28, height: 28)
                                .background(Color.black.opacity(0.45))
                                .overlay(Circle().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        .help("Queue")
                        .popover(isPresented: $showQueue, arrowEdge: .trailing) {
                            QueueView()
                                .frame(width: 300, height: 400)
                        }
                    }
                    .padding(12)
                    
                    Spacer(minLength: 4)
                    
                    // Track Info
                    VStack(spacing: 4) {
                        Text(vm.currentTrack?.title ?? "YM Pro")
                            .font(.system(size: 15, weight: .heavy))
                            .foregroundColor(.white)
                            .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
                            .lineLimit(1)
                        
                        Text(vm.currentTrack?.artistName ?? "No Track Playing")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.white.opacity(0.78))
                            .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 16)
                    .contentShape(Rectangle())
                    .contextMenu {
                        if let path = vm.currentTrack?.filePath, !path.isEmpty {
                            Button {
                                PlaybackViewModel.showInFinder(path: path)
                            } label: {
                                Label("Show in Finder", systemImage: "folder")
                            }
                        }
                    }
                    
                    Spacer(minLength: 6)
                    
                    // Transport Controls
                    HStack(spacing: 18) {
                        Button(action: { vm.toggleShuffle() }) {
                            Image(systemName: "shuffle")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(vm.isShuffled ? themeManager.accentColor.color : .white.opacity(0.8))
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        .help(vm.isShuffled ? "Shuffle: On" : "Shuffle: Off")

                        Button(action: { vm.skipPrevious() }) {
                            Image(systemName: "backward.end.fill")
                                .font(.system(size: 18))
                                .foregroundColor(.white)
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        .disabled(vm.currentTrack == nil)
                        
                        Button(action: { vm.togglePlayPause() }) {
                            Image(systemName: vm.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                .font(.system(size: 40))
                                .foregroundColor(.white)
                                .shadow(color: .black.opacity(0.35), radius: 4, x: 0, y: 2)
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        .disabled(vm.currentTrack == nil && vm.queue.isEmpty)
                        
                        Button(action: { vm.skipNext() }) {
                            Image(systemName: "forward.end.fill")
                                .font(.system(size: 18))
                                .foregroundColor(.white)
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        .disabled(vm.currentTrack == nil)

                        Button(action: { vm.cycleRepeatMode() }) {
                            Image(systemName: vm.repeatMode.systemImage)
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(vm.repeatMode != .off ? themeManager.accentColor.color : .white.opacity(0.8))
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        .help(vm.repeatMode.helpText)
                    }
                    .padding(.bottom, 10)

                    // Slim Interactive Progress Scrubber
                    MiniPlayerProgressSection(
                        vm: vm,
                        progressState: vm.progressState,
                        accentColor: themeManager.accentColor.color,
                        isScrubberHovered: $isScrubberHovered
                    )
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                }
            }
        }
        .frame(width: 260, height: 260)
        .cornerRadius(16) // Smooth rounded corners for the entire window
        .contextMenu {
            if let path = vm.currentTrack?.filePath, !path.isEmpty {
                Button {
                    PlaybackViewModel.showInFinder(path: path)
                } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
            }
        }
        .onHover { h in
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                isHovered = h
            }
        }
        .onAppear {
            // macOS hack to make the mini player float on top of everything and join all spaces
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                if let window = NSApp.windows.first(where: { $0.frame.width == 260 || $0.frame.height == 260 }) {
                    window.level = .floating
                    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
                }
            }
        }
    }
}
// MenuBarAppView.swift
// ytsplayer

import SwiftUI

struct MenuBarAppView: View {
    @EnvironmentObject var vm: PlaybackViewModel
    @EnvironmentObject var themeManager: ThemeManager
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss
    @State private var isOpenAppHovered = false
    
    var body: some View {
        VStack(spacing: 14) {
            // Artwork & Info
            HStack(spacing: 12) {
                if let path = vm.currentTrack?.albumArtworkPath,
                   let cacheDir = ImageDownsampler.artworkCacheDirectory() {
                    let url = cacheDir.appendingPathComponent(path)
                    CachedAsyncImage(url: url) {
                        Rectangle().fill(Color.gray.opacity(0.2))
                    }
                    .scaledToFill()
                    .frame(width: 60, height: 60)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                } else {
                    ZStack {
                        Rectangle().fill(Color.gray.opacity(0.2))
                        Image(systemName: "music.note").foregroundColor(.gray)
                    }
                    .frame(width: 60, height: 60)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                
                VStack(alignment: .leading, spacing: 4) {
                    Text(vm.currentTrack?.title ?? "Not Playing")
                        .font(.system(size: 14, weight: .bold))
                        .lineLimit(1)
                    Text(vm.currentTrack?.artistName ?? "")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer()
            }
            
            // Transport Controls
            HStack(spacing: 32) {
                Button(action: { vm.skipPrevious() }) {
                    Image(systemName: "backward.fill").font(.system(size: 16))
                }.buttonStyle(.plain)
                
                Button(action: { vm.togglePlayPause() }) {
                    Image(systemName: vm.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 24))
                }.buttonStyle(.plain)
                
                Button(action: { vm.skipNext() }) {
                    Image(systemName: "forward.fill").font(.system(size: 16))
                }.buttonStyle(.plain)
            }
            
            // Volume
            VStack(spacing: 6) {
                HStack {
                    Image(systemName: "speaker.fill").foregroundColor(.secondary).font(.caption)
                    Slider(value: $vm.volume, in: 0...1)
                        .tint(vm.isVolumeControlLocked ? .gray : themeManager.accentColor.color)
                    Image(systemName: "speaker.wave.3.fill").foregroundColor(.secondary).font(.caption)
                }
                .grayscale(vm.isVolumeControlLocked ? 1.0 : 0.0)
                .opacity(vm.isVolumeControlLocked ? 0.35 : 1.0)
                .disabled(vm.isVolumeControlLocked)

                if vm.isHogMode || vm.isBitPerfect {
                    HStack(spacing: 6) {
                        if vm.isHogMode {
                            modeIndicator(title: "Hog Mode", color: .orange)
                        }
                        if vm.isBitPerfect {
                            modeIndicator(title: "Bit-Perfect", color: themeManager.accentColor.color)
                        }
                    }
                }
            }

            VStack(spacing: 10) {
                Divider()
                    .opacity(0.45)

                Button(action: openMainWindow) {
                    HStack(spacing: 8) {
                        Image(systemName: "macwindow")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(themeManager.accentColor.color)
                        Text("Open YM Pro")
                            .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: "arrow.up.forward")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(themeManager.accentColor.color.opacity(isOpenAppHovered ? 0.20 : 0.11))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(themeManager.accentColor.color.opacity(isOpenAppHovered ? 0.45 : 0.22), lineWidth: 0.75)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .focusable(false)
                .onHover { hovering in
                    withAnimation(.easeOut(duration: 0.14)) {
                        isOpenAppHovered = hovering
                    }
                }
                .help("Open or focus YM Pro (⌘0)")
            }
        }
        .padding(16)
        .frame(width: 250)
    }

    private func openMainWindow() {
        if NSApp.isHidden {
            NSApp.unhide(nil)
        }

        let mainWindow = NSApp.windows.first { window in
            guard !(window is NSPanel), window.canBecomeMain else { return false }
            let identifier = window.identifier?.rawValue ?? ""
            if identifier.contains("MiniPlayer") || identifier.contains("PlaylistEditor") {
                return false
            }
            if identifier == "main" || identifier.hasPrefix("main-") {
                return true
            }
            return window.title == "YM Pro"
        }

        if let mainWindow, mainWindow.isVisible || mainWindow.isMiniaturized {
            if mainWindow.isMiniaturized {
                mainWindow.deminiaturize(nil)
            }
            mainWindow.makeKeyAndOrderFront(nil)
            mainWindow.orderFrontRegardless()
            NSApp.activate(ignoringOtherApps: true)
        } else {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }

        dismiss()
    }

    private func modeIndicator(title: String, color: Color) -> some View {
        Text(title)
            .font(.system(size: 9, weight: .semibold, design: .rounded))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.14)))
            .overlay(Capsule().stroke(color.opacity(0.4), lineWidth: 0.75))
    }
}

private struct MiniPlayerProgressSection: View {
    let vm: PlaybackViewModel
    @ObservedObject var progressState: PlaybackProgressState
    let accentColor: Color
    @Binding var isScrubberHovered: Bool

    var body: some View {
        VStack(spacing: 3) {
            GeometryReader { geo in
                let isExpanded = vm.isScrubbing || isScrubberHovered
                let width = max(1, geo.size.width)
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.22))
                        .frame(height: isExpanded ? 6 : 3.5)
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [accentColor, accentColor.opacity(0.8)],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(
                            width: max(0, min(width, width * progressState.playbackProgress)),
                            height: isExpanded ? 6 : 3.5
                        )
                }
                .frame(maxHeight: .infinity, alignment: .center)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { val in
                            guard vm.currentTrack != nil else { return }
                            vm.isScrubbing = true
                            progressState.playbackProgress = max(0, min(1, val.location.x / width))
                        }
                        .onEnded { val in
                            guard vm.currentTrack != nil else { return }
                            let finalScrub = max(0, min(1, val.location.x / width))
                            progressState.playbackProgress = finalScrub
                            vm.seek(to: finalScrub)
                            vm.isScrubbing = false
                        }
                )
                .onHover { hovering in
                    withAnimation(.easeInOut(duration: 0.15)) {
                        isScrubberHovered = hovering
                    }
                }
            }
            .frame(height: 14)

            HStack {
                Text(progressState.currentTimeString)
                    .font(.system(size: 9.5, weight: .medium, design: .rounded))
                    .foregroundColor(.white.opacity(0.72))
                    .monospacedDigit()
                Spacer()
                Text(progressState.totalTimeString)
                    .font(.system(size: 9.5, weight: .medium, design: .rounded))
                    .foregroundColor(.white.opacity(0.72))
                    .monospacedDigit()
            }
        }
    }
}
