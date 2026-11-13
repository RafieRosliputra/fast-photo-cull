import Foundation

/// Batch renaming rules shared by the engine and any future UI.
///
/// The new name is `[prefix "-"] + base + ["-" suffix] + "." + extension`,
/// where the dash is emitted only for a non-empty part and the extension is
/// kept exactly as it exists on disk (callers pass `url.pathExtension`, never
/// the lowercased `ImageFile.fileExtension`).
public enum BatchRename {
    /// Trims whitespace/newlines, strips leading and trailing `-`, then trims
    /// whitespace again so a part like `" - foo - "` becomes `"foo"`.
    public static func clean(_ part: String) -> String {
        var result = part.trimmingCharacters(in: .whitespacesAndNewlines)
        while result.hasPrefix("-") { result.removeFirst() }
        while result.hasSuffix("-") { result.removeLast() }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func newName(baseName: String, fileExtension: String, prefix: String, suffix: String) -> String {
        let p = clean(prefix)
        let s = clean(suffix)
        var name = baseName
        if !p.isEmpty { name = p + "-" + name }
        if !s.isEmpty { name = name + "-" + s }
        return name + "." + fileExtension
    }

    /// Full new filename for `url`. A cull marker (xx_ / pending_) stays at the
    /// very front so the reject/pending decision survives the rename:
    /// xx_IMG_1.jpg -> xx_abc-IMG_1-def.jpg.
    public static func targetName(for url: URL, prefix: String, suffix: String) -> String {
        let stem = url.deletingPathExtension().lastPathComponent
        let marker = RenameProtocol.knownPrefixes.first { stem.hasPrefix($0) } ?? ""
        return marker + newName(
            baseName: String(stem.dropFirst(marker.count)),
            fileExtension: url.pathExtension,
            prefix: prefix,
            suffix: suffix
        )
    }

    /// Returns an English error message, or nil when the parts are acceptable.
    public static func validate(prefix: String, suffix: String) -> String? {
        let p = clean(prefix)
        let s = clean(suffix)
        guard !p.isEmpty || !s.isEmpty else { return "Type text in at least one box." }
        if p.contains("/") || p.contains(":") || s.contains("/") || s.contains(":") {
            return "Names cannot contain / or :."
        }
        let extra = (p.isEmpty ? 0 : p.count + 1) + (s.isEmpty ? 0 : s.count + 1)
        if extra > 200 { return "Text is too long." }
        return nil
    }
}

/// One planned rename: which image, from where, to where.
public struct BatchRenamePlanItem {
    public let image: ImageFile
    public let from: URL
    public let to: URL
}

/// Pre-flight conflicts. Nothing touches disk before these are resolved.
public enum BatchRenameConflict: Error, LocalizedError {
    case exists(String)
    case duplicate(String)

    public var errorDescription: String? {
        switch self {
        case let .exists(name): "\"\(name)\" already exists in this folder. Nothing was renamed."
        case let .duplicate(name): "Two files would both become \"\(name)\". Nothing was renamed."
        }
    }
}
