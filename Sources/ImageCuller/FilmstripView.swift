import AppKit
import CullerCore

/// Auto-hiding horizontal strip of thumbnails pinned to the bottom of the loupe.
///
/// It is a preview, not a second browser: hovering the bottom edge reveals it,
/// the current frame is ringed, and a click jumps there. Thumbnails are decoded
/// at strip resolution through the shared byte-accounted cache, so the strip
/// cannot push the main image pipeline over its memory ceiling.
final class FilmstripView: NSView {
    var engine: CullingEngine? {
        didSet { rebind() }
    }

    var onSelect: ((Int) -> Void)?
    var onScrub: (() -> Void)?

    private var loader: Prefetcher?
    private var offsetX: CGFloat = 0
    private var thumbPixelSize = 192
    private var activeIndex = 0

    private let itemWidth: CGFloat = 92
    private let itemHeight: CGFloat = 64
    private let gap: CGFloat = 6
    private let pad: CGFloat = 8

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.10, alpha: 0.92).cgColor
        layer?.cornerRadius = 10
        layer?.borderWidth = 1
        layer?.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.10).cgColor
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }

    private func rebind() {
        guard let engine else { return }
        loader = Prefetcher(cache: engine.cache)
        loader?.onDecode = { [weak self] _, _ in
            DispatchQueue.main.async { self?.needsDisplay = true }
        }
        reload()
    }

    func reload() {
        guard let engine else { return }
        thumbPixelSize = Int(itemHeight * (window?.backingScaleFactor ?? 2))
        loader?.configure(maxPixelSize: thumbPixelSize, window: 40)
        activeIndex = engine.currentIndex
        centerOn(index: activeIndex)
        updateWindow()
        needsDisplay = true
    }

    /// Called when the engine advances; keeps the current frame visible.
    /// `center` is true only for ←/→ navigation. Scrolling just keeps the
    /// current frame visible without yanking the strip around.
    func syncToCurrent(_ index: Int, center: Bool) {
        activeIndex = index
        if center {
            offsetX = centeredOffset(for: index)
        } else {
            revealMinimally(index: index)
        }
        updateWindow()
        needsDisplay = true
    }

    private func revealMinimally(index: Int) {
        let frame = rect(for: index)
        let margin: CGFloat = 12
        if frame.minX < margin {
            offsetX = max(0, offsetX - (margin - frame.minX))
        } else if frame.maxX > bounds.width - margin {
            offsetX = min(max(0, totalWidth - bounds.width), offsetX + (frame.maxX - (bounds.width - margin)))
        }
    }

    // MARK: - Geometry

    private var totalWidth: CGFloat {
        guard let engine else { return 0 }
        return pad * 2 + CGFloat(engine.count) * (itemWidth + gap)
    }

    private func rect(for index: Int) -> CGRect {
        CGRect(
            x: pad + CGFloat(index) * (itemWidth + gap) - offsetX,
            y: (bounds.height - itemHeight) / 2,
            width: itemWidth,
            height: itemHeight
        )
    }

    private func centeredOffset(for index: Int) -> CGFloat {
        let raw = pad + CGFloat(index) * (itemWidth + gap) - (bounds.width - itemWidth) / 2
        return min(max(0, raw), max(0, totalWidth - bounds.width))
    }

    private func centerOn(index: Int) {
        offsetX = centeredOffset(for: index)
    }

    private func index(at point: CGPoint) -> Int? {
        guard let engine, engine.count > 0 else { return nil }
        let local = point.x + offsetX - pad
        let index = Int(local / (itemWidth + gap))
        guard index >= 0, index < engine.count else { return nil }
        return rect(for: index).contains(point) ? index : nil
    }

    private func updateWindow() {
        guard let engine, let loader, engine.count > 0 else { return }
        let first = max(0, Int((offsetX - pad) / (itemWidth + gap)))
        let count = Int(bounds.width / (itemWidth + gap)) + 3
        let last = min(engine.count - 1, first + count)
        var entries: [(Int, URL)] = []
        if first <= last {
            for index in first...last { entries.append((index, engine.images[index].url)) }
        }
        // A few frames either side so the strip keeps up with a fast scroll.
        for offset in 1...12 {
            let next = last + offset
            if next < engine.count { entries.append((next, engine.images[next].url)) }
            let previous = first - offset
            if previous >= 0 { entries.append((previous, engine.images[previous].url)) }
        }
        loader.setWindow(center: activeIndex, entries: entries)
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let engine, engine.count > 0 else { return }
        let visible = dirtyRect.insetBy(dx: -itemWidth, dy: 0)
        for index in 0..<engine.count {
            let frame = rect(for: index)
            if !frame.intersects(visible) { continue }
            drawItem(index: index, in: frame, engine: engine)
        }
    }

    private func drawItem(index: Int, in frame: CGRect, engine: CullingEngine) {
        let image = engine.images[index]
        NSColor(calibratedWhite: 0.16, alpha: 1).setFill()
        NSBezierPath(roundedRect: frame, xRadius: 4, yRadius: 4).fill()

        let key = ImageCache.Key(url: image.url, maxPixelSize: thumbPixelSize)
        if let decoded = engine.cache.value(for: key) {
            let nsImage = NSImage(
                cgImage: decoded.image,
                size: NSSize(width: decoded.pixelWidth, height: decoded.pixelHeight)
            )
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: frame, xRadius: 4, yRadius: 4).addClip()
            let fitted = aspectFit(
                CGSize(width: decoded.pixelWidth, height: decoded.pixelHeight),
                in: frame.insetBy(dx: 1, dy: 1)
            )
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

        if index == activeIndex {
            let ring = NSBezierPath(roundedRect: frame.insetBy(dx: -1, dy: -1), xRadius: 5, yRadius: 5)
            ring.lineWidth = 2.5
            NSColor.controlAccentColor.setStroke()
            ring.stroke()
        }
        let rating = engine.rating(for: image)
        if rating > 0 {
            NSColor(calibratedWhite: 0, alpha: 0.55).setFill()
            NSBezierPath(
                roundedRect: CGRect(x: frame.minX + 3, y: frame.maxY - 16, width: 60, height: 13),
                xRadius: 3,
                yRadius: 3
            ).fill()
            Stars.draw(
                rating: rating,
                in: CGRect(x: frame.minX + 6, y: frame.maxY - 16, width: 60, height: 13),
                pointSize: 9
            )
        }

        if image.decision != .undecided {
            let color: NSColor = switch image.decision {
            case .rejected: .systemRed
            case .pending: .systemOrange
            case .picked: .systemGreen
            case .undecided: .clear
            }
            color.setFill()
            NSBezierPath(ovalIn: CGRect(x: frame.minX + 5, y: frame.maxY - 11, width: 6, height: 6)).fill()
        }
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

    // MARK: - Input

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let index = index(at: point) else { return }
        onSelect?(index)
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.scrollingDeltaX != 0 ? event.scrollingDeltaX : event.scrollingDeltaY
        let maxOffset = max(0, totalWidth - bounds.width)
        offsetX = min(max(0, offsetX - delta * (event.hasPreciseScrollingDeltas ? 1 : 10)), maxOffset)
        updateWindow()
        needsDisplay = true
        onScrub?()
    }
}
