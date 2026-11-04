import AppKit
import CullerCore
import UniformTypeIdentifiers

/// Makes ImageCuller the default app for JPEG and WebP.
///
/// Finder's "Always Open With" only sticks when the bundle declares itself with
/// `LSHandlerRank` Default; with Alternate, LaunchServices keeps Preview. This
/// routine does the same thing programmatically so it works even if the user
/// already clicked the wrong thing.
enum DefaultHandler {
    static let types: [UTType] = [.jpeg, .webP]

    @discardableResult
    static func setAsDefault() -> Bool {
        let appURL = Bundle.main.bundleURL
        guard appURL.pathExtension == "app" else { return false }
        for type in types {
            NSWorkspace.shared.setDefaultApplication(at: appURL, toOpen: type)
        }
        // Trust the system's answer over the call's, which silently no-ops when
        // LaunchServices is holding a stale bundle record.
        return types.allSatisfy { isDefault(for: $0) }
    }

    static func isDefault(for type: UTType) -> Bool {
        guard let handler = NSWorkspace.shared.urlForApplication(toOpen: type) else { return false }
        return handler.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL
    }
}
