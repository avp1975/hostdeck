import Foundation

/// What an import of OpenSSH hosts did, by alias.
public struct SSHConfigImportResult: Equatable, Sendable {
    /// Aliases added to the server list.
    public var added: [String]
    /// Aliases already in the list.
    public var existing: [String]
    /// Aliases not imported (unsupported proxy command, invalid port, or a jump server that
    /// cannot be used).
    public var skipped: [String]
    /// The `IdentityAgent` of an added host that is not the agent chosen in Settings; nil when none.
    public var differentAgentPath: String?

    public init(added: [String], existing: [String], skipped: [String], differentAgentPath: String? = nil) {
        self.added = added
        self.existing = existing
        self.skipped = skipped
        self.differentAgentPath = differentAgentPath
    }

    /// A line for the import summary when some added host names another agent than the chosen one.
    public var differentAgentNote: String? {
        differentAgentPath.map {
            loc("Some hosts use a different SSH agent (\($0)). Choose it in Settings → SSH.")
        }
    }
}

extension ServerTree {
    /// Adds every new entry as an SFTP server into the root folder named `folderName`
    /// (created at the end of the roots only when something is added).
    /// An entry is already present when any SFTP server in the tree, or an earlier
    /// entry of the same import, has the same host (case-insensitive), port and user.
    /// Servers already in the tree are never changed: only new ones get an agent sign-in or a jump server.
    ///
    /// - Parameters:
    ///   - agentSocketPath: the agent chosen in Settings; an `IdentityAgent` naming another socket is
    ///     reported in the result (`none` and `SSH_AUTH_SOCK` never differ).
    ///   - files: where `IdentityFile` keys and their `.pub` files are looked up.
    public mutating func importSSHConfig(_ entries: [SSHConfigEntry], folderName: String,
                                         agentSocketPath: String? = nil,
                                         files: SSHConfigFiles = .live) -> SSHConfigImportResult {
        var skipped: Set<Int> = []
        var plan = SSHConfigImportPlan(entries: entries, tree: self, files: files, skipped: skipped)
        // A skipped entry can be what another entry jumps through, so plan again until none is added.
        while !plan.newlySkipped.isEmpty {
            skipped.formUnion(plan.newlySkipped)
            plan = SSHConfigImportPlan(entries: entries, tree: self, files: files, skipped: skipped)
        }

        var result = SSHConfigImportResult(added: plan.added, existing: plan.existing, skipped: plan.skipped)
        for index in plan.addedIndices {
            guard let agent = entries[index].identityAgent, !["none", "SSH_AUTH_SOCK"].contains(agent),
                  agent != agentSocketPath else { continue }
            result.differentAgentPath = agent
            break
        }
        guard !plan.servers.isEmpty else { return result }

        var folderID: UUID?
        var reused = false
        for case .folder(let f, _) in roots where f.name == folderName {
            folderID = f.id
            reused = true
            break
        }
        if folderID == nil { folderID = addFolder(name: folderName, parent: nil) }
        for server in plan.servers { addServer(server, parent: folderID) }
        if reused, let folderID { setExpanded(folderID, true) }
        return result
    }
}

/// The servers one pass over the entries would add, with their sign-in and jump servers.
private struct SSHConfigImportPlan {
    var servers: [Server] = []
    var added: [String] = []
    var existing: [String] = []
    var skipped: [String] = []
    /// Indices (into the entries) of the entries that became servers.
    var addedIndices: [Int] = []
    /// Entries that turned out not to be importable only now (their jump server is unusable).
    var newlySkipped: Set<Int> = []

    private let entries: [SSHConfigEntry]
    private let tree: ServerTree
    private var idByKey: [String: UUID] = [:]
    private var serverIndex: [UUID: Int] = [:]
    /// The server each importable entry stands for (new or already saved).
    private var serverOfEntry: [Int: UUID] = [:]

    init(entries: [SSHConfigEntry], tree: ServerTree, files: SSHConfigFiles, skipped skip: Set<Int>) {
        self.entries = entries
        self.tree = tree
        for server in tree.allServers().map(\.server) where server.proto == .sftp {
            idByKey[Self.key(server.host, server.port, server.user)] = server.id
        }

        for (index, entry) in entries.enumerated() {
            if entry.unsupported != nil || entry.invalidPort != nil || skip.contains(index) {
                skipped.append(entry.alias)
                continue
            }
            let key = Self.key(entry.host, entry.port, entry.user)
            if let id = idByKey[key] {
                existing.append(entry.alias)
                serverOfEntry[index] = id
                continue
            }
            let server = Server(name: entry.alias, proto: .sftp, host: entry.host, port: entry.port,
                                user: entry.user, auth: Self.auth(for: entry, files: files))
            append(server)
            idByKey[key] = server.id
            serverOfEntry[index] = server.id
            added.append(entry.alias)
            addedIndices.append(index)
        }

        // Each new entry's own jump server first, so the links between jump servers see them.
        var chains: [Int: [UUID]] = [:]
        for index in addedIndices where !entries[index].proxyJump.isEmpty {
            guard let chain = resolve(entries[index].proxyJump, before: serverOfEntry[index]!) else {
                newlySkipped.insert(index)
                continue
            }
            chains[index] = chain
            servers[serverIndex[serverOfEntry[index]!]!].jumpServerID = chain.last
        }
        // `a,b`: the target goes through `b`, and `b` through `a`.
        for index in addedIndices.sorted() where chains[index] != nil && !newlySkipped.contains(index) {
            let chain = chains[index]!
            let links = (1..<chain.count).map { (server: chain[$0], through: chain[$0 - 1]) }
            let conflict = links.contains { link in
                if let current = jump(of: link.server) { return current != link.through }
                return false
            }
            if conflict {
                newlySkipped.insert(index)
                continue
            }
            for link in links { setJump(of: link.server, to: link.through) }
        }
        // Loops and chains that are too long.
        if newlySkipped.isEmpty {
            for index in addedIndices {
                let id = serverOfEntry[index]!
                let target = servers[serverIndex[id]!]
                if (try? JumpChain.resolve(target, lookup: lookup)) == nil { newlySkipped.insert(index) }
            }
        }
    }

    private static func key(_ host: String, _ port: Int, _ user: String) -> String {
        "\(user)@\(host.lowercased()):\(port)"
    }

    private mutating func append(_ server: Server, at position: Int? = nil) {
        if let position {
            servers.insert(server, at: position)
            serverIndex = Dictionary(uniqueKeysWithValues: servers.enumerated().map { ($1.id, $0) })
        } else {
            servers.append(server)
            serverIndex[server.id] = servers.count - 1
        }
    }

    private func lookup(_ id: UUID) -> Server? {
        serverIndex[id].map { servers[$0] } ?? tree.server(id)
    }

    private func jump(of id: UUID) -> UUID? { lookup(id)?.jumpServerID }

    /// Only servers of this import change.
    private mutating func setJump(of id: UUID, to jump: UUID) {
        if let index = serverIndex[id] { servers[index].jumpServerID = jump }
    }

    /// The servers for `tokens`, creating one for each `user@host[:port]` not known yet (placed
    /// before `target`); nil when a token names nothing usable.
    private mutating func resolve(_ tokens: [String], before target: UUID) -> [UUID]? {
        var ids: [UUID] = []
        for token in tokens {
            if let index = entries.firstIndex(where: { $0.alias == token }) {
                guard let id = serverOfEntry[index] else { return nil }
                ids.append(id)
            } else if let (user, host, port) = Self.parseAddress(token) {
                if let id = idByKey[Self.key(host, port, user)] {
                    ids.append(id)
                } else {
                    let created = Server(name: host, proto: .sftp, host: host, port: port, user: user)
                    append(created, at: serverIndex[target])
                    idByKey[Self.key(host, port, user)] = created.id
                    ids.append(created.id)
                }
            } else {
                return nil
            }
        }
        return ids
    }

    /// `[ssh://]user@host[:port]`.
    private static func parseAddress(_ token: String) -> (user: String, host: String, port: Int)? {
        var text = token
        if text.lowercased().hasPrefix("ssh://") { text.removeFirst(6) }
        guard let at = text.lastIndex(of: "@") else { return nil }
        let user = String(text[..<at])
        var host = String(text[text.index(after: at)...])
        var port = 22
        if host.hasPrefix("["), let close = host.firstIndex(of: "]") {
            let rest = host[host.index(after: close)...]
            let inner = String(host[host.index(after: host.startIndex)..<close])
            if rest.hasPrefix(":") {
                guard let number = Int(rest.dropFirst()), (1...65535).contains(number) else { return nil }
                port = number
            } else if !rest.isEmpty {
                return nil
            }
            host = inner
        } else if let colon = host.lastIndex(of: ":"), host.firstIndex(of: ":") == colon {
            guard let number = Int(host[host.index(after: colon)...]), (1...65535).contains(number) else { return nil }
            port = number
            host = String(host[..<colon])
        }
        guard !user.isEmpty, !host.isEmpty else { return nil }
        return (user, host, port)
    }

    // MARK: - Sign-in

    private static func auth(for entry: SSHConfigEntry, files: SSHConfigFiles) -> AuthKind {
        let agentNamed = entry.identityAgent.map { $0 != "none" } ?? false
        if let path = entry.identityFile {
            if path.hasSuffix(".pub") {
                return .agent(publicKey: publicKey(at: path, files: files))
            }
            // The private key is not on disk (1Password and Secretive export only `.pub` files),
            // or the agent is named: the matching `.pub` picks the key from the agent.
            let hasPrivate = !files.glob(path).isEmpty
            if !hasPrivate || agentNamed, let blob = publicKey(at: path + ".pub", files: files) {
                return .agent(publicKey: blob)
            }
            return agentNamed && !hasPrivate ? .agent(publicKey: nil) : .keyFile(path: path)
        }
        return agentNamed ? .agent(publicKey: nil) : .password
    }

    /// The key blob in the `.pub` file at `path`; nil when it cannot be read or parsed.
    private static func publicKey(at path: String, files: SSHConfigFiles) -> Data? {
        guard let text = files.read(path) else { return nil }
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            if fields.count >= 2, fields[0].hasPrefix("ssh-") || fields[0].hasPrefix("ecdsa-")
                || fields[0].hasPrefix("sk-"), let blob = Data(base64Encoded: String(fields[1])) {
                return blob
            }
        }
        return nil
    }
}
