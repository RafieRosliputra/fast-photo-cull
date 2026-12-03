import AppKit
import CullerCore
import UniformTypeIdentifiers

extension MainWindowController {

    // MARK: - Zoom

    @objc func zoomIn(_ sender: Any?) {
        viewer.zoomStep(by: 1.25)
        zoomSlider?.doubleValue = Double(viewer.stickyZoomScale * 100)
        updateStatus()
    }

    @objc func zoomOut(_ sender: Any?) {
        viewer.zoomStep(by: 0.8)
        zoomSlider?.doubleValue = Double(viewer.stickyZoomScale * 100)
        updateStatus()
    }

    @objc func toggleZoom(_ sender: Any?) {
        viewer.toggleStickyZoom()
        updateStatus()
    }

    @objc func zoomSliderChanged(_ sender: NSSlider) {
        viewer.setStickyZoom(sender.doubleValue)
        _ = sender
        updateStatus()
    }

    /// Esc unwinds one layer at a time: zoom, then fullscreen (back to the grid),
    /// then compare, and only then quits.
    func handleEscape() {
        if viewer.zoomActive {
            viewer.resetZoom()
        } else if isFullscreen {
            window?.toggleFullScreen(nil)
            setMode(.grid)
        } else if mode == .loupe && engine.count > 0 {
            setMode(.grid)
        } else if overlay.showCompare {
            overlay.showCompare = false
        } else {
            NSApp.terminate(nil)
        }
    }

    // MARK: - Ratings

    @objc func rateOne(_ sender: Any?) { rate(1) }
    @objc func rateTwo(_ sender: Any?) { rate(2) }
    @objc func rateThree(_ sender: Any?) { rate(3) }
    @objc func rateFour(_ sender: Any?) { rate(4) }
    @objc func rateFive(_ sender: Any?) { rate(5) }

    func rate(_ value: Int) {
        guard engine.count > 0 else { return }
        // Grid: rate what is selected (1 or many), not the hidden loupe frame.
        if mode == .grid, !grid.selection.isEmpty {
            let n = engine.setRating(value, indices: grid.selection.sorted())
            grid.reload()
            refreshRatingUI()
            flashStatus(value == 0 ? "Rating cleared: \(n) files" : "\(value)★ → \(n) file\(n == 1 ? "" : "s")")
            return
        }
        engine.setRating(value)
        refreshRatingUI()
    }

    @objc func rateFromMenu(_ sender: Any?) { rate(0) }

    @objc func escapePressed(_ sender: Any?) { handleEscape() }

    @objc func middleClick(_ sender: Any?) {
        guard engine.count > 0 else { return }
        engine.toggleFiveStars()
        refreshRatingUI()
    }

    // MARK: - Rename

    @objc func renameCurrent(_ sender: Any?) {
        if mode == .grid && grid.selection.count > 1 {
            batchRename(sender)
            return
        }
        // Grid clicks do not move the engine's current frame; rename the tile
        // the user actually selected, not whatever was last shown in loupe.
        if mode == .grid, grid.selection.count == 1, let selected = grid.selection.first,
           selected != engine.currentIndex {
            engine.show(index: selected)
        }
        guard let image = engine.currentImage else { return }
        let alert = NSAlert()
        alert.messageText = "Rename File"
        alert.informativeText = "Extension .\(image.fileExtension) is kept automatically."
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = image.url.deletingPathExtension().lastPathComponent
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != image.url.deletingPathExtension().lastPathComponent else { return }
        switch engine.renameCurrent(to: name) {
        case .success:
            updateStatus()
        case let .failure(error):
            presentAlert(title: "Rename failed", message: error.localizedDescription)
        }
    }

    @objc func batchRename(_ sender: Any?) {
        let indices = mode == .grid ? Array(grid.selection).sorted() : []
        guard indices.count >= 2 else {
            flashStatus("Select two or more images in the grid to batch rename")
            return
        }
        let samples = indices.prefix(3).map { engine.images[$0].url }
        BatchRenameDialog.run(window: window, samples: samples, count: indices.count) { [weak self] prefix, suffix in
            guard let self else { return }
            switch self.engine.renameBatch(indices: indices, prefix: prefix, suffix: suffix) {
            case .success:
                self.updateStatus()
                self.grid.reload()
            case let .failure(error):
                self.presentAlert(title: "Rename Failed", message: error.localizedDescription)
            }
        }
    }

    // MARK: - Copy / Move to folder

    private func chooseDestination(verb: String, count: Int) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = verb
        panel.message = "\(verb) \(count) file\(count == 1 ? "" : "s") to:"
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        if url.standardizedFileURL == engine.folder?.standardizedFileURL {
            flashStatus("Pilih folder lain")
            return nil
        }
        return url
    }

    @objc func copyToFolder(_ sender: Any?) {
        let indices = Array(grid.selection).sorted()
        guard !indices.isEmpty, let dest = chooseDestination(verb: "Copy", count: indices.count) else { return }
        if case let .failure(error) = engine.copyImages(indices: indices, to: dest) {
            presentAlert(title: "Copy failed", message: error.localizedDescription)
        } else {
            flashStatus("Copied \(indices.count) to \(dest.lastPathComponent)")
        }
    }

    @objc func moveToFolder(_ sender: Any?) {
        let indices = Array(grid.selection).sorted()
        guard !indices.isEmpty, let dest = chooseDestination(verb: "Move", count: indices.count) else { return }
        let result = engine.moveImages(indices: indices, to: dest)
        grid.clearSelection()
        grid.reload()
        updateStatus()
        if case let .failure(error) = result {
            presentAlert(title: "Move failed", message: error.localizedDescription)
        }
    }

    // MARK: - External editor (E / Shift+E)

    /// Grid: selected tiles (or the active one). Loupe: the current frame.
    func editTargetURLs() -> [URL] {
        if mode == .grid {
            let indices = grid.selection.isEmpty ? [grid.activeIndex] : Array(grid.selection).sorted()
            return indices.filter { engine.images.indices.contains($0) }.map { engine.images[$0].url }
        }
        return engine.currentImage.map { [$0.url] } ?? []
    }

    @objc func editWithDefaultEditor(_ sender: Any?) {
        let files = editTargetURLs()
        guard !files.isEmpty else { return }
        if let app = ExternalEditor.appURL {
            ExternalEditor.open(files, with: app)
            flashStatus("Edit with \(ExternalEditor.name(of: app)): \(files.count) file\(files.count == 1 ? "" : "s")")
        } else {
            // No Photoshop and nothing chosen yet: ask once, remember it.
            ExternalEditor.chooseApp(attachedTo: window) { [weak self] app in
                ExternalEditor.set(app)
                ExternalEditor.open(files, with: app)
                self?.flashStatus("Default editor: \(ExternalEditor.name(of: app))")
            }
        }
    }

    @objc func showOpenWithMenu(_ sender: Any?) {
        let files = editTargetURLs()
        guard let first = files.first, let content = window?.contentView else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let header = NSMenuItem(
            title: files.count > 1 ? "Open \(files.count) Files With" : "Open With",
            action: nil,
            keyEquivalent: ""
        )
        header.isEnabled = false
        menu.addItem(header)
        let editor = ExternalEditor.appURL?.standardizedFileURL
        for app in ExternalEditor.candidates(for: first) {
            let isDefault = app.standardizedFileURL == editor
            let item = NSMenuItem(
                title: ExternalEditor.name(of: app) + (isDefault ? "  (E)" : ""),
                action: #selector(openFilesWithApp(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.image = ExternalEditor.icon(for: app)
            item.representedObject = OpenWithRequest(app: app, files: files)
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let other = NSMenuItem(title: "Other…", action: #selector(openFilesWithOther(_:)), keyEquivalent: "")
        other.target = self
        other.representedObject = OpenWithRequest(app: nil, files: files)
        menu.addItem(other)

        var point = content.convert(window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil)
        if !content.bounds.contains(point) { point = CGPoint(x: content.bounds.midX, y: content.bounds.midY) }
        menu.popUp(positioning: nil, at: point, in: content)
    }

    @objc func openFilesWithApp(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? OpenWithRequest, let app = request.app else { return }
        ExternalEditor.open(request.files, with: app)
    }

    @objc func openFilesWithOther(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? OpenWithRequest else { return }
        ExternalEditor.chooseApp(attachedTo: window) { app in
            ExternalEditor.open(request.files, with: app)
        }
    }

    // MARK: - Context menu

    @discardableResult
    func showGridContextMenu(for event: NSEvent) -> NSMenu {
        let menu = NSMenu()
        let edit = NSMenuItem(
            title: "Edit with \(ExternalEditor.appName)   E",
            action: #selector(editWithDefaultEditor(_:)),
            keyEquivalent: ""
        )
        edit.target = self
        menu.addItem(edit)
        let openWithAny = NSMenuItem(title: "Open With…   ⇧E", action: #selector(showOpenWithMenu(_:)), keyEquivalent: "")
        openWithAny.target = self
        menu.addItem(openWithAny)
        menu.addItem(.separator())
        if grid.selection.count > 1 {
            let item = NSMenuItem(
                title: "Rename \(grid.selection.count) Files…",
                action: #selector(batchRename(_:)),
                keyEquivalent: ""
            )
            item.target = self
            menu.addItem(item)
        } else {
            let rename = NSMenuItem(
                title: "Rename…",
                action: #selector(renameCurrent(_:)),
                keyEquivalent: ""
            )
            rename.target = self
            menu.addItem(rename)
            let reveal = NSMenuItem(
                title: "Reveal in Finder",
                action: #selector(revealInFinder(_:)),
                keyEquivalent: ""
            )
            reveal.target = self
            menu.addItem(reveal)
        }
        menu.addItem(.separator())
        let n = grid.selection.count
        let suffix = n > 1 ? " \(n) Files" : ""
        let copyItem = NSMenuItem(title: "Copy\(suffix) to…", action: #selector(copyToFolder(_:)), keyEquivalent: "")
        copyItem.target = self
        menu.addItem(copyItem)
        let moveItem = NSMenuItem(title: "Move\(suffix) to…", action: #selector(moveToFolder(_:)), keyEquivalent: "")
        moveItem.target = self
        menu.addItem(moveItem)
        NSMenu.popUpContextMenu(menu, with: event, for: grid)
        return menu
    }

    func showContextMenu(for event: NSEvent) {
        guard let image = engine.currentImage else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false

        menu.addItem(
            withTitle: "Edit with \(ExternalEditor.appName)   E",
            action: #selector(editWithDefaultEditor(_:)),
            keyEquivalent: ""
        ).target = self
        let openWith = NSMenuItem(title: "Open With", action: nil, keyEquivalent: "")
        let openWithMenu = NSMenu()
        for app in NSWorkspace.shared.urlsForApplications(toOpen: image.url).prefix(6) {
            let item = NSMenuItem(
                title: app.deletingPathExtension().lastPathComponent,
                action: #selector(openWithApplication(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = app
            openWithMenu.addItem(item)
        }
        if openWithMenu.items.isEmpty {
            openWithMenu.addItem(NSMenuItem(title: "No applications", action: nil, keyEquivalent: ""))
        }
        openWith.submenu = openWithMenu
        menu.addItem(openWith)

        menu.addItem(withTitle: "Reveal in Finder", action: #selector(revealInFinder(_:)), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Copy Path", action: #selector(copyPath(_:)), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Rename…   F2", action: #selector(renameCurrent(_:)), keyEquivalent: "").target = self

        let ratingItem = NSMenuItem(title: "Rating", action: nil, keyEquivalent: "")
        let ratingMenu = NSMenu()
        let current = engine.rating(for: image)
        for stars in 0...5 {
            let title = stars == 0 ? "☆☆☆☆☆  None" : String(repeating: "★", count: stars) + String(repeating: "☆", count: 5 - stars)
            let item = NSMenuItem(title: title, action: #selector(setRatingFromMenu(_:)), keyEquivalent: "")
            item.target = self
            item.tag = stars
            item.state = current == stars ? .on : .off
            ratingMenu.addItem(item)
        }
        ratingItem.submenu = ratingMenu
        menu.addItem(ratingItem)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Pick", action: #selector(pickAction(_:)), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Pending", action: #selector(pendingAction(_:)), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Reject", action: #selector(rejectAction(_:)), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Move to Trash", action: #selector(moveToTrash(_:)), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Empty Cache", action: #selector(emptyCache(_:)), keyEquivalent: "").target = self

        NSMenu.popUpContextMenu(menu, with: event, for: viewer)
    }

    @objc func setRatingFromMenu(_ sender: NSMenuItem) {
        rate(sender.tag)
    }

    @objc func openWithApplication(_ sender: NSMenuItem) {
        guard let appURL = sender.representedObject as? URL,
              let image = engine.currentImage else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open([image.url], withApplicationAt: appURL, configuration: configuration)
    }

    @objc func copyPath(_ sender: Any?) {
        guard let image = engine.currentImage else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(image.url.path, forType: .string)
        flashStatus("Path copied")
    }

    @objc func moveToTrash(_ sender: Any?) {
        guard let image = engine.currentImage else { return }
        let alert = NSAlert()
        alert.messageText = "Move \(image.name) to Trash?"
        alert.informativeText = "It stays recoverable from the Trash."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            try FileManager.default.trashItem(at: image.url, resultingItemURL: nil)
            engine.forgetCurrent()
            updateStatus()
        } catch {
            presentAlert(title: "Could not move to Trash", message: error.localizedDescription)
        }
    }

    // MARK: - Demo hooks (verification only)

    func demoShowSettings() { showPreferences(nil) }

    func demoShowShortcutTab() { showPreferences(nil); settingsController?.selectTab(1) }

    func demoSaveSettings() { settingsController?.triggerSave() }

    func demoRecordKey() {
        showPreferences(nil)
        settingsController?.demoStartRecording()
    }

    func demoShowSidebar() { setSidebarVisible(true) }

    func demoRate(_ stars: Int) {
        engine.setRating(stars, advance: false)
        updateStatus()
    }

    func demoToolbarDump() {
        for item in filterPopup?.menu?.items ?? [] {
            if item.isSeparatorItem {
                FileHandle.standardError.write(Data("FM ----\n".utf8))
            } else {
                FileHandle.standardError.write(Data("FM \(item.title) tag=\(item.tag)\n".utf8))
            }
        }
        for item in window?.toolbar?.items ?? [] {
            let frame = item.view.map { NSStringFromRect($0.frame) } ?? "nil"
            let hidden = item.view?.isHidden.description ?? "-"
            FileHandle.standardError.write(
                Data("TB \(item.itemIdentifier.rawValue) frame=\(frame) hidden=\(hidden)\n".utf8)
            )
        }
    }

    func demoFullscreen() { toggleFullscreen(nil) }

    /// Sends a real Escape key event through the grid's key path.
    func demoSendEscapeToGrid() {
        setMode(.grid)
        guard let window,
              let event = NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "\u{1b}",
                charactersIgnoringModifiers: "\u{1b}",
                isARepeat: false,
                keyCode: 53
              ) else { return }
        grid.keyDown(with: event)
    }

    func demoEdge(_ end: Bool) {
        FileHandle.standardError.write(Data("demoEdge end=\(end) count=\(engine.count)\n".utf8))
        guard engine.count > 0 else { return }
        engine.show(index: end ? engine.count - 1 : 0)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            end ? self.engine.next() : self.engine.previous()
        }
    }

    func demoSeedRatings() {
        let values = [5, 3, 0, 4, 1, 2]
        for (offset, stars) in values.enumerated() where offset < engine.count {
            engine.show(index: offset, decode: false)
            engine.setRating(stars, advance: false)
        }
        engine.show(index: 0)
        overlay.rating = engine.rating(for: engine.currentImage ?? ImageFile(id: 0, url: URL(fileURLWithPath: "/")))
        updateStatus()
    }

    func demoApplyFilter(_ mode: RatingFilterMode, _ stars: Int) {
        engine.setRatingFilter(mode: mode, value: stars)
        filterPopup?.selectItem(withTag: filterTag)
        updateStatus()
    }

    func demoShowGrid() { setMode(.grid) }

    func demoStickyNav() {
        viewer.demoStickyZoom(normalizedX: 0.22, normalizedY: 0.78)
        updateStatus()
    }

    func demoToggleZoom() {
        viewer.setStickyZoom(300)
        viewer.toggleStickyZoom()
        updateStatus()
    }

    // MARK: - Rating filter

    @objc func filterPopupChanged(_ sender: NSPopUpButton) {
        applyFilterTag(sender.selectedItem?.tag ?? 0)
    }

    @objc func setFilterFromMenu(_ sender: NSMenuItem) {
        applyFilterTag(sender.tag)
        filterPopup?.selectItem(withTag: sender.tag)
    }

    private func applyFilterTag(_ tag: Int) {
        if tag == 0 {
            engine.setRatingFilter(mode: .atLeast, value: 0)
        } else {
            let mode: RatingFilterMode = tag / 100 == 1 ? .atLeast : (tag / 100 == 2 ? .equals : .atMost)
            engine.setRatingFilter(mode: mode, value: tag % 100)
        }
        filterPopup?.selectItem(withTag: filterTag)
        updateStatus()
    }

    func refreshRatingUI() {
        if let image = engine.currentImage {
            overlay.rating = engine.rating(for: image)
        } else {
            overlay.rating = 0
        }
        grid.needsDisplay = true
        filmstrip.needsDisplay = true
        updateStatus()
    }

    // MARK: - Default handler

    @objc func setAsDefaultViewer(_ sender: Any?) {
        let ok = DefaultHandler.setAsDefault()
        let jpeg = DefaultHandler.isDefault(for: .jpeg)
        let webp = DefaultHandler.isDefault(for: .webP)
        if ok && jpeg && webp {
            Toast.show("ImageCuller is the default for JPG & WebP", near: window)
        } else {
            presentAlert(
                title: "Could not set the default",
                message: "macOS kept the previous handler. Open the app from /Applications and try again, "
                    + "or use Finder ▸ Get Info ▸ Open with ▸ Change All."
            )
        }
    }

    // MARK: - Cache

    @objc func emptyCache(_ sender: Any?) {
        let result = engine.emptyCaches()
        let diskMB = ImageStore.diskCache.map { Double($0.totalBytes) / 1_048_576 } ?? 0
        flashStatus(String(format: "Cache cleared · %d files removed · %.0f MB now", result.disk, diskMB))
        updateStatus()
    }
}

/// Payload for Open With menu items.
final class OpenWithRequest: NSObject {
    let app: URL?
    let files: [URL]
    init(app: URL?, files: [URL]) {
        self.app = app
        self.files = files
    }
}
