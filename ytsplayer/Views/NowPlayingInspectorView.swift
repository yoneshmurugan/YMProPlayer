// NowPlayingInspectorView.swift
// ytsplayer

import SwiftUI
import UniformTypeIdentifiers

struct NowPlayingInspectorView: View {
    @ObservedObject var vm: PlaybackViewModel
    var onArtworkTap: (() -> Void)? = nil
    @State private var draggedItem: QueueItem?
    @State private var isContainerDropTargeted = false
    @State private var isRowDropTargeted = false

    private var isExternalDropTargeted: Bool {
        isContainerDropTargeted || isRowDropTargeted
    }
    
    private var artworkURL: URL? {
        guard let path = vm.currentTrack?.albumArtworkPath else { return nil }
        let cacheDir = ImageDownsampler.artworkCacheDirectory()
        return cacheDir?.appendingPathComponent(path)
    }
    
    var body: some View {
        VStack(spacing: 16) {
            if let track = vm.currentTrack {
                // Large Artwork
                Button(action: { onArtworkTap?() }) {
                    ZStack {
                        if let url = artworkURL {
                            CachedAsyncImage(url: url) {
                                fallbackArtwork
                            }
                            .scaledToFit()
                        } else {
                            fallbackArtwork
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .aspectRatio(1, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .shadow(color: .black.opacity(0.3), radius: 15, y: 10)
                }
                .buttonStyle(.plain)
                .focusable(false)
                
                // Track Info
                VStack(spacing: 8) {
                    Text(track.title)
                        .font(.system(size: 20, weight: .bold, design: .rounded))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .lineLimit(3)
                    
                    Text(track.artistName ?? "Unknown Artist")
                        .font(.system(size: 16, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .lineLimit(2)
                    
                    if let album = track.albumTitle {
                        Text(album)
                            .font(.system(size: 14, weight: .regular, design: .rounded))
                            .foregroundStyle(.tertiary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .lineLimit(2)
                    }
                }
                .padding(.horizontal)
                
                // Audio Specs Badge
                HStack(spacing: 6) {
                    if vm.currentBitDepth >= 24 {
                        Image(systemName: "hifispeaker.fill")
                            .foregroundStyle(.purple)
                        Text("Hi-Res Lossless")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.purple)
                    } else {
                        Image(systemName: "hifispeaker")
                            .foregroundStyle(.secondary)
                        Text("Lossless")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    
                    Text("•")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        
                    Text("\(vm.currentBitDepth)-bit / \(vm.currentSampleRate / 1000)kHz")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 12)
                .background(.ultraThinMaterial)
                .clipShape(Capsule())
                
                Divider().background(Color.primary.opacity(0.1)).padding(.vertical, 8)
                
                // Up Next Queue
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("Up Next")
                            .font(.system(size: 14, weight: .bold, design: .rounded))
                            .foregroundStyle(.primary)
                        Spacer()
                        Button("Clear Queue") {
                            vm.clearQueue()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(vm.queue.isEmpty ? Color.secondary.opacity(0.4) : Color.secondary)
                        .disabled(vm.queue.isEmpty)
                    }
                    .padding(.horizontal)
                    .padding(.top, 8)
                    
                    if vm.queue.isEmpty {
                        Text("Queue is empty")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                    } else {
                        ScrollView(showsIndicators: false) {
                            LazyVStack(spacing: 8) {
                                let startIndex = vm.queueIndex + 1
                                if startIndex < vm.queue.count {
                                    ForEach(Array(vm.queue[startIndex...].enumerated()), id: \.element.id) { index, queueItem in
                                        let upcomingTrack = queueItem.track
                                        InspectorQueueRow(
                                            track: upcomingTrack,
                                            index: index + 1,
                                            onSelect: {
                                                vm.play(track: upcomingTrack, queue: vm.queue.map { $0.track }, startIndex: startIndex + index, context: vm.currentContext)
                                            },
                                            onRemove: {
                                                vm.removeFromQueue(itemId: queueItem.id)
                                            },
                                            onDragStarted: {
                                                self.draggedItem = queueItem
                                                return NSItemProvider(object: queueItem.id.uuidString as NSString)
                                            }
                                        )
                                        .onDrop(
                                            of: [UTType.plainText, UTType.fileURL],
                                            delegate: QueueDropDelegate(
                                                item: queueItem,
                                                items: vm.queue,
                                                playbackVM: vm,
                                                draggedItem: $draggedItem,
                                                isExternalDropTargeted: $isRowDropTargeted
                                            )
                                        )
                                    }
                                } else {
                                    Text("End of Queue")
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                        .frame(maxWidth: .infinity, alignment: .center)
                                        .padding(.vertical, 16)
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                
            } else {
                VStack(spacing: 16) {
                    Image(systemName: "music.note")
                        .font(.system(size: 48))
                        .foregroundStyle(.secondary.opacity(0.5))
                    Text("Not Playing")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding([.horizontal, .bottom], 20)
        .padding(.top, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(
            GeometryReader { geo in
                ZStack {
                    if let url = artworkURL, vm.currentTrack != nil {
                        CachedAsyncImage(url: url) {
                            Color.clear
                        }
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                        .blur(radius: 80, opaque: true)
                        .saturation(1.5)
                        .opacity(0.8)
                    } else {
                        fallbackArtwork
                            .blur(radius: 80, opaque: true)
                    }
                    
                    Rectangle()
                        .fill(.ultraThinMaterial)
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .clipShape(Rectangle())
            }
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.accentColor, lineWidth: isExternalDropTargeted ? 2.5 : 0)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.accentColor.opacity(isExternalDropTargeted ? 0.1 : 0))
                )
                .padding(4)
                .allowsHitTesting(false)
        )
        .onDrop(of: [UTType.fileURL], isTargeted: $isContainerDropTargeted) { providers in
            ExternalDropHelper.handleExternalAudioDrop(providers: providers, playbackVM: vm)
        }
    }
    
    private var fallbackArtwork: some View {
        ZStack {
            LinearGradient(
                colors: [Color.purple.opacity(0.4), Color.blue.opacity(0.3)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: "music.quarternote.3")
                .font(.system(size: 64))
                .foregroundStyle(.primary.opacity(0.5))
        }
    }
}

struct InspectorQueueRow: View {
    let track: TrackViewModel
    let index: Int
    var onSelect: () -> Void = {}
    var onRemove: (() -> Void)? = nil
    var onDragStarted: (() -> NSItemProvider)? = nil
    @State private var isHovered = false
    
    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                Text("\(index)")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary.opacity(0.5))
                    .frame(width: 20, alignment: .trailing)
                
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    
                    if let artist = track.artistName {
                        Text(artist)
                            .font(.system(size: 11, design: .rounded))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                
                Spacer()
                
                Text(formatTime(track.duration))
                    .font(.system(size: 11, design: .rounded))
                    .foregroundStyle(.secondary.opacity(0.7))
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onSelect)

            if let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(isHovered ? 1.0 : 0.0)
                .help("Remove from Queue")
            }
                
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 14))
                .foregroundColor(.secondary.opacity(0.5))
                .padding(.leading, 2)
                .contentShape(Rectangle())
                .onDrag {
                    onDragStarted?() ?? NSItemProvider()
                }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isHovered ? Color.primary.opacity(0.08) : Color.clear)
        )
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.1)) {
                isHovered = hovering
            }
        }
        .contextMenu {
            if let onRemove {
                Button("Remove from Queue", role: .destructive, action: onRemove)
            }
        }
    }
    
    private func formatTime(_ time: Double) -> String {
        let m = Int(time) / 60
        let s = Int(time) % 60
        return String(format: "%d:%02d", m, s)
    }
}
