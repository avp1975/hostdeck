import Foundation
import Observation

/// A folder that was shown for a saved server.
public struct RecentFolder: Equatable, Sendable {
    public var serverID: UUID
    public var path: String
    public var time: Date

    public init(serverID: UUID, path: String, time: Date) {
        self.serverID = serverID
        self.path = path
        self.time = time
    }
}

/// The last folders shown for each saved server, kept in `UserDefaults`.
/// Only the server id, the path and the time are stored.
@MainActor @Observable public final class RecentFolders {
    static let key = "folders.recent"
    public static let perServerLimit = 10
    public static let totalLimit = 100

    @ObservationIgnored private let defaults: UserDefaults
    /// Newest first.
    private var entries: [RecentFolder]

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let raw = defaults.array(forKey: Self.key) as? [[String: Any]] ?? []
        entries = raw.compactMap { item in
            guard let id = (item["server"] as? String).flatMap(UUID.init(uuidString:)),
                  let path = item["path"] as? String, !path.isEmpty,
                  let time = item["time"] as? Double else { return nil }
            return RecentFolder(serverID: id, path: path, time: Date(timeIntervalSince1970: time))
        }
        .sorted { $0.time > $1.time }
    }

    public func record(serverID: UUID, path: String, at date: Date = Date()) {
        guard !path.isEmpty else { return }
        entries.removeAll { $0.serverID == serverID && $0.path == path }
        entries.append(RecentFolder(serverID: serverID, path: path, time: date))
        entries.sort { $0.time > $1.time }
        var kept = 0
        entries = entries.filter { entry in
            guard entry.serverID == serverID else { return true }
            kept += 1
            return kept <= Self.perServerLimit
        }
        if entries.count > Self.totalLimit { entries.removeLast(entries.count - Self.totalLimit) }
        save()
    }

    public func forget(serverID: UUID) {
        let before = entries.count
        entries.removeAll { $0.serverID == serverID }
        if entries.count != before { save() }
    }

    /// The newest folders of servers that still exist in `tree`.
    public func recent(in tree: ServerTree, limit: Int) -> [RecentFolder] {
        let ids = Set(tree.allServers().map(\.server.id))
        return Array(entries.filter { ids.contains($0.serverID) }.prefix(max(limit, 0)))
    }

    private func save() {
        defaults.set(entries.map { ["server": $0.serverID.uuidString, "path": $0.path, "time": $0.time.timeIntervalSince1970] as [String: Any] }, forKey: Self.key)
    }
}
