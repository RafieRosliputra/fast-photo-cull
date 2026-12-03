import AppKit
import CullerCore
import UniformTypeIdentifiers

enum ViewMode {
    case loupe
    case grid
}

/// Accepts folder drops anywhere in the window.
final class DropContainerView: NSView {
    var onDrop: ((URL) -> Void)?
    var onMouseMoved: ((CGPoint) -> Void)?
    var onMouseExited: (() -> Void)?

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
        onMouseMoved?(convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        onMouseExited?()
    }


    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        registerForDraggedTypes([.fileURL])
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard folderURL(from: sender) != nil else { return [] }
        return .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let url = folderURL(from: sender) else { return false }
        onDrop?(url)
        return true
    }

    private func folderURL(from sender: NSDraggingInfo) -> URL? {
        guard let item = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        )?.first as? URL else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: item.path, isDirectory: &isDirectory) else { return nil }
        return isDirectory.boolValue ? item : item.deletingLastPathComponent()
    }
}

final class MainWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSMenuItemValidation {
    let engine: CullingEngine

    let viewer = ViewerNSView()
    let grid = GridView()
    let overlay = OverlayView()
    let filmstrip = FilmstripView()
    let sidebar = SidebarView()
    let fullscreenHUD = FullscreenHUD()
    private var hudWidthConstraint: NSLayoutConstraint?
    private var pointerVisitedSidebar = false
    let statusLabel = NSTextField(labelWithString: "")
    let hintLabel = NSTextField(labelWithString: "X reject   P pending   S pick   ⌘Z undo")
    let loopCheckbox = NSButton(checkboxWithTitle: "Loop", target: nil, action: nil)
    private let statusBar = NSView()
    private let container = DropContainerView()
    private let emptyStack = NSStackView()

    var mode: ViewMode = .loupe
    var settingsController: SettingsWindowController?
    private(set) var centerFilmstripOnNextChange = false
    var zoomSlider: NSSlider?
    var filterPopup: NSPopUpButton?
    private var statusResetWork: DispatchWorkItem?
    private var resizeWork: DispatchWorkItem?

    private var gridDelegateWork: DispatchWorkItem?

    // MARK: - Init

    init() {
        var stateDirectory = AppPaths.stateDirectory
        if let override = ProcessInfo.processInfo.environment["CULLER_STATE_DIR"] {
            stateDirectory = URL(fileURLWithPath: override)
        }
        engine = CullingEngine(stateDirectory: stateDirectory)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "ImageCuller"
        window.minSize = NSSize(width: 900, height: 600)
        window.toolbarStyle = .unified
        window.titlebarSeparatorStyle = .automatic
        window.tabbingMode = .disallowed
        super.init(window: window)
        window.delegate = self
        window.center()

        buildInterface()
        wireEngine()
        installToolbar()
        // Persisted settings must be live from the first launch, not only after
        // the Settings window has been opened once.
        applyPreferences()
        updateEmptyState()
        refreshSidebar()
        updateStatus()
    }

    required init?(coder: NSCoder) {
        fatalError("not supported")
    }

    // MARK: - Interface

    private func buildInterface() {
        guard let window, let content = window.contentView else { return }

        container.translatesAutoresizingMaskIntoConstraints = false
        container.onDrop = { [weak self] url in self?.openFolder(url: url) }
        window.contentView = container

        viewer.translatesAutoresizingMaskIntoConstraints = false
        grid.translatesAutoresizingMaskIntoConstraints = false
        overlay.translatesAutoresizingMaskIntoConstraints = false
        statusBar.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        hintLabel.translatesAutoresizingMaskIntoConstraints = false

        statusBar.wantsLayer = true
        statusBar.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        statusLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingMiddle
        hintLabel.font = NSFont.systemFont(ofSize: 11)
        hintLabel.textColor = .tertiaryLabelColor

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        filmstrip.translatesAutoresizingMaskIntoConstraints = false
        filmstrip.alphaValue = 0
        filmstrip.isHidden = true
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        sidebar.alphaValue = 0
        sidebar.isHidden = true

        container.addSubview(viewer)
        container.addSubview(grid)
        container.addSubview(overlay)
        fullscreenHUD.translatesAutoresizingMaskIntoConstraints = false
        fullscreenHUD.isHidden = true
        container.addSubview(fullscreenHUD)

        container.addSubview(sidebar)
        container.addSubview(filmstrip)
        container.addSubview(statusBar)
        statusBar.addSubview(separator)
        let sidebarButton = makeSidebarButton()
        statusBar.addSubview(sidebarButton)
        statusBar.addSubview(statusLabel)
        statusBar.addSubview(loopCheckbox)
        statusBar.addSubview(hintLabel)

        loopCheckbox.translatesAutoresizingMaskIntoConstraints = false
        loopCheckbox.font = NSFont.systemFont(ofSize: 11)
        loopCheckbox.state = engine.loopEnabled ? .on : .off
        loopCheckbox.target = self
        loopCheckbox.action = #selector(toggleLoop(_:))

        grid.isHidden = true

        let hudWidth = fullscreenHUD.widthAnchor.constraint(equalToConstant: 220)
        hudWidthConstraint = hudWidth
        NSLayoutConstraint.activate([
            fullscreenHUD.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            fullscreenHUD.topAnchor.constraint(equalTo: container.topAnchor, constant: 20),
            fullscreenHUD.heightAnchor.constraint(equalToConstant: 30),
            hudWidth,

            viewer.topAnchor.constraint(equalTo: container.topAnchor),
            viewer.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            viewer.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            viewer.bottomAnchor.constraint(equalTo: statusBar.topAnchor),

            grid.topAnchor.constraint(equalTo: viewer.topAnchor),
            grid.leadingAnchor.constraint(equalTo: viewer.leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: viewer.trailingAnchor),
            grid.bottomAnchor.constraint(equalTo: viewer.bottomAnchor),

            sidebar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            sidebar.topAnchor.constraint(equalTo: container.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: 232),

            filmstrip.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            filmstrip.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            filmstrip.bottomAnchor.constraint(equalTo: statusBar.topAnchor, constant: -10),
            filmstrip.heightAnchor.constraint(equalToConstant: 84),

            overlay.topAnchor.constraint(equalTo: viewer.topAnchor),
            overlay.leadingAnchor.constraint(equalTo: viewer.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: viewer.trailingAnchor),
            overlay.bottomAnchor.constraint(equalTo: viewer.bottomAnchor),

            statusBar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            statusBar.heightAnchor.constraint(equalToConstant: 26),

            separator.topAnchor.constraint(equalTo: statusBar.topAnchor),
            separator.leadingAnchor.constraint(equalTo: statusBar.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: statusBar.trailingAnchor),

            sidebarButton.leadingAnchor.constraint(equalTo: statusBar.leadingAnchor, constant: 10),
            sidebarButton.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),

            statusLabel.leadingAnchor.constraint(equalTo: sidebarButton.trailingAnchor, constant: 8),
            statusLabel.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: loopCheckbox.leadingAnchor, constant: -12),

            loopCheckbox.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            loopCheckbox.trailingAnchor.constraint(equalTo: hintLabel.leadingAnchor, constant: -16),

            hintLabel.trailingAnchor.constraint(equalTo: statusBar.trailingAnchor, constant: -12),
            hintLabel.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
        ])

        buildEmptyState(in: container)

        viewer.onStep = { [weak self] direction in
            self?.performStep(direction, center: false)
        }
        viewer.onJump = { [weak self] direction in
            guard let self else { return }
            let amount = max(2, UserDefaults.standard.object(forKey: "shiftJump") as? Int ?? 10)
            self.centerFilmstripOnNextChange = false
            self.engine.jump(by: direction * amount)
        }
        viewer.onRequestContextMenu = { [weak self] event in
            self?.showContextMenu(for: event)
        }
        viewer.onZoomStateChanged = { [weak self] zoomed in
            self?.overlay.isZooming = zoomed
            self?.updateStatus()
        }
        viewer.onEscape = { [weak self] in
            self?.handleEscape()
        }
        viewer.onMiddleClick = { [weak self] in
            self?.middleClick(nil)
        }
        viewer.onZoomEnter = { [weak self] in
            self?.loadHighResForZoom()
        }
        container.onMouseMoved = { [weak self] point in
            self?.handleMouseMoved(point)
        }
        container.onMouseExited = { [weak self] in
            self?.setFilmstripVisible(false)
            self?.setSidebarVisible(false)
        }
        sidebar.onSelect = { [weak self] url in
            self?.openFolder(url: url)
            self?.setSidebarVisible(false)
        }
        sidebar.onChooseFolder = { [weak self] in
            self?.setSidebarVisible(false)
            self?.openFolder(nil)
        }
        sidebar.onTogglePin = { [weak self] url in
            FolderStore.shared.togglePin(url)
            self?.refreshSidebar()
        }

        filmstrip.onSelect = { [weak self] index in
            guard let self else { return }
            self.viewer.resetZoom()
            self.engine.show(index: index)
        }
        filmstrip.onScrub = { [weak self] in
            self?.setFilmstripVisible(true)
        }
        filmstrip.engine = engine

        grid.engine = engine
        grid.onOpenLoupe = { [weak self] index in
            guard let self else { return }
            self.setMode(.loupe)
            self.engine.show(index: index)
        }
        grid.onSelectionChanged = { [weak self] in
            self?.updateStatus()
        }
        grid.onEscape = { [weak self] in
            self?.handleEscape()
        }
        grid.onContextMenu = { [weak self] event in
            self?.showGridContextMenu(for: event)
        }

        content.postsFrameChangedNotifications = true
    }

    private func buildEmptyState(in content: NSView) {
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "photo.stack", accessibilityDescription: "Images")
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 44, weight: .light)
        icon.contentTintColor = .tertiaryLabelColor

        let title = NSTextField(labelWithString: "No folder open")
        title.font = NSFont.systemFont(ofSize: 20, weight: .semibold)
        title.alignment = .center

        let subtitle = NSTextField(labelWithString: "Choose a folder of JPG or WebP images to start culling.")
        subtitle.font = NSFont.systemFont(ofSize: 13)
        subtitle.textColor = .secondaryLabelColor
        subtitle.alignment = .center

        let button = NSButton(title: "Open Folder…", target: self, action: #selector(openFolder(_:)))
        button.bezelStyle = .rounded
        button.keyEquivalent = "\r"

        emptyStack.orientation = .vertical
        emptyStack.alignment = .centerX
        emptyStack.spacing = 12
        emptyStack.translatesAutoresizingMaskIntoConstraints = false
        emptyStack.addArrangedSubview(icon)
        emptyStack.addArrangedSubview(title)
        emptyStack.addArrangedSubview(subtitle)
        emptyStack.addArrangedSubview(button)
        emptyStack.setCustomSpacing(18, after: subtitle)
        content.addSubview(emptyStack)

        NSLayoutConstraint.activate([
            emptyStack.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            emptyStack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            emptyStack.widthAnchor.constraint(lessThanOrEqualToConstant: 460),
        ])
    }

    private func installToolbar() {
        // The identifier is versioned and autosave is off: a saved toolbar
        // configuration otherwise wins over the default list forever, which hid
        // newly added items (the star filter) on machines that had run an
        // earlier build.
        let toolbar = NSToolbar(identifier: "com.johorstudio.culler.toolbar.v2")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        window?.toolbar = toolbar
    }

    // MARK: - Engine wiring

    private func wireEngine() {
        engine.onCurrentChanged = { [weak self] in
            guard let self else { return }
            self.updateStatus()
            self.window?.title = self.engine.folder?.lastPathComponent ?? "ImageCuller"
            self.fullscreenHUD.fileName = self.engine.currentImage?.name ?? ""
            self.hudWidthConstraint?.constant = FullscreenHUD.preferredWidth(
                fileName: self.engine.currentImage?.name ?? ""
            )
            if let image = self.engine.currentImage {
                self.fullscreenHUD.rating = self.engine.rating(for: image)
            }
            if self.mode == .grid {
                self.grid.select(index: self.engine.currentIndex)
            } else {
                self.filmstrip.syncToCurrent(
                    self.engine.currentIndex,
                    center: self.centerFilmstripOnNextChange
                )
                self.centerFilmstripOnNextChange = false
            }
        }
        engine.onCatalogChanged = { [weak self] in
            guard let self else { return }
            self.filterPopup?.selectItem(withTag: self.filterTag)
            self.grid.reload()
            self.filmstrip.reload()
            self.updateEmptyState()
            self.updateStatus()
        }
        engine.onStatus = { [weak self] message in
            self?.flashStatus(message)
        }
        engine.onEdge = { [weak self] edge in
            guard let self else { return }
            switch edge {
            case .end:
                Toast.show("End of folder", near: self.window, position: .right)
                self.viewer.bumpNudge(.end)
            case .start:
                Toast.show("First image", near: self.window, position: .left)
                self.viewer.bumpNudge(.start)
            }
        }
        engine.onDecodedCurrent = { [weak self] _, decoded in
            guard let self else { return }
            self.viewer.display(decoded.image)
            if let image = self.engine.currentImage { self.overlay.rating = self.engine.rating(for: image) }
            self.overlay.setDecodeInfo(megapixels: 0, decodeSeconds: decoded.decodeSeconds)
            self.overlay.display(decoded.image)
            self.updateStatus()
        }
    }

    // MARK: - Folder

    @objc func openFolder(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose a folder of JPG or WebP images"
        panel.prompt = "Open"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openFolder(url: url)
    }

    /// Single entry point for anything that hands us a URL: the Open panel, a
    /// drop on the window, a drop on the Dock icon, or a Finder double-click.
    func openExternal(_ url: URL, fullscreen: Bool = false) {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return }
        if isDirectory.boolValue {
            openFolder(url: url)
        } else {
            let folder = url.deletingLastPathComponent()
            openFolder(url: folder)
            if let index = engine.images.firstIndex(
                where: { $0.url.standardizedFileURL == url.standardizedFileURL }
            ) {
                engine.show(index: index)
            }
        }
        if fullscreen, !isFullscreen {
            window?.toggleFullScreen(nil)
        }
    }

    func openFolder(url: URL, showErrors: Bool = true) {
        // Clear the old frame first: a failed decode used to leave the previous
        // photo on screen while the status bar showed the new file.
        viewer.display(nil)
        overlay.display(nil)
        do {
            let recursive = UserDefaults.standard.bool(forKey: "scanSubfolders")
            let count = try engine.open(folder: url, recursive: recursive)
            UserDefaults.standard.set(url.path, forKey: "lastFolder")
            recordHistory(url)
            if count == 0 {
                flashStatus("No JPG/WebP images in \(url.lastPathComponent)")
                presentAlert(
                    title: "No images found",
                    message: "\(url.lastPathComponent) has no .jpg, .jpeg or .webp at its top level.\n\n"
                        + "This folder is scanned without subfolders. Turn on View ▸ Include Subfolders to go deeper."
                )
            }
            updateEmptyState()
        } catch {
            flashStatus(error.localizedDescription)
            if showErrors {
                presentAlert(title: "Could not open folder", message: error.localizedDescription)
            }
        }
    }

    @objc func reloadFolder(_ sender: Any?) {
        guard let folder = engine.folder else { return }
        let currentName = engine.currentImage?.name
        do {
            _ = try engine.open(folder: folder)
            if let currentName, let index = engine.images.firstIndex(where: { $0.name == currentName }) {
                engine.show(index: index)
            }
        } catch {
            flashStatus(error.localizedDescription)
        }
    }

    @objc func closeFolder(_ sender: Any?) {
        engine.openEmpty()
        viewer.display(nil)
        overlay.display(nil)
        grid.reload()
        window?.title = "ImageCuller"
        updateEmptyState()
        updateStatus()
    }

    @objc func revealInFinder(_ sender: Any?) {
        guard let image = engine.currentImage else { return }
        NSWorkspace.shared.activateFileViewerSelecting([image.url])
    }

    @objc func exportDecisions(_ sender: Any?) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "decisions.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try engine.exportDecisions(to: url)
            flashStatus("Exported decisions to \(url.lastPathComponent)")
        } catch {
            presentAlert(title: "Export failed", message: error.localizedDescription)
        }
    }

    func updateEmptyState() {
        let empty = engine.count == 0
        emptyStack.isHidden = !empty
        viewer.showsEmptyState = empty
        if empty {
            viewer.display(nil)
            overlay.display(nil)
        }
    }

    // MARK: - Culling actions

    @objc func pickAction(_ sender: Any?) { perform(.pick) }
    @objc func rejectAction(_ sender: Any?) { perform(.reject) }
    @objc func pendingAction(_ sender: Any?) { perform(.pending) }

    private func perform(_ action: DecisionAction) {
        guard engine.count > 0 else { return }
        if mode == .grid, !grid.selection.isEmpty {
            let indices = grid.selection.sorted()
            let result = engine.decideBatch(action, indices: indices)
            grid.reload()
            flashStatus("\(action.rawValue.capitalized): \(result.ok) applied, \(result.failed) failed")
            return
        }
        switch engine.decide(action) {
        case .success:
            break
        case let .failure(error):
            NSSound.beep()
            presentAlert(title: "Could not \(action.rawValue)", message: error.localizedDescription)
        }
    }

    @objc func undoCull(_ sender: Any?) {
        switch engine.undoLast() {
        case .success:
            break
        case let .failure(error):
            flashStatus(error.localizedDescription)
        }
    }

    @objc func nextImage(_ sender: Any?) {
        if mode == .grid { grid.advanceSelection(by: 1) } else { performStep(1, center: true) }
    }

    @objc func previousImage(_ sender: Any?) {
        if mode == .grid { grid.advanceSelection(by: -1) } else { performStep(-1, center: true) }
    }

    /// `center` is true only for ←/→; scrolling keeps the strip where it is.
    func performStep(_ direction: Int, center: Bool) {
        centerFilmstripOnNextChange = center
        direction > 0 ? engine.next() : engine.previous()
    }

    // MARK: - Modes and overlays

    var isFullscreen: Bool { window?.styleMask.contains(.fullScreen) ?? false }

    @objc func toggleLoop(_ sender: NSButton) {
        engine.loopEnabled = sender.state == .on
        flashStatus(engine.loopEnabled ? "Loop on" : "Loop off")
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        statusBar.isHidden = true
        window?.toolbar?.isVisible = false
        filmstrip.isHidden = true
        fullscreenHUD.isHidden = false
        if let image = engine.currentImage {
            fullscreenHUD.fileName = image.name
            fullscreenHUD.rating = engine.rating(for: image)
            hudWidthConstraint?.constant = FullscreenHUD.preferredWidth(fileName: image.name)
        }
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        statusBar.isHidden = false
        window?.toolbar?.isVisible = true
        fullscreenHUD.isHidden = true
    }

    @objc func toggleFullscreen(_ sender: Any?) {
        window?.toggleFullScreen(nil)
    }

    @objc func toggleSubfolders(_ sender: Any?) {
        let defaults = UserDefaults.standard
        let next = !defaults.bool(forKey: "scanSubfolders")
        defaults.set(next, forKey: "scanSubfolders")
        guard let folder = engine.folder else { return }
        let keep = engine.currentImage?.url
        do {
            let count = try engine.open(folder: folder, recursive: next)
            if let keep, let index = engine.images.firstIndex(where: { $0.url == keep }) {
                engine.show(index: index)
            }
            flashStatus(next ? "Including subfolders (\(count) files)" : "Root folder only")
        } catch {
            flashStatus(error.localizedDescription)
        }
    }

    @objc func pinCurrentFolder(_ sender: Any?) {
        guard let folder = engine.folder else { return }
        FolderStore.shared.togglePin(folder)
        refreshSidebar()
        flashStatus(FolderStore.shared.isPinned(folder) ? "Pinned \(folder.lastPathComponent)" : "Unpinned")
    }

    @objc func toggleGrid(_ sender: Any?) {
        setMode(mode == .loupe ? .grid : .loupe)
    }

    func setMode(_ newMode: ViewMode) {
        mode = newMode
        grid.isHidden = newMode == .loupe
        viewer.isHidden = newMode == .grid
        overlay.isHidden = newMode == .grid
        if newMode == .grid {
            setFilmstripVisible(false)
        }
        filmstrip.reload()
        if newMode == .grid {
            grid.reload()
            grid.select(index: engine.currentIndex)
            window?.makeFirstResponder(grid)
        } else {
            window?.makeFirstResponder(viewer)
            if let image = viewer.displayedImage { overlay.display(image) }
        }
        if let item = window?.toolbar?.items.first(where: { $0.itemIdentifier.rawValue == "grid" }) {
            item.isNavigational = newMode == .grid
        }
        updateStatus()
    }

    @objc func toggleHistogram(_ sender: Any?) {
        overlay.showHistogram.toggle()
        updateStatus()
    }

    private func handleMouseMoved(_ point: CGPoint) {
        // The sidebar no longer opens on left-edge hover (it got in the way);
        // it opens with O over the image or the status-bar button, and closes
        // once the pointer has been inside it and leaves again.
        if !sidebar.isHidden {
            if sidebar.frame.contains(point) {
                pointerVisitedSidebar = true
            } else if pointerVisitedSidebar {
                setSidebarVisible(false)
            }
        }

        guard mode == .loupe, engine.count > 0 else {
            setFilmstripVisible(false)
            return
        }
        let inStrip = filmstrip.frame.contains(point)
        setFilmstripVisible(inStrip || point.y < 130)
    }

    func setSidebarVisible(_ visible: Bool) {
        guard sidebar.isHidden == visible || sidebar.alphaValue != (visible ? 1 : 0) else { return }
        pointerVisitedSidebar = false
        if visible {
            sidebar.isHidden = false
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                sidebar.animator().alphaValue = 1
            }
        } else {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.14
                sidebar.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                guard let self, self.sidebar.alphaValue == 0 else { return }
                self.sidebar.isHidden = true
            })
        }
    }

    func sweepStaleCacheAtLaunch() {
        let result = engine.sweepCaches(olderThan: 7)
        if result.thumbnails > 0 || result.ratings > 0 {
            FileHandle.standardError.write(
                Data("cache sweep: -\(result.thumbnails) thumbs, -\(result.ratings) ratings\n".utf8)
            )
        }
    }

    private func recordHistory(_ url: URL) {
        FolderStore.shared.record(url)
        refreshSidebar()
    }

    func refreshSidebar() {
        FolderStore.shared.prune()
        sidebar.reload(pinned: FolderStore.shared.pinned, history: FolderStore.shared.history)
    }

    func setFilmstripVisible(_ visible: Bool) {
        let shouldShow = visible && mode == .loupe && engine.count > 0
        guard filmstrip.isHidden == shouldShow || filmstrip.alphaValue != (shouldShow ? 1 : 0) else { return }
        if shouldShow {
            filmstrip.isHidden = false
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                filmstrip.animator().alphaValue = 1
            }
        } else {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.15
                filmstrip.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                guard let self, self.filmstrip.alphaValue == 0 else { return }
                self.filmstrip.isHidden = true
            })
        }
    }

    @objc func toggleClipping(_ sender: Any?) {
        overlay.showClipping.toggle()
        updateStatus()
    }

    @objc func toggleCompare(_ sender: Any?) {
        overlay.showCompare.toggle()
        if overlay.showCompare {
            // Pin the frame that is on screen now; the left pane keeps following
            // the current frame so the user can A/B against a reference.
            overlay.compareImage = viewer.displayedImage
            flashStatus("Compare: right pane pinned to this frame")
        } else {
            overlay.compareImage = nil
        }
        updateStatus()
    }

    // MARK: - QA demo hooks (driven by --demo-* launch flags)

    func demoFilmstrip() {
        setFilmstripVisible(true)
    }

    func demoZoom() { viewer.demoZoom() }

    func demoEndZoom() { viewer.resetZoom() }

    @objc func showHelp(_ sender: Any?) {
        presentAlert(
            title: "ImageCuller",
            message: """
            Scroll to move between images.
            Hold the mouse button to zoom to 200%, drag to pan.

            S  Pick        X  Reject
            P  Pending     ⌘Z Undo
            G  Grid        H  Histogram
            F  Focus peaking  C  Clipping
            """
        )
    }

    @objc func showPreferences(_ sender: Any?) {
        if settingsController == nil {
            settingsController = SettingsWindowController(
                engine: engine,
                shortcuts: ShortcutConfig.shared,
                onChange: { [weak self] in self?.applyPreferences() }
            )
        }
        settingsController?.showWindow(nil)
        settingsController?.window?.makeKeyAndOrderFront(nil)
    }

    func applyPreferences() {
        let defaults = UserDefaults.standard

        let holdPercent = defaults.double(forKey: "holdZoomPercent")
        viewer.holdZoomScale = CGFloat(min(8.0, max(1.2, (holdPercent > 0 ? holdPercent : 200) / 100)))

        let stickyPercent = defaults.double(forKey: "zoomPercent")
        let clamped = min(800, max(120, stickyPercent > 0 ? stickyPercent : 200))
        viewer.stickyZoomScale = CGFloat(clamped / 100)
        zoomSlider?.doubleValue = clamped

        viewer.panMode = PanMode(rawValue: defaults.string(forKey: "panMode") ?? "directed") ?? .directed
        let window = defaults.integer(forKey: "prefetchWindow")
        if window >= 2 { engine.prefetchWindow = window }
        updateStatus()
    }

    // MARK: - Status

    func updateStatus() {
        guard engine.count > 0 else {
            statusLabel.stringValue = "No folder open"
            return
        }
        var parts: [String] = []
        parts.append(engine.currentImage?.name ?? "-")
        parts.append("\(engine.currentIndex + 1)/\(engine.count)")
        if let image = engine.currentImage,
           let size = engine.pixelSize(for: image) {
            let mp = Double(size.width * size.height) / 1_000_000
            parts.append(String(format: "%.1f MP", mp))
        }
        parts.append(engine.currentImage?.decision.label ?? "")
        var starText: String?
        if let image = engine.currentImage {
            let stars = engine.rating(for: image)
            let text = String(repeating: "★", count: stars)
                + String(repeating: "☆", count: 5 - stars)
            starText = text
            parts.append(text)
        }
        if viewer.zoomActive {
            parts.append(String(format: "%.0f%%", Double(viewer.stickyZoomScale * 100)))
        }
        if mode == .grid, !grid.selection.isEmpty {
            parts.append("\(grid.selection.count) selected")
        }
        let cacheMB = Double(engine.cache.currentBytes) / (1024 * 1024)
        parts.append(String(format: "cache %.0f MB", cacheMB))
        let flags = [
            overlay.showHistogram ? "HIST" : nil,
            overlay.showClipping ? "CLIP" : nil,
            overlay.showCompare ? "CMP" : nil,
        ].compactMap { $0 }
        if !flags.isEmpty { parts.append(flags.joined(separator: "+")) }
        let joined = parts.joined(separator: "   ·   ")
        let attributed = NSMutableAttributedString(
            string: joined,
            attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
        )
        if let starText,
           let range = joined.range(of: starText) {
            attributed.addAttribute(
                .foregroundColor,
                value: NSColor.systemYellow,
                range: NSRange(range, in: joined)
            )
        }
        statusLabel.attributedStringValue = attributed
    }

    func flashStatus(_ message: String) {
        statusLabel.stringValue = message
        statusLabel.textColor = NSColor.systemOrange
        statusResetWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.statusLabel.textColor = .secondaryLabelColor
            self?.updateStatus()
        }
        statusResetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    func presentAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    // MARK: - Window

    func windowDidResize(_ notification: Notification) {
        scheduleDecodeSizeUpdate()
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        scheduleDecodeSizeUpdate(immediately: true)
    }

    private func scheduleDecodeSizeUpdate(immediately: Bool = false) {
        resizeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.updateDecodeSize() }
        resizeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (immediately ? 0 : 0.25), execute: work)
    }

    private func updateDecodeSize() {
        let scale = window?.backingScaleFactor ?? 2
        let viewport = max(viewer.bounds.width, viewer.bounds.height) * scale
        // Base bitmap: exactly the viewport in device pixels. Measured at ~95 ms
        // for a 42 MP JPEG at 3200 px, which keeps first-frame latency under the
        // 150 ms target. The 2x bitmap needed for a sharp 200% zoom is fetched
        // on demand instead of up front.
        let base = min(3200, max(1024, Int(viewport)))
        let highRes = min(6400, max(2048, Int(viewport * 2)))
        engine.highResMaxPixelSize = highRes
        guard engine.thumbnailMaxPixelSize != base else { return }
        engine.thumbnailMaxPixelSize = base
        engine.refreshCurrent()
    }

    private func loadHighResForZoom() {
        guard engine.count > 0 else { return }
        let index = engine.currentIndex
        engine.requestHighRes(index: index) { [weak self] decoded in
            guard let self, self.viewer.zoomActive, self.engine.currentIndex == index else { return }
            self.viewer.upgradeImage(decoded.image)
            self.overlay.display(decoded.image)
        }
    }

    /// Encodes the current filter into one integer shared by the popup and the menu.
    static func filterTag(mode: RatingFilterMode, value: Int) -> Int {
        switch mode {
        case .atLeast: 100 + value
        case .equals: 200 + value
        case .atMost: 300 + value
        }
    }

    var filterTag: Int {
        guard engine.ratingFilterValue > 0 else { return 0 }
        return Self.filterTag(mode: engine.ratingFilterMode, value: engine.ratingFilterValue)
    }

    func refreshMenuState() {
        NSApp.mainMenu?.update()
    }

    // MARK: - Menu validation

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let hasImages = engine.count > 0
        // Main-menu item only (context items carry their own "   E" hint and no key).
        if menuItem.action == #selector(editWithDefaultEditor(_:)), !menuItem.keyEquivalent.isEmpty {
            menuItem.title = "Edit with \(ExternalEditor.appName)"
        }
        // Single-letter shortcuts must never fire while a text field owns the
        // keyboard (Settings, save panels); otherwise typing "10" would also
        // reject frames in the background.
        let editingText = NSApp.keyWindow !== window
        let typingSensitive: [Selector] = [
            #selector(pickAction(_:)), #selector(rejectAction(_:)), #selector(pendingAction(_:)),
            #selector(nextImage(_:)), #selector(previousImage(_:)),
            #selector(toggleGrid(_:)), #selector(toggleHistogram(_:)),
            #selector(toggleClipping(_:)), #selector(toggleCompare(_:)),
            #selector(rateOne(_:)), #selector(rateTwo(_:)), #selector(rateThree(_:)),
            #selector(rateFour(_:)), #selector(rateFive(_:)), #selector(rateFromMenu(_:)),
            #selector(renameCurrent(_:)), #selector(zoomIn(_:)), #selector(zoomOut(_:)),
            #selector(toggleZoom(_:)),
            #selector(editWithDefaultEditor(_:)), #selector(showOpenWithMenu(_:)),
        ]
        if editingText, let action = menuItem.action, typingSensitive.contains(action) {
            return false
        }
        switch menuItem.action {
        case #selector(undoCull(_:)):
            return engine.undo.depth > 0
        case #selector(pickAction(_:)), #selector(rejectAction(_:)), #selector(pendingAction(_:)),
             #selector(nextImage(_:)), #selector(previousImage(_:)),
             #selector(exportDecisions(_:)), #selector(revealInFinder(_:)), #selector(closeFolder(_:)),
             #selector(renameCurrent(_:)), #selector(emptyCache(_:)),
             #selector(editWithDefaultEditor(_:)), #selector(showOpenWithMenu(_:)),
             #selector(rateOne(_:)), #selector(rateTwo(_:)), #selector(rateThree(_:)),
             #selector(rateFour(_:)), #selector(rateFive(_:)), #selector(rateFromMenu(_:)),
             #selector(zoomIn(_:)), #selector(zoomOut(_:)), #selector(toggleZoom(_:)):
            return hasImages
        case #selector(toggleHistogram(_:)):
            menuItem.state = overlay.showHistogram ? .on : .off
            return hasImages
        case #selector(toggleClipping(_:)):
            menuItem.state = overlay.showClipping ? .on : .off
            return hasImages
        case #selector(toggleCompare(_:)):
            menuItem.state = overlay.showCompare ? .on : .off
            return hasImages
        case #selector(toggleGrid(_:)):
            menuItem.state = mode == .grid ? .on : .off
            return hasImages
        case #selector(toggleSubfolders(_:)):
            menuItem.state = UserDefaults.standard.bool(forKey: "scanSubfolders") ? .on : .off
            return true
        case #selector(toggleFullscreen(_:)):
            return true
        case #selector(pinCurrentFolder(_:)):
            return hasImages
        case #selector(batchRename(_:)):
            return mode == .grid && grid.selection.count > 1
        case #selector(setFilterFromMenu(_:)):
            menuItem.state = menuItem.tag == filterTag ? .on : .off
            return true
        default:
            return true
        }
    }

    // MARK: - Toolbar

    private enum ItemID {
        static let open = NSToolbarItem.Identifier("open")
        static let grid = NSToolbarItem.Identifier("grid")
        static let histogram = NSToolbarItem.Identifier("histogram")
        static let clipping = NSToolbarItem.Identifier("clipping")
        static let zoom = NSToolbarItem.Identifier("zoom")
        static let filter = NSToolbarItem.Identifier("filter")
        static let undo = NSToolbarItem.Identifier("undo")
        static let export = NSToolbarItem.Identifier("export")
        static let preferences = NSToolbarItem.Identifier("preferences")
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [ItemID.open, ItemID.zoom, ItemID.filter, ItemID.grid, ItemID.histogram, ItemID.clipping,
         .flexibleSpace, ItemID.undo, ItemID.export, ItemID.preferences]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [.space, .flexibleSpace]
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        if itemIdentifier == ItemID.zoom {
            let slider = NSSlider(
                value: Double(viewer.stickyZoomScale * 100),
                minValue: 120,
                maxValue: 800,
                target: self,
                action: #selector(zoomSliderChanged(_:))
            )
            slider.controlSize = .small
            slider.isContinuous = true
            slider.toolTip = "Zoom level — space toggles it, ⌘=/⌘− nudges it"
            // The toolbar sizes itself from the view's frame; minSize/maxSize are
            // deprecated, so the slider lives in a container with a fixed frame.
            let container = NSView()
            container.translatesAutoresizingMaskIntoConstraints = false
            slider.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(slider)
            NSLayoutConstraint.activate([
                container.widthAnchor.constraint(equalToConstant: 126),
                container.heightAnchor.constraint(equalToConstant: 22),
                slider.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                slider.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                slider.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            ])
            let zoomItem = NSToolbarItem(itemIdentifier: itemIdentifier)
            zoomItem.label = "Zoom"
            zoomItem.paletteLabel = "Zoom"
            zoomItem.toolTip = "Zoom level — space toggles it, ⌘=/⌘− nudges it"
            zoomItem.view = container
            zoomSlider = slider
            return zoomItem
        }

        if itemIdentifier == ItemID.filter {
            let popup = NSPopUpButton(frame: .zero, pullsDown: false)
            popup.menu = MenuBuilder.ratingFilterMenu(target: self)
            popup.controlSize = .small
            popup.font = NSFont.systemFont(ofSize: 11)
            popup.target = self
            popup.action = #selector(filterPopupChanged(_:))
            popup.toolTip = "Show only frames rated at least N stars"
            popup.selectItem(withTag: filterTag)
            filterPopup = popup

            let container = NSView()
            container.translatesAutoresizingMaskIntoConstraints = false
            popup.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(popup)
            NSLayoutConstraint.activate([
                container.widthAnchor.constraint(equalToConstant: 104),
                container.heightAnchor.constraint(equalToConstant: 22),
                popup.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                popup.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                popup.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            ])
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = "Filter"
            item.paletteLabel = "Filter"
            item.toolTip = "Filter by star rating"
            item.view = container
            return item
        }

        let spec: (label: String, symbol: String, action: Selector, tooltip: String)
        switch itemIdentifier {
        case ItemID.open:
            spec = ("Open", "folder", #selector(openFolder(_:)), "Open a folder of images")
        case ItemID.grid:
            spec = ("Grid", "square.grid.2x2", #selector(toggleGrid(_:)), "Toggle grid view")
        case ItemID.histogram:
            spec = ("Histogram", "chart.bar.xaxis", #selector(toggleHistogram(_:)), "Show RGB histogram")
        case ItemID.clipping:
            spec = ("Clipping", "exclamationmark.triangle", #selector(toggleClipping(_:)), "Clipping warning")
        case ItemID.undo:
            spec = ("Undo", "arrow.uturn.backward", #selector(undoCull(_:)), "Undo last cull")
        case ItemID.export:
            spec = ("Export", "square.and.arrow.up", #selector(exportDecisions(_:)), "Export decisions as JSON")
        case ItemID.preferences:
            spec = ("Settings", "gearshape", #selector(showPreferences(_:)), "Settings")
        default:
            return nil
        }


        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.label = spec.label
        item.paletteLabel = spec.label
        item.toolTip = spec.tooltip
        item.image = NSImage(systemSymbolName: spec.symbol, accessibilityDescription: spec.label)
        item.target = self
        item.action = spec.action
        item.isBordered = true
        return item
    }
}
