import Foundation

public struct RatingEntry: Codable, Sendable {
    public var rating: Int
    public var updated: Date

    public init(rating: Int, updated: Date = Date()) {
        self.rating = rating
        self.updated = updated
    }
}

/// Star ratings, kept in the app cache rather than beside the photos.
///
/// Rafi's call: ratings are a within-the-week working aid, not a permanent
/// record, so nothing is written into the photo folder and entries expire with
/// the rest of the cache. Keyed by absolute path; a cull rename carries the
/// rating across to the new name.
public final class RatingStore: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: RatingEntry] = [:]
    private let url: URL
    private var dirty = false

    public init(stateDirectory: URL) {
        try? FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        url = stateDirectory.appendingPathComponent("ratings.json")
        load()
    }

    private func load() {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: RatingEntry].self, from: data) else { return }
        entries = decoded
    }

    public func rating(for path: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return entries[path]?.rating ?? 0
    }

    public func set(_ rating: Int, for path: String) {
        lock.lock()
        entries[path] = RatingEntry(rating: max(0, min(5, rating)))
        dirty = true
        lock.unlock()
        save()
    }

    /// Keeps the star count when a cull rename moves the file.
    public func move(from oldPath: String, to newPath: String) {
        lock.lock()
        guard let entry = entries.removeValue(forKey: oldPath) else {
            lock.unlock()
            return
        }
        entries[newPath] = entry
        dirty = true
        lock.unlock()
        save()
    }

    public func remove(path: String) {
        lock.lock()
        entries.removeValue(forKey: path)
        dirty = true
        lock.unlock()
        save()
    }

    @discardableResult
    public func prune(olderThan days: Double) -> Int {
        let cutoff = Date().addingTimeInterval(-days * 86_400)
        lock.lock()
        let before = entries.count
        entries = entries.filter { $0.value.updated >= cutoff }
        let removed = before - entries.count
        dirty = removed > 0
        lock.unlock()
        if dirty { save() }
        return removed
    }

    public func clear() {
        lock.lock()
        entries.removeAll()
        dirty = true
        lock.unlock()
        save()
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    private func save() {
        lock.lock()
        guard dirty else {
            lock.unlock()
            return
        }
        dirty = false
        let snapshot = entries
        lock.unlock()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(snapshot) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
