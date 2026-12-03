import AppKit
import CullerCore

/// Grid mode.
///
/// Hand-drawn rather than `NSCollectionView`: the collection view allocates a
/// cell view per visible item and runs its own layout invalidation, which shows
/// up as a stutter when a 1000-item catalog is first shown. Here a cell is just
/// a rectangle plus whatever bitmap the cache already holds, so scrolling the
/// grid never blocks on layout.
final class GridView: NSView {
    var engine: CullingEngine? {
        didSet { rebind() }
    }

    var onOpenLoupe: ((Int) -> Void)?
    var onSelectionChanged: (() -> Void)?
    /// Esc is handled here because the grid owns the keyboard in this mode; the
    /// menu's Esc equivalent never reaches an NSView that does not implement it.
    var onEscape: (() -> Void)?
    var onContextMenu: ((NSEvent) -> Void)?

    private(set) var selection: Set<Int> = []
    private var lastClickedIndex: Int?
    private var scrollOffset: CGFloat = 0
    private var contentHeight: CGFloat = 0

    private var loader: Prefetcher?
    private var thumbPixelSize = 640

    private let padding: CGFloat = 20
    private let gap: CGFloat = 12
    private let labelHeight: CGFloat = 4

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    private func rebind() {
        guard let engine else { return }
        loader = Prefetcher(cache: engine.cache)
        loader?.onDecode = { [weak self] index, _ in
            DispatchQueue.main.async { self?.setNeedsDisplay(self?.rect(for: index) ?? .zero) }
        }
        reload()
    }

    override var isFlipped: Bool { true }

    // MARK: - Geometry

    private var columns: Int {
        let usable = bounds.width - padding * 2
        let minimum: CGFloat = 200
        return max(1, Int((usable + gap) / (minimum + gap)))
    }

    private var cellWidth: CGFloat {
        let usable = bounds.width - padding * 2
        let cols = CGFloat(columns)
        return max(120, (usable - gap * (cols - 1)) / cols)
    }

    private var cellHeight: CGFloat { cellWidth * 0.72 }

    private func rect(for index: Int) -> CGRect {
        let cols = columns
        let row = index / cols
        let column = index % cols
        return CGRect(
            x: padding + CGFloat(column) * (cellWidth + gap),
            y: padding + CGFloat(row) * (cellHeight + gap) - scrollOffset,
            width: cellWidth,
            height: cellHeight
        )
    }

    private func index(at point: CGPoint) -> Int? {
        guard let engine else { return nil }
        let cols = columns
        for index in 0..<engine.count where rect(for: index).insetBy(dx: -gap / 2, dy: -gap / 2).contains(point) {
            guard index / cols == Int((point.y + scrollOffset - padding) / (cellHeight + gap)) else { continue }
            return index
        }
        return nil
    }

    // MARK: - Data

    func clearSelection() { selection.removeAll() }

    func reload() {
        guard let engine else {
            selection.removeAll()
            setNeedsDisplay(bounds)
            return
        }
        let cols = columns
        let rows = Int(ceil(Double(engine.count) / Double(max(1, cols))))
        contentHeight = padding * 2 + CGFloat(rows) * (cellHeight + gap)
        scrollOffset = min(scrollOffset, max(0, contentHeight - bounds.height))
        updatePrefetch()
        setNeedsDisplay(bounds)
        onSelectionChanged?()
    }

    func select(index: Int?) {
        selection.removeAll()
        if let index { selection.insert(index); lastClickedIndex = index }
        activeIndex = index ?? 0
        scrollToVisible(index: index ?? 0)
        onSelectionChanged?()
        setNeedsDisplay(bounds)
    }

    private(set) var activeIndex: Int = 0

    private func updatePrefetch() {
        guard let engine, let loader else { return }
        thumbPixelSize = Int(min(cellWidth, 512) * (window?.backingScaleFactor ?? 2))
        loader.configure(maxPixelSize: thumbPixelSize, window: 40)
        let cols = columns
        let firstVisible = max(0, Int((scrollOffset - padding) / (cellHeight + gap)) - 1)
        let lastVisible = firstVisible + Int(bounds.height / (cellHeight + gap)) + 3
        var entries: [(Int, URL)] = []
        for row in firstVisible...max(firstVisible, lastVisible) {
            for column in 0..<cols {
                let index = row * cols + column
                guard index < engine.count else { break }
                entries.append((index, engine.images[index].url))
            }
        }
        loader.setWindow(center: (firstVisible * cols), entries: entries)
    }

    func advanceSelection(by delta: Int) {
        guard let engine, engine.count > 0 else { return }
        let next = min(max(0, activeIndex + delta), engine.count - 1)
        selection = [next]
        activeIndex = next
        lastClickedIndex = next
        scrollToVisible(index: next)
        onSelectionChanged?()
        setNeedsDisplay(bounds)
    }

    private func scrollToVisible(index: Int) {
        guard let engine, engine.count > 0 else { return }
        let cols = columns
        let row = index / cols
        let top = padding + CGFloat(row) * (cellHeight + gap)
        let bottom = top + cellHeight + gap
        if top - scrollOffset < padding { scrollOffset = max(0, top - padding - 8) }
        if bottom - scrollOffset > bounds.height - padding { scrollOffset = bottom - bounds.height + padding + 8 }
        scrollOffset = min(max(0, scrollOffset), max(0, contentHeight - bounds.height))
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let engine else { return }
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()
        guard engine.count > 0 else {
            drawCentered("No images", attributes: [
                .font: NSFont.systemFont(ofSize: 14),
                .foregroundColor: NSColor.secondaryLabelColor,
            ])
            return
        }

        let clip = dirtyRect
        for index in 0..<engine.count {
            let frame = rect(for: index)
            if !frame.intersects(clip.insetBy(dx: 0, dy: -cellHeight)) { continue }
            drawCell(index: index, in: frame, engine: engine)
        }
    }

    private func drawCell(index: Int, in frame: CGRect, engine: CullingEngine) {
        let image = engine.images[index]
        let content = frame.insetBy(dx: 0, dy: labelHeight)

        NSColor(calibratedWhite: 0.12, alpha: 1).setFill()
        NSBezierPath(roundedRect: content, xRadius: 6, yRadius: 6).fill()

        let key = ImageCache.Key(url: image.url, maxPixelSize: thumbPixelSize)
        if let decoded = engine.cache.value(for: key) {
            // Drawn through NSImage with respectFlipped, not CGContext.draw: this
            // view is flipped, and a raw CGImage draw inherits the flipped CTM and
            // renders the photo upside down.
            let nsImage = NSImage(
                cgImage: decoded.image,
                size: NSSize(width: decoded.pixelWidth, height: decoded.pixelHeight)
            )
            let fitted = aspectFit(
                CGSize(width: decoded.pixelWidth, height: decoded.pixelHeight),
                in: content.insetBy(dx: 4, dy: 4)
            )
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: content, xRadius: 6, yRadius: 6).addClip()
            nsImage.draw(
                in: fitted,
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0,
                respectFlipped: true,
                hints: [.interpolation: NSImageInterpolation.medium]
            )
            NSGraphicsContext.restoreGraphicsState()
        }

        // selection ring
        let isSelected = selection.contains(index)
        let isActive = index == activeIndex
        if isSelected || isActive {
            let ring = NSBezierPath(roundedRect: content.insetBy(dx: -1, dy: -1), xRadius: 7, yRadius: 7)
            ring.lineWidth = 3
            (isActive ? NSColor.controlAccentColor : NSColor.selectedContentBackgroundColor).setStroke()
            ring.stroke()
        }


        // decision badge
        switch image.decision {
        case .undecided: break
        case .rejected:
            drawBadge("REJ", color: .systemRed, in: content)
        case .pending:
            drawBadge("PEND", color: .systemOrange, in: content)
        case .picked:
            drawBadge("KEEP", color: .systemGreen, in: content)
        }

        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: isActive ? NSColor.labelColor : NSColor.secondaryLabelColor,
        ]
        let name = image.name as NSString
        let size = name.size(withAttributes: attributes)
        let point = CGPoint(x: frame.minX + 2, y: frame.maxY - labelHeight)

        // Rating sits right after the file name: "Guru - 00086.JPG  5★".
        // Concrete colour (not a dynamic catalog colour) — see GOTCHA in project notes.
        let rating = engine.rating(for: image)
        var ratingText: NSAttributedString?
        if rating > 0 {
            ratingText = NSAttributedString(string: "\(rating)★", attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .heavy),
                .foregroundColor: NSColor(srgbRed: 1.0, green: 0.84, blue: 0.0, alpha: 1),
            ])
        }
        let ratingWidth = ratingText.map { $0.size().width + 8 } ?? 0
        let nameWidth = min(size.width, frame.width - 4 - ratingWidth)
        name.draw(
            with: CGRect(x: point.x, y: point.y, width: max(0, nameWidth), height: size.height),
            options: [.truncatesLastVisibleLine, .usesLineFragmentOrigin],
            attributes: attributes
        )
        if let ratingText {
            let ratingSize = ratingText.size()
            ratingText.draw(at: CGPoint(
                x: point.x + nameWidth + 8,
                y: point.y + (size.height - ratingSize.height) / 2
            ))
        }
    }

    private func drawBadge(_ text: String, color: NSColor, in rect: CGRect) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10, weight: .bold),
            .foregroundColor: NSColor.white,
        ]
        let size = (text as NSString).size(withAttributes: attributes)
        let badgeRect = CGRect(
            x: rect.maxX - size.width - 14,
            y: rect.minY + 8,
            width: size.width + 10,
            height: size.height + 4
        )
        color.withAlphaComponent(0.92).setFill()
        NSBezierPath(roundedRect: badgeRect, xRadius: 4, yRadius: 4).fill()
        (text as NSString).draw(
            at: CGPoint(x: badgeRect.minX + 5, y: badgeRect.minY + 2),
            withAttributes: attributes
        )
    }

    private func aspectFit(_ size: CGSize, in rect: CGRect) -> CGRect {
        let scale = min(rect.width / size.width, rect.height / size.height)
        let fitted = CGSize(width: size.width * scale, height: size.height * scale)
        return CGRect(
            x: rect.midX - fitted.width / 2,
            y: rect.midY - fitted.height / 2,
            width: fitted.width,
            height: fitted.height
        )
    }

    private func drawCentered(_ text: String, attributes: [NSAttributedString.Key: Any]) {
        let size = (text as NSString).size(withAttributes: attributes)
        (text as NSString).draw(
            at: CGPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2),
            withAttributes: attributes
        )
    }

    // MARK: - Input

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let index = index(at: point) else { return }
        if event.clickCount == 2 {
            onOpenLoupe?(index)
            return
        }
        if event.modifierFlags.contains(.command) {
            if selection.contains(index) { selection.remove(index) } else { selection.insert(index) }
            lastClickedIndex = index
        } else if event.modifierFlags.contains(.shift), let anchor = lastClickedIndex {
            let range = anchor <= index ? anchor...index : index...anchor
            selection.formUnion(range)
        } else {
            selection = [index]
            lastClickedIndex = index
        }
        activeIndex = index
        onSelectionChanged?()
        setNeedsDisplay(bounds)
    }

    override func rightMouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let index = index(at: point) {
            if !selection.contains(index) {
                selection = [index]
                lastClickedIndex = index
                activeIndex = index
                onSelectionChanged?()
                setNeedsDisplay(bounds)
            }
            onContextMenu?(event)
        } else if !selection.isEmpty {
            onContextMenu?(event)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onEscape?()
            return
        }
        guard let engine, engine.count > 0 else { return }
        var next = activeIndex
        switch event.keyCode {
        case 123: next = max(0, activeIndex - 1) // left
        case 124: next = min(engine.count - 1, activeIndex + 1) // right
        case 126: next = max(0, activeIndex - columns) // up
        case 125: next = min(engine.count - 1, activeIndex + columns) // down
        default:
            super.keyDown(with: event)
            return
        }
        if next != activeIndex {
            selection = [next]
            activeIndex = next
            scrollToVisible(index: next)
            setNeedsDisplay(bounds)
            onSelectionChanged?()
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.scrollingDeltaY
        let maxOffset = max(0, contentHeight - bounds.height)
        scrollOffset = min(max(0, scrollOffset - delta * (event.hasPreciseScrollingDeltas ? 1 : 12)), maxOffset)
        updatePrefetch()
        // Grid scroll must not synchronously decode rows.
        setNeedsDisplay(bounds)
    }

    override func layout() {
        super.layout()
        reload()
    }
}
