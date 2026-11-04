import AppKit
import CullerCore

/// Non-interactive overlay above the loupe: RGB histogram, clipping statistics
/// and the A/B compare split.
///
/// It is a sibling view rather than a layer on the viewer so that drawing here
/// can never invalidate the image layer's contents.
final class OverlayView: NSView {
    var showHistogram = false { didSet { needsDisplay = true } }
    var showClipping = false { didSet { needsDisplay = true } }
    var showCompare = false { didSet { needsDisplay = true } }
    var compareImage: CGImage?
    var isZooming = false
    var rating: Int = 0 { didSet { if oldValue != rating { needsDisplay = true } } }

    private var sourceImage: CGImage?
    private var histograms: (r: [Int], g: [Int], b: [Int])?
    private var clippingPercent: (highlights: Double, shadows: Double) = (0, 0)
    private var lastDecodeSeconds: Double = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func display(_ image: CGImage?) {
        let changed = sourceImage !== image
        sourceImage = image
        if changed { recomputeStatistics() }
        needsDisplay = true
    }

    func setDecodeInfo(megapixels: Double, decodeSeconds: Double) {
        lastDecodeSeconds = decodeSeconds
        needsDisplay = true
    }

    // MARK: - Analysis

    /// Histogram and clipping are taken from a 256 px raster: 2 ms, deterministic,
    /// and accurate enough for an exposure read-out.
    private func recomputeStatistics() {
        guard let image = sourceImage else {
            histograms = nil
            clippingPercent = (0, 0)
            return
        }
        let width = 256
        let height = max(1, Int(Double(image.height) / Double(image.width) * Double(width)))
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let bitmap = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }
        bitmap.interpolationQuality = .low
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        var red = [Int](repeating: 0, count: 256)
        var green = [Int](repeating: 0, count: 256)
        var blue = [Int](repeating: 0, count: 256)
        var highlights = 0
        var shadows = 0
        let total = width * height
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let r = Int(pixels[index])
            let g = Int(pixels[index + 1])
            let b = Int(pixels[index + 2])
            red[r] += 1
            green[g] += 1
            blue[b] += 1
            if r >= 250 && g >= 250 && b >= 250 { highlights += 1 }
            if r <= 4 && g <= 4 && b <= 4 { shadows += 1 }
        }
        histograms = (red, green, blue)
        clippingPercent = (
            Double(highlights) / Double(total) * 100,
            Double(shadows) / Double(total) * 100
        )
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let image = sourceImage else { return }

        if showCompare, let compare = compareImage {
            let half = NSRect(x: bounds.minX, y: bounds.minY, width: bounds.width / 2, height: bounds.height)
            if let context = NSGraphicsContext.current?.cgContext {
                context.saveGState()
                NSColor(calibratedWhite: 0.07, alpha: 1).setFill()
                half.fill()
                context.draw(image, in: fittedRect(for: image, in: half))
                context.restoreGState()
            }
            let rightHalf = NSRect(
                x: bounds.midX, y: bounds.minY, width: bounds.width / 2, height: bounds.height
            )
            if let context = NSGraphicsContext.current?.cgContext {
                context.saveGState()
                context.draw(compare, in: fittedRect(for: compare, in: rightHalf))
                context.restoreGState()
            }
            NSColor.separatorColor.setFill()
            NSRect(x: bounds.midX - 0.5, y: 0, width: 1, height: bounds.height).fill()
        }

        if showHistogram, let histograms {
            drawHistogram(histograms)
        }
        if showClipping {
            drawClippingBadge()
        }
        if rating > 0 {
            drawRatingBadge()
        }
    }

    private func drawRatingBadge() {
        let box = NSRect(x: bounds.minX + 16, y: bounds.maxY - 46, width: 112, height: 30)
        guard box.intersects(bounds) else { return }
        NSColor(calibratedWhite: 0, alpha: 0.5).setFill()
        NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8).fill()
        Stars.draw(rating: rating, in: box.insetBy(dx: 10, dy: 0), pointSize: 14)
    }

    private func fittedRect(for image: CGImage, in rect: NSRect? = nil) -> CGRect {
        let target = rect ?? bounds
        let imageSize = CGSize(width: image.width, height: image.height)
        let scale = min(target.width / imageSize.width, target.height / imageSize.height)
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(
            x: target.midX - size.width / 2,
            y: target.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
    }

    private func drawHistogram(_ histogram: (r: [Int], g: [Int], b: [Int])) {
        let box = NSRect(x: bounds.maxX - 292, y: bounds.maxY - 152, width: 272, height: 132)
        guard box.intersects(bounds) else { return }
        NSColor(calibratedWhite: 0.0, alpha: 0.55).setFill()
        NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8).fill()

        let inner = box.insetBy(dx: 10, dy: 12)
        let peak = max(1, (histogram.r + histogram.g + histogram.b).max() ?? 1)
        let channels: [(color: NSColor, values: [Int])] = [
            (.systemRed, histogram.r), (.systemGreen, histogram.g), (.systemBlue, histogram.b),
        ]
        for channel in channels {
            let path = NSBezierPath()
            path.lineWidth = 1
            for index in 0..<256 {
                let x = inner.minX + inner.width * CGFloat(index) / 255
                let value = CGFloat(channel.values[index]) / CGFloat(peak)
                let y = inner.minY + inner.height * value
                index == 0 ? path.move(to: CGPoint(x: x, y: y)) : path.line(to: CGPoint(x: x, y: y))
            }
            channel.color.withAlphaComponent(0.85).setStroke()
            path.stroke()
        }

        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular),
            .foregroundColor: NSColor.white.withAlphaComponent(0.7),
        ]
        let text = String(format: "RGB  Δ%.0f ms", lastDecodeSeconds * 1000)
        (text as NSString).draw(at: CGPoint(x: box.minX + 10, y: box.maxY - 13), withAttributes: attributes)
    }

    private func drawClippingBadge() {
        let box = NSRect(x: bounds.maxX - 292, y: bounds.maxY - 190, width: 272, height: 30)
        NSColor(calibratedWhite: 0, alpha: 0.55).setFill()
        NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let text = String(
            format: "clipped  hi %.2f%%   lo %.2f%%",
            clippingPercent.highlights,
            clippingPercent.shadows
        )
        (text as NSString).draw(at: CGPoint(x: box.minX + 10, y: box.minY + 9), withAttributes: attributes)
    }
}
