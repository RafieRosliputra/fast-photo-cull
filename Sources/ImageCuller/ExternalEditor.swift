import AppKit
import UniformTypeIdentifiers

/// E = edit in the default external editor (Photoshop unless changed in Settings).
/// Shift+E = Open With menu (all apps that open the file, plus "Other…").
enum ExternalEditor {
    static let defaultsKey = "editorAppPath"

    /// User choice if it still exists, otherwise Photoshop.
    static var appURL: URL? {
        if let path = UserDefaults.standard.string(forKey: defaultsKey),
           FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return photoshopURL
    }

    static var photoshopURL: URL? {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.adobe.Photoshop") {
            return url
        }
        // LaunchServices miss: look for /Applications/Adobe Photoshop <year>/Adobe Photoshop <year>.app
        let apps = URL(fileURLWithPath: "/Applications")
        let items = (try? FileManager.default.contentsOfDirectory(at: apps, includingPropertiesForKeys: nil)) ?? []
        for dir in items.sorted(by: { $0.lastPathComponent > $1.lastPathComponent })
        where dir.lastPathComponent.hasPrefix("Adobe Photoshop") {
            if dir.pathExtension == "app" { return dir }
            let inner = dir.appendingPathComponent(dir.lastPathComponent + ".app")
            if FileManager.default.fileExists(atPath: inner.path) { return inner }
        }
        return nil
    }

    static func name(of app: URL?) -> String {
        guard let app else { return "None" }
        return app.deletingPathExtension().lastPathComponent
    }

    static var appName: String { name(of: appURL) }

    static func set(_ app: URL?) {
        UserDefaults.standard.set(app?.path, forKey: defaultsKey)
    }

    static func chooseApp(attachedTo window: NSWindow?, completion: @escaping (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose an application"
        if let window {
            panel.beginSheetModal(for: window) { response in
                if response == .OK, let url = panel.url { completion(url) }
            }
        } else if panel.runModal() == .OK, let url = panel.url {
            completion(url)
        }
    }

    static func open(_ files: [URL], with app: URL) {
        guard !files.isEmpty else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open(files, withApplicationAt: app, configuration: configuration) { _, error in
            guard let error else { return }
            DispatchQueue.main.async { NSAlert(error: error).runModal() }
        }
    }

    /// Apps that can open `file`, default editor first, max 12.
    static func candidates(for file: URL) -> [URL] {
        var list = NSWorkspace.shared.urlsForApplications(toOpen: file)
        if let editor = appURL {
            list.removeAll { $0.standardizedFileURL == editor.standardizedFileURL }
            list.insert(editor, at: 0)
        }
        var seen = Set<String>()
        return list.filter { seen.insert($0.lastPathComponent).inserted }.prefix(12).map { $0 }
    }

    static func icon(for app: URL) -> NSImage {
        let image = NSWorkspace.shared.icon(forFile: app.path)
        image.size = NSSize(width: 16, height: 16)
        return image
    }
}
