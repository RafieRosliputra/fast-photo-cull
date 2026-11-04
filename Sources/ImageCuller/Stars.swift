import AppKit

/// One star renderer for the grid, the filmstrip and the loupe overlay.
///
/// A filled and an empty star use the same glyph at different alphas, so the
/// five positions never shift when the rating changes.
enum Stars {
    static func draw(
        rating: Int,
        in rect: CGRect,
        pointSize: CGFloat,
        alignment: NSTextAlignment = .left
    ) {
        let font = NSFont.systemFont(ofSize: pointSize, weight: .medium)
        let clamped = max(0, min(5, rating))
        let full: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.systemYellow,
        ]
        let empty: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor(calibratedWhite: 0.85, alpha: 0.28),
        ]
        let filled = String(repeating: "★", count: clamped)
        let remaining = String(repeating: "★", count: 5 - clamped)
        let text = NSMutableAttributedString(string: filled, attributes: full)
        text.append(NSAttributedString(string: remaining, attributes: empty))

        let size = text.size()
        var x = rect.minX
        switch alignment {
        case .center: x = rect.midX - size.width / 2
        case .right: x = rect.maxX - size.width
        default: break
        }
        let y = rect.midY - size.height / 2
        text.draw(at: NSPoint(x: x, y: y))
    }

    static func width(pointSize: CGFloat) -> CGFloat {
        ("★★★★★" as NSString).size(
            withAttributes: [.font: NSFont.systemFont(ofSize: pointSize, weight: .medium)]
        ).width
    }
}
