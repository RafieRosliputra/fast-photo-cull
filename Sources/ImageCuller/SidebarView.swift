import AppKit

/// Left-edge folder switcher: pinned folders first, then recent history.
///
/// Only folders that actually exist are listed, the list scrolls when it grows,
/// and a pin click keeps a folder at the top permanently.
final class SidebarView: NSView {
    var onSelect: ((URL) -> Void)?
    var onChooseFolder: (() -> Void)?
    var onTogglePin: ((URL) -> Void)?

    private struct Row {
        let url: URL?
        let title: String
        let subtitle: String
        let pinned: Bool
    }

    private var rows: [Row] = []
    private var hovered = -1
    private var scrollOffset: CGFloat = 0
    private var contentHeight: CGFloat = 0

    private let rowHeight: CGFloat = 44
    private let headerHeight: CGFloat = 24
    private let pinWidth: CGFloat = 32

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

    func reload(pinned: [URL], history: [URL]) {
        var built: [Row] = []
        if !pinned.isEmpty {
            built.append(Row(url: nil, title: "Pinned", subtitle: "", pinned: false))
            for url in pinned {
                built.append(Row(url: url, title: url.lastPathComponent, subtitle: "pinned", pinned: true))
            }
        }
        built.append(Row(url: nil, title: "Recent", subtitle: "", pinned: false))
        let recent = history.filter { !pinned.contains($0) }
        if recent.isEmpty {
            built.append(Row(url: nil, title: "No folders yet", subtitle: "", pinned: false))
        } else {
            for url in recent {
                built.append(Row(url: url, title: url.lastPathComponent, subtitle: url.deletingLastPathComponent().path, pinned: false))
            }
        }
        built.append(Row(url: nil, title: "Choose Folder…", subtitle: "⌘O", pinned: false))

        rows = built
        contentHeight = rows.reduce(0) { $0 + ($1.url == nil && !$1.subtitle.isEmpty ? rowHeight : ($1.pinned || $1.url != nil ? rowHeight : headerHeight)) } + 12
        scrollOffset = min(scrollOffset, max(0, contentHeight - bounds.height))
        needsDisplay = true
    }

    // MARK: - Geometry

    private func isHeader(_ row: Row) -> Bool {
        row.url == nil && row.subtitle.isEmpty
    }

    private func rowRect(_ index: Int) -> CGRect {
        var y: CGFloat = 8 - scrollOffset
        for i in 0..<index {
            y += isHeader(rows[i]) ? headerHeight : rowHeight
        }
        let height = isHeader(rows[index]) ? headerHeight : rowHeight
        return CGRect(x: 0, y: y, width: bounds.width, height: height)
    }

    private func index(at point: CGPoint) -> Int? {
        for index in rows.indices where rowRect(index).contains(point) {
            return index
        }
        return nil
    }

    private func pinRect(_ index: Int) -> CGRect {
        let r = rowRect(index)
        return CGRect(x: r.maxX - pinWidth, y: r.minY, width: pinWidth, height: r.height)
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        for (index, row) in rows.enumerated() {
            let rect = rowRect(index)
            if rect.maxY < dirtyRect.minY || rect.minY > dirtyRect.maxY { continue }

            if isHeader(row) {
                (row.title as NSString).draw(
                    at: CGPoint(x: 16, y: rect.minY + 6),
                    withAttributes: [
                        .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                        .foregroundColor: NSColor.secondaryLabelColor,
                    ]
                )
                continue
            }

            if hovered == index {
                NSColor(calibratedWhite: 1, alpha: 0.08).setFill()
                rect.fill()
            }
            let icon = row.pinned ? "pin.fill" : (index == rows.count - 1 && row.url == nil ? "folder.badge.plus" : "folder")
            if let image = NSImage(systemSymbolName: icon, accessibilityDescription: nil) {
                image.draw(
                    in: CGRect(x: 14, y: rect.minY + 13, width: 15, height: 15),
                    from: .zero,
                    operation: .sourceOver,
                    fraction: 0.85,
                    respectFlipped: true,
                    hints: nil
                )
            }
            (row.title as NSString).draw(
                in: CGRect(x: 38, y: rect.minY + 7, width: bounds.width - 38 - pinWidth, height: 17),
                withAttributes: [
                    .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                    .foregroundColor: NSColor.labelColor,
                ]
            )
            (row.subtitle as NSString).draw(
                in: CGRect(x: 38, y: rect.minY + 23, width: bounds.width - 38 - pinWidth, height: 15),
                withAttributes: [
                    .font: NSFont.systemFont(ofSize: 9),
                    .foregroundColor: NSColor.tertiaryLabelColor,
                ]
            )
            if row.url != nil, hovered == index {
                let symbol = row.pinned ? "pin.slash" : "pin"
                if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "pin") {
                    image.draw(
                        in: CGRect(x: rect.maxX - 24, y: rect.minY + 14, width: 13, height: 13),
                        from: .zero,
                        operation: .sourceOver,
                        fraction: 0.7,
                        respectFlipped: true,
                        hints: nil
                    )
                }
            }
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
        let index = index(at: convert(event.locationInWindow, from: nil)) ?? -1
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
        guard let index = index(at: point), index < rows.count else { return }
        let row = rows[index]
        guard let url = row.url else {
            if row.title.hasPrefix("Choose") { onChooseFolder?() }
            return
        }
        if pinRect(index).contains(point) {
            onTogglePin?(url)
        } else {
            onSelect?(url)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.scrollingDeltaY
        let maxOffset = max(0, contentHeight - bounds.height)
        scrollOffset = min(max(0, scrollOffset - delta * (event.hasPreciseScrollingDeltas ? 1 : 10)), maxOffset)
        hovered = -1
        needsDisplay = true
    }
}
