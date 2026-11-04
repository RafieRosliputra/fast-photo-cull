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
        var succeeded = true
        for type in types {
            do {
                try NSWorkspace.shared.setDefaultApplication(at: appURL, toOpen: type)
            } catch {
                succeeded = false
            }
        }
        return succeeded
    }

    static func isDefault(for type: UTType) -> Bool {
        guard let handler = NSWorkspace.shared.urlForApplication(toOpen: type) else { return false }
        return handler.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL
    }
}
