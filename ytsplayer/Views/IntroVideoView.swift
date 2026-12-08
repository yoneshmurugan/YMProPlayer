// IntroVideoView.swift
// ytsplayer
//
// Seamless intro video splash screen.

import SwiftUI
import AVFoundation
import AVKit

struct IntroVideoView: View {
    @Binding var isFinished: Bool
    var statusBadgeTitle: String? = nil
    var statusBadgeSubtitle: String? = nil

    @State private var player: AVPlayer? = nil
    @State private var opacity: Double = 1.0
    @State private var hasFinished = false
    @State private var observers: [NSObjectProtocol] = []
    @State private var timeoutWorkItem: DispatchWorkItem? = nil
    @State private var hudVisible = false
    @State private var pulseExpanded = false

    private static let brandPurple = Color(red: 0.78, green: 0.52, blue: 1.0)
    private static let laserGreen = Color(red: 0x4A / 255.0, green: 0xDE / 255.0, blue: 0x80 / 255.0)
    private static let obsidian = Color(red: 0.07, green: 0.04, blue: 0.13)

    var body: some View {
        ZStack {
            Color.black

            if let player = player {
                // Use a wrapper around AVPlayerView to completely hide all controls.
                SeamlessVideoPlayerView(player: player)
            }

            // Invisible button over the whole screen to allow click-to-skip
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { finishIntro() }

            if let badgeTitle = statusBadgeTitle, !badgeTitle.isEmpty {
                remoteConnectedOverlay(title: badgeTitle, subtitle: statusBadgeSubtitle)
            }
                
            // Subtle Skip button
            VStack {
                HStack {
                    Spacer()
                    Button(action: { finishIntro() }) {
                        Text("Skip ▹")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(Color.primary.opacity(0.6))
                            .padding(8)
                            .background(Color.primary.opacity(0.3))
                            .cornerRadius(8)
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .padding(20)
                }
                Spacer()
            }
        }
        .opacity(opacity)
        .onAppear {
            setupAndPlay()
        }
        .onDisappear {
            cleanupResources()
        }
    }

    private func remoteConnectedOverlay(title: String, subtitle: String?) -> some View {
        VStack {
            Spacer()

            HStack(spacing: 16) {
                ZStack {
                    Circle()
                        .stroke(Self.laserGreen.opacity(pulseExpanded ? 0.0 : 0.65), lineWidth: 2)
                        .frame(width: 44, height: 44)
                        .scaleEffect(pulseExpanded ? 1.65 : 0.95)
                        .animation(.easeOut(duration: 1.6).repeatForever(autoreverses: false), value: pulseExpanded)

                    Circle()
                        .fill(Self.brandPurple.opacity(0.18))
                        .overlay(
                            Circle()
                                .stroke(Self.brandPurple.opacity(0.45), lineWidth: 1.25)
                        )
                        .frame(width: 42, height: 42)

                    Image(systemName: "iphone.radiowaves.left.and.right")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(
                            LinearGradient(
                                colors: [Self.brandPurple, Self.laserGreen],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("YM Pro WI-FI REMOTE")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .tracking(1.4)
                        .foregroundStyle(Self.brandPurple)

                    Text(title)
                        .font(.system(size: 20, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)

                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                }

                Spacer(minLength: 8)

                HStack(alignment: .bottom, spacing: 3) {
                    ForEach(0..<3, id: \.self) { idx in
                        Capsule()
                            .fill(idx == 2 ? Self.laserGreen : Self.brandPurple)
                            .frame(width: 3, height: pulseExpanded ? CGFloat(10 + idx * 4) : 6)
                            .animation(
                                .easeInOut(duration: 0.65)
                                    .repeatForever(autoreverses: true)
                                    .delay(Double(idx) * 0.16),
                                value: pulseExpanded
                            )
                    }
                }
                .frame(height: 20, alignment: .bottom)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 16)
            .frame(maxWidth: 460)
            .background {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(Self.obsidian.opacity(0.86))
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            }
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                Self.brandPurple.opacity(0.75),
                                Self.laserGreen.opacity(0.55)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1.25
                    )
            )
            .shadow(color: Self.brandPurple.opacity(0.35), radius: 24, x: 0, y: 12)
            .scaleEffect(hudVisible ? 1.0 : 0.90)
            .opacity(hudVisible ? 1.0 : 0.0)
            .offset(y: hudVisible ? 0 : 18)
            .padding(.horizontal, 24)
            .padding(.bottom, 44)
        }
        .allowsHitTesting(false)
    }

    private func setupAndPlay() {
        let videoName = "intro_video"
        var videoURL = Bundle.main.url(forResource: videoName, withExtension: "mp4")

        // Fallback for local debugging
        if videoURL == nil {
            let path = "/Users/yonesh/Projects/Player/ytsplayer/Assets/\(videoName).mp4"
            if FileManager.default.fileExists(atPath: path) {
                videoURL = URL(fileURLWithPath: path)
            }
        }

        guard let url = videoURL else {
            finishIntro()
            return
        }

        let avPlayer = AVPlayer(url: url)
        // Mute the video to prevent conflict with our CoreAudio HAL engine!
        avPlayer.isMuted = true
        avPlayer.actionAtItemEnd = .none
        self.player = avPlayer

        let endObs = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: avPlayer.currentItem,
            queue: .main
        ) { _ in finishIntro() }

        let failObs = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: avPlayer.currentItem,
            queue: .main
        ) { _ in finishIntro() }
        observers = [endObs, failObs]

        // Max duration 10.5s fallback
        let workItem = DispatchWorkItem { finishIntro() }
        timeoutWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 10.5, execute: workItem)

        avPlayer.play()

        if statusBadgeTitle != nil {
            withAnimation(.spring(response: 0.58, dampingFraction: 0.80)) {
                hudVisible = true
            }
            pulseExpanded = true
        }
    }

    private func cleanupResources() {
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
        player?.pause()
    }

    private func finishIntro() {
        guard !hasFinished else { return }
        hasFinished = true
        cleanupResources()
        
        withAnimation(.easeOut(duration: 0.5)) {
            opacity = 0.0
            hudVisible = false
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            player = nil
            isFinished = true
        }
    }
}

// Seamless AppKit video player that hides all controls natively
struct SeamlessVideoPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .none // Hides all player controls completely!
        view.videoGravity = .resizeAspectFill
        view.showsFullScreenToggleButton = false
        view.showsSharingServiceButton = false
        
        // CRITICAL FIX: Prevent AVPlayerView from arguing with SwiftUI's layout engine
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.defaultLow, for: .vertical)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        nsView.player = player
    }
}

