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

        // Built once and kept alive: rebuilding the font + bridged attribute
        // dictionary on every frame crashed inside CoreText under memory
        // pressure ("attempt to insert nil object", v1.3.6).
        let label = NSAttributedString(string: fileName, attributes: Self.nameAttributes)
        let nameSize = label.size()
        label.draw(at: CGPoint(x: 14, y: (bounds.height - nameSize.height) / 2))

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

    private static let nameFont: NSFont =
        NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
    private static let nameAttributes: [NSAttributedString.Key: Any] = [
        .font: nameFont,
        .foregroundColor: NSColor.white,
    ]

    static func preferredWidth(fileName: String) -> CGFloat {
        let nameSize = NSAttributedString(string: fileName, attributes: nameAttributes).size()
        return nameSize.width + Stars.width(pointSize: 12) + 46
    }
}
