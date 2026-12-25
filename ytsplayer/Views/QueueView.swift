import SwiftUI
import UniformTypeIdentifiers

enum ExternalDropHelper {
    static func extractFileURLs(from providers: [NSItemProvider]) async -> [URL] {
        var urls: [URL] = []
        for provider in providers {
            guard provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else { continue }
            if let url = await loadFileURL(from: provider) {
                urls.append(url)
            }
        }
        return urls
    }

    static func extractTrackPayloads(from providers: [NSItemProvider]) async -> [TrackDropPayload] {
        var payloads: [TrackDropPayload] = []
        for provider in providers {
            guard provider.hasItemConformingToTypeIdentifier(UTType.ytsplayerTrack.identifier) else { continue }
            if let payload = await loadTrackPayload(from: provider) {
                payloads.append(payload)
            }
        }
        return payloads
    }

    @MainActor
    @discardableResult
    static func handleExternalAudioDrop(providers: [NSItemProvider], playbackVM: PlaybackViewModel) -> Bool {
        let matching = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !matching.isEmpty else { return false }
        let optionHeld = NSEvent.modifierFlags.contains(.option)
        Task { @MainActor in
            let urls = await extractFileURLs(from: matching)
            guard !urls.isEmpty else { return }
            playbackVM.handleExternalDrop(urls: urls, replaceAndPlay: optionHeld)
        }
        return true
    }

    private static func loadFileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let data = item as? Data,
                   let url = URL(dataRepresentation: data, relativeTo: nil) {
                    continuation.resume(returning: url)
                } else if let url = item as? URL {
                    continuation.resume(returning: url)
                } else if let str = item as? String, let url = URL(string: str) {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private static func loadTrackPayload(from provider: NSItemProvider) async -> TrackDropPayload? {
        await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: UTType.ytsplayerTrack.identifier) { data, _ in
                guard let data = data,
                      let payload = try? JSONDecoder().decode(TrackDropPayload.self, from: data) else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: payload)
            }
        }
    }
}

struct QueueView: View {
    @EnvironmentObject var playbackVM: PlaybackViewModel
    @State private var draggedItem: QueueItem?
    @State private var isContainerDropTargeted = false
    @State private var isRowDropTargeted = false

    private var isExternalDropTargeted: Bool {
        isContainerDropTargeted || isRowDropTargeted
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Text("Up Next")
                    .font(.system(size: 20, weight: .bold))
                Spacer()
                Text("\(max(0, playbackVM.queue.count - playbackVM.queueIndex - 1)) Tracks")
                    .font(.subheadline)
                    .foregroundColor(.secondary)

                Button("Clear Queue") {
                    playbackVM.clearQueue()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(playbackVM.queue.isEmpty)
            }
            .padding()
            // Removed solid background to let the native popover glass shine through
            
            Divider()
                .background(Color.white.opacity(0.1))
            
            if playbackVM.queue.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "music.note.list")
                        .font(.system(size: 40))
                        .foregroundColor(.secondary)
                    Text("Queue is empty")
                        .font(.title3)
                        .foregroundColor(.secondary)
                    Text("Drop audio files or folders here")
                        .font(.caption)
                        .foregroundColor(.secondary.opacity(0.75))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(playbackVM.queue.enumerated()), id: \.element.id) { index, queueItem in
                            let track = queueItem.track
                            let isPlaying = (index == playbackVM.queueIndex)
                            let isPast = (index < playbackVM.queueIndex)
                            
                            QueueRowView(
                                track: track,
                                isPlaying: isPlaying,
                                onSelect: {
                                    playbackVM.play(track: track, queue: playbackVM.queue.map { $0.track }, startIndex: index)
                                },
                                onPlayNext: { playbackVM.playNext(track) },
                                onEnqueue: { playbackVM.enqueue(track) },
                                onRemove: { playbackVM.removeFromQueue(itemId: queueItem.id) },
                                onDragStarted: {
                                    self.draggedItem = queueItem
                                    return NSItemProvider(object: queueItem.id.uuidString as NSString)
                                }
                            )
                            .opacity(isPast ? 0.4 : 1.0)
                            .onDrop(
                                of: [UTType.plainText, UTType.fileURL],
                                delegate: QueueDropDelegate(
                                    item: queueItem,
                                    items: playbackVM.queue,
                                    playbackVM: playbackVM,
                                    draggedItem: $draggedItem,
                                    isExternalDropTargeted: $isRowDropTargeted
                                )
                            )
                        }
                    }
                    .padding(.vertical, 8)
                    .padding(.horizontal, 16)
                }
            }
        }
        .frame(minWidth: 300, idealWidth: 400, minHeight: 400)
        .liquidGlassBackground(cornerRadius: 16)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.accentColor, lineWidth: isExternalDropTargeted ? 2.5 : 0)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.accentColor.opacity(isExternalDropTargeted ? 0.1 : 0))
                )
                .allowsHitTesting(false)
        )
        .onDrop(of: [UTType.fileURL], isTargeted: $isContainerDropTargeted) { providers in
            ExternalDropHelper.handleExternalAudioDrop(providers: providers, playbackVM: playbackVM)
        }
    }
}

private struct QueueRowView: View {
    let track: TrackViewModel
    let isPlaying: Bool
    let onSelect: () -> Void
    let onPlayNext: () -> Void
    let onEnqueue: () -> Void
    let onRemove: () -> Void
    let onDragStarted: () -> NSItemProvider

    @State private var isHovered = false

    private var artworkURL: URL? {
        guard let path = track.albumArtworkPath,
              let cacheDir = ImageDownsampler.artworkCacheDirectory() else { return nil }
        return cacheDir.appendingPathComponent(path)
    }

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                if let url = artworkURL {
                    CachedAsyncImage(url: url) {
                        RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.1))
                    }
                    .frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                } else {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.primary.opacity(0.08))
                        .frame(width: 36, height: 36)
                        .overlay(
                            Image(systemName: "music.note")
                                .font(.system(size: 12))
                                .foregroundStyle(.primary.opacity(0.3))
                        )
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.system(size: 13, weight: isPlaying ? .semibold : .regular))
                        .foregroundStyle(isPlaying ? Color.purple : Color.white)
                        .lineLimit(1)

                    if let artist = track.artistName, !artist.isEmpty {
                        Text(artist)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer()

                if MultichannelBadgeHelper.isMultichannel(track) {
                    let ext = (track.filePath as NSString).pathExtension.uppercased()
                    HStack(spacing: 4) {
                        DolbyInlineIcon(
                            height: 7.5,
                            color: isPlaying ? Color.purple : Color.primary.opacity(0.68)
                        )
                        if !ext.isEmpty {
                            Text(ext)
                                .font(.system(size: 8.5, weight: .bold, design: .rounded))
                                .tracking(0.3)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 4.5)
                                .padding(.vertical, 1.5)
                                .foregroundStyle(.secondary)
                                .background(Capsule().fill(Color.primary.opacity(0.08)))
                                .overlay(Capsule().stroke(Color.primary.opacity(0.18), lineWidth: 0.75))
                        }
                    }
                }

                Text(formatDuration(track.duration))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary.opacity(0.75))
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onSelect)

            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(isHovered ? 1.0 : 0.0)
            .help("Remove from Queue")

            Image(systemName: "line.3.horizontal")
                .font(.system(size: 14))
                .foregroundStyle(isHovered ? Color.primary.opacity(0.6) : Color.primary.opacity(0.2))
                .contentShape(Rectangle())
                .onDrag(onDragStarted)
        }
        .padding(.horizontal, 8)
        .frame(height: 48)
        .background(isHovered ? Color.primary.opacity(0.06) : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .onHover { isHovered = $0 }
        .contextMenu {
            Button("Play Next", action: onPlayNext)
            Button("Add to Queue", action: onEnqueue)
            Divider()
            Button {
                PlaybackViewModel.showInFinder(path: track.filePath)
            } label: {
                Label("Show in Finder", systemImage: "folder")
            }
            Divider()
            Button("Remove from Queue", role: .destructive, action: onRemove)
        }
    }

    private func formatDuration(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

struct QueueDropDelegate: DropDelegate {
    let item: QueueItem
    let items: [QueueItem]
    let playbackVM: PlaybackViewModel
    @Binding var draggedItem: QueueItem?
    @Binding var isExternalDropTargeted: Bool

    func validateDrop(info: DropInfo) -> Bool {
        if info.hasItemsConforming(to: [UTType.fileURL]) {
            return true
        }
        return draggedItem != nil && info.hasItemsConforming(to: [UTType.plainText])
    }

    func dropEntered(info: DropInfo) {
        if info.hasItemsConforming(to: [UTType.fileURL]) {
            draggedItem = nil
            isExternalDropTargeted = true
        } else if let draggedItem {
            guard draggedItem.id != item.id,
                  let from = items.firstIndex(where: { $0.id == draggedItem.id }),
                  let to = items.firstIndex(where: { $0.id == item.id }) else { return }

            if from != to {
                withAnimation(.default) {
                    playbackVM.moveInQueue(from: IndexSet(integer: from), to: to > from ? to + 1 : to)
                }
            }
        }
    }

    func dropExited(info: DropInfo) {
        isExternalDropTargeted = false
    }
    
    func dropUpdated(info: DropInfo) -> DropProposal? {
        if info.hasItemsConforming(to: [UTType.fileURL]) {
            return DropProposal(operation: .copy)
        }
        if draggedItem != nil {
            return DropProposal(operation: .move)
        }
        return DropProposal(operation: .forbidden)
    }
    
    func performDrop(info: DropInfo) -> Bool {
        isExternalDropTargeted = false
        if info.hasItemsConforming(to: [UTType.fileURL]) {
            draggedItem = nil
            return ExternalDropHelper.handleExternalAudioDrop(
                providers: info.itemProviders(for: [UTType.fileURL]),
                playbackVM: playbackVM
            )
        }
        if draggedItem != nil {
            self.draggedItem = nil
            return true
        }
        return false
    }
}
