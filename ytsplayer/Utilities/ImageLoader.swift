// ImageLoader.swift
// ytsplayer

import SwiftUI
import Combine
import ImageIO

class ImageCache {
    static let shared = ImageCache()
    private let cache = NSCache<NSURL, NSImage>()
    
    init() {
        cache.countLimit = 1200 // Max 1200 decoded images in memory
    }
    
    func get(for url: URL) -> NSImage? {
        return cache.object(forKey: url as NSURL)
    }
    
    func set(_ image: NSImage, for url: URL) {
        cache.setObject(image, forKey: url as NSURL)
    }
}

class ImageLoader: ObservableObject {
    @Published var image: NSImage?
    var url: URL
    private var cancellable: AnyCancellable?
    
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
        
        if self.image != nil {
            self.image = nil
        }
        
        // Pre-decode on background thread via ImageIO so scroll blitting never stalls the main thread
        cancellable = Future<NSImage?, Never> { [url] promise in
            DispatchQueue.global(qos: .userInitiated).async {
                let decoded = Self.decodeBitmapImage(at: url)
                promise(.success(decoded))
            }
        }
        .handleEvents(receiveOutput: { [url] img in
            if let img = img {
                ImageCache.shared.set(img, for: url)
            }
        })
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in self?.image = $0 }
    }
    
    func cancel() {
        cancellable?.cancel()
    }

    private static func decodeBitmapImage(at url: URL) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return NSImage(contentsOf: url)
        }
        let options: [CFString: Any] = [
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceShouldCache: true
        ]
        if let cgImage = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary) {
            return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        }
        return NSImage(contentsOf: url)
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
        Group {
            if let image = loader.image {
                Image(nsImage: image)
                    .resizable()
            } else {
                placeholder
            }
        }
        .onAppear {
            loader.load()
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
