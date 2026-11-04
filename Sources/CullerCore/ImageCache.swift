import CoreGraphics
import Foundation

/// LRU cache for decoded bitmaps, sized in bytes rather than entry count.
///
/// Thread safety: every mutation goes through `lock`. Lookups therefore cost one
/// uncontended `NSLock` acquisition (~20 ns) which is far below the frame budget,
/// and keeps the cache usable from the prefetch workers and the main thread
/// without hopping queues.
///
/// Eviction is driven twice: opportunistically when the byte budget is exceeded,
/// and forcibly by `DispatchSourceMemoryPressure` notifications.
public final class ImageCache: @unchecked Sendable {
    public struct Key: Hashable, Sendable {
        public let path: String
        public let maxPixelSize: Int

        public init(url: URL, maxPixelSize: Int) {
            self.path = url.path
            self.maxPixelSize = maxPixelSize
        }
    }

    private final class Node {
        let key: Key
        var value: DecodedImage
        var prev: Node?
        var next: Node?

        init(key: Key, value: DecodedImage) {
            self.key = key
            self.value = value
        }
    }

    private let lock = NSLock()
    private var nodes: [Key: Node] = [:]
    private var head: Node? // most recently used
    private var tail: Node? // least recently used
    private var bytes = 0
    private var pinned: Set<Key> = []

    /// Byte ceiling. Recomputed once at init from the memory policy; lowered
    /// temporarily when the kernel reports pressure.
    public private(set) var capacityBytes: Int
    private let nominalCapacityBytes: Int

    public private(set) var pressureLevel: MemoryPressureLevel = .normal

    // Counters, read by the HUD and the benchmark.
    public private(set) var hits = 0
    public private(set) var misses = 0
    public private(set) var evictions = 0
    public private(set) var peakBytes = 0

    private var pressureSource: DispatchSourceMemoryPressure?

    public init(capacityBytes: Int, observeMemoryPressure: Bool = true) {
        let cap = max(32 * 1024 * 1024, capacityBytes)
        self.capacityBytes = cap
        self.nominalCapacityBytes = cap
        if observeMemoryPressure {
            startObservingPressure()
        }
    }

    deinit {
        pressureSource?.cancel()
    }

    // MARK: - Access

    public func value(for key: Key) -> DecodedImage? {
        lock.lock()
        defer { lock.unlock() }
        guard let node = nodes[key] else {
            misses += 1
            return nil
        }
        hits += 1
        moveToFront(node)
        return node.value
    }

    public func contains(_ key: Key) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return nodes[key] != nil
    }

    public func insert(_ value: DecodedImage, for key: Key) {
        lock.lock()
        defer { lock.unlock() }
        if let existing = nodes[key] {
            // Same key implies the same pixel size, so the byte cost is stable.
            bytes += value.byteCost - existing.value.byteCost
            existing.value = value
            moveToFront(existing)
            peakBytes = max(peakBytes, bytes)
            return
        }
        let node = Node(key: key, value: value)
        nodes[key] = node
        insertAtFront(node)
        bytes += value.byteCost
        peakBytes = max(peakBytes, bytes)
        evictIfNeeded()
    }

    /// Marks the frames that must survive a critical-pressure sweep (current,
    /// previous and next).
    public func setPinned(_ keys: Set<Key>) {
        lock.lock()
        pinned = keys
        lock.unlock()
    }

    public func removeAll() {
        lock.lock()
        nodes.removeAll()
        head = nil
        tail = nil
        bytes = 0
        lock.unlock()
    }

    /// Drops every entry whose path matches, used right before a rename so that
    /// no decoded bitmap outlives its file.
    public func invalidate(paths: Set<String>) {
        lock.lock()
        defer { lock.unlock() }
        for (key, node) in nodes where paths.contains(key.path) {
            unlink(node)
            nodes.removeValue(forKey: key)
            bytes -= node.value.byteCost
        }
    }

    public var currentBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return bytes
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return nodes.count
    }

    // MARK: - Pressure

    private func startObservingPressure() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { [weak self] in
            guard let self, let event = self.pressureSource?.data else { return }
            if event.contains(.critical) {
                self.handlePressure(.critical)
            } else if event.contains(.warning) {
                self.handlePressure(.warning)
            }
        }
        source.resume()
        pressureSource = source
    }

    /// Exposed so the benchmark can replay a kernel event without allocating
    /// eight gigabytes to provoke a real one.
    public func handlePressure(_ level: MemoryPressureLevel) {
        lock.lock()
        defer { lock.unlock() }
        pressureLevel = level
        switch level {
        case .normal:
            capacityBytes = nominalCapacityBytes
        case .warning:
            capacityBytes = max(32 * 1024 * 1024, nominalCapacityBytes / 2)
            evictWhileOverBudget(protectPinned: true)
        case .critical:
            capacityBytes = max(16 * 1024 * 1024, nominalCapacityBytes / 8)
            var node = tail
            while let current = node {
                let previous = current.prev
                if !pinned.contains(current.key) {
                    unlink(current)
                    nodes.removeValue(forKey: current.key)
                    bytes -= current.value.byteCost
                    evictions += 1
                }
                node = previous
            }
            if bytes > capacityBytes { evictWhileOverBudget(protectPinned: true) }
        }
    }

    // MARK: - LRU plumbing

    private func insertAtFront(_ node: Node) {
        node.prev = nil
        node.next = head
        head?.prev = node
        head = node
        if tail == nil { tail = node }
    }

    private func unlink(_ node: Node) {
        node.prev?.next = node.next
        node.next?.prev = node.prev
        if head === node { head = node.next }
        if tail === node { tail = node.prev }
        node.prev = nil
        node.next = nil
    }

    private func moveToFront(_ node: Node) {
        guard head !== node else { return }
        unlink(node)
        insertAtFront(node)
    }

    private func evictIfNeeded() {
        evictWhileOverBudget(protectPinned: true)
    }

    private func evictWhileOverBudget(protectPinned: Bool) {
        var node = tail
        while bytes > capacityBytes, let current = node {
            node = current.prev
            if protectPinned && pinned.contains(current.key) {
                // Walk past pinned entries; they are at most three frames.
                continue
            }
            unlink(current)
            nodes.removeValue(forKey: current.key)
            bytes -= current.value.byteCost
            evictions += 1
        }
    }
}

public enum MemoryPressureLevel: String, Sendable {
    case normal, warning, critical
}

/// Cap arithmetic in one place so the UI and the cache cannot drift.
public enum MemoryPolicy {
    /// 85% of physical memory is the spec's adaptive target, but the cache is
    /// only one of several consumers, so a fixed 4 GB ceiling applies on top.
    public static func cacheCapacityBytes(hardCeilingBytes: Int = 4 * 1024 * 1024 * 1024) -> Int {
        let physical = Int(ProcessInfo.processInfo.physicalMemory)
        let adaptive = Int(Double(physical) * 0.85) - (2 * 1024 * 1024 * 1024)
        return max(256 * 1024 * 1024, min(hardCeilingBytes, adaptive))
    }
}
