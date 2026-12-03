import Foundation

/// The four culling states. `undecided` is the natural state of a freshly
/// scanned file; the other three are produced by a user decision and are
/// encoded in the filename rather than in a sidecar.
public enum Decision: String, Codable, Sendable, CaseIterable {
    case undecided
    case picked
    case pending
    case rejected

    public var label: String {
        switch self {
        case .undecided: "Undecided"
        case .picked: "Picked"
        case .pending: "Pending"
        case .rejected: "Rejected"
        }
    }
}

/// One image on disk.
///
/// `url` is mutable because a culling decision renames the file in place. The
/// numeric `id` is stable for the lifetime of the catalog so that caches,
/// selection and undo records can refer to a frame after it has moved.
public final class ImageFile: Identifiable, Hashable, @unchecked Sendable {
    public let id: Int
    public private(set) var url: URL
    public private(set) var decision: Decision

    public init(id: Int, url: URL, decision: Decision = .undecided) {
        self.id = id
        self.url = url
        self.decision = decision
    }

    public var name: String { url.lastPathComponent }
    public var fileExtension: String { url.pathExtension.lowercased() }
    public var directory: URL { url.deletingLastPathComponent() }

    /// Filename without any cull prefix, used by undo to restore the original.
    public var baseName: String {
        let stem = url.deletingPathExtension().lastPathComponent
        for prefix in RenameProtocol.knownPrefixes where stem.hasPrefix(prefix) {
            return String(stem.dropFirst(prefix.count))
        }
        return stem
    }

    public func setURL(_ newURL: URL, decision: Decision) {
        self.url = newURL
        self.decision = decision
    }

    public static func == (lhs: ImageFile, rhs: ImageFile) -> Bool { lhs.id == rhs.id }
    public func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// How a star filter compares, Lightroom style.
public enum RatingFilterMode: String, Sendable, CaseIterable {
    case atLeast
    case equals
    case atMost

    public var symbol: String {
        switch self {
        case .atLeast: "≥"
        case .atMost: "≤"
        case .equals: "="
        }
    }

    public var label: String {
        switch self {
        case .atLeast: "at least"
        case .atMost: "at most"
        case .equals: "exactly"
        }
    }
}

/// Prefix conventions. Kept in one place so that the scanner, the renamer and
/// the undo stack can never disagree about what counts as a cull marker.
public enum RenameProtocol {
    public static let rejectPrefix = "xx_"
    public static let pendingPrefix = "pending_"
    public static let pickPrefix = "ok_"
    public static let knownPrefixes = [rejectPrefix, pendingPrefix, pickPrefix]

    /// Strips a known prefix, if any.
    public static func strip(_ name: String) -> String {
        for prefix in knownPrefixes where name.hasPrefix(prefix) {
            return String(name.dropFirst(prefix.count))
        }
        return name
    }

    public static func apply(prefix: String, to name: String) -> String {
        name.hasPrefix(prefix) ? name : prefix + strip(name)
    }
}

/// Folder scanning.
public enum FileScanner {
    public static let supportedExtensions: Set<String> = ["jpg", "jpeg", "webp"]

    public enum ScanError: Error, CustomStringConvertible {
        case notADirectory(URL)
        case unreadable(URL, underlying: Error)

        public var description: String {
            switch self {
            case let .notADirectory(url): "not a directory: \(url.path)"
            case let .unreadable(url, err): "cannot read \(url.path): \(err.localizedDescription)"
            }
        }
    }

    /// Enumerates `root` (optionally recursively), keeping only supported
    /// image extensions, sorted with Finder's natural ordering so that
    /// `DSC_2` precedes `DSC_10`.
    public static func scan(
        root: URL,
        recursive: Bool = true,
        includeSubfolders: Bool = true
    ) throws -> [ImageFile] {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else {
            throw ScanError.notADirectory(root)
        }

        let keys: [URLResourceKey] = [.isRegularFileKey, .nameKey, .isHiddenKey]
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: recursive && includeSubfolders
                ? [.skipsHiddenFiles, .skipsPackageDescendants]
                : [.skipsHiddenFiles, .skipsPackageDescendants, .skipsSubdirectoryDescendants]
        ) else {
            throw ScanError.unreadable(root, underlying: CocoaError(.fileReadNoPermission))
        }

        var urls: [URL] = []
        urls.reserveCapacity(1200)
        for case let url as URL in enumerator {
            guard supportedExtensions.contains(url.pathExtension.lowercased()) else { continue }
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isRegularFile == false { continue }
            urls.append(url)
        }

        urls.sort { a, b in
            let cmp = a.path.localizedStandardCompare(b.path)
            if cmp == .orderedSame { return a.path < b.path }
            return cmp == .orderedAscending
        }

        return urls.enumerated().map { index, url in
            ImageFile(id: index, url: url, decision: decision(for: url.lastPathComponent))
        }
    }

    public static func decision(for name: String) -> Decision {
        if name.hasPrefix(RenameProtocol.rejectPrefix) { return .rejected }
        if name.hasPrefix(RenameProtocol.pendingPrefix) { return .pending }
        if name.hasPrefix(RenameProtocol.pickPrefix) { return .picked }
        return .undecided
    }
}
