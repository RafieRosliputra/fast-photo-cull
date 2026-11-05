import Foundation

/// Bidirectional nearest-first prefetch pool.
///
/// The pool has no job queue in the traditional sense: `setWindow` replaces the
/// pending set wholesale and workers always pop the entry closest to the current
/// frame. That gives free cancellation — after a fast scroll past ten frames,
/// the stale entries have simply been dropped from `pending` — without any
/// per-request token bookkeeping.
public final class Prefetcher: @unchecked Sendable {
    public typealias DecodeHandler = (Int, DecodedImage) -> Void

    private let cache: ImageCache
    private let lock = NSLock()
    private let queue = DispatchQueue(
        label: "com.johorstudio.culler.prefetch",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private var pending: [Int: URL] = [:]
    private var inFlight: Set<Int> = []
    private var target = 0
    private var window = 8
    private var maxPixelSize = 2048
    private var activeTasks = 0
    // Capped at 4: one worker per core meant ~9 full-size JPEG decodes in
    // flight (3+ GB of raster) on a 10-core Mac, which starved the main thread.
    private let maxWorkers = min(4, max(2, ProcessInfo.processInfo.activeProcessorCount - 1))

    /// Called on the main queue after a prefetched frame lands in the cache.
    public var onDecode: DecodeHandler?

    public init(cache: ImageCache) {
        self.cache = cache
    }

    public func configure(maxPixelSize: Int, window: Int) {
        lock.lock()
        self.maxPixelSize = max(128, maxPixelSize)
        self.window = max(1, window)
        lock.unlock()
    }

    /// Replaces the pending window around `center`.
    ///
    /// `entries` should already be ordered nearest-first; the ordering is not
    /// required, the pool re-derives distance so that a late call cannot
    /// regress priority.
    public func setWindow(center: Int, entries: [(index: Int, url: URL)]) {
        lock.lock()
        target = center
        pending = [:]
        for entry in entries { pending[entry.index] = entry.url }
        lock.unlock()
        pump()
    }

    public func cancelAll() {
        lock.lock()
        pending.removeAll()
        lock.unlock()
    }

    /// Blocks until no worker is running. Benchmark-only convenience.
    public func waitUntilIdle(timeout: TimeInterval = 60) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            lock.lock()
            let busy = activeTasks > 0 || !pending.isEmpty
            lock.unlock()
            if !busy { return }
            Thread.sleep(forTimeInterval: 0.005)
        }
    }

    public var pendingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pending.count
    }

    // MARK: - Pool

    private func pump() {
        lock.lock()
        while activeTasks < maxWorkers, !pending.isEmpty {
            activeTasks += 1
            lock.unlock()
            queue.async { [weak self] in self?.drain() }
            lock.lock()
        }
        lock.unlock()
    }

    private func drain() {
        while true {
            lock.lock()
            guard let job = nextJobLocked() else {
                activeTasks -= 1
                lock.unlock()
                return
            }
            let size = maxPixelSize
            let currentTarget = target
            let currentWindow = window
            lock.unlock()

            var decoded: DecodedImage?
            do {
                decoded = try ImageDecoder.decode(url: job.url, maxPixelSize: size)
            } catch {
                decoded = nil
            }

            lock.lock()
            let stillRelevant = abs(job.index - currentTarget) <= currentWindow
            inFlight.remove(job.index)
            lock.unlock()

            if let decoded, stillRelevant || job.index == currentTarget {
                cache.insert(decoded, for: ImageCache.Key(url: job.url, maxPixelSize: size))
                if let handler = onDecode {
                    DispatchQueue.main.async { handler(job.index, decoded) }
                }
            }
        }
    }

    private func nextJobLocked() -> (index: Int, url: URL)? {
        var best: (index: Int, url: URL)?
        var bestDistance = Int.max
        for (index, url) in pending where !inFlight.contains(index) {
            let distance = abs(index - target)
            if distance < bestDistance {
                bestDistance = distance
                best = (index, url)
            }
        }
        guard let best else { return nil }
        pending.removeValue(forKey: best.index)
        inFlight.insert(best.index)
        return best
    }
}
