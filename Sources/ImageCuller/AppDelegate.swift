import AppKit
import CullerCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var windowController: MainWindowController?
    private let shortcuts = ShortcutConfig.shared
    /// URLs that arrived before the window existed.
    private var pendingOpen: [URL] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        // L2 thumbnail cache: installed before anything can decode, then swept so
        // a folder reopened after a week starts clean.
        if ImageStore.diskCache == nil {
            ImageStore.diskCache = DiskThumbnailCache(root: DiskThumbnailCache.defaultRoot())
        }
        ImageStore.diskCache?.sweep(olderThan: 7)

        let controller = MainWindowController()
        windowController = controller
        MenuBuilder.install(target: controller, shortcuts: shortcuts.keys)
        shortcuts.startWatching { [weak self] in
            guard let self, let controller = self.windowController else { return }
            MenuBuilder.install(target: controller, shortcuts: self.shortcuts.keys)
            controller.refreshMenuState()
        }
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        controller.sweepStaleCacheAtLaunch()

        let arguments = CommandLine.arguments
        if let flagIndex = arguments.firstIndex(of: "--folder"), arguments.count > flagIndex + 1 {
            controller.openFolder(url: URL(fileURLWithPath: arguments[flagIndex + 1]), showErrors: false)
        } else if let path = UserDefaults.standard.string(forKey: "lastFolder") {
            controller.openFolder(url: URL(fileURLWithPath: path), showErrors: false)
        }
        scheduleDemoHooks(arguments: arguments, controller: controller)

        if !pendingOpen.isEmpty {
            applyOpen(pendingOpen, to: controller)
            pendingOpen.removeAll()
        }
    }

    /// Purely for verification runs: lets the real viewer code path be driven
    /// without synthetic CGEvents (which need Accessibility approval).
    private func scheduleDemoHooks(arguments: [String], controller: MainWindowController) {
        if arguments.contains("--demo-zoom") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { controller.demoZoom() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) { controller.demoEndZoom() }
        }
        if arguments.contains("--demo-cull") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { controller.rejectAction(nil) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) { controller.undoCull(nil) }
        }
        if arguments.contains("--demo-grid") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { controller.toggleGrid(nil) }
        }
        if arguments.contains("--demo-analyze") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                controller.toggleHistogram(nil)
            }
        }
        if arguments.contains("--demo-settings") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { controller.demoShowSettings() }
        }
        if arguments.contains("--demo-sidebar") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { controller.demoShowSidebar() }
        }
        if arguments.contains("--demo-rate") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { controller.demoRate(4) }
        }
        if arguments.contains("--demo-sticky-zoom") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { controller.demoToggleZoom() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) { controller.nextImage(nil) }
        }
        if arguments.contains("--demo-record-key") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { controller.demoRecordKey() }
        }
        if arguments.contains("--demo-shortcuts") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { controller.demoShowShortcutTab() }
        }
        if arguments.contains("--demo-set-default") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { controller.setAsDefaultViewer(nil) }
        }
        if arguments.contains("--demo-escape-grid") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { controller.demoSendEscapeToGrid() }
        }
        if arguments.contains("--demo-edge-end") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { controller.demoEdge(true) }
        }
        if arguments.contains("--demo-edge-start") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { controller.demoEdge(false) }
        }
        if arguments.contains("--demo-save-toast") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { controller.demoShowSettings() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { controller.demoSaveSettings() }
        }
        if arguments.contains("--demo-fullscreen") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { controller.demoFullscreen() }
        }
        if arguments.contains("--demo-toolbar") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { controller.demoToolbarDump() }
        }
        if arguments.contains("--demo-ratings") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { controller.demoSeedRatings() }
        }
        if arguments.contains("--demo-ratings-grid") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { controller.demoSeedRatings() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) { controller.demoShowGrid() }
        }
        if arguments.contains("--demo-filter") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { controller.demoSeedRatings() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) { controller.demoShowGrid() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) {
                controller.demoApplyFilter(.atLeast, 3)
            }
        }
        if arguments.contains("--demo-sticky-nav") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { controller.demoStickyNav() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) { controller.nextImage(nil) }
        }
        if arguments.contains("--demo-strip") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { controller.demoFilmstrip() }
        }
        if arguments.contains("--demo-scroll") {
            for step in 1...6 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 + Double(step) * 0.7) {
                    controller.nextImage(nil)
                }
            }
        }
    }

    /// Finder double-click, or dropping a file/folder on the Dock icon.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let first = urls.first else { return }
        if let controller = windowController {
            applyOpen([first] + urls.dropFirst(), to: controller)
        } else {
            pendingOpen = urls
        }
    }

    private func applyOpen(_ urls: [URL], to controller: MainWindowController) {
        guard let first = urls.first else { return }
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: first.path, isDirectory: &isDirectory)
        guard exists else { return }
        // A file dropped on the icon opens its folder and goes fullscreen on
        // that file; a folder just opens.
        controller.openExternal(first, fullscreen: !isDirectory.boolValue)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }
}
