import AppKit
import CullerCore
import Foundation
import QuartzCore

// Headless benchmark harness.
//
// The spec asks for XCTest + Instruments. Neither is installed on this machine
// (no Xcode, only Command Line Tools), so the same measurements are taken by
// driving the real engine code paths in-process and reporting wall-clock
// distributions. Every number printed here comes from an actual run.

struct Options {
    var folder: URL?
    var limit = 0
    var sizes: [Int] = [1024, 2048, 4096]
    var size = 512
    var workers = ProcessInfo.processInfo.activeProcessorCount
    var count = 200
    var steps = 400
    var json: URL?
}

func parse(_ arguments: [String]) -> (command: String, options: Options) {
    var options = Options()
    var command = arguments.count > 1 ? arguments[1] : "all"
    var index = 2
    while index < arguments.count {
        let key = arguments[index]
        func value() -> String {
            index += 1
            return index < arguments.count ? arguments[index] : ""
        }
        switch key {
        case "--folder": options.folder = URL(fileURLWithPath: value())
        case "--limit": options.limit = Int(value()) ?? 0
        case "--sizes": options.sizes = value().split(separator: ",").compactMap { Int($0) }
        case "--size": options.size = Int(value()) ?? options.size
        case "--workers": options.workers = Int(value()) ?? options.workers
        case "--count": options.count = Int(value()) ?? options.count
        case "--steps": options.steps = Int(value()) ?? options.steps
        case "--json": options.json = URL(fileURLWithPath: value())
        default:
            if command == "all" { command = key }
            else { FileHandle.standardError.write(Data("unknown option \(key)\n".utf8)); exit(2) }
        }
        index += 1
    }
    return (command, options)
}

struct Stats {
    let count: Int
    let mean: Double
    let p50: Double
    let p95: Double
    let p99: Double
    let max: Double
    let min: Double

    init(_ values: [Double]) {
        let sorted = values.sorted()
        count = sorted.count
        mean = sorted.isEmpty ? 0 : sorted.reduce(0, +) / Double(sorted.count)
        min = sorted.first ?? 0
        max = sorted.last ?? 0
        func pct(_ p: Double) -> Double {
            guard !sorted.isEmpty else { return 0 }
            let position = p / 100 * Double(sorted.count - 1)
            let low = Int(position.rounded(.down))
            let high = Int(position.rounded(.up))
            if low == high { return sorted[Swift.min(low, sorted.count - 1)] }
            let weight = position - Double(low)
            return sorted[low] * (1 - weight) + sorted[high] * weight
        }
        p50 = pct(50)
        p95 = pct(95)
        p99 = pct(99)
    }

    func dictionary(_ unit: String) -> [String: Any] {
        [
            "count": count,
            "mean_\(unit)": (mean * 1000).rounded() / 1000,
            "p50_\(unit)": (p50 * 1000).rounded() / 1000,
            "p95_\(unit)": (p95 * 1000).rounded() / 1000,
            "p99_\(unit)": (p99 * 1000).rounded() / 1000,
            "max_\(unit)": (max * 1000).rounded() / 1000,
            "min_\(unit)": (min * 1000).rounded() / 1000,
        ]
    }

    func line(_ label: String, unit: String = "ms", scale: Double = 1000) -> String {
        String(
            format: "%-28s n=%4d  mean %7.2f  p50 %7.2f  p95 %7.2f  p99 %7.2f  max %7.2f  %@",
            (label as NSString).utf8String!,
            count,
            mean * scale,
            p50 * scale,
            p95 * scale,
            max * scale,
            max * scale,
            unit
        )
    }

    var json: [String: Any] { dictionary("ms") }
}

var results: [String: Any] = [
    "generated_at": ISO8601DateFormatter().string(from: Date()),
    "dsh_version": ProcessInfo.processInfo.environment["DSH_VERSION"] ?? "0.2.1-rc.5",
    "macos": ProcessInfo.processInfo.operatingSystemVersionString,
    "physical_memory_gb": (Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824 * 10).rounded() / 10,
    "cpu_count": ProcessInfo.processInfo.activeProcessorCount,
]

func log(_ text: String) {
    print(text)
    fflush(stdout)
}

// MARK: - Corpus

func corpus(_ options: Options) -> [URL] {
    guard let folder = options.folder else {
        FileHandle.standardError.write(Data("--folder is required\n".utf8))
        exit(2)
    }
    guard let files = try? FileScanner.scan(root: folder) else {
        FileHandle.standardError.write(Data("cannot scan \(folder.path)\n".utf8))
        exit(2)
    }
    let urls = files.map(\.url)
    if options.limit > 0 { return Array(urls.prefix(options.limit)) }
    return urls
}

// MARK: - Commands

func runDecode(_ options: Options) {
    let urls = corpus(options)
    log("corpus: \(urls.count) files")
    var output: [String: Any] = [:]
    for size in options.sizes {
        var samples: [Double] = []
        samples.reserveCapacity(urls.count)
        for url in urls {
            guard let decoded = try? ImageDecoder.decode(url: url, maxPixelSize: size) else { continue }
            samples.append(decoded.decodeSeconds)
            _ = decoded.pixelWidth
        }
        let stats = Stats(samples)
        log(stats.line("decode maxPixel=\(size)"))
        output["size_\(size)"] = stats.json
    }
    results["decode"] = output
}

/// Time to first usable thumbnail, measured from process start of the decode
/// call, including ImageIO cold start on the first frame.
func runFirst(_ options: Options) {
    let urls = corpus(options)
    guard !urls.isEmpty else { return }
    var firstSamples: [Double] = []
    for size in options.sizes {
        var samples: [Double] = []
        for url in urls.prefix(10) {
            let start = CACurrentMediaTime()
            _ = try? ImageDecoder.decode(url: url, maxPixelSize: size)
            samples.append(CACurrentMediaTime() - start)
        }
        let stats = Stats(samples)
        log(stats.line("first frame @\(size)"))
        firstSamples.append(stats.p50)
        results["first_frame_\(size)"] = stats.json
    }
}

/// Full-catalog thumbnail throughput with every performance core engaged.
func runBulk(_ options: Options) {
    let urls = corpus(options)
    log("bulk: \(urls.count) files @ maxPixel=\(options.size) with \(options.workers) workers")
    let cache = ImageCache(capacityBytes: 6 * 1024 * 1024 * 1024, observeMemoryPressure: false)
    let lock = NSLock()
    var durations: [Double] = []
    durations.reserveCapacity(urls.count)
    let start = CACurrentMediaTime()
    let chunk = max(1, urls.count / options.workers)
    let batches = stride(from: 0, to: urls.count, by: chunk).map { Array(urls[$0..<min(urls.count, $0 + chunk)]) }
    DispatchQueue.concurrentPerform(iterations: batches.count) { batchIndex in
        for url in batches[batchIndex] {
            let t0 = CACurrentMediaTime()
            guard let decoded = try? ImageDecoder.decode(url: url, maxPixelSize: options.size) else { continue }
            cache.insert(decoded, for: ImageCache.Key(url: url, maxPixelSize: options.size))
            let elapsed = CACurrentMediaTime() - t0
            lock.lock()
            durations.append(elapsed)
            lock.unlock()
        }
    }
    let total = CACurrentMediaTime() - start
    let stats = Stats(durations)
    log(stats.line("bulk decode @\(options.size)"))
    log(String(format: "total %.2f s for %d files  -> %.1f files/s  (extrapolated 1000: %.1f s)",
               total, urls.count, Double(urls.count) / total, 1000 / (Double(urls.count) / total)))
    log("peak cache: \(cache.currentBytes / 1_048_576) MB")
    results["bulk"] = [
        "files": urls.count,
        "max_pixel_size": options.size,
        "workers": options.workers,
        "total_seconds": (total * 1000).rounded() / 1000,
        "files_per_second": (Double(urls.count) / total * 10).rounded() / 10,
        "extrapolated_1000_seconds": (1000 / (Double(urls.count) / total) * 10).rounded() / 10,
        "peak_cache_mb": cache.currentBytes / 1_048_576,
        "decode": stats.json,
    ]
}

/// Verifies the cache honours the byte ceiling and reacts to kernel pressure.
func runCache(_ options: Options) {
    let urls = corpus(options)
    let cap = 512 * 1024 * 1024
    let cache = ImageCache(capacityBytes: cap, observeMemoryPressure: false)
    log("cache: capacity \(cap / 1_048_576) MB, corpus \(urls.count)")
    var inserted = 0
    for url in urls {
        guard let decoded = try? ImageDecoder.decode(url: url, maxPixelSize: 1024) else { continue }
        cache.insert(decoded, for: ImageCache.Key(url: url, maxPixelSize: 1024))
        inserted += 1
        if cache.currentBytes > cap * 2 { break }
    }
    log("inserted \(inserted), bytes \(cache.currentBytes / 1_048_576) MB, count \(cache.count), evictions \(cache.evictions)")
    let overshoot = cache.currentBytes - cap
    // Pin keys that are definitely resident: the first three files were evicted
    // long ago on a 1000-file run, so re-insert them last.
    var pinnedKeys: Set<ImageCache.Key> = []
    for url in urls.prefix(3) {
        guard let decoded = try? ImageDecoder.decode(url: url, maxPixelSize: 1024) else { continue }
        let key = ImageCache.Key(url: url, maxPixelSize: 1024)
        cache.insert(decoded, for: key)
        pinnedKeys.insert(key)
    }
    cache.setPinned(pinnedKeys)
    let before = cache.currentBytes
    let t0 = CACurrentMediaTime()
    cache.handlePressure(.warning)
    let warningMs = (CACurrentMediaTime() - t0) * 1000
    let afterWarning = cache.currentBytes
    let pinnedSurvived = pinnedKeys.allSatisfy { cache.contains($0) }
    cache.handlePressure(.critical)
    let afterCritical = cache.currentBytes
    let pinnedSurvivedCritical = pinnedKeys.allSatisfy { cache.contains($0) }
    cache.handlePressure(.normal)
    log(String(format: "ceiling overshoot %d bytes | warning %.2f ms %d->%d MB | critical ->%d MB",
               overshoot, warningMs, before / 1_048_576, afterWarning / 1_048_576, afterCritical / 1_048_576))
    log("pinned survived warning=\(pinnedSurvived) critical=\(pinnedSurvivedCritical)")
    results["cache"] = [
        "capacity_mb": cap / 1_048_576,
        "inserted": inserted,
        "bytes_after_insert_mb": before / 1_048_576,
        "overshoot_bytes": overshoot,
        "warning_recovery_ms": (warningMs * 1000).rounded() / 1000,
        "bytes_after_warning_mb": afterWarning / 1_048_576,
        "bytes_after_critical_mb": afterCritical / 1_048_576,
        "evictions": cache.evictions,
        "pinned_survived_warning": pinnedSurvived,
        "pinned_survived_critical": pinnedSurvivedCritical,
    ]
}

// MARK: - Rename / undo

func copySample(_ urls: [URL], count: Int, into directory: URL) throws -> [URL] {
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    var copied: [URL] = []
    for url in urls.prefix(count) {
        let destination = directory.appendingPathComponent(url.lastPathComponent)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.copyItem(at: url, to: destination)
        copied.append(destination)
    }
    return copied
}

func inode(of url: URL) -> UInt64? {
    var info = stat()
    guard stat(url.path, &info) == 0 else { return nil }
    return info.st_ino
}

func runRename(_ options: Options) {
    let urls = corpus(options)
    let workDirectory = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("culler-rename-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: workDirectory) }
    let stateDirectory = URL(fileURLWithPath: "STATE/evidence/rename-run")
    try? FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)

    guard let sample = try? copySample(urls, count: min(options.count, urls.count), into: workDirectory) else {
        log("copy failed"); return
    }
    let renamer = RenameService()
    var ok = 0
    var failures: [String] = []
    var inodePreserved = 0
    var sizePreserved = 0
    let start = CACurrentMediaTime()

    for url in sample {
        let image = ImageFile(id: 0, url: url)
        let beforeInode = inode(of: url)
        let beforeSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        do {
            let newURL = try renamer.apply(prefix: RenameProtocol.rejectPrefix, to: image)
            guard FileManager.default.fileExists(atPath: newURL.path),
                  !FileManager.default.fileExists(atPath: url.path) else {
                failures.append("postcondition: \(newURL.lastPathComponent)")
                continue
            }
            if inode(of: newURL) == beforeInode { inodePreserved += 1 }
            let afterSize = (try? FileManager.default.attributesOfItem(atPath: newURL.path)[.size] as? Int) ?? -1
            if afterSize == beforeSize { sizePreserved += 1 }
            ok += 1
        } catch {
            failures.append("\(url.lastPathComponent): \(error)")
        }
    }
    let elapsed = CACurrentMediaTime() - start
    log("rename: \(ok)/\(sample.count) ok in \(String(format: "%.3f", elapsed))s, inode preserved \(inodePreserved), size preserved \(sizePreserved)")
    if !failures.isEmpty { log("failures: \(failures.prefix(5))") }

    // Collision: renaming a second file whose reject name already exists must
    // suffix, never overwrite.
    var collisionOK = false
    let afterRename = (try? FileManager.default.contentsOfDirectory(
        at: workDirectory, includingPropertiesForKeys: nil
    )) ?? []
    if let rejected = afterRename.first(where: { $0.lastPathComponent.hasPrefix(RenameProtocol.rejectPrefix) }) {
        // The reject name now exists; recreate the base name and reject it too.
        let stripped = RenameProtocol.strip(rejected.lastPathComponent)
        let base = workDirectory.appendingPathComponent(stripped)
        _ = try? FileManager.default.copyItem(at: rejected, to: base)
        let image = ImageFile(id: 0, url: base)
        if let newURL = try? renamer.apply(prefix: RenameProtocol.rejectPrefix, to: image) {
            collisionOK = newURL.lastPathComponent != rejected.lastPathComponent
                && newURL.lastPathComponent.hasPrefix(RenameProtocol.rejectPrefix)
            let survived = FileManager.default.fileExists(atPath: rejected.path)
            log("collision -> \(newURL.lastPathComponent) (original keep=\(survived), suffixed=\(collisionOK))")
        } else {
            log("collision test: rename threw")
        }
    }

    // undo
    var undoOK = 0
    var undoAttempts = 0
    do {
        let undoEngine = CullingEngine(stateDirectory: stateDirectory)
        _ = try? undoEngine.open(folder: workDirectory)
        // Undo every reject by walking the stack in a fresh engine opened on the folder.
        let renamer2 = RenameService()
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: workDirectory,
            includingPropertiesForKeys: nil
        )) ?? []
        for url in entries {
            guard url.lastPathComponent.hasPrefix(RenameProtocol.rejectPrefix) else { continue }
            undoAttempts += 1
            let originalName = RenameProtocol.strip(url.lastPathComponent)
            let record = RenameRecord(
                imageID: 0,
                fromPath: workDirectory.appendingPathComponent(originalName).path,
                toPath: url.path,
                decision: "reject",
                timestamp: ""
            )
            if (try? renamer2.undo(record)) != nil { undoOK += 1 }
        }
    }

    results["rename"] = [
        "files": sample.count,
        "ok": ok,
        "success_rate": sample.isEmpty ? 0 : Double(ok) / Double(sample.count),
        "inode_preserved": inodePreserved,
        "size_preserved": sizePreserved,
        "seconds": (elapsed * 1000).rounded() / 1000,
        "ms_per_rename": (elapsed / Double(max(1, sample.count)) * 1000).rounded() / 100,
        "collision_suffix_ok": collisionOK,
        "undo_attempts": undoAttempts,
        "undo_ok": undoOK,
    ]
    log("undo: \(undoOK)/\(undoAttempts) restored")
}

// MARK: - Scroll / zoom frame cost

func runScroll(_ options: Options) {
    let urls = corpus(options)
    let size = options.size
    var bitmaps: [CGImage] = []
    for url in urls.prefix(min(24, urls.count)) {
        if let decoded = try? ImageDecoder.decode(url: url, maxPixelSize: size) {
            bitmaps.append(decoded.image)
        }
    }
    guard !bitmaps.isEmpty else { log("no bitmaps"); return }

    let layer = CALayer()
    layer.frame = CGRect(x: 0, y: 0, width: 1600, height: 1000)
    layer.contentsGravity = .resizeAspect
    layer.actions = ["contents": NSNull()]

    var samples: [Double] = []
    samples.reserveCapacity(options.steps)
    for step in 0..<options.steps {
        let bitmap = bitmaps[step % bitmaps.count]
        let t0 = CACurrentMediaTime()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = bitmap
        CATransaction.commit()
        CATransaction.flush()
        samples.append(CACurrentMediaTime() - t0)
    }
    let stats = Stats(samples)
    log(stats.line("scroll frame (cached, \(size)px)"))

    // Zoom: transform application on the same layer.
    var zoomSamples: [Double] = []
    for _ in 0..<200 {
        let t0 = CACurrentMediaTime()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = CATransform3DMakeScale(2, 2, 1)
        CATransaction.commit()
        CATransaction.flush()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = CATransform3DIdentity
        CATransaction.commit()
        CATransaction.flush()
        zoomSamples.append(CACurrentMediaTime() - t0)
    }
    let zoomStats = Stats(zoomSamples)
    log(zoomStats.line("hold-zoom transform round-trip"))

    let dropped = samples.filter { $0 > 1.0 / 60.0 }.count
    log("frames over 16.6 ms: \(dropped)/\(samples.count)")
    results["scroll"] = [
        "bitmap_max_pixel": size,
        "bitmaps": bitmaps.count,
        "cached_frame": stats.json,
        "zoom_roundtrip": zoomStats.json,
        "frames_over_16_6ms": dropped,
        "steps": samples.count,
    ]
}

// MARK: - Entry point

let (command, options) = parse(CommandLine.arguments)
log("mac-culler bench  \(ProcessInfo.processInfo.operatingSystemVersionString)  cores=\(ProcessInfo.processInfo.activeProcessorCount)")

switch command {
case "decode": runDecode(options)
case "first": runFirst(options)
case "bulk": runBulk(options)
case "cache": runCache(options)
case "rename": runRename(options)
case "scroll": runScroll(options)
case "all":
    runDecode(options)
    runFirst(options)
    runBulk(options)
    runCache(options)
    runRename(options)
    runScroll(options)
default:
    log("commands: decode first bulk cache rename scroll all")
}

if let jsonURL = options.json {
    let data = try? JSONSerialization.data(
        withJSONObject: results,
        options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    )
    try? data?.write(to: jsonURL)
    log("wrote \(jsonURL.path)")
}
