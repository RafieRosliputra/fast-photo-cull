import AppKit

/// Left-edge folder switcher.
///
/// Hovering the very left of the window slides it in; it lists the folders this
/// machine actually opened recently plus the usual photo locations, so switching
/// events does not mean going back to Finder.
final class SidebarView: NSView {
    var onSelect: ((URL) -> Void)?
    var onChooseFolder: (() -> Void)?

    private var rows: [(title: String, subtitle: String, url: URL?)] = []
    private var hovered = -1

    private let rowHeight: CGFloat = 46
    private let topInset: CGFloat = 44

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.11, alpha: 0.97).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor(calibratedWhite: 1, alpha: 0.08).cgColor
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) { super.init(coder: coder) }

    override var isFlipped: Bool { true }

    func reload(recent: [URL]) {
        var items: [(String, String, URL?)] = []
        for url in recent.prefix(8) {
            items.append((url.lastPathComponent, url.deletingLastPathComponent().path, url))
        }
        let quick = [
            FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first,
            FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first,
            URL(fileURLWithPath: NSHomeDirectory()),
        ].compactMap { $0 }
        for url in quick where !recent.prefix(8).contains(url) {
            items.append((url.lastPathComponent, "Quick location", url))
        }
        items.append(("Choose Folder…", "⌘O", nil))
        rows = items
        needsDisplay = true
    }

    // MARK: - Geometry

    private func rowRect(_ index: Int) -> CGRect {
        CGRect(x: 0, y: topInset + CGFloat(index) * rowHeight, width: bounds.width, height: rowHeight)
    }

    private func index(at point: CGPoint) -> Int? {
        let index = Int((point.y - topInset) / rowHeight)
        guard index >= 0, index < rows.count, rowRect(index).contains(point) else { return nil }
        return index
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        NSColor(calibratedWhite: 0.28, alpha: 1).setFill()
        ("Folders" as NSString).draw(
            at: CGPoint(x: 16, y: 16),
            withAttributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
        )

        for (index, row) in rows.enumerated() {
            let rect = rowRect(index)
            if hovered == index {
                NSColor(calibratedWhite: 1, alpha: 0.08).setFill()
                rect.fill()
            }
            if index == rows.count - 1 {
                NSColor.separatorColor.setFill()
                NSRect(x: 12, y: rect.minY, width: bounds.width - 24, height: 1).fill()
            }
            let icon = row.url == nil ? "folder.badge.plus" : "folder"
            if let image = NSImage(systemSymbolName: icon, accessibilityDescription: nil) {
                image.draw(
                    in: CGRect(x: 14, y: rect.minY + 14, width: 16, height: 16),
                    from: .zero,
                    operation: .sourceOver,
                    fraction: 0.9,
                    respectFlipped: true,
                    hints: nil
                )
            }
            (row.title as NSString).draw(
                in: CGRect(x: 40, y: rect.minY + 8, width: bounds.width - 52, height: 18),
                withAttributes: [
                    .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                    .foregroundColor: NSColor.labelColor,
                ]
            )
            (row.subtitle as NSString).draw(
                in: CGRect(x: 40, y: rect.minY + 24, width: bounds.width - 52, height: 16),
                withAttributes: [
                    .font: NSFont.systemFont(ofSize: 10),
                    .foregroundColor: NSColor.tertiaryLabelColor,
                ]
            )
        }
    }

    // MARK: - Input

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let index = index(at: point) ?? -1
        if index != hovered {
            hovered = index
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        hovered = -1
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let index = index(at: point) else { return }
        if let url = rows[index].url {
            onSelect?(url)
        } else {
            onChooseFolder?()
        }
    }
}
