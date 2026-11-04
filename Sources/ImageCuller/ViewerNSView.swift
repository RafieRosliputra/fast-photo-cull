import AppKit
import CullerCore

enum PanMode: String {
    case directed   // drag points at the part you want to see
    case grab       // the photo follows the cursor
}

enum ZoomMode {
    case fitted
    case hold      // mouse held down
    case sticky    // space / ⌘+ / ⌘-, survives navigation
}

/// Loupe viewer.
///
/// Not `NSImageView`, not SwiftUI: the image is a single `CALayer.contents`
/// assignment so Core Animation hands the bitmap straight to the window server
/// with no draw pass, and the scroll event path stays ours.
///
/// Zoom is a transform on that layer, never a re-decode. Three gestures drive it:
///   * left button held  -> zoom in at the cursor, release returns to fit
///   * right button, while the left is held -> double the current zoom
///   * space / ⌘+ / ⌘-   -> sticky zoom that survives navigation
///
/// Pan is absolute rather than delta-based: the cursor's travel from where the
/// drag started is mapped onto the remaining pan range, so dragging to the edge
/// of the window always reaches the edge of the photo, whatever the zoom level.
final class ViewerNSView: NSView {
    private let imageLayer = CALayer()
    private var fittedFrame: CGRect = .zero

    // Settings
    var holdZoomScale: CGFloat = 2.0
    var stickyZoomScale: CGFloat = 2.0
    var panMode: PanMode = .directed

    // State
    private(set) var mode: ZoomMode = .fitted
    private var boost: CGFloat = 1.0
    private var baseScale: CGFloat = 1.0
    private var boostAnchor: CGPoint = .zero

    // Pan state
    /// Where the viewport sits inside the photo, 0...1 on each axis. Kept across
    /// navigation so a sticky zoom stays on the same part of the next frame.
    private var normalizedPan = CGPoint(x: 0.5, y: 0.5)
    private var dragStart: CGPoint = .zero
    private var positionAtDragStart: CGPoint = .zero
    private var didPan = false

    // Scroll accumulation
    private var accumulatedScroll: CGFloat = 0
    private var lastScrollEvent: TimeInterval = 0

    var onStep: ((Int) -> Void)?
    var onJump: ((Int) -> Void)?
    var onRequestContextMenu: ((NSEvent) -> Void)?
    var onZoomStateChanged: ((Bool) -> Void)?
    var onZoomEnter: (() -> Void)?
    var onEscape: (() -> Void)?
    var onMiddleClick: (() -> Void)?

    private(set) var displayedImage: CGImage?
    var zoomActive: Bool { mode != .fitted }
    var hasImage: Bool { displayedImage != nil }

    private var currentScale: CGFloat {
        mode == .fitted ? 1 : baseScale * boost
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.07, alpha: 1).cgColor
        layer?.masksToBounds = true
        imageLayer.contentsGravity = .resize
        imageLayer.magnificationFilter = .linear
        imageLayer.minificationFilter = .trilinear
        imageLayer.actions = [
            "contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "transform": NSNull(),
        ]
        layer?.addSublayer(imageLayer)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Image viewer")
    }

    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { true }

    // MARK: - Content

    func display(_ image: CGImage?) {
        displayedImage = image
        imageLayer.contents = image
        layoutImageLayer()
        if mode == .sticky || mode == .hold {
            // The zoom and the part of the frame under it both survive
            // navigation: same scale, same relative position in the next photo.
            baseScale = mode == .sticky ? stickyZoomScale : holdZoomScale
            boost = 1.0
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            imageLayer.transform = CATransform3DMakeScale(currentScale, currentScale, 1)
            CATransaction.commit()
            restoreNormalizedPan()
        }
        needsDisplay = true
    }

    func upgradeImage(_ image: CGImage) {
        displayedImage = image
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = image
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        layoutImageLayer()
        if mode != .fitted {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            imageLayer.transform = CATransform3DMakeScale(currentScale, currentScale, 1)
            CATransaction.commit()
            restoreNormalizedPan()
        }
    }

    private func layoutImageLayer() {
        guard let image = displayedImage else {
            imageLayer.isHidden = true
            return
        }
        imageLayer.isHidden = false
        let viewSize = bounds.size
        guard viewSize.width > 1, viewSize.height > 1 else { return }
        let imageSize = CGSize(width: image.width, height: image.height)
        let scale = min(viewSize.width / imageSize.width, viewSize.height / imageSize.height)
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        fittedFrame = CGRect(
            x: (viewSize.width - size.width) / 2,
            y: (viewSize.height - size.height) / 2,
            width: size.width,
            height: size.height
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.bounds = CGRect(origin: .zero, size: size)
        imageLayer.position = CGPoint(x: fittedFrame.midX, y: fittedFrame.midY)
        imageLayer.transform = CATransform3DIdentity
        CATransaction.commit()
    }

    // MARK: - Zoom transforms

    /// Scales about `anchor` (a point in view coordinates), keeping that point
    /// pinned: with k = newScale / oldScale, P' = anchor + k * (P - anchor).
    private func applyTransform(scale: CGFloat, anchor: CGPoint? = nil, centered: Bool = false) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if centered || anchor == nil {
            imageLayer.transform = CATransform3DMakeScale(scale, scale, 1)
            imageLayer.position = CGPoint(x: fittedFrame.midX, y: fittedFrame.midY)
        } else if let anchor {
            let k = scale / max(0.0001, currentTransformScale())
            let position = imageLayer.position
            imageLayer.position = CGPoint(
                x: anchor.x + k * (position.x - anchor.x),
                y: anchor.y + k * (position.y - anchor.y)
            )
            imageLayer.transform = CATransform3DMakeScale(scale, scale, 1)
        }
        CATransaction.commit()
        clampPosition()
        captureNormalizedPan()
    }

    private func currentTransformScale() -> CGFloat {
        let transform = imageLayer.transform
        return max(0.0001, sqrt(transform.m11 * transform.m11 + transform.m12 * transform.m12))
    }

    private func enter(_ newMode: ZoomMode, scale: CGFloat, at point: CGPoint) {
        let previous = currentTransformScale()
        mode = newMode
        baseScale = scale
        boost = 1.0
        let k = scale / max(0.0001, previous)
        let position = imageLayer.position
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.transform = CATransform3DMakeScale(scale, scale, 1)
        imageLayer.position = CGPoint(
            x: point.x + k * (position.x - point.x),
            y: point.y + k * (position.y - point.y)
        )
        CATransaction.commit()
        clampPosition()
        captureNormalizedPan()
        onZoomStateChanged?(true)
        onZoomEnter?()
    }

    func resetZoom() {
        guard mode != .fitted else { return }
        mode = .fitted
        baseScale = 1
        boost = 1
        normalizedPan = CGPoint(x: 0.5, y: 0.5)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.transform = CATransform3DIdentity
        imageLayer.position = CGPoint(x: fittedFrame.midX, y: fittedFrame.midY)
        CATransaction.commit()
        onZoomStateChanged?(false)
    }

    /// Space bar and the toolbar slider drive this.
    func toggleStickyZoom() {
        if mode == .sticky {
            resetZoom()
        } else {
            let anchor = window?.mouseLocationOutsideOfEventStream ?? .zero
            let point = convert(anchor, from: nil)
            enter(.sticky, scale: stickyZoomScale, at: point)
        }
    }

    func setStickyZoom(_ percent: Double) {
        stickyZoomScale = CGFloat(min(8.0, max(1.2, percent / 100)))
        if mode == .sticky {
            let anchor = window?.mouseLocationOutsideOfEventStream ?? .zero
            applyTransform(scale: stickyZoomScale * boost, anchor: convert(anchor, from: nil))
        }
    }

    func zoomStep(by factor: CGFloat) {
        let next = CGFloat(min(8.0, max(1.2, Double(stickyZoomScale) * Double(factor))))
        stickyZoomScale = next
        if mode == .sticky {
            applyTransform(scale: next * boost, centered: true)
        } else {
            let anchor = window?.mouseLocationOutsideOfEventStream ?? .zero
            enter(.sticky, scale: next, at: convert(anchor, from: nil))
        }
    }

    // MARK: - Scroll navigation

    override func scrollWheel(with event: NSEvent) {
        // While the button is held the gesture owns the mouse; scrolling in
        // sticky zoom navigates and keeps the zoom.
        if mode == .hold { return }
        if event.momentumPhase != [] { return }

        if event.modifierFlags.contains(.shift) {
            if event.scrollingDeltaY < 0 { onJump?(1) } else if event.scrollingDeltaY > 0 { onJump?(-1) }
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        if now - lastScrollEvent > 0.25 { accumulatedScroll = 0 }
        lastScrollEvent = now

        let step: CGFloat = event.hasPreciseScrollingDeltas ? 18 : 1
        accumulatedScroll += event.scrollingDeltaY
        var steps = 0
        while abs(accumulatedScroll) >= step, steps < 4 {
            onStep?(accumulatedScroll < 0 ? 1 : -1)
            accumulatedScroll -= accumulatedScroll < 0 ? -step : step
            steps += 1
        }
        if event.phase == .ended || event.phase == .cancelled { accumulatedScroll = 0 }
    }

    // MARK: - Mouse

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        beginDrag(at: point)

        if !hasImage { return }
        if mode == .fitted {
            // Instant: no hold delay, no timer.
            enter(.hold, scale: holdZoomScale, at: point)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard mode != .fitted, hasImage else { return }
        let point = convert(event.locationInWindow, from: nil)
        updateDrag(to: point)
    }

    override func mouseUp(with event: NSEvent) {
        if mode == .hold { resetZoom() }
        endDrag()
    }

    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2 { onMiddleClick?() }
    }

    override func rightMouseDown(with event: NSEvent) {
        if mode == .hold {
            // Double the zoom without releasing the left button.
            boost = 2.0
            boostAnchor = convert(event.locationInWindow, from: nil)
            applyTransform(scale: baseScale * boost, anchor: boostAnchor)
            return
        }
        onRequestContextMenu?(event)
    }

    override func rightMouseUp(with event: NSEvent) {
        guard mode == .hold, boost != 1.0 else { return }
        let anchor = convert(event.locationInWindow, from: nil)
        boost = 1.0
        applyTransform(scale: baseScale, anchor: anchor)
    }

    // MARK: - Absolute pan

    private func beginDrag(at point: CGPoint) {
        dragStart = point
        positionAtDragStart = imageLayer.position
        didPan = false
    }

    private func endDrag() {
        didPan = false
    }

    /// Maps the cursor's travel from the drag origin onto the remaining pan
    /// range in that direction, so the window edge is the photo edge.
    private func updateDrag(to point: CGPoint) {
        guard let (minX, maxX, minY, maxY) = positionRange() else { return }
        let dx = point.x - dragStart.x
        let dy = point.y - dragStart.y
        if abs(dx) > 0.5 || abs(dy) > 0.5 { didPan = true }

        let rightRoom = max(1, bounds.width - dragStart.x)
        let leftRoom = max(1, dragStart.x)
        let upRoom = max(1, bounds.height - dragStart.y)
        let downRoom = max(1, dragStart.y)

        let fractionX = dx >= 0 ? min(1, dx / rightRoom) : max(-1, dx / leftRoom)
        let fractionY = dy >= 0 ? min(1, dy / upRoom) : max(-1, dy / downRoom)

        var x = positionAtDragStart.x
        var y = positionAtDragStart.y

        // Space-zoom is a grab gesture: the photo follows the cursor. The held
        // left-button zoom keeps the configured direction.
        let effectivePan: PanMode = mode == .sticky ? .grab : panMode
        switch effectivePan {
        case .directed:
            // Drag right -> reveal what is to the right -> the layer moves left.
            if fractionX >= 0 {
                x = positionAtDragStart.x - fractionX * (positionAtDragStart.x - minX)
            } else {
                x = positionAtDragStart.x + (-fractionX) * (maxX - positionAtDragStart.x)
            }
            if fractionY >= 0 {
                y = positionAtDragStart.y - fractionY * (positionAtDragStart.y - minY)
            } else {
                y = positionAtDragStart.y + (-fractionY) * (maxY - positionAtDragStart.y)
            }
        case .grab:
            if fractionX >= 0 {
                x = positionAtDragStart.x + fractionX * (maxX - positionAtDragStart.x)
            } else {
                x = positionAtDragStart.x - (-fractionX) * (positionAtDragStart.x - minX)
            }
            if fractionY >= 0 {
                y = positionAtDragStart.y + fractionY * (maxY - positionAtDragStart.y)
            } else {
                y = positionAtDragStart.y - (-fractionY) * (positionAtDragStart.y - minY)
            }
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.position = CGPoint(x: min(max(x, minX), maxX), y: min(max(y, minY), maxY))
        CATransaction.commit()
        captureNormalizedPan()
    }

    /// Records the viewport's position inside the photo as 0...1.
    private func captureNormalizedPan() {
        guard let (minX, maxX, minY, maxY) = positionRange() else { return }
        let p = imageLayer.position
        normalizedPan = CGPoint(
            x: maxX - minX < 1 ? 0.5 : min(max(0, (p.x - minX) / (maxX - minX)), 1),
            y: maxY - minY < 1 ? 0.5 : min(max(0, (p.y - minY) / (maxY - minY)), 1)
        )
    }

    private func restoreNormalizedPan() {
        guard let (minX, maxX, minY, maxY) = positionRange() else { return }
        let x = maxX - minX < 1 ? fittedFrame.midX : minX + normalizedPan.x * (maxX - minX)
        let y = maxY - minY < 1 ? fittedFrame.midY : minY + normalizedPan.y * (maxY - minY)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.position = CGPoint(x: x, y: y)
        CATransaction.commit()
    }

    private func positionRange() -> (CGFloat, CGFloat, CGFloat, CGFloat)? {
        guard displayedImage != nil else { return nil }
        let scale = currentScale
        let scaled = CGSize(width: fittedFrame.width * scale, height: fittedFrame.height * scale)
        let minX: CGFloat
        let maxX: CGFloat
        if scaled.width <= bounds.width {
            minX = fittedFrame.midX
            maxX = fittedFrame.midX
        } else {
            minX = bounds.width - scaled.width / 2
            maxX = scaled.width / 2
        }
        let minY: CGFloat
        let maxY: CGFloat
        if scaled.height <= bounds.height {
            minY = fittedFrame.midY
            maxY = fittedFrame.midY
        } else {
            minY = bounds.height - scaled.height / 2
            maxY = scaled.height / 2
        }
        return (minX, maxX, minY, maxY)
    }

    private func clampPosition() {
        guard let (minX, maxX, minY, maxY) = positionRange() else { return }
        let position = imageLayer.position
        imageLayer.position = CGPoint(
            x: min(max(position.x, minX), maxX),
            y: min(max(position.y, minY), maxY)
        )
    }

    // MARK: - Escape

    override func cancelOperation(_ sender: Any?) {
        if mode != .fitted {
            resetZoom()
        } else {
            onEscape?()
        }
    }

    // MARK: - Empty state

    var showsEmptyState: Bool = false {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        if showsEmptyState {
            NSColor(calibratedWhite: 0.07, alpha: 1).setFill()
            dirtyRect.fill()
            let text = "Drop a folder here, or press ⌘O"
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 15, weight: .regular),
                .foregroundColor: NSColor(calibratedWhite: 0.55, alpha: 1),
            ]
            let size = text.size(withAttributes: attributes)
            text.draw(
                at: NSPoint(x: (bounds.width - size.width) / 2, y: bounds.height / 2 - size.height / 2),
                withAttributes: attributes
            )
        }
    }

    /// Small rebound when navigation hits a folder edge, so the wall is felt as
    /// well as read in the toast.
    func bumpNudge(_ edge: CullingEngine.Edge) {
        guard mode == .fitted, displayedImage != nil else { return }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let delta: CGFloat = edge == .end ? -16 : 16
        let animation = CABasicAnimation(keyPath: "position.x")
        animation.fromValue = imageLayer.position.x
        animation.toValue = imageLayer.position.x + delta
        animation.duration = 0.09
        animation.autoreverses = true
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        imageLayer.add(animation, forKey: "nudge")
    }

    func demoStickyZoom(normalizedX: CGFloat, normalizedY: CGFloat) {
        enter(
            .sticky,
            scale: stickyZoomScale,
            at: CGPoint(x: bounds.width * normalizedX, y: bounds.height * normalizedY)
        )
    }

    func demoZoom() {
        enter(.hold, scale: holdZoomScale, at: CGPoint(x: bounds.midX, y: bounds.midY))
    }

    func demoEndZoom() {
        resetZoom()
    }
}
