// ImageDownsampler.swift
// ytsplayer
//
// Downsample raw embedded JPEG/PNG artwork to a 400×400 JPEG and cache it to disk.
// Cache key: MD5 of the source bytes (stable across re-scans of the same file).

import CoreGraphics
import ImageIO
import Foundation
import CryptoKit

enum ImageDownsampler {

    static let maxPixelSize: Int = 400
    static let jpegQuality: Float = 0.82

    // Returns the relative cache path ("artwork/<hash>.jpg") on success.
    static func downsampleAndCache(
        artworkData: Data,
        cacheDirectory: URL,
        filenamePrefix: String = ""
    ) -> String? {
        let hash = Insecure.MD5.hash(data: artworkData).map { String(format: "%02x", $0) }.joined()
        let filename   = "\(filenamePrefix)\(hash).jpg"
        let outputURL  = cacheDirectory.appendingPathComponent(filename)

        // Return existing cached path without re-decoding
        if FileManager.default.fileExists(atPath: outputURL.path) {
            return filename
        }

        guard let source = CGImageSourceCreateWithData(artworkData as CFData, nil) else {
            return nil
        }

        // Decode at 1:1 and downsample using ImageIO thumbnail pipeline
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways:  true,
            kCGImageSourceCreateThumbnailWithTransform:    true,
            kCGImageSourceShouldCacheImmediately:          false,
            kCGImageSourceThumbnailMaxPixelSize:           maxPixelSize
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }

        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)

        // Write via unique temp file then move atomically so concurrent scans
        // extracting identical album artwork cannot race on the same destination file.
        let tempURL = cacheDirectory.appendingPathComponent(".\(filename).tmp.\(UUID().uuidString)")
        guard let dest = CGImageDestinationCreateWithURL(tempURL as CFURL, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, thumbnail, [kCGImageDestinationLossyCompressionQuality: jpegQuality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            try? FileManager.default.removeItem(at: tempURL)
            return nil
        }

        if FileManager.default.fileExists(atPath: outputURL.path) {
            try? FileManager.default.removeItem(at: tempURL)
            return filename
        }

        do {
            try FileManager.default.moveItem(at: tempURL, to: outputURL)
            return filename
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            return FileManager.default.fileExists(atPath: outputURL.path) ? filename : nil
        }
    }

    private static let cachedArtworkDirectory: URL? = {
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let persistentDir = appSupport.appendingPathComponent("ytsplayer/artwork", isDirectory: true)
        do {
            try fm.createDirectory(at: persistentDir, withIntermediateDirectories: true)
        } catch {
            NSLog("[ImageDownsampler] Failed to create persistent artwork directory: %@", String(describing: error))
            return nil
        }

        // One-time migration from legacy purgeable ~/Library/Caches/ytsplayer/artwork/
        if let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let legacyDir = caches.appendingPathComponent("ytsplayer/artwork", isDirectory: true)
            if fm.fileExists(atPath: legacyDir.path),
               let items = try? fm.contentsOfDirectory(
                   at: legacyDir,
                   includingPropertiesForKeys: [.isRegularFileKey],
                   options: [.skipsHiddenFiles]
               ) {
                var migratedCount = 0
                for item in items {
                    let dest = persistentDir.appendingPathComponent(item.lastPathComponent)
                    if !fm.fileExists(atPath: dest.path) {
                        do {
                            try fm.moveItem(at: item, to: dest)
                            migratedCount += 1
                        } catch {
                            if (try? fm.copyItem(at: item, to: dest)) != nil {
                                migratedCount += 1
                            }
                        }
                    }
                }
                if migratedCount > 0 {
                    NSLog("[ImageDownsampler] Migrated %d artwork files from Caches to Application Support.", migratedCount)
                }
            }
        }

        return persistentDir
    }()

    static func artworkCacheDirectory() -> URL? {
        cachedArtworkDirectory
    }
}
