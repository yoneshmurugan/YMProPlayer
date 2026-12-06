// ImageLoader.swift
// ytsplayer

import SwiftUI
import ImageIO

final class ImageCache {
    static let shared = ImageCache()
    private let cache = NSCache<NSURL, NSImage>()

    init() {
        cache.countLimit = 1200
        cache.totalCostLimit = 120 * 1024 * 1024 // Cap decoded bitmap footprint (~120 MB) on 8 GB Macs
    }

    func get(for url: URL) -> NSImage? {
        cache.object(forKey: url as NSURL)
    }

    func set(_ image: NSImage, for url: URL, cost: Int? = nil) {
        let estimatedCost = cost ?? max(1, Int(image.size.width * image.size.height) * 4)
        cache.setObject(image, forKey: url as NSURL, cost: estimatedCost)
    }
}

@MainActor
final class ImageLoader: ObservableObject {
    @Published var image: NSImage?
    var url: URL
    private var loadTask: Task<Void, Never>?

    init(url: URL) {
        self.url = url
        self._image = Published(initialValue: ImageCache.shared.get(for: url))
    }

    func load() {
        if let cached = ImageCache.shared.get(for: url) {
            if self.image !== cached {
                self.image = cached
            }
            return
        }

        loadTask?.cancel()
        if self.image != nil {
            self.image = nil
        }

        let targetURL = url
        loadTask = Task { [weak self] in
            let decoded: (image: NSImage, cost: Int)? = await Task.detached(priority: .userInitiated) {
                guard !Task.isCancelled else { return nil }
                return Self.decodeBitmapImage(at: targetURL)
            }.value

            guard !Task.isCancelled, let self, self.url == targetURL else { return }
            if let decoded {
                ImageCache.shared.set(decoded.image, for: targetURL, cost: decoded.cost)
                self.image = decoded.image
            }
        }
    }

    func cancel() {
        loadTask?.cancel()
        loadTask = nil
    }

    nonisolated private static func decodeBitmapImage(at url: URL) -> (image: NSImage, cost: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            guard let img = NSImage(contentsOf: url) else { return nil }
            let cost = max(1, Int(img.size.width * img.size.height) * 4)
            return (img, cost)
        }
        let options: [CFString: Any] = [
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceShouldCache: true
        ]
        if let cgImage = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary) {
            let cost = max(1, cgImage.bytesPerRow * cgImage.height)
            let img = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            return (img, cost)
        }
        guard let img = NSImage(contentsOf: url) else { return nil }
        let cost = max(1, Int(img.size.width * img.size.height) * 4)
        return (img, cost)
    }
}

struct CachedAsyncImage<Placeholder: View>: View {
    @StateObject private var loader: ImageLoader
    let url: URL
    private let placeholder: Placeholder

    init(url: URL, @ViewBuilder placeholder: () -> Placeholder) {
        self.url = url
        _loader = StateObject(wrappedValue: ImageLoader(url: url))
        self.placeholder = placeholder()
    }

    var body: some View {
        let resolved = ImageCache.shared.get(for: url) ?? loader.image
        Group {
            if let image = resolved {
                Image(nsImage: image)
                    .resizable()
            } else {
                placeholder
            }
        }
        .onAppear {
            if ImageCache.shared.get(for: url) == nil {
                loader.load()
            }
        }
        .onChange(of: url) { newURL in
            loader.cancel()
            loader.url = newURL
            loader.load()
        }
        .onDisappear {
            loader.cancel()
        }
    }
}
