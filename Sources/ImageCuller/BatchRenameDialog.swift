import AppKit
import CullerCore

/// Modal batch-rename dialog: one prefix field, one suffix field, a live
/// preview and a validation line. Preview and validation both go through the
/// shared `BatchRename` rules, so what the dialog shows always matches what the
/// engine will do.
final class BatchRenameDialog: NSObject, NSTextFieldDelegate {
    static func run(
        window: NSWindow?,
        samples: [URL],
        count: Int,
        completion: @escaping (_ prefix: String, _ suffix: String) -> Void
    ) {
        let dialog = BatchRenameDialog(samples: samples, count: count, completion: completion)
        // The text-field delegate is the dialog itself; keep it alive until the
        // sheet has finished.
        activeDialog = dialog
        dialog.present(window: window)
    }

    private static var activeDialog: BatchRenameDialog?

    private let samples: [URL]
    private let count: Int
    private let completion: (String, String) -> Void

    private let alert = NSAlert()
    private let prefixField = NSTextField()
    private let suffixField = NSTextField()
    private let previewLabel = NSTextField(wrappingLabelWithString: "")
    private let errorLabel = NSTextField(labelWithString: "")
    private var renameButton: NSButton?

    private init(samples: [URL], count: Int, completion: @escaping (String, String) -> Void) {
        self.samples = samples
        self.count = count
        self.completion = completion
        super.init()
    }

    private func present(window: NSWindow?) {
        alert.messageText = "Rename \(count) Files"
        renameButton = alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        alert.accessoryView = buildAccessory()
        alert.window.initialFirstResponder = prefixField
        refresh()

        if let window {
            alert.beginSheetModal(for: window) { [weak self] response in
                guard let self else { return }
                Self.activeDialog = nil
                if response == .alertFirstButtonReturn {
                    self.completion(self.prefixField.stringValue, self.suffixField.stringValue)
                }
            }
            // The sheet can reset the first responder while it attaches; nudge
            // focus back to the prefix field once it is on screen.
            DispatchQueue.main.async { [weak self] in
                self?.alert.window.makeFirstResponder(self?.prefixField)
            }
        } else {
            let response = alert.runModal()
            Self.activeDialog = nil
            if response == .alertFirstButtonReturn {
                completion(prefixField.stringValue, suffixField.stringValue)
            }
        }
    }

    private func buildAccessory() -> NSView {
        let width: CGFloat = 460

        prefixField.placeholderString = "Text"
        prefixField.font = NSFont.systemFont(ofSize: 13)
        prefixField.delegate = self
        prefixField.frame = NSRect(x: 0, y: 88, width: 150, height: 24)

        let dash = NSTextField(labelWithString: "– original filename –")
        dash.textColor = .secondaryLabelColor
        dash.alignment = .center
        dash.font = NSFont.systemFont(ofSize: 12)
        dash.frame = NSRect(x: 158, y: 91, width: 144, height: 18)

        suffixField.placeholderString = "Text"
        suffixField.font = NSFont.systemFont(ofSize: 13)
        suffixField.delegate = self
        suffixField.frame = NSRect(x: 310, y: 88, width: 150, height: 24)

        previewLabel.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        previewLabel.textColor = .secondaryLabelColor
        previewLabel.maximumNumberOfLines = 4
        previewLabel.lineBreakMode = .byTruncatingTail
        previewLabel.frame = NSRect(x: 0, y: 26, width: width, height: 58)

        errorLabel.font = NSFont.systemFont(ofSize: 11)
        errorLabel.textColor = .systemRed
        errorLabel.lineBreakMode = .byTruncatingMiddle
        errorLabel.frame = NSRect(x: 0, y: 4, width: width, height: 16)

        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 114))
        container.addSubview(prefixField)
        container.addSubview(dash)
        container.addSubview(suffixField)
        container.addSubview(previewLabel)
        container.addSubview(errorLabel)
        return container
    }

    func controlTextDidChange(_ obj: Notification) {
        refresh()
    }

    private func refresh() {
        let prefix = prefixField.stringValue
        let suffix = suffixField.stringValue

        var lines: [String] = []
        for url in samples.prefix(3) {
            let old = url.lastPathComponent
            let new = BatchRename.targetName(for: url, prefix: prefix, suffix: suffix)
            lines.append("\(old)  →  \(new)")
        }
        if count > 3 {
            lines.append("…and \(count - 3) more")
        }
        previewLabel.stringValue = lines.joined(separator: "\n")

        if let message = BatchRename.validate(prefix: prefix, suffix: suffix) {
            errorLabel.stringValue = message
            renameButton?.isEnabled = false
        } else {
            errorLabel.stringValue = ""
            renameButton?.isEnabled = true
        }
    }
}
