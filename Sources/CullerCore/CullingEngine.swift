import CoreGraphics
import Foundation

public enum DecisionAction: String, Sendable, CaseIterable {
    case reject
    case pending
    case pick

    public var decision: Decision {
        switch self {
        case .reject: .rejected
        case .pending: .pending
        case .pick: .picked
        }
    }

    public var prefix: String? {
        switch self {
        case .reject: RenameProtocol.rejectPrefix
        case .pending: RenameProtocol.pendingPrefix
        case .pick: RenameProtocol.pickPrefix
        }
    }
}

/// Owns the catalog, the current position and the cull workflow.
///
/// Threading contract: every mutable member is main-thread only. Decoding is
/// farmed out to `Prefetcher`/`ImageCache`, which are internally locked, and
/// results are delivered back on the main queue.
public final class CullingEngine {
    public private(set) var folder: URL?
    /// The whole folder.
    private var allImages: [ImageFile] = []
    /// What the UI navigates: `allImages` narrowed by the star filter.
    public private(set) var images: [ImageFile] = []
    public private(set) var currentIndex: Int = 0

    public let cache: ImageCache
    public let prefetcher: Prefetcher
    public let undo: UndoStack
    public let journal: DecisionJournal
    public let ratings: RatingStore
    private let renamer = RenameService()

    /// Longest edge of the bitmap used for browsing (fit-to-window).
    ///
    /// Sized to the viewport in device pixels: enough for a 1:1 fit, and cheap
    /// enough that the first frame lands in well under 150 ms on a 42 MP JPEG.
    public var thumbnailMaxPixelSize: Int {
        didSet { applyPrefetchConfiguration() }
    }

    /// Longest edge of the bitmap fetched on demand when the user holds to zoom.
    /// Never prefetched: only the frame under the cursor is ever decoded twice.
    public var highResMaxPixelSize: Int = 6400

    private var hiResToken = 0
    /// Exactly one hi-res bitmap is kept. At 6400 px a frame costs ~109 MB, so a
    /// handful of them would dwarf the browsing cache; only the frame under the
    /// cursor can ever be zoomed.
    private var hiResSlot: (key: ImageCache.Key, image: DecodedImage)?
    private var pixelSizes: [String: (width: Int, height: Int)] = [:]

    public var prefetchWindow: Int {
        didSet { applyPrefetchConfiguration() }
    }

    /// Star filter, Lightroom style: an operator plus a star count.
    /// A value of 0 means "no filter"; unrated frames never match a starred filter.
    public private(set) var ratingFilterMode: RatingFilterMode = .atLeast
    public private(set) var ratingFilterValue: Int = 0

    public var ratingFilter: Int { ratingFilterValue }

    /// Wraps navigation around the folder instead of stopping at the ends.
    public var loopEnabled: Bool = UserDefaults.standard.bool(forKey: "loopFolder") {
        didSet { UserDefaults.standard.set(loopEnabled, forKey: "loopFolder") }
    }

    /// Fired when navigation hits an edge and looping is off.
    public var onEdge: ((Edge) -> Void)?

    public enum Edge {
        case start
        case end
    }

    public var onCatalogChanged: (() -> Void)?
    public var onRatingChanged: (() -> Void)?
    public var onCurrentChanged: (() -> Void)?
    public var onStatus: ((String) -> Void)?

    /// Called with a decoded bitmap when the frame the viewer asked for arrives.
    public var onDecodedCurrent: ((Int, DecodedImage) -> Void)?

    private var interactiveToken = 0

    public init(stateDirectory: URL,
                cache: ImageCache = ImageCache(capacityBytes: MemoryPolicy.cacheCapacityBytes())) {
        self.cache = cache
        self.prefetcher = Prefetcher(cache: cache)
        self.journal = DecisionJournal(stateDirectory: stateDirectory)
        self.undo = UndoStack(journal: journal)
        self.ratings = RatingStore(stateDirectory: stateDirectory)
        self.thumbnailMaxPixelSize = 4096
        self.prefetchWindow = 8
        applyPrefetchConfiguration()
        prefetcher.onDecode = { _, _ in
            // Grid cells repaint themselves from the cache; the status bar is
            // owned by the window controller, which formats it itself.
        }
    }

    private func applyPrefetchConfiguration() {
        prefetcher.configure(maxPixelSize: thumbnailMaxPixelSize, window: prefetchWindow)
    }

    // MARK: - Catalog

    @discardableResult
    public func open(folder: URL, recursive: Bool = false) throws -> Int {
        let scanned = try FileScanner.scan(root: folder, recursive: recursive)
        self.folder = folder
        self.allImages = scanned
        self.images = filtered(scanned)
        self.currentIndex = 0
        self.undo.removeAll()
        cache.removeAll()
        prefetcher.cancelAll()
        hiResSlot = nil
        pixelSizes.removeAll()
        onCatalogChanged?()
        if !scanned.isEmpty { show(index: 0) }
        return scanned.count
    }

    public var count: Int { images.count }

    public var totalCount: Int { allImages.count }

    private func matchesFilter(_ image: ImageFile) -> Bool {
        guard ratingFilterValue > 0 else { return true }
        let rating = ratings.rating(for: image.url.path)
        guard rating > 0 else { return false }
        switch ratingFilterMode {
        case .atLeast: return rating >= ratingFilterValue
        case .atMost: return rating <= ratingFilterValue
        case .equals: return rating == ratingFilterValue
        }
    }

    private func filtered(_ source: [ImageFile]) -> [ImageFile] {
        ratingFilterValue == 0 ? source : source.filter(matchesFilter)
    }

    /// Changes the star filter and rebuilds the visible list, staying on the
    /// frame that was on screen if it still matches.
    public func setRatingFilter(_ value: Int) {
        setRatingFilter(mode: ratingFilterMode, value: value)
    }

    public func setRatingFilter(mode: RatingFilterMode, value: Int) {
        let clamped = max(0, min(5, value))
        guard clamped != ratingFilterValue || mode != ratingFilterMode else { return }
        let keep = currentImage
        ratingFilterMode = mode
        ratingFilterValue = clamped
        images = filtered(allImages)
        if let keep, let index = images.firstIndex(where: { $0.id == keep.id }) {
            currentIndex = index
        } else {
            currentIndex = min(currentIndex, max(0, images.count - 1))
        }
        onCatalogChanged?()
        if images.isEmpty {
            onCurrentChanged?()
            onStatus?(clamped == 0 ? "Showing all \(allImages.count) images" : "No images match the star filter")
        } else {
            onStatus?(clamped == 0
                ? "Showing all \(allImages.count) images"
                : "Showing \(images.count) of \(allImages.count) images (\(mode.symbol) \(clamped)★)")
            show(index: currentIndex)
        }
    }

    /// Re-applies the current filter after a rating changes.
    private func reapplyFilter(keeping image: ImageFile?) {
        guard ratingFilter > 0 else { return }
        images = filtered(allImages)
        if let image, let index = images.firstIndex(where: { $0.id == image.id }) {
            currentIndex = index
        } else {
            currentIndex = min(currentIndex, max(0, images.count - 1))
        }
        onCatalogChanged?()
    }

    /// Clears the catalog without touching anything on disk.
    public func openEmpty() {
        folder = nil
        allImages = []
        images = []
        currentIndex = 0
        undo.removeAll()
        cache.removeAll()
        prefetcher.cancelAll()
        hiResSlot = nil
        pixelSizes.removeAll()
        onCatalogChanged?()
        onCurrentChanged?()
    }

    public var currentImage: ImageFile? {
        guard images.indices.contains(currentIndex) else { return nil }
        return images[currentIndex]
    }

    public var isAtEnd: Bool { currentIndex >= images.count - 1 }

    // MARK: - Navigation

    public func show(index: Int, decode: Bool = true) {
        guard !images.isEmpty else { return }
        let clamped = min(max(0, index), images.count - 1)
        currentIndex = clamped
        let image = images[clamped]
        if let slot = hiResSlot, slot.key.path != image.url.path { hiResSlot = nil }

        cache.setPinned(pinnedKeys())
        prefetcher.setWindow(center: clamped, entries: prefetchEntries(around: clamped))

        if decode {
            if let hit = cache.value(for: key(for: image)) {
                onDecodedCurrent?(clamped, hit)
            } else {
                requestInteractiveDecode(index: clamped)
            }
        }
        onCurrentChanged?()
    }

    public func next() {
        guard !images.isEmpty else { return }
        if currentIndex + 1 < images.count {
            show(index: currentIndex + 1)
        } else if loopEnabled {
            show(index: 0)
            onStatus?("↻ Looped to the first image")
        } else {
            onEdge?(.end)
        }
    }

    public func previous() {
        guard !images.isEmpty else { return }
        if currentIndex > 0 {
            show(index: currentIndex - 1)
        } else if loopEnabled {
            show(index: images.count - 1)
            onStatus?("↻ Looped to the last image")
        } else {
            onEdge?(.start)
        }
    }

    private func requestInteractiveDecode(index: Int) {
        guard images.indices.contains(index) else { return }
        let image = images[index]
        let url = image.url
        let size = thumbnailMaxPixelSize
        interactiveToken &+= 1
        let token = interactiveToken
        let key = ImageCache.Key(url: url, maxPixelSize: size)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            guard let decoded = try? ImageDecoder.decode(url: url, maxPixelSize: size) else {
                DispatchQueue.main.async { self.onStatus?("Failed to load \(image.name)") }
                return
            }
            self.cache.insert(decoded, for: key)
            DispatchQueue.main.async {
                guard token == self.interactiveToken else { return }
                self.onDecodedCurrent?(index, decoded)
            }
        }
    }

    /// Decodes the current frame at `highResMaxPixelSize` and delivers it to
    /// `completion` on the main queue.
    ///
    /// The viewer shows the base bitmap immediately and swaps in this one when
    /// it lands, so entering 200% zoom never waits on ImageIO.
    public func requestHighRes(index: Int? = nil, completion: @escaping (DecodedImage) -> Void) {
        let target = index ?? currentIndex
        guard images.indices.contains(target) else { return }
        let image = images[target]
        let url = image.url
        let size = min(highResMaxPixelSize, 8192)
        let key = ImageCache.Key(url: url, maxPixelSize: size)
        if let slot = hiResSlot, slot.key == key {
            completion(slot.image)
            return
        }
        hiResToken &+= 1
        let token = hiResToken
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            guard let decoded = try? ImageDecoder.decode(url: url, maxPixelSize: size) else { return }
            DispatchQueue.main.async {
                guard token == self.hiResToken else { return }
                self.hiResSlot = (key, decoded)
                completion(decoded)
            }
        }
    }

    /// Re-decodes the current frame after a window resize changes the target size.
    public func refreshCurrent() {
        guard let image = currentImage else { return }
        requestInteractiveDecode(index: image.id)
    }

    /// Pixel dimensions, read once per file. `ImageDecoder.pixelSize` opens the
    /// file, so calling it from the status bar on every navigation was a hidden
    /// 1-3 ms main-thread cost.
    public func pixelSize(for image: ImageFile) -> (width: Int, height: Int)? {
        if let cached = pixelSizes[image.url.path] { return cached }
        guard let size = ImageDecoder.pixelSize(of: image.url) else { return nil }
        pixelSizes[image.url.path] = size
        return size
    }

    public func key(for image: ImageFile) -> ImageCache.Key {
        ImageCache.Key(url: image.url, maxPixelSize: thumbnailMaxPixelSize)
    }

    private func pinnedKeys() -> Set<ImageCache.Key> {
        var keys: Set<ImageCache.Key> = []
        for offset in -1...1 {
            let index = currentIndex + offset
            guard images.indices.contains(index) else { continue }
            keys.insert(key(for: images[index]))
        }
        return keys
    }

    private func prefetchEntries(around center: Int) -> [(index: Int, url: URL)] {
        var entries: [(index: Int, url: URL)] = []
        let forward = prefetchWindow
        let backward = max(2, prefetchWindow / 2)
        for offset in 1...forward {
            let index = center + offset
            if images.indices.contains(index) { entries.append((index, images[index].url)) }
        }
        for offset in 1...backward {
            let index = center - offset
            if images.indices.contains(index) { entries.append((index, images[index].url)) }
        }
        return entries
    }

    // MARK: - Decisions

    @discardableResult
    public func decide(_ action: DecisionAction) -> Result<Int, RenameError> {
        guard let image = currentImage else {
            return .failure(.other(URL(fileURLWithPath: "/"), "no image selected"))
        }

        guard let prefix = action.prefix else {
            image.setURL(image.url, decision: .picked)
            journal.recordDecision(action: action.rawValue, image: image, outcome: "marked", detail: nil)
            advanceAfterDecision()
            return .success(currentIndex)
        }

        let original = image.url
        // 1. release everything that refers to the old path before touching it
        cache.invalidate(paths: [original.path])
        // 2. atomic move + verify
        do {
            let newURL = try renamer.apply(prefix: prefix, to: image)
            if newURL == original {
                advanceAfterDecision()
                return .success(currentIndex)
            }
            image.setURL(newURL, decision: action.decision)
            ratings.move(from: original.path, to: newURL.path)
            undo.push(RenameRecord(
                imageID: image.id,
                fromPath: original.path,
                toPath: newURL.path,
                decision: action.rawValue,
                timestamp: ISO8601DateFormatter().string(from: Date())
            ))
            journal.recordDecision(action: action.rawValue, image: image, outcome: "renamed", detail: newURL.lastPathComponent)
            onStatus?("\(image.name) → \(newURL.lastPathComponent)")
            advanceAfterDecision()
            return .success(currentIndex)
        } catch {
            let mapped = error as? RenameError ?? .other(original, error.localizedDescription)
            // 3. never advance on failure; the frame is still where it was.
            journal.recordDecision(action: action.rawValue, image: image, outcome: "failed", detail: mapped.localizedDescription)
            onStatus?("Rename failed: \(mapped.localizedDescription)")
            cache.removeAll()
            requestInteractiveDecode(index: image.id)
            return .failure(mapped)
        }
    }

    private func advanceAfterDecision() {
        onCatalogChanged?()
        if currentIndex + 1 < images.count {
            show(index: currentIndex + 1)
        } else {
            // Last frame: stay put but refresh so the new name is visible.
            show(index: currentIndex, decode: false)
            onStatus?("Last frame in folder")
        }
    }

    @discardableResult
    public func undoLast() -> Result<Void, RenameError> {
        guard let record = undo.last else {
            onStatus?("Nothing to undo")
            return .failure(.other(URL(fileURLWithPath: "/"), "undo stack empty"))
        }
        let isBatch = record.batchID != nil
        let records = undo.popBatch()
        var restoredCount = 0
        var lastRestored: URL?
        var lastImageID: Int?
        // Show once after the loop: a per-record show() decoded every frame of
        // a large batch.
        defer { if let lastImageID { show(index: lastImageID) } }
        for (index, record) in records.enumerated() {
            let target = URL(fileURLWithPath: record.toPath)
            cache.invalidate(paths: [record.toPath, record.fromPath])
            do {
                let restored = try renamer.undo(record)
                lastRestored = restored
                restoredCount += 1
                if let image = images.first(where: { $0.id == record.imageID }) {
                    image.setURL(restored, decision: FileScanner.decision(for: restored.lastPathComponent))
                    ratings.move(from: record.toPath, to: restored.path)
                    lastImageID = image.id
                }
                journal.recordDecision(action: "undo", image: currentImage ?? images[0], outcome: "restored", detail: restored.lastPathComponent)
            } catch {
                // Keep every record that did not restore on the stack (original
                // order preserved) so a later undo can still reach them.
                for pending in records[index...].reversed() {
                    undo.push(pending)
                }
                let mapped = error as? RenameError ?? .other(target, error.localizedDescription)
                onStatus?("Undo failed: \(mapped.localizedDescription)")
                return .failure(mapped)
            }
        }
        onCatalogChanged?()
        if isBatch {
            onStatus?("Undo → \(restoredCount) files")
        } else if let lastRestored {
            onStatus?("Undo → \(lastRestored.lastPathComponent)")
        }
        return .success(())
    }

    // MARK: - Ratings

    public func rating(for image: ImageFile) -> Int {
        ratings.rating(for: image.url.path)
    }

    /// Sets a star rating. `advance` mirrors the cull actions: rate, then move on.
    @discardableResult
    public func setRating(_ value: Int, advance: Bool = true) -> Int {
        guard let image = currentImage else { return 0 }
        let clamped = max(0, min(5, value))
        ratings.set(clamped, for: image.url.path)
        journal.recordDecision(
            action: "rate\(clamped)",
            image: image,
            outcome: "rated",
            detail: nil
        )
        onRatingChanged?()
        reapplyFilter(keeping: image)
        if advance {
            advanceAfterDecision()
        } else if let index = images.firstIndex(where: { $0.id == image.id }) {
            show(index: index, decode: false)
        }
        return clamped
    }

    /// Grid multi-select: same rating on every index, no advance.
    @discardableResult
    public func setRating(_ value: Int, indices: [Int]) -> Int {
        let clamped = max(0, min(5, value))
        let targets = indices.filter { images.indices.contains($0) }.map { images[$0] }
        for image in targets {
            ratings.set(clamped, for: image.url.path)
            journal.recordDecision(action: "rate\(clamped)", image: image, outcome: "rated", detail: "batch")
        }
        onRatingChanged?()
        reapplyFilter(keeping: currentImage)
        return targets.count
    }

    /// Middle-click behaviour: five stars, or back to zero if it is already five.
    @discardableResult
    public func toggleFiveStars(advance: Bool = true) -> Int {
        guard let image = currentImage else { return 0 }
        let next = rating(for: image) == 5 ? 0 : 5
        return setRating(next, advance: advance)
    }

    // MARK: - Rename

    @discardableResult
    public func renameCurrent(to name: String) -> Result<URL, RenameError> {
        guard let image = currentImage else {
            return .failure(.other(URL(fileURLWithPath: "/"), "no image selected"))
        }
        let original = image.url
        cache.invalidate(paths: [original.path])
        ImageStore.diskCache?.invalidate(path: original.path)
        do {
            let newURL = try renamer.rename(image, to: name)
            image.setURL(newURL, decision: FileScanner.decision(for: newURL.lastPathComponent))
            ratings.move(from: original.path, to: newURL.path)
            journal.recordDecision(
                action: "rename",
                image: image,
                outcome: "renamed",
                detail: newURL.lastPathComponent
            )
            onCatalogChanged?()
            onCurrentChanged?()
            onStatus?("Renamed to \(newURL.lastPathComponent)")
            return .success(newURL)
        } catch {
            let mapped = error as? RenameError ?? .other(original, error.localizedDescription)
            onStatus?("Rename failed: \(mapped.localizedDescription)")
            return .failure(mapped)
        }
    }

    /// Drops the current frame from the catalog after it leaves the disk.
    public func forgetCurrent() {
        guard images.indices.contains(currentIndex) else { return }
        let removed = images.remove(at: currentIndex)
        allImages.removeAll { $0.id == removed.id }
        if currentIndex >= images.count { currentIndex = max(0, images.count - 1) }
        onCatalogChanged?()
        if images.isEmpty {
            onCurrentChanged?()
        } else {
            show(index: currentIndex)
        }
    }

    // MARK: - Navigation helpers

    public func jump(by delta: Int) {
        guard !images.isEmpty else { return }
        show(index: min(max(0, currentIndex + delta), images.count - 1))
    }

    // MARK: - Cache

    public func emptyCaches() -> (memory: Int, disk: Int) {
        cache.removeAll()
        let removed = ImageStore.diskCache?.clear() ?? 0
        prefetcher.cancelAll()
        requestInteractiveDecode(index: currentIndex)
        onStatus?("Cache cleared (\(removed) files on disk)")
        return (0, removed)
    }

    @discardableResult
    public func sweepCaches(olderThan days: Double) -> (thumbnails: Int, ratings: Int) {
        let thumbs = ImageStore.diskCache?.sweep(olderThan: days).removed ?? 0
        let pruned = ratings.prune(olderThan: days)
        return (thumbs, pruned)
    }

    // MARK: - Batch

    public func decideBatch(_ action: DecisionAction, indices: [Int]) -> (ok: Int, failed: Int) {
        var ok = 0
        var failed = 0
        for index in indices {
            guard images.indices.contains(index) else { continue }
            let image = images[index]
            guard let prefix = action.prefix else {
                image.setURL(image.url, decision: .picked)
                journal.recordDecision(action: action.rawValue, image: image, outcome: "marked", detail: "batch")
                ok += 1
                continue
            }
            let original = image.url
            cache.invalidate(paths: [original.path])
            do {
                let newURL = try renamer.apply(prefix: prefix, to: image)
                if newURL == original { ok += 1; continue } // already has this prefix
                image.setURL(newURL, decision: action.decision)
                ratings.move(from: original.path, to: newURL.path)
                undo.push(RenameRecord(
                    imageID: image.id,
                    fromPath: original.path,
                    toPath: newURL.path,
                    decision: action.rawValue,
                    timestamp: ISO8601DateFormatter().string(from: Date())
                ))
                journal.recordDecision(action: action.rawValue, image: image, outcome: "renamed", detail: "batch")
                ok += 1
            } catch {
                failed += 1
                onStatus?("Batch rename failed on \(image.name)")
            }
        }
        prefetcher.setWindow(center: currentIndex, entries: prefetchEntries(around: currentIndex))
        onCatalogChanged?()
        return (ok, failed)
    }

    /// Batch-renames the given images with `prefix`/`suffix`, all-or-nothing.
    ///
    /// Conflicts are resolved before anything touches disk, and a mid-run move
    /// failure rolls back every file already renamed.
    @discardableResult
    public func renameBatch(indices: [Int], prefix: String, suffix: String) -> Result<Int, Error> {
        let root = folder ?? URL(fileURLWithPath: "/")
        if let message = BatchRename.validate(prefix: prefix, suffix: suffix) {
            return .failure(RenameError.other(root, message))
        }

        var seen = Set<Int>()
        var selected: [ImageFile] = []
        for index in indices where images.indices.contains(index) && !seen.contains(index) {
            seen.insert(index)
            selected.append(images[index])
        }

        var plan: [BatchRenamePlanItem] = []
        for image in selected {
            let from = image.url
            let name = BatchRename.targetName(for: from, prefix: prefix, suffix: suffix)
            let to = from.deletingLastPathComponent().appendingPathComponent(name)
            plan.append(BatchRenamePlanItem(image: image, from: from, to: to))
        }

        guard !plan.isEmpty else {
            return .failure(RenameError.other(root, "No images selected."))
        }

        var targets: Set<String> = []
        for item in plan {
            let key = item.to.path.lowercased()
            if targets.contains(key) {
                return .failure(BatchRenameConflict.duplicate(item.to.lastPathComponent))
            }
            targets.insert(key)
        }
        for item in plan where FileManager.default.fileExists(atPath: item.to.path) {
            return .failure(BatchRenameConflict.exists(item.to.lastPathComponent))
        }

        let batchID = UUID().uuidString
        var moved: [BatchRenamePlanItem] = []
        for item in plan {
            cache.invalidate(paths: [item.from.path])
            ImageStore.diskCache?.invalidate(path: item.from.path)
            do {
                try renamer.renameExact(from: item.from, to: item.to)
            } catch {
                var stuck: [String] = []
                for movedItem in moved.reversed() {
                    cache.invalidate(paths: [movedItem.to.path])
                    ImageStore.diskCache?.invalidate(path: movedItem.to.path)
                    do {
                        try renamer.renameExact(from: movedItem.to, to: movedItem.from)
                    } catch {
                        stuck.append(movedItem.to.lastPathComponent)
                    }
                }
                if !stuck.isEmpty {
                    let message = "\(error.localizedDescription) Could not restore \(stuck.count) file(s): "
                        + stuck.prefix(3).joined(separator: ", ")
                    return .failure(RenameError.other(item.from, message))
                }
                return .failure(error)
            }
            moved.append(item)
        }

        for item in plan {
            item.image.setURL(item.to, decision: FileScanner.decision(for: item.to.lastPathComponent))
            ratings.move(from: item.from.path, to: item.to.path)
            undo.push(RenameRecord(
                imageID: item.image.id,
                fromPath: item.from.path,
                toPath: item.to.path,
                decision: "rename",
                timestamp: ISO8601DateFormatter().string(from: Date()),
                batchID: batchID
            ))
            journal.recordDecision(action: "batch_rename", image: item.image, outcome: "renamed", detail: item.to.lastPathComponent)
        }
        onCatalogChanged?()
        onCurrentChanged?()
        onStatus?("Renamed \(plan.count) files")
        return .success(plan.count)
    }

    // MARK: - Copy / Move to folder

    /// Free destination name: `name.jpg`, then `name 2.jpg`, `name 3.jpg`, ...
    private func freeDestination(for url: URL, in folder: URL) -> URL {
        let fm = FileManager.default
        var candidate = folder.appendingPathComponent(url.lastPathComponent)
        var n = 2
        let stem = url.deletingPathExtension().lastPathComponent
        while fm.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent("\(stem) \(n)." + url.pathExtension)
            n += 1
        }
        return candidate
    }

    /// Copies the images at `indices` into `folder`. Catalog is untouched.
    public func copyImages(indices: [Int], to folder: URL) -> Result<Int, Error> {
        var done = 0
        for index in indices where images.indices.contains(index) {
            let image = images[index]
            do {
                try FileManager.default.copyItem(at: image.url, to: freeDestination(for: image.url, in: folder))
                journal.recordDecision(action: "copy", image: image, outcome: "copied", detail: folder.path)
                done += 1
            } catch {
                onStatus?("Copied \(done) files")
                return .failure(error)
            }
        }
        onStatus?("Copied \(done) files")
        return .success(done)
    }

    /// Moves the images at `indices` into `folder` and drops them from the catalog.
    /// Not undoable (file leaves the culled folder).
    public func moveImages(indices: [Int], to folder: URL) -> Result<Int, Error> {
        var movedIDs: Set<Int> = []
        var failure: Error?
        for index in indices where images.indices.contains(index) {
            let image = images[index]
            let source = image.url
            let target = freeDestination(for: source, in: folder)
            cache.invalidate(paths: [source.path])
            ImageStore.diskCache?.invalidate(path: source.path)
            do {
                try FileManager.default.moveItem(at: source, to: target)
                ratings.remove(path: source.path)
                journal.recordDecision(action: "move", image: image, outcome: "moved", detail: folder.path)
                movedIDs.insert(image.id)
            } catch {
                failure = error
                break
            }
        }
        if !movedIDs.isEmpty {
            images.removeAll { movedIDs.contains($0.id) }
            allImages.removeAll { movedIDs.contains($0.id) }
            currentIndex = min(currentIndex, max(0, images.count - 1))
            onCatalogChanged?()
            onCurrentChanged?()
            onStatus?("Moved \(movedIDs.count) files")
        }
        if let failure { return .failure(failure) }
        return .success(movedIDs.count)
    }

    // MARK: - HUD

    public var statusLine: String {
        guard let image = currentImage else { return "No folder open" }
        let cacheMB = Double(cache.currentBytes) / (1024 * 1024)
        let capMB = Double(cache.capacityBytes) / (1024 * 1024)
        return "\(image.name)  ·  \(currentIndex + 1)/\(images.count)  ·  "
            + "\(Int(cacheMB))/\(Int(capMB)) MB  ·  \(image.decision.label)"
    }

    public func exportDecisions(to url: URL) throws {
        let payload: [String: Any] = [
            "folder": folder?.path ?? "",
            "exported": ISO8601DateFormatter().string(from: Date()),
            "images": allImages.map {
                [
                    "id": $0.id,
                    "name": $0.name,
                    "decision": $0.decision.rawValue,
                    "rating": ratings.rating(for: $0.url.path),
                ]
            },
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
    }
}
