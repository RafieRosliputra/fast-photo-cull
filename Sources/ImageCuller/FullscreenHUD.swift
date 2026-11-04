import AppKit

/// Floating label shown in fullscreen, where the toolbar and status bar are gone.
final class FullscreenHUD: NSView {
    var fileName: String = "" { didSet { needsDisplay = true } }
    var rating: Int = 0 { didSet { needsDisplay = true } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    required init?(coder: NSCoder) { super.init(coder: coder) }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard !fileName.isEmpty else { return }
        let pill = bounds
        NSColor(calibratedWhite: 0, alpha: 0.55).setFill()
        NSBezierPath(roundedRect: pill, xRadius: 9, yRadius: 9).fill()

        let nameAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let nameSize = (fileName as NSString).size(withAttributes: nameAttributes)
        (fileName as NSString).draw(
            at: CGPoint(x: 14, y: (bounds.height - nameSize.height) / 2),
            withAttributes: nameAttributes
        )

        let starWidth = Stars.width(pointSize: 12)
        Stars.draw(
            rating: rating,
            in: CGRect(
                x: 14 + nameSize.width + 14,
                y: 0,
                width: starWidth + 4,
                height: bounds.height
            ),
            pointSize: 12
        )
    }

    static func preferredWidth(fileName: String) -> CGFloat {
        let nameSize = (fileName as NSString).size(
            withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)]
        )
        return nameSize.width + Stars.width(pointSize: 12) + 46
    }
}
