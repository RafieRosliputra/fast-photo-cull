import AppKit

extension MainWindowController {
    @objc func toggleSidebar(_ sender: Any?) {
        if NSApp.currentEvent?.type == .keyDown {
            guard mode == .loupe, let window = window else { return }
            let mouse = viewer.convert(window.mouseLocationOutsideOfEventStream, from: nil)
            guard viewer.bounds.contains(mouse) else { return }
        }
        setSidebarVisible(sidebar.isHidden || sidebar.alphaValue < 0.5)
    }

    func makeSidebarButton() -> NSButton {
        let button = NSButton(
            image: NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: "Folders")
                ?? NSImage(size: NSSize(width: 18, height: 18)),
            target: self,
            action: #selector(toggleSidebar(_:))
        )
        button.isBordered = false
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = "Folders and history (O, with the pointer over the image)"
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: 18).isActive = true
        button.heightAnchor.constraint(equalToConstant: 18).isActive = true
        return button
    }
}
