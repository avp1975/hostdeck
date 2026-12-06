import Foundation
import Observation

/// The snippet library, kept in `snippets.json` (`{"version":1,"snippets":[…]}`) in a directory
/// and written as soon as it changes. Holds no secrets.
///
/// A file that cannot be read (damaged, or written by a newer version) is never overwritten: the
/// library starts empty, `loadFailed` is true, and every save is skipped for the life of the
/// store, so the original file stays as it was.
@MainActor @Observable
public final class SnippetStore {
    private struct FileContents: Codable {
        var version: Int
        var snippets: [Snippet]
    }
    private static let currentVersion = 1

    @ObservationIgnored private let fileURL: URL

    /// True when `snippets.json` exists but could not be used; nothing is saved then.
    public private(set) var loadFailed = false

    public var snippets: [Snippet] = [] {
        didSet { save() }
    }

    public init(directory: URL) {
        fileURL = directory.appending(path: "snippets.json", directoryHint: .notDirectory)
        guard let data = try? Data(contentsOf: fileURL) else {
            // Missing file: empty library. Any other read error is treated as unreadable.
            if FileManager.default.fileExists(atPath: fileURL.path) { loadFailed = true }
            return
        }
        if let file = try? JSONDecoder().decode(FileContents.self, from: data), file.version <= Self.currentVersion {
            snippets = file.snippets
        } else {
            loadFailed = true
        }
    }

    /// Snippets for a tab: those bound to this server first, then those for every server.
    /// Snippets bound only to other servers are left out; without a server only unbound ones show.
    public func snippets(for serverID: UUID?) -> [Snippet] {
        let unbound = snippets.filter(\.serverIDs.isEmpty)
        guard let serverID else { return unbound }
        return snippets.filter { $0.serverIDs.contains(serverID) } + unbound
    }

    /// Drops deleted servers from every binding; a snippet left with none becomes «all servers».
    public func forgetServers(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        var updated = snippets
        for index in updated.indices where !ids.isDisjoint(with: updated[index].serverIDs) {
            updated[index].serverIDs.removeAll { ids.contains($0) }
        }
        if updated != snippets { snippets = updated }
    }

    private func save() {
        guard !loadFailed else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(FileContents(version: Self.currentVersion, snippets: snippets)) else { return }
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }
}
