import AppKit

/// Small floating confirmation, used after Save in Settings.
enum Toast {
    private static var current: NSPanel?
    private static var dismissWork: DispatchWorkItem?

    static func show(_ text: String, near parent: NSWindow?) {
        dismissWork?.cancel()
        current?.close()

        guard let parent else { return }
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        label.alignment = .center
        label.sizeToFit()

        let padding: CGFloat = 18
        let size = NSSize(width: label.frame.width + padding * 2, height: 34)
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.ignoresMouseEvents = true

        let background = NSView(frame: NSRect(origin: .zero, size: size))
        background.wantsLayer = true
        background.layer?.backgroundColor = NSColor(calibratedWhite: 0.15, alpha: 0.95).cgColor
        background.layer?.cornerRadius = 9
        label.frame = NSRect(x: padding, y: (size.height - label.frame.height) / 2,
                             width: label.frame.width, height: label.frame.height)
        background.addSubview(label)
        panel.contentView = background

        let parentFrame = parent.frame
        panel.setFrameOrigin(NSPoint(
            x: parentFrame.midX - size.width / 2,
            y: parentFrame.minY + 24
        ))
        panel.alphaValue = 0
        panel.orderFront(nil)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            panel.animator().alphaValue = 1
        }
        current = panel

        let work = DispatchWorkItem {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.25
                panel.animator().alphaValue = 0
            }, completionHandler: {
                panel.close()
                if current === panel { current = nil }
            })
        }
        dismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: work)
    }
}
