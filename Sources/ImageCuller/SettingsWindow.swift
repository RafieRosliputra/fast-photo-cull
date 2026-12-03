import AppKit
import CullerCore

enum AppPaths {
    static var supportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("ImageCuller", isDirectory: true)
    }

    static var stateDirectory: URL { supportDirectory.appendingPathComponent("STATE", isDirectory: true) }
    static var shortcutsURL: URL { supportDirectory.appendingPathComponent("shortcuts.json") }
}

/// Click, then press a key. Esc cancels the recording.
final class KeyRecorderView: NSView {
    var binding: String {
        didSet { needsDisplay = true }
    }
    var onChange: ((String) -> Void)?
    var placeholderWhenEmpty: String?
    private var recording = false

    init(binding: String) {
        self.binding = binding
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.separatorColor.cgColor
        setContentHuggingPriority(.defaultLow, for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    override var acceptsFirstResponder: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: 96, height: 22) }

    func beginRecording() {
        recording = true
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        recording = true
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        guard recording else { return super.keyDown(with: event) }
        if event.keyCode == 53 {
            recording = false
            needsDisplay = true
            return
        }
        var parts: [String] = []
        let flags = event.modifierFlags
        if flags.contains(.command) { parts.append("cmd") }
        if flags.contains(.shift) { parts.append("shift") }
        if flags.contains(.option) { parts.append("opt") }
        if flags.contains(.control) { parts.append("ctrl") }
        var key: String
        switch event.keyCode {
        case 48: key = "tab"
        case 49: key = "space"
        case 123: key = "left"
        case 124: key = "right"
        case 125: key = "down"
        case 126: key = "up"
        case 120: key = "f2"
        default: key = (event.charactersIgnoringModifiers ?? "").lowercased()
        }
        parts.append(key)
        binding = parts.joined(separator: "+")
        recording = false
        onChange?(binding)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
        if recording {
            NSColor.controlAccentColor.setStroke()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5).stroke()
        }
        let text = recording ? "press a key…" : (binding.isEmpty ? (placeholderWhenEmpty ?? "") : binding)
        // A fixed grey, not a dynamic label colour: resolving a catalog colour
        // inside this layer-backed draw made CoreText build an attribute
        // dictionary with a nil value and abort the process.
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: recording
                ? NSColor(calibratedWhite: 0.55, alpha: 1)
                : NSColor.labelColor,
        ]
        let size = (text as NSString).size(withAttributes: attributes)
        (text as NSString).draw(
            at: CGPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2),
            withAttributes: attributes
        )
    }
}

final class SettingsWindowController: NSWindowController {
    private let engine: CullingEngine
    private let shortcutStore: ShortcutConfig
    private let onChange: () -> Void

    private let holdField = NSTextField(string: "200")
    private let zoomField = NSTextField(string: "200")
    private let jumpField = NSTextField(string: "10")
    private let prefetchField = NSTextField(string: "8")
    private let panPopup = NSPopUpButton()
    private let editorButton = NSButton(title: "", target: nil, action: nil)
    private let editorReset = NSButton(title: "Photoshop", target: nil, action: nil)
    private let cacheLabel = NSTextField(labelWithString: "")
    private let pruneField = NSTextField(string: "7")

    init(engine: CullingEngine, shortcuts: ShortcutConfig, onChange: @escaping () -> Void) {
        self.engine = engine
        self.shortcutStore = shortcuts
        self.onChange = onChange
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 520),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "ImageCuller Settings"
        super.init(window: window)
        build()
        window.center()
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    // MARK: - Build

    private func build() {
        guard let content = window?.contentView else { return }
        let tabs = NSTabView()
        tabs.translatesAutoresizingMaskIntoConstraints = false
        tabsView = tabs
        tabs.addTabViewItem(tab(title: "General", view: buildGeneral()))
        tabs.addTabViewItem(tab(title: "Shortcuts", view: buildShortcuts()))
        tabs.addTabViewItem(tab(title: "Cache", view: buildCache()))

        let apply = NSButton(title: "Save", target: self, action: #selector(apply(_:)))
        apply.bezelStyle = .rounded
        apply.keyEquivalent = "\r"
        apply.translatesAutoresizingMaskIntoConstraints = false

        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel(_:)))
        cancel.bezelStyle = .rounded
        cancel.keyEquivalent = "\u{1b}"
        cancel.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(tabs)
        content.addSubview(apply)
        content.addSubview(cancel)
        NSLayoutConstraint.activate([
            tabs.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            tabs.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            tabs.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            tabs.bottomAnchor.constraint(equalTo: apply.topAnchor, constant: -12),
            apply.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            apply.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            cancel.trailingAnchor.constraint(equalTo: apply.leadingAnchor, constant: -10),
            cancel.centerYAnchor.constraint(equalTo: apply.centerYAnchor),
        ])
        refreshCacheLabel()
    }

    private func tab(title: String, view: NSView) -> NSTabViewItem {
        let item = NSTabViewItem(identifier: title)
        item.label = title
        item.view = view
        return item
    }

    private func field(_ value: String) -> NSTextField {
        let field = NSTextField(string: value)
        field.alignment = .right
        field.widthAnchor.constraint(equalToConstant: 90).isActive = true
        return field
    }

    private func label(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.alignment = .right
        return label
    }

    private func buildGeneral() -> NSView {
        let view = NSView()
        let defaults = UserDefaults.standard
        holdField.stringValue = String(Int(defaults.object(forKey: "holdZoomPercent") as? Double ?? 200))
        zoomField.stringValue = String(Int(defaults.object(forKey: "zoomPercent") as? Double ?? 200))
        jumpField.stringValue = String(defaults.object(forKey: "shiftJump") as? Int ?? 10)
        prefetchField.stringValue = String(defaults.object(forKey: "prefetchWindow") as? Int ?? 8)
        panPopup.addItems(withTitles: ["Directed (drag toward what you want)", "Grab (photo follows cursor)"])
        panPopup.selectItem(at: (defaults.string(forKey: "panMode") ?? "directed") == "grab" ? 1 : 0)

        let grid = NSGridView(views: [
            [label("Hold-to-zoom (%):"), holdField],
            [label("Space / ⌘= zoom (%):"), zoomField],
            [label("Shift+scroll jump (files):"), jumpField],
            [label("Prefetch window:"), prefetchField],
            [label("Pan direction:"), panPopup],
            [label("Edit with (E):"), editorRow()],
        ])
        grid.rowSpacing = 12
        grid.columnSpacing = 14
        grid.translatesAutoresizingMaskIntoConstraints = false

        let note = NSTextField(wrappingLabelWithString:
            "Left button zooms instantly at the cursor; right button doubles the zoom while held. "
            + "Space toggles a sticky zoom that survives navigation; Esc fits, and quits when already fitted.")
        note.font = NSFont.systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        note.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(grid)
        view.addSubview(note)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: view.topAnchor, constant: 28),
            grid.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 28),
            grid.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24),
            note.topAnchor.constraint(equalTo: grid.bottomAnchor, constant: 20),
            note.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 28),
            note.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -28),
        ])
        return view
    }

    private func editorRow() -> NSView {
        editorButton.bezelStyle = .rounded
        editorButton.target = self
        editorButton.action = #selector(chooseEditor(_:))
        editorReset.bezelStyle = .rounded
        editorReset.target = self
        editorReset.action = #selector(resetEditor(_:))
        editorReset.toolTip = "Back to Adobe Photoshop"
        refreshEditorButton()
        let row = NSStackView(views: [editorButton, editorReset])
        row.orientation = .horizontal
        row.spacing = 8
        return row
    }

    private func refreshEditorButton() {
        let app = ExternalEditor.appURL
        editorButton.title = ExternalEditor.name(of: app) + "…"
        editorButton.image = app.map { ExternalEditor.icon(for: $0) }
        editorButton.imagePosition = .imageLeading
        editorReset.isHidden = UserDefaults.standard.string(forKey: ExternalEditor.defaultsKey) == nil
    }

    /// Takes effect at once (menu title included); no Save needed.
    @objc private func chooseEditor(_ sender: Any?) {
        ExternalEditor.chooseApp(attachedTo: window) { [weak self] app in
            ExternalEditor.set(app)
            self?.refreshEditorButton()
            self?.onChange()
        }
    }

    @objc private func resetEditor(_ sender: Any?) {
        ExternalEditor.set(nil)
        refreshEditorButton()
        onChange()
    }

    private func buildShortcuts() -> NSView {
        let view = NSView()
        let rowsHeight = CGFloat(25 * 30 + 20)
        let document = FlippedView(frame: NSRect(x: 0, y: 0, width: 500, height: rowsHeight))
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)

        let rows: [(String, String, String)] = [
            ("reject", "Reject", "x"),
            ("pending", "Pending", "p"),
            ("pick", "Pick", "s"),
            ("undo", "Undo", "cmd+z"),
            ("next", "Next image", "right"),
            ("previous", "Previous image", "left"),
            ("grid", "Toggle grid", "g"),
            ("histogram", "Histogram", "h"),
            ("clipping", "Clipping", "c"),
            ("compare", "Compare", "tab"),
            ("zoom_in", "Zoom in", "cmd+="),
            ("zoom_out", "Zoom out", "cmd+-"),
            ("toggle_zoom", "Toggle zoom", "space"),
            ("rename", "Rename file", "f2"),
            ("edit_with", "Edit with editor", "e"),
            ("open_with", "Open With menu", "shift+e"),
            ("toggle_sidebar", "Folders sidebar", "o"),
            ("rate0", "Clear rating", "0"),
            ("rate1", "Rate 1 star", "1"),
            ("rate2", "Rate 2 stars", "2"),
            ("rate3", "Rate 3 stars", "3"),
            ("rate4", "Rate 4 stars", "4"),
            ("rate5", "Rate 5 stars", "5"),
            ("open", "Open folder", "cmd+o"),
            ("export", "Export decisions", "cmd+e"),
        ]

        let heading = NSStackView()
        heading.orientation = .horizontal
        heading.spacing = 12
        let spacer = NSTextField(labelWithString: "")
        spacer.widthAnchor.constraint(equalToConstant: 130).isActive = true
        let primaryTitle = NSTextField(labelWithString: "Primary")
        primaryTitle.widthAnchor.constraint(equalToConstant: 104).isActive = true
        primaryTitle.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        primaryTitle.textColor = .secondaryLabelColor
        let alternateTitle = NSTextField(labelWithString: "Second (optional)")
        alternateTitle.widthAnchor.constraint(equalToConstant: 104).isActive = true
        alternateTitle.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        alternateTitle.textColor = .secondaryLabelColor
        heading.addArrangedSubview(spacer)
        heading.addArrangedSubview(primaryTitle)
        heading.addArrangedSubview(alternateTitle)
        stack.addArrangedSubview(heading)

        for (name, title, fallback) in rows {
            let row = NSStackView()
            row.orientation = .horizontal
            row.spacing = 12
            let label = NSTextField(labelWithString: title)
            label.widthAnchor.constraint(equalToConstant: 130).isActive = true
            label.alignment = .right
            let recorder = KeyRecorderView(binding: shortcutStore.keys[name] ?? fallback)
            recorder.widthAnchor.constraint(equalToConstant: 104).isActive = true
            recorder.heightAnchor.constraint(equalToConstant: 22).isActive = true
            recorder.onChange = { [weak self] binding in
                self?.shortcutStore.update(name, to: binding)
                self?.onChange()
            }
            let alternate = KeyRecorderView(binding: shortcutStore.secondaryBinding(name))
            alternate.widthAnchor.constraint(equalToConstant: 104).isActive = true
            alternate.heightAnchor.constraint(equalToConstant: 22).isActive = true
            alternate.placeholderWhenEmpty = "—"
            alternate.onChange = { [weak self] binding in
                self?.shortcutStore.updateSecondary(name, to: binding)
                self?.onChange()
            }
            row.addArrangedSubview(label)
            row.addArrangedSubview(recorder)
            row.addArrangedSubview(alternate)
            shortcutRows.append(recorder)
            stack.addArrangedSubview(row)
        }

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = document

        view.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.topAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 8),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -8),
        ])
        return view
    }

    private func buildCache() -> NSView {
        let view = NSView()
        cacheLabel.translatesAutoresizingMaskIntoConstraints = false
        cacheLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)

        let empty = NSButton(title: "Empty All Cache", target: self, action: #selector(emptyCache(_:)))
        empty.bezelStyle = .rounded

        let pruneRow = NSStackView()
        pruneRow.orientation = .horizontal
        pruneRow.spacing = 8
        let prune = NSButton(title: "Delete Unused", target: self, action: #selector(pruneCache(_:)))
        prune.bezelStyle = .rounded
        pruneField.alignment = .right
        pruneField.widthAnchor.constraint(equalToConstant: 50).isActive = true
        pruneRow.addArrangedSubview(pruneField)
        pruneRow.addArrangedSubview(NSTextField(labelWithString: "days old, then"))
        pruneRow.addArrangedSubview(prune)

        let note = NSTextField(wrappingLabelWithString:
            "Ratings live in this cache too — they are a within-the-week working aid, "
            + "not written into your photo folders. Deleting unused entries removes stale "
            + "thumbnails (automatic at every launch, 7 days) and old ratings.")
        note.font = NSFont.systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        note.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(cacheLabel)
        view.addSubview(empty)
        view.addSubview(pruneRow)
        view.addSubview(note)
        empty.translatesAutoresizingMaskIntoConstraints = false
        pruneRow.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            cacheLabel.topAnchor.constraint(equalTo: view.topAnchor, constant: 28),
            cacheLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 28),
            cacheLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -28),
            empty.topAnchor.constraint(equalTo: cacheLabel.bottomAnchor, constant: 18),
            empty.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 28),
            pruneRow.topAnchor.constraint(equalTo: empty.bottomAnchor, constant: 12),
            pruneRow.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 28),
            note.topAnchor.constraint(equalTo: pruneRow.bottomAnchor, constant: 22),
            note.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 28),
            note.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -28),
        ])
        return view
    }

    private var tabsView: NSTabView?
    private var shortcutRows: [KeyRecorderView] = []

    func selectTab(_ index: Int) {
        tabsView?.selectTabViewItem(at: index)
    }

    func triggerSave() {
        apply(nil)
    }

    func demoStartRecording() {
        selectTab(1)
        for row in shortcutRows.prefix(1) {
            row.beginRecording()
        }
    }

    private func refreshCacheLabel() {
        let memoryMB = Double(engine.cache.currentBytes) / 1_048_576
        let diskBytes = ImageStore.diskCache?.totalBytes ?? 0
        let diskCount = ImageStore.diskCache?.count ?? 0
        cacheLabel.stringValue = String(
            format: "Memory cache: %.0f MB of %.0f MB\nDisk cache: %d thumbnails, %.0f MB\nRatings stored: %d",
            memoryMB,
            Double(engine.cache.capacityBytes) / 1_048_576,
            diskCount,
            Double(diskBytes) / 1_048_576,
            engine.ratings.count
        )
    }

    // MARK: - Actions

    @objc private func apply(_ sender: Any?) {
        let defaults = UserDefaults.standard
        defaults.set(min(800, max(120, Double(holdField.stringValue) ?? 200)), forKey: "holdZoomPercent")
        defaults.set(min(800, max(120, Double(zoomField.stringValue) ?? 200)), forKey: "zoomPercent")
        defaults.set(min(50, max(2, Int(jumpField.stringValue) ?? 10)), forKey: "shiftJump")
        defaults.set(min(24, max(2, Int(prefetchField.stringValue) ?? 8)), forKey: "prefetchWindow")
        defaults.set(panPopup.indexOfSelectedItem == 1 ? "grab" : "directed", forKey: "panMode")
        onChange()
        refreshCacheLabel()
        Toast.show("Settings saved", near: window)
    }

    /// Esc or Cancel: throw away edits, keep what was last saved.
    @objc func cancel(_ sender: Any?) {
        window?.close()
    }

    override func cancelOperation(_ sender: Any?) {
        cancel(sender)
    }

    @objc private func emptyCache(_ sender: Any?) {
        _ = engine.emptyCaches()
        refreshCacheLabel()
    }

    @objc private func pruneCache(_ sender: Any?) {
        let days = min(365, max(1, Double(pruneField.stringValue) ?? 7))
        let result = engine.sweepCaches(olderThan: days)
        cacheLabel.stringValue = "Removed \(result.thumbnails) thumbnails and \(result.ratings) ratings"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.refreshCacheLabel() }
    }
}

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
