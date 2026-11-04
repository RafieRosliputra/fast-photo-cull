import Foundation

/// Recent folders and pins for the left-edge sidebar.
///
/// History is capped at 30 and pruned of folders that no longer exist, so a
/// deleted or renamed event folder cannot rot in the list.
final class FolderStore {
    static let shared = FolderStore()

    private struct State: Codable {
        var history: [String] = []
        var pinned: [String] = []
    }

    private var state = State()
    private let fileManager = FileManager.default
    private let url: URL

    private init() {
        try? fileManager.createDirectory(at: AppPaths.supportDirectory, withIntermediateDirectories: true)
        url = AppPaths.supportDirectory.appendingPathComponent("folders.json")
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(State.self, from: data) {
            state = decoded
        }
        prune()
    }

    var history: [URL] { state.history.map { URL(fileURLWithPath: $0) } }
    var pinned: [URL] { state.pinned.map { URL(fileURLWithPath: $0) } }

    func isPinned(_ folder: URL) -> Bool {
        state.pinned.contains(folder.standardizedFileURL.path)
    }

    func record(_ folder: URL) {
        let path = folder.standardizedFileURL.path
        state.history.removeAll { $0 == path }
        state.history.insert(path, at: 0)
        if state.history.count > 30 { state.history.removeLast(state.history.count - 30) }
        prune()
        save()
    }

    func togglePin(_ folder: URL) {
        let path = folder.standardizedFileURL.path
        if let index = state.pinned.firstIndex(of: path) {
            state.pinned.remove(at: index)
        } else {
            state.pinned.insert(path, at: 0)
        }
        save()
    }

    func remove(_ folder: URL) {
        let path = folder.standardizedFileURL.path
        state.history.removeAll { $0 == path }
        state.pinned.removeAll { $0 == path }
        save()
    }

    /// Drops entries whose folder vanished.
    func prune() {
        let before = state.history.count + state.pinned.count
        state.history.removeAll { !fileManager.fileExists(atPath: $0) }
        state.pinned.removeAll { !fileManager.fileExists(atPath: $0) }
        if state.history.count + state.pinned.count != before { save() }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
