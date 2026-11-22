import Foundation

/// What an import of OpenSSH hosts did, by alias.
public struct SSHConfigImportResult: Equatable, Sendable {
    /// Aliases added to the server list.
    public var added: [String]
    /// Aliases already in the list.
    public var existing: [String]
    /// Aliases not imported (unsupported proxy or invalid port).
    public var skipped: [String]

    public init(added: [String], existing: [String], skipped: [String]) {
        self.added = added
        self.existing = existing
        self.skipped = skipped
    }
}

extension ServerTree {
    /// Adds every new entry as an SFTP server into the root folder named `folderName`
    /// (created at the end of the roots only when something is added).
    /// An entry is already present when any SFTP server in the tree, or an earlier
    /// entry of the same import, has the same host (case-insensitive), port and user.
    public mutating func importSSHConfig(_ entries: [SSHConfigEntry], folderName: String) -> SSHConfigImportResult {
        func key(_ host: String, _ port: Int, _ user: String) -> String {
            "\(user)@\(host.lowercased()):\(port)"
        }
        var known = Set(allServers().filter { $0.server.proto == .sftp }
            .map { key($0.server.host, $0.server.port, $0.server.user) })
        var result = SSHConfigImportResult(added: [], existing: [], skipped: [])
        var folderID: UUID?
        var reused = false
        for case .folder(let f, _) in roots where f.name == folderName {
            folderID = f.id
            reused = true
            break
        }

        for entry in entries {
            if entry.unsupported != nil || entry.invalidPort != nil {
                result.skipped.append(entry.alias)
                continue
            }
            guard known.insert(key(entry.host, entry.port, entry.user)).inserted else {
                result.existing.append(entry.alias)
                continue
            }
            if folderID == nil { folderID = addFolder(name: folderName, parent: nil) }
            let auth: AuthKind = entry.identityFile.map { .keyFile(path: $0) } ?? .password
            addServer(Server(name: entry.alias, proto: .sftp, host: entry.host, port: entry.port,
                             user: entry.user, auth: auth), parent: folderID)
            result.added.append(entry.alias)
        }
        if reused, !result.added.isEmpty, let folderID { setExpanded(folderID, true) }
        return result
    }
}
