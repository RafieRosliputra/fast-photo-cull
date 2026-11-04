import CoreGraphics
import Foundation
import ImageIO

/// A decoded bitmap ready to be assigned to a `CALayer.contents`.
///
/// `CGImage` is immutable and safe to hand across threads; the `@unchecked
/// Sendable` is only compensating for the fact that CoreFoundation types do not
/// carry the annotation.
public struct DecodedImage: @unchecked Sendable {
    public let image: CGImage
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let byteCost: Int
    /// Wall time spent inside ImageIO for this decode, in seconds.
    public let decodeSeconds: Double

    public init(image: CGImage, decodeSeconds: Double) {
        self.image = image
        self.pixelWidth = image.width
        self.pixelHeight = image.height
        self.byteCost = image.width * image.height * 4
        self.decodeSeconds = decodeSeconds
    }
}

public enum DecodeError: Error, CustomStringConvertible {
    case sourceUnavailable(URL)
    case thumbnailFailed(URL, underlying: String?)

    public var description: String {
        switch self {
        case let .sourceUnavailable(url):
            "no image source for \(url.lastPathComponent)"
        case let .thumbnailFailed(url, underlying):
            "thumbnail failed for \(url.lastPathComponent)\(underlying.map { ": \($0)" } ?? "")"
        }
    }
}

/// Thin wrapper over ImageIO thumbnail generation.
///
/// Everything here is synchronous and must be called from a background thread;
/// `ImageIO` has no thread affinity but it does block for tens of milliseconds
/// on a 42 MP frame, which is fatal on the main thread.
public enum ImageDecoder {
    /// Downsampling options shared by every call site.
    ///
    /// - `CreateThumbnailFromImageAlways` forces a real downsample instead of
    ///   trusting an embedded EXIF thumbnail, which would be too small to fill
    ///   a 2x viewport.
    ///
    ///   Measured caveat: this is *not* a decode shortcut. At 2560 px it costs
    ///   about the same as decoding the whole 42 MP frame (99 ms vs 91 ms for
    ///   decode+draw, see STATE/evidence/baseline_full_vs_thumb.txt); only at
    ///   power-of-two fractions such as 1/8 (1024 px) is it materially cheaper
    ///   (43 ms). The win from the thumbnail path is memory, not time: a 2560 px
    ///   bitmap is 17 MB against 168 MB for the full frame, which is what makes
    ///   a multi-hundred-frame cache possible at all.
    /// - `ShouldCacheImmediately` moves the pixel decode into this call, so the
    ///   main thread only ever receives a ready bitmap.
    /// - `CreateThumbnailWithTransform` applies EXIF orientation, otherwise
    ///   portrait frames arrive sideways.
    private static func thumbnailOptions(maxPixelSize: Int) -> CFDictionary {
        [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ] as CFDictionary
    }

    public static func decode(url: URL, maxPixelSize: Int) throws -> DecodedImage {
        if let cached = ImageStore.decode(url: url, maxPixelSize: maxPixelSize) {
            return cached
        }
        let started = DispatchTime.now().uptimeNanoseconds
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else {
            throw DecodeError.sourceUnavailable(url)
        }
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
            source,
            0,
            thumbnailOptions(maxPixelSize: max(64, maxPixelSize))
        ) else {
            throw DecodeError.thumbnailFailed(url, underlying: nil)
        }
        let seconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000
        return DecodedImage(image: cgImage, decodeSeconds: seconds)
    }

    /// Source pixel dimensions without decoding pixels.
    public static func pixelSize(of url: URL) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return nil }
        guard let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return (width, height)
    }
}

/// Decode strategy shared by the app and the benchmark.
public enum ImageStore {
    /// L2 cache; set once at startup.
    public static var diskCache: DiskThumbnailCache?
    private static let lock = NSLock()
    private static var remoteRoots: [String: Bool] = [:]

    /// Network volumes answer every random read with a round trip, which turns a
    /// thumbnail into hundreds of small stalls. For those, the file is pulled
    /// into memory once and decoded from data — one sequential read instead of
    /// many.
    public static func isRemote(_ url: URL) -> Bool {
        let directory = url.deletingLastPathComponent().path
        lock.lock()
        if let cached = remoteRoots[directory] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        let values = try? url.resourceValues(forKeys: [.volumeIsLocalKey])
        let remote = values?.volumeIsLocal == false
        lock.lock()
        remoteRoots[directory] = remote
        lock.unlock()
        return remote
    }

    public static func decode(url: URL, maxPixelSize: Int) -> DecodedImage? {
        let started = DispatchTime.now().uptimeNanoseconds
        // The stat only exists to build a disk-cache key; without a disk cache
        // (the benchmark, or a stripped build) skip it entirely.
        var attributes: [FileAttributeKey: Any]?
        var modified: TimeInterval = 0
        var size: Int64 = 0
        if diskCache != nil, maxPixelSize <= 768 {
            attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            size = (attributes?[.size] as? Int64) ?? 0
        }

        // Only the small browsing thumbnails go through the disk cache: a JPEG
        // round trip is invisible on a 512 px cell but would soften the loupe,
        // where sharpness is the whole point of culling.
        var cacheKey: String?
        if let cache = diskCache, attributes != nil {
            let key = cache.key(path: url.path, modified: modified, size: size, maxPixel: maxPixelSize)
            cacheKey = key
            if let image = cache.load(key) {
                let seconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000
                return DecodedImage(image: image, decodeSeconds: seconds)
            }
        }

        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        let source: CGImageSource?
        if isRemote(url) {
            guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else { return nil }
            source = CGImageSourceCreateWithData(data as CFData, sourceOptions)
        } else {
            source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions)
        }
        guard let source else { return nil }
        let options: CFDictionary = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixelSize),
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ] as CFDictionary
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        if let cache = diskCache, let key = cacheKey {
            cache.store(cgImage, key: key)
        }
        let seconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000
        return DecodedImage(image: cgImage, decodeSeconds: seconds)
    }
}
