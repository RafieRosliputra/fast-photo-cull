import Foundation

public struct RenameRecord: Codable, Sendable {
    public let imageID: Int
    public let fromPath: String
    public let toPath: String
    public let decision: String
    public let timestamp: String
    public let batchID: String?

    public init(imageID: Int, fromPath: String, toPath: String, decision: String, timestamp: String, batchID: String? = nil) {
        self.imageID = imageID
        self.fromPath = fromPath
        self.toPath = toPath
        self.decision = decision
        self.timestamp = timestamp
        self.batchID = batchID
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        imageID = try container.decode(Int.self, forKey: .imageID)
        fromPath = try container.decode(String.self, forKey: .fromPath)
        toPath = try container.decode(String.self, forKey: .toPath)
        decision = try container.decode(String.self, forKey: .decision)
        timestamp = try container.decode(String.self, forKey: .timestamp)
        batchID = try container.decodeIfPresent(String.self, forKey: .batchID)
    }
}

public enum RenameError: Error, LocalizedError {
    case sourceMissing(URL)
    case collisionExhausted(URL)
    case permissionDenied(URL)
    case busy(URL, attempts: Int)
    case diskFull(URL)
    case verificationFailed(URL)
    case other(URL, String)

    public var errorDescription: String? {
        switch self {
        case let .sourceMissing(url): "File no longer exists: \(url.lastPathComponent)"
        case let .collisionExhausted(url): "Could not find a free name for \(url.lastPathComponent)"
        case let .permissionDenied(url): "Permission denied renaming \(url.lastPathComponent)"
        case let .busy(url, attempts): "File busy after \(attempts) attempts: \(url.lastPathComponent)"
        case let .diskFull(url): "Disk full while renaming \(url.lastPathComponent)"
        case let .verificationFailed(url): "Rename did not land on disk: \(url.lastPathComponent)"
        case let .other(url, message): "\(url.lastPathComponent): \(message)"
        }
    }
}

/// Atomic in-place renames.
///
/// A cull decision is a filename change inside the same directory, so
/// `FileManager.moveItem` maps to `rename(2)` on APFS and is atomic: the file is
/// never visible under both names, and a crash mid-call leaves the old name.
/// The service deliberately does not use `replaceItemAt`, which would need a
/// temporary backup file and gives up atomicity in exchange for overwrite
/// semantics we never want.
public final class RenameService {
    private let fileManager: FileManager

    public init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    /// Applies `prefix` to `image`, returning the new URL after verifying it
    /// exists on disk.
    ///
    /// Callers must invalidate view-side state for `image.url` *before* invoking
    /// this, so no decoded bitmap or open handle outlives the move.
    public func apply(prefix: String, to image: ImageFile) throws -> URL {
        try move(from: image.url, toName: prefix + image.baseName + "." + image.fileExtension)
    }

    /// Renames to an arbitrary user-supplied name, keeping the extension.
    public func rename(_ image: ImageFile, to name: String) throws -> URL {
        let ext = image.fileExtension
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw RenameError.other(image.url, "empty name") }
        var target = trimmed
        if !target.lowercased().hasSuffix("." + ext) { target += "." + ext }
        return try move(from: image.url, toName: target)
    }

    /// Moves `source` to `destination` exactly, never auto-numbering and never
    /// overwriting an existing file.
    public func renameExact(from source: URL, to destination: URL) throws {
        guard fileManager.fileExists(atPath: source.path) else {
            throw RenameError.sourceMissing(source)
        }
        if fileManager.fileExists(atPath: destination.path) {
            throw RenameError.other(destination, "already exists")
        }
        do {
            try fileManager.moveItem(at: source, to: destination)
            guard fileManager.fileExists(atPath: destination.path) else {
                throw RenameError.verificationFailed(destination)
            }
        } catch {
            throw map(error, at: source, attempt: 1)
        }
    }

    /// Restores the original name recorded in `record`, collision-safe.
    public func undo(_ record: RenameRecord) throws -> URL {
        let source = URL(fileURLWithPath: record.toPath)
        let originalURL = URL(fileURLWithPath: record.fromPath)
        return try move(
            from: source,
            toName: originalURL.deletingPathExtension().lastPathComponent
                + "." + originalURL.pathExtension
        )
    }

    private func move(from source: URL, toName name: String) throws -> URL {
        guard fileManager.fileExists(atPath: source.path) else {
            throw RenameError.sourceMissing(source)
        }
        let directory = source.deletingLastPathComponent()
        let destination = uniqueDestination(directory: directory, name: name, origin: source)
        if destination == source { return source }

        var lastError: Error?
        for attempt in 1...3 {
            do {
                try fileManager.moveItem(at: source, to: destination)
                guard fileManager.fileExists(atPath: destination.path) else {
                    throw RenameError.verificationFailed(destination)
                }
                return destination
            } catch {
                lastError = error
                let mapped = map(error, at: source, attempt: attempt)
                switch mapped {
                case .busy:
                    Thread.sleep(forTimeInterval: 0.05)
                    continue
                default:
                    throw mapped
                }
            }
        }
        if let lastError {
            throw map(lastError, at: source, attempt: 3)
        }
        throw RenameError.verificationFailed(destination)
    }

    /// `photo.jpg` -> `photo_1.jpg`, `photo_2.jpg`, ... never overwrites.
    private func uniqueDestination(directory: URL, name: String, origin: URL) -> URL {
        let candidate = directory.appendingPathComponent(name)
        if !fileManager.fileExists(atPath: candidate.path) || candidate == origin {
            return candidate
        }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        for index in 1...9999 {
            let next = ext.isEmpty ? "\(base)_\(index)" : "\(base)_\(index).\(ext)"
            let url = directory.appendingPathComponent(next)
            if !fileManager.fileExists(atPath: url.path) { return url }
        }
        return candidate
    }

    private func map(_ error: Error, at url: URL, attempt: Int) -> RenameError {
        let nsError = error as NSError
        if let mapped = error as? RenameError { return mapped }

        var code = nsError.code
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            code = underlying.code
        }
        let posix = Int32(truncatingIfNeeded: code)
        switch code {
        case NSFileWriteNoPermissionError:
            return .permissionDenied(url)
        case NSFileWriteOutOfSpaceError:
            return .diskFull(url)
        case NSFileWriteFileExistsError:
            return .collisionExhausted(url)
        default:
            break
        }
        switch posix {
        case EACCES, EPERM:
            return .permissionDenied(url)
        case ENOSPC:
            return .diskFull(url)
        case EBUSY, ETXTBSY:
            return .busy(url, attempts: attempt)
        case EEXIST:
            return .collisionExhausted(url)
        default:
            return .other(url, nsError.localizedDescription)
        }
    }
}

/// Append-only JSONL journal. One line per decision, one per undo.
public final class DecisionJournal: @unchecked Sendable {
    private let lock = NSLock()
    private let fileManager = FileManager.default
    public let decisionsURL: URL
    public let undoURL: URL

    public init(stateDirectory: URL) {
        try? fileManager.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        decisionsURL = stateDirectory.appendingPathComponent("decisions.jsonl")
        undoURL = stateDirectory.appendingPathComponent("undo_stack.jsonl")
    }

    private static let iso: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    public func record(record: RenameRecord) {
        append(record, to: undoURL)
    }

    public func recordDecision(action: String, image: ImageFile, outcome: String, detail: String?) {
        var dict: [String: Any] = [
            "timestamp": Self.iso.string(from: Date()),
            "action": action,
            "file": image.name,
            "id": image.id,
            "outcome": outcome,
        ]
        if let detail { dict["detail"] = detail }
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]) else { return }
        appendLine(data, to: decisionsURL)
    }

    private func append<T: Encodable>(_ value: T, to url: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value) else { return }
        appendLine(data, to: url)
    }

    private func appendLine(_ data: Data, to url: URL) {
        lock.lock()
        defer { lock.unlock() }
        if fileManager.fileExists(atPath: url.path) {
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data + Data("\n".utf8))
        } else {
            try? (data + Data("\n".utf8)).write(to: url, options: .atomic)
        }
    }
}

/// Session undo stack.
///
/// Unlimited depth by default; each entry is the pair of absolute paths so the
/// restore is collision-safe even if the folder changed underneath us.
public final class UndoStack {
    private var records: [RenameRecord] = []
    private let journal: DecisionJournal

    public init(journal: DecisionJournal) {
        self.journal = journal
    }

    public var depth: Int { records.count }
    public var last: RenameRecord? { records.last }

    public func push(_ record: RenameRecord) {
        records.append(record)
        journal.record(record: record)
    }

    public func pop() -> RenameRecord? {
        records.popLast()
    }

    /// Pops a batch: if the top record carries a `batchID`, pops and returns
    /// every trailing record sharing that id (most recent first); otherwise
    /// pops and returns just the last record, or `[]` when empty.
    public func popBatch() -> [RenameRecord] {
        guard let last = records.last else { return [] }
        guard let batchID = last.batchID else {
            records.removeLast()
            return [last]
        }
        var batch: [RenameRecord] = []
        while let record = records.last, record.batchID == batchID {
            batch.append(records.removeLast())
        }
        return batch
    }

    public func removeAll() {
        records.removeAll()
    }
}
