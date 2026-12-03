import AppKit
import CullerCore

/// `config/shortcuts.json` backed key map with hot reload.
///
/// The menu is rebuilt — not just patched — when the file changes, because key
/// equivalents live on `NSMenuItem` and are matched against the main menu at
/// event time. Rebinding one key therefore means reinstalling the menu, which is
/// cheap (a few dozen objects) and keeps the menu as the single source of truth.
final class ShortcutConfig {
    /// One instance shared by the menu builder, the settings window and the watcher.
    static let shared = ShortcutConfig()

    static let defaults: [String: String] = [
        "reject": "x",
        "pending": "p",
        "pick": "s",
        "undo": "cmd+z",
        "histogram": "h",
        "clipping": "c",
        "compare": "tab",
        "grid": "g",
        "export": "cmd+e",
        "open": "cmd+o",
        "next": "right",
        "previous": "left",
        "zoom_in": "cmd+=",
        "zoom_out": "cmd+-",
        "toggle_zoom": "space",
        "rename": "f2",
        "edit_with": "e",
        "open_with": "shift+e",
        "toggle_sidebar": "o",
        "toggle_fullscreen": "f",
        "pin_folder": "cmd+d",
        "rate0": "0",
        "rate1": "1",
        "rate2": "2",
        "rate3": "3",
        "rate4": "4",
        "rate5": "5",
    ]

    private(set) var keys: [String: String] = ShortcutConfig.defaults
    /// Optional second binding per action, empty by default. Stored as `<name>_2`.
    private(set) var secondary: [String: String] = [:]
    private var watcher: DispatchSourceFileSystemObject?
    private var descriptor: Int32 = -1
    private var onChange: (() -> Void)?

    init() {
        seedIfNeeded()
        load()
    }

    deinit {
        watcher?.cancel()
        if descriptor >= 0 { close(descriptor) }
    }

    private func seedIfNeeded() {
        let url = AppPaths.shortcutsURL
        try? FileManager.default.createDirectory(
            at: AppPaths.supportDirectory,
            withIntermediateDirectories: true
        )
        if !FileManager.default.fileExists(atPath: url.path) {
            let payload = ["_comment": "key map for ImageCuller; use cmd+, none for letters"]
                .merging(Self.defaults) { $1 }
            if let data = try? JSONSerialization.data(
                withJSONObject: payload,
                options: [.prettyPrinted, .sortedKeys]
            ) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: AppPaths.shortcutsURL),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            keys = Self.defaults
            return
        }
        var merged = Self.defaults
        var secondaries: [String: String] = [:]
        for (key, value) in raw where key != "_comment" && !value.isEmpty {
            if key.hasSuffix("_2") {
                secondaries[String(key.dropLast(2))] = value
            } else {
                merged[key] = value
            }
        }
        keys = merged
        secondary = secondaries
        FileHandle.standardError.write(
            Data("shortcuts: loaded \(keys["reject"] ?? "?")/\(keys["pending"] ?? "?")/\(keys["pick"] ?? "?")\n".utf8)
        )
    }

    func startWatching(onChange: @escaping () -> Void) {
        self.onChange = onChange
        descriptor = open(AppPaths.shortcutsURL.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .rename, .delete],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.load()
            FileHandle.standardError.write(Data("shortcuts: hot reload\n".utf8))
            self.onChange?()
        }
        source.resume()
        watcher = source
    }

    static func keyEquivalent(_ raw: String) -> (key: String, modifiers: NSEvent.ModifierFlags) {
        var tokens = raw.split(separator: "+").map(String.init)
        guard let last = tokens.popLast() else { return ("", []) }
        var modifiers: NSEvent.ModifierFlags = []
        for token in tokens {
            switch token.lowercased() {
            case "cmd", "command": modifiers.insert(.command)
            case "shift": modifiers.insert(.shift)
            case "opt", "option", "alt": modifiers.insert(.option)
            case "ctrl", "control": modifiers.insert(.control)
            default: break
            }
        }
        switch last.lowercased() {
        case "tab": return ("\t", modifiers)
        case "space": return (" ", modifiers)
        case "escape": return ("\u{1b}", modifiers)
        case "f2": return (String(UnicodeScalar(NSF2FunctionKey)!), modifiers)
        case "down": return (String(UnicodeScalar(NSDownArrowFunctionKey)!), modifiers)
        case "up": return (String(UnicodeScalar(NSUpArrowFunctionKey)!), modifiers)
        case "left": return (String(UnicodeScalar(NSLeftArrowFunctionKey)!), modifiers)
        case "right": return (String(UnicodeScalar(NSRightArrowFunctionKey)!), modifiers)
        default: return (last.lowercased(), modifiers)
        }
    }

    /// Persists one rebinding; the file watcher then reloads and rebuilds the menu.
    func update(_ name: String, to binding: String) {
        keys[name] = binding
        persist()
    }

    func updateSecondary(_ name: String, to binding: String) {
        if binding.isEmpty {
            secondary.removeValue(forKey: name)
        } else {
            secondary[name] = binding
        }
        persist()
    }

    func secondaryBinding(_ name: String) -> String { secondary[name] ?? "" }

    func persist() {
        var payload: [String: String] = ["_comment": "key map for ImageCuller; cmd+/shift+ prefixes; <name>_2 = optional second binding"]
        for (key, value) in keys { payload[key] = value }
        for (name, value) in secondary where !value.isEmpty { payload["\(name)_2"] = value }
        guard let data = try? JSONSerialization.data(
            withJSONObject: payload,
            options: [.prettyPrinted, .sortedKeys]
        ) else { return }
        try? data.write(to: AppPaths.shortcutsURL, options: .atomic)
    }
}
