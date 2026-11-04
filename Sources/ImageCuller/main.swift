import AppKit
import CullerCore

// Entry point. `main.swift` keeps top-level code, which is why this target has
// no `@main` type: with SwiftPM a `main.swift` and an `@main` attribute cannot
// coexist.
let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.regular)
application.run()
