import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// L2 disk cache for decoded thumbnails.
///
/// Why it exists: reopening a folder re-decoded every frame (2 s for a 113-file
/// WebP folder, 26 s for 1000 × 42 MP). Storing the thumbnails lets the second
/// visit start warm.
///
/// The file's own modification date doubles as its last-access time — a read
/// touches it — so the 7-day sweep is a single directory walk with no index file
/// to keep in sync.
public final class DiskThumbnailCache: @unchecked Sendable {
    public let root: URL
    private let fileManager = FileManager.default
    private let lock = NSLock()

    public private(set) var hits = 0
    public private(set) var misses = 0
    public private(set) var writes = 0

    public init(root: URL) {
        self.root = root
        try? fileManager.createDirectory(at: root, withIntermediateDirectories: true)
    }

    public static func defaultRoot() -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Caches")
        return base.appendingPathComponent("com.johorstudio.imageculler/thumbs", isDirectory: true)
    }

    private func digest(_ text: String, limit: Int = 16) -> String {
        SHA256.hash(data: Data(text.utf8))
            .prefix(limit / 2)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// `<path-hash>-<content-hash>`: the path hash is what lets a rename evict
    /// every size variant of one file in a single pass.
    public func key(path: String, modified: TimeInterval, size: Int64, maxPixel: Int) -> String {
        "\(digest(path))-\(digest("\(path)|\(Int(modified))|\(size)|\(maxPixel)"))"
    }

    private func fileURL(_ key: String) -> URL {
        root.appendingPathComponent(key).appendingPathExtension("jpg")
    }

    public func load(_ key: String) -> CGImage? {
        let url = fileURL(key)
        guard fileManager.fileExists(atPath: url.path) else {
            lock.lock(); misses += 1; lock.unlock()
            return nil
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            lock.lock(); misses += 1; lock.unlock()
            return nil
        }
        // Touch so the 7-day sweep sees this as recently used.
        try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        lock.lock(); hits += 1; lock.unlock()
        return image
    }

    public func store(_ image: CGImage, key: String) {
        let url = fileURL(key)
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else { return }
        CGImageDestinationAddImage(destination, image, [
            kCGImageDestinationLossyCompressionQuality: 0.82,
        ] as CFDictionary)
        if CGImageDestinationFinalize(destination) {
            lock.lock(); writes += 1; lock.unlock()
        }
    }

    /// Deletes every entry whose last touch is older than `days`.
    @discardableResult
    public func sweep(olderThan days: Double) -> (removed: Int, bytes: Int) {
        let cutoff = Date().addingTimeInterval(-days * 86_400)
        guard let files = try? fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]
        ) else { return (0, 0) }
        var removed = 0
        var bytes = 0
        for url in files {
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            guard let date = values?.contentModificationDate, date < cutoff else { continue }
            bytes += values?.fileSize ?? 0
            if (try? fileManager.removeItem(at: url)) != nil { removed += 1 }
        }
        return (removed, bytes)
    }

    @discardableResult
    public func clear() -> Int {
        guard let files = try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else {
            return 0
        }
        var removed = 0
        for url in files where (try? fileManager.removeItem(at: url)) != nil { removed += 1 }
        return removed
    }

    public var totalBytes: Int {
        guard let files = try? fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.fileSizeKey]
        ) else { return 0 }
        return files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    public var count: Int {
        (try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).count) ?? 0
    }

    /// Drops the cached thumbnails for one path (used before/after a rename).
    public func invalidate(path: String) {
        guard let files = try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else {
            return
        }
        let prefix = digest(path)
        for url in files where url.lastPathComponent.hasPrefix(prefix) {
            try? fileManager.removeItem(at: url)
        }
    }
}
