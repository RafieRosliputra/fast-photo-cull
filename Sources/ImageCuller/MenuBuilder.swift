import AppKit
import CullerCore

/// Builds the main menu.
///
/// The menu is the single source of truth for every command: toolbar items call
/// the *same* selectors, and each command exists here first. Key equivalents come
/// from `shortcuts.json`, so rebinding never touches the viewer.
enum MenuBuilder {
    static func install(target: MainWindowController, shortcuts: [String: String]) {
        let mainMenu = NSMenu()

        func binding(_ name: String, _ fallback: String) -> (String, NSEvent.ModifierFlags) {
            ShortcutConfig.keyEquivalent(shortcuts[name] ?? fallback)
        }

        // ---- Application ------------------------------------------------
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenuItem.submenu = appMenu
        appMenu.addItem(
            withTitle: "About ImageCuller",
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""
        )
        let setDefault = appMenu.addItem(
            withTitle: "Set as Default for JPG & WebP",
            action: #selector(MainWindowController.setAsDefaultViewer(_:)),
            keyEquivalent: ""
        )
        setDefault.target = target
        appMenu.addItem(.separator())
        let preferences = appMenu.addItem(
            withTitle: "Settings…",
            action: #selector(MainWindowController.showPreferences(_:)),
            keyEquivalent: ","
        )
        preferences.target = target
        appMenu.addItem(.separator())
        let servicesItem = appMenu.addItem(withTitle: "Services", action: nil, keyEquivalent: "")
        servicesItem.submenu = NSMenu()
        NSApp.servicesMenu = servicesItem.submenu
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "Hide ImageCuller",
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        ).keyEquivalentModifierMask = [.command]
        appMenu.addItem(
            withTitle: "Quit ImageCuller",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        ).keyEquivalentModifierMask = [.command]

        // ---- File -------------------------------------------------------
        let fileMenuItem = NSMenuItem()
        mainMenu.addItem(fileMenuItem)
        let fileMenu = NSMenu(title: "File")
        fileMenuItem.submenu = fileMenu
        add(to: fileMenu, title: "Open Folder…", action: #selector(MainWindowController.openFolder(_:)),
            binding: binding("open", "cmd+o"), target: target)
        add(to: fileMenu, title: "Reload Folder", action: #selector(MainWindowController.reloadFolder(_:)),
            binding: ("r", [.command, .shift]), target: target)
        fileMenu.addItem(.separator())
        add(to: fileMenu, title: "Export Decisions…", action: #selector(MainWindowController.exportDecisions(_:)),
            binding: binding("export", "cmd+e"), target: target)
        add(to: fileMenu, title: "Rename…", action: #selector(MainWindowController.renameCurrent(_:)),
            binding: binding("rename", "f2"), target: target)
        add(to: fileMenu, title: "Batch Rename…", action: #selector(MainWindowController.batchRename(_:)),
            binding: ("", []), target: target)
        add(to: fileMenu, title: "Edit with \(ExternalEditor.appName)",
            action: #selector(MainWindowController.editWithDefaultEditor(_:)),
            binding: binding("edit_with", "e"), target: target)
        add(to: fileMenu, title: "Open With…", action: #selector(MainWindowController.showOpenWithMenu(_:)),
            binding: binding("open_with", "shift+e"), target: target)
        add(to: fileMenu, title: "Reveal in Finder", action: #selector(MainWindowController.revealInFinder(_:)),
            binding: ("r", [.command]), target: target)
        fileMenu.addItem(.separator())
        add(to: fileMenu, title: "Close Folder", action: #selector(MainWindowController.closeFolder(_:)),
            binding: ("w", [.command, .shift]), target: target)

        // ---- Edit -------------------------------------------------------
        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "Edit")
        editMenuItem.submenu = editMenu
        add(to: editMenu, title: "Undo Cull", action: #selector(MainWindowController.undoCull(_:)),
            binding: binding("undo", "cmd+z"), target: target)

        // ---- Culling ----------------------------------------------------
        let cullMenuItem = NSMenuItem()
        mainMenu.addItem(cullMenuItem)
        let cullMenu = NSMenu(title: "Culling")
        cullMenuItem.submenu = cullMenu
        add(to: cullMenu, title: "Pick", action: #selector(MainWindowController.pickAction(_:)),
            binding: binding("pick", "s"), target: target)
        add(to: cullMenu, title: "Pending", action: #selector(MainWindowController.pendingAction(_:)),
            binding: binding("pending", "p"), target: target)
        add(to: cullMenu, title: "Reject", action: #selector(MainWindowController.rejectAction(_:)),
            binding: binding("reject", "x"), target: target)
        cullMenu.addItem(.separator())
        let ratingItem = NSMenuItem(title: "Rating", action: nil, keyEquivalent: "")
        let ratingMenu = NSMenu()
        let ratingBindings: [(String, Selector, String)] = [
            ("rate1", #selector(MainWindowController.rateOne(_:)), "1"),
            ("rate2", #selector(MainWindowController.rateTwo(_:)), "2"),
            ("rate3", #selector(MainWindowController.rateThree(_:)), "3"),
            ("rate4", #selector(MainWindowController.rateFour(_:)), "4"),
            ("rate5", #selector(MainWindowController.rateFive(_:)), "5"),
        ]
        for (name, action, fallback) in ratingBindings {
            add(to: ratingMenu, title: "★ \(name.suffix(1))", action: action,
                binding: binding(name, fallback), target: target)
        }
        add(to: ratingMenu, title: "Clear Rating", action: #selector(MainWindowController.rateFromMenu(_:)),
            binding: binding("rate0", "0"), target: target)
        ratingItem.submenu = ratingMenu
        cullMenu.addItem(ratingItem)
        cullMenu.addItem(.separator())
        add(to: cullMenu, title: "Next Image", action: #selector(MainWindowController.nextImage(_:)),
            binding: binding("next", "right"), target: target)
        add(to: cullMenu, title: "Previous Image", action: #selector(MainWindowController.previousImage(_:)),
            binding: binding("previous", "left"), target: target)

        // ---- View -------------------------------------------------------
        let viewMenuItem = NSMenuItem()
        mainMenu.addItem(viewMenuItem)
        let viewMenu = NSMenu(title: "View")
        viewMenuItem.submenu = viewMenu
        add(to: viewMenu, title: "Toggle Grid", action: #selector(MainWindowController.toggleGrid(_:)),
            binding: binding("grid", "g"), target: target)

        let filterItem = NSMenuItem(title: "Filter by Rating", action: nil, keyEquivalent: "")
        filterItem.submenu = ratingFilterMenu(target: target)
        viewMenu.addItem(filterItem)
        viewMenu.addItem(.separator())
        add(to: viewMenu, title: "Histogram", action: #selector(MainWindowController.toggleHistogram(_:)),
            binding: binding("histogram", "h"), target: target)
        add(to: viewMenu, title: "Clipping Warning", action: #selector(MainWindowController.toggleClipping(_:)),
            binding: binding("clipping", "c"), target: target)
        add(to: viewMenu, title: "Compare", action: #selector(MainWindowController.toggleCompare(_:)),
            binding: binding("compare", "tab"), target: target)
        viewMenu.addItem(.separator())
        add(to: viewMenu, title: "Fullscreen", action: #selector(MainWindowController.toggleFullscreen(_:)),
            binding: binding("toggle_fullscreen", "f"), target: target)
        add(to: viewMenu, title: "Include Subfolders", action: #selector(MainWindowController.toggleSubfolders(_:)),
            binding: ("", []), target: target)
        add(to: viewMenu, title: "Pin Current Folder", action: #selector(MainWindowController.pinCurrentFolder(_:)),
            binding: binding("pin_folder", "cmd+d"), target: target)
        add(to: viewMenu, title: "Folders Sidebar", action: #selector(MainWindowController.toggleSidebar(_:)),
            binding: binding("toggle_sidebar", "o"), target: target)
        viewMenu.addItem(.separator())
        add(to: viewMenu, title: "Zoom In", action: #selector(MainWindowController.zoomIn(_:)),
            binding: binding("zoom_in", "cmd+="), target: target)
        add(to: viewMenu, title: "Zoom Out", action: #selector(MainWindowController.zoomOut(_:)),
            binding: binding("zoom_out", "cmd+-"), target: target)
        add(to: viewMenu, title: "Toggle Zoom", action: #selector(MainWindowController.toggleZoom(_:)),
            binding: binding("toggle_zoom", "space"), target: target)
        add(to: viewMenu, title: "Fit / Close", action: #selector(MainWindowController.escapePressed(_:)),
            binding: ("escape", []), target: target)
        viewMenu.addItem(.separator())
        add(to: viewMenu, title: "Empty Cache", action: #selector(MainWindowController.emptyCache(_:)),
            binding: ("", []), target: target)
        viewMenu.addItem(.separator())
        add(to: viewMenu, title: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)),
            binding: ("f", [.command, .control]), target: nil)

        // ---- Window -----------------------------------------------------
        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenuItem.submenu = windowMenu
        windowMenu.addItem(
            withTitle: "Minimize",
            action: #selector(NSWindow.performMiniaturize(_:)),
            keyEquivalent: "m"
        ).keyEquivalentModifierMask = [.command]
        windowMenu.addItem(
            withTitle: "Zoom",
            action: #selector(NSWindow.performZoom(_:)),
            keyEquivalent: ""
        )
        NSApp.windowsMenu = windowMenu

        // ---- Help -------------------------------------------------------
        let helpMenuItem = NSMenuItem()
        mainMenu.addItem(helpMenuItem)
        let helpMenu = NSMenu(title: "Help")
        helpMenuItem.submenu = helpMenu
        helpMenu.addItem(
            withTitle: "ImageCuller Help",
            action: #selector(MainWindowController.showHelp(_:)),
            keyEquivalent: "?"
        ).target = target

        installAlternates(in: mainMenu, shortcuts: shortcuts)
        NSApp.mainMenu = mainMenu
    }

    /// Every configurable command gets a hidden twin carrying the optional
    /// second shortcut. Hidden menu items still match key equivalents once
    /// `allowsKeyEquivalentWhenHidden` is set, which is the only supported way
    /// to bind two combinations to one action.
    private static func installAlternates(in menu: NSMenu, shortcuts: [String: String]) {
        let names: [Selector: String] = [
            #selector(MainWindowController.rejectAction(_:)): "reject",
            #selector(MainWindowController.pendingAction(_:)): "pending",
            #selector(MainWindowController.pickAction(_:)): "pick",
            #selector(MainWindowController.undoCull(_:)): "undo",
            #selector(MainWindowController.nextImage(_:)): "next",
            #selector(MainWindowController.previousImage(_:)): "previous",
            #selector(MainWindowController.toggleGrid(_:)): "grid",
            #selector(MainWindowController.toggleHistogram(_:)): "histogram",
            #selector(MainWindowController.toggleClipping(_:)): "clipping",
            #selector(MainWindowController.toggleCompare(_:)): "compare",
            #selector(MainWindowController.zoomIn(_:)): "zoom_in",
            #selector(MainWindowController.zoomOut(_:)): "zoom_out",
            #selector(MainWindowController.toggleZoom(_:)): "toggle_zoom",
            #selector(MainWindowController.toggleFullscreen(_:)): "toggle_fullscreen",
            #selector(MainWindowController.toggleSidebar(_:)): "toggle_sidebar",
            #selector(MainWindowController.renameCurrent(_:)): "rename",
        ]
        let snapshot = menu.items
        for item in snapshot {
            if let submenu = item.submenu {
                installAlternates(in: submenu, shortcuts: shortcuts)
            }
            guard let action = item.action, let name = names[action],
                  let alternate = shortcuts["\(name)_2"], !alternate.isEmpty
            else { continue }
            let (key, modifiers) = ShortcutConfig.keyEquivalent(alternate)
            guard !key.isEmpty else { continue }
            let twin = NSMenuItem(title: item.title, action: action, keyEquivalent: key)
            twin.keyEquivalentModifierMask = modifiers
            twin.target = item.target
            twin.isHidden = true
            twin.allowsKeyEquivalentWhenHidden = true
            menu.addItem(twin)
        }
    }

    /// Lightroom-style star filter: an operator row for ≥, = and ≤.
    static func ratingFilterMenu(target: MainWindowController) -> NSMenu {
        let menu = NSMenu()
        let all = NSMenuItem(
            title: "All",
            action: #selector(MainWindowController.setFilterFromMenu(_:)),
            keyEquivalent: ""
        )
        all.tag = 0
        all.target = target
        menu.addItem(all)

        for mode in RatingFilterMode.allCases {
            menu.addItem(.separator())
            for stars in 1...5 {
                let item = NSMenuItem(
                    title: "\(mode.symbol) " + String(repeating: "★", count: stars),
                    action: #selector(MainWindowController.setFilterFromMenu(_:)),
                    keyEquivalent: ""
                )
                item.tag = MainWindowController.filterTag(mode: mode, value: stars)
                item.target = target
                menu.addItem(item)
            }
        }
        return menu
    }

    @discardableResult
    private static func add(
        to menu: NSMenu,
        title: String,
        action: Selector,
        binding: (String, NSEvent.ModifierFlags),
        target: AnyObject?
    ) -> NSMenuItem {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: binding.0)
        item.keyEquivalentModifierMask = binding.1
        if let target { item.target = target }
        return item
    }
}
