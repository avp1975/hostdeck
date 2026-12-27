import Foundation

/// The folder of this Mac and the skip text last used with a folder of a saved server, kept in `UserDefaults`.
/// Only the server id, the two folders, the text and the time are stored.
@MainActor public final class SyncPairs {
    static let key = "folders.synchronized"
    static let limit = 100

    private struct Entry {
        var serverID: UUID
        var folder: String
        var mac: String
        var skip: String
        var time: Date

        func isFor(_ serverID: UUID, _ folder: String) -> Bool {
            self.serverID == serverID && ExactText(self.folder) == ExactText(SyncPairs.plain(folder))
        }
    }

    private let defaults: UserDefaults
    /// Newest first.
    private var entries: [Entry]

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let raw = defaults.array(forKey: Self.key) ?? []
        entries = raw.compactMap { item in
            guard let item = item as? [String: Any],
                  let id = (item["server"] as? String).flatMap(UUID.init(uuidString:)),
                  let folder = item["folder"] as? String, let mac = item["mac"] as? String, RemotePath.isAbsolute(mac),
                  let skip = item["skip"] as? String, let time = item["time"] as? Double else { return nil }
            return Entry(serverID: id, folder: folder, mac: mac, skip: skip, time: Date(timeIntervalSince1970: time))
        }
        .sorted { $0.time > $1.time }
    }

    /// `skip` may be empty: then nothing is to be skipped. nil: nothing was used with this folder yet.
    public func pair(serverID: UUID, folder: String) -> (mac: String, skip: String)? {
        entries.first { $0.isFor(serverID, folder) }.map { ($0.mac, $0.skip) }
    }

    /// `mac` is a whole path, from "/" on; nothing else is kept.
    public func record(serverID: UUID, folder: String, mac: String, skip: String, at date: Date = Date()) {
        guard RemotePath.isAbsolute(mac) else { return }
        entries.removeAll { $0.isFor(serverID, folder) }
        entries.append(Entry(serverID: serverID, folder: Self.plain(folder), mac: mac, skip: skip, time: date))
        entries.sort { $0.time > $1.time }
        if entries.count > Self.limit { entries.removeLast(entries.count - Self.limit) }
        save()
    }

    public func forget(serverID: UUID) {
        let before = entries.count
        entries.removeAll { $0.serverID == serverID }
        if entries.count != before { save() }
    }

    /// Without slashes at the end.
    private nonisolated static func plain(_ folder: String) -> String {
        "/" + RemotePath.names(in: folder).joined(separator: "/")
    }

    private func save() {
        defaults.set(entries.map {
            ["server": $0.serverID.uuidString, "folder": $0.folder, "mac": $0.mac, "skip": $0.skip,
             "time": $0.time.timeIntervalSince1970] as [String: Any]
        }, forKey: Self.key)
    }
}
