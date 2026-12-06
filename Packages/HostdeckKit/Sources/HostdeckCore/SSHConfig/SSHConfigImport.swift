import Foundation

/// Why an entry of the OpenSSH config was not imported.
public enum SSHConfigSkipReason: Error, Equatable, Sendable {
    /// A `ProxyCommand` other than `ssh -W %h:%p host`.
    case proxyCommand
    case invalidPort
    /// A jump server is neither a config alias nor `user@host[:port]`.
    case jumpNotFound
    /// A jump server is itself skipped.
    case jumpSkipped
    /// A middle jump server of a chain already has another (or an unchangeable) jump server.
    case jumpConflict
    /// The jump servers form a loop or are more than `JumpChain.maxLinks`.
    case jumpChain

    /// Short text for the import summary.
    public var text: String {
        switch self {
        case .proxyCommand: loc("unsupported ProxyCommand")
        case .invalidPort: loc("invalid port")
        case .jumpNotFound: loc("jump server not found in the config")
        case .jumpSkipped: loc("its jump server is skipped")
        case .jumpConflict: loc("a jump server in the chain already has another jump server")
        case .jumpChain: loc("jump servers loop or are too many")
        }
    }
}

/// What an import of OpenSSH hosts did, by alias.
public struct SSHConfigImportResult: Equatable, Sendable {
    /// Aliases added to the server list.
    public var added: [String]
    /// Aliases already in the list.
    public var existing: [String]
    /// Aliases not imported, each with its reason in `skipReasons`.
    public var skipped: [String]
    public var skipReasons: [String: SSHConfigSkipReason]
    /// The `IdentityAgent` of an added host that is not the agent chosen in Settings; nil when none.
    public var differentAgentPath: String?

    public init(added: [String], existing: [String], skipped: [String],
                skipReasons: [String: SSHConfigSkipReason] = [:], differentAgentPath: String? = nil) {
        self.skipReasons = skipReasons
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
    ///   - localUser: the user of a jump server written without `user@`.
    ///   - files: where `IdentityFile` keys and their `.pub` files are looked up.
    public mutating func importSSHConfig(_ entries: [SSHConfigEntry], folderName: String,
                                         agentSocketPath: String? = nil,
                                         localUser: String = NSUserName(),
                                         files: SSHConfigFiles = .live) -> SSHConfigImportResult {
        var skipped: [Int: SSHConfigSkipReason] = [:]
        var plan = SSHConfigImportPlan(entries: entries, tree: self, files: files, localUser: localUser, skipped: skipped)
        // A skipped entry can be what another entry jumps through, so plan again until none is added.
        while !plan.newlySkipped.isEmpty {
            skipped.merge(plan.newlySkipped) { first, _ in first }
            plan = SSHConfigImportPlan(entries: entries, tree: self, files: files, localUser: localUser, skipped: skipped)
        }

        var result = SSHConfigImportResult(added: plan.added, existing: plan.existing, skipped: plan.skipped,
                                         skipReasons: plan.skipReasons)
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
    var skipReasons: [String: SSHConfigSkipReason] = [:]
    /// Indices (into the entries) of the entries that became servers.
    var addedIndices: [Int] = []
    /// Entries that turned out not to be importable only now (their jump server is unusable).
    var newlySkipped: [Int: SSHConfigSkipReason] = [:]

    private let entries: [SSHConfigEntry]
    private let tree: ServerTree
    private let localUser: String
    private var idByKey: [String: UUID] = [:]
    private var serverIndex: [UUID: Int] = [:]
    /// The server each importable entry stands for (new or already saved).
    private var serverOfEntry: [Int: UUID] = [:]

    init(entries: [SSHConfigEntry], tree: ServerTree, files: SSHConfigFiles, localUser: String,
         skipped skip: [Int: SSHConfigSkipReason]) {
        self.entries = entries
        self.localUser = localUser
        self.tree = tree
        for server in tree.allServers().map(\.server) where server.proto == .sftp {
            idByKey[Self.key(server.host, server.port, server.user)] = server.id
        }

        for (index, entry) in entries.enumerated() {
            let reason: SSHConfigSkipReason? = entry.unsupported != nil ? .proxyCommand
                : entry.invalidPort != nil ? .invalidPort : skip[index]
            if let reason {
                skipped.append(entry.alias)
                skipReasons[entry.alias] = reason
                continue
            }
            let key = Self.key(entry.host, entry.port, entry.user)
            if let id = idByKey[key] {
                existing.append(entry.alias)
                serverOfEntry[index] = id
                continue
            }
            let server = Server(name: entry.alias, proto: .sftp, host: entry.host, port: entry.port,
                                user: entry.user, auth: Self.auth(for: entry, files: files),
                                portForwards: entry.localForwards)
            append(server)
            idByKey[key] = server.id
            serverOfEntry[index] = server.id
            added.append(entry.alias)
            addedIndices.append(index)
        }

        // Each new entry's own jump server first, so the links between jump servers see them.
        var chains: [Int: [UUID]] = [:]
        for index in addedIndices where !entries[index].proxyJump.isEmpty {
            let chain: [UUID]
            do {
                chain = try resolve(entries[index].proxyJump, before: serverOfEntry[index]!)
            } catch {
                newlySkipped[index] = error
                continue
            }
            chains[index] = chain
            servers[serverIndex[serverOfEntry[index]!]!].jumpServerID = chain.last
        }
        // `a,b`: the target goes through `b`, and `b` through `a`.
        for index in addedIndices.sorted() where chains[index] != nil && newlySkipped[index] == nil {
            let chain = chains[index]!
            let links = (1..<chain.count).map { (server: chain[$0], through: chain[$0 - 1]) }
            // A saved server is never changed, so it must already go through the previous link.
            let conflict = links.contains { link in
                if let current = jump(of: link.server) { return current != link.through }
                return serverIndex[link.server] == nil
            }
            if conflict {
                newlySkipped[index] = .jumpConflict
                continue
            }
            for link in links { setJump(of: link.server, to: link.through) }
        }
        // Loops and chains that are too long.
        if newlySkipped.isEmpty {
            for index in addedIndices {
                let id = serverOfEntry[index]!
                let target = servers[serverIndex[id]!]
                if (try? JumpChain.resolve(target, lookup: lookup)) == nil { newlySkipped[index] = .jumpChain }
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
    private mutating func resolve(_ tokens: [String], before target: UUID) throws(SSHConfigSkipReason) -> [UUID] {
        var ids: [UUID] = []
        for token in tokens {
            if let index = entries.firstIndex(where: { $0.alias == token }) {
                guard let id = serverOfEntry[index] else { throw .jumpSkipped }
                ids.append(id)
            } else if let (user, host, port) = Self.parseAddress(token, localUser: localUser) {
                if let id = idByKey[Self.key(host, port, user)] {
                    ids.append(id)
                } else {
                    let created = Server(name: host, proto: .sftp, host: host, port: port, user: user)
                    append(created, at: serverIndex[target])
                    idByKey[Self.key(host, port, user)] = created.id
                    ids.append(created.id)
                }
            } else {
                throw .jumpNotFound
            }
        }
        return ids
    }

    /// `[ssh://][user@]host[:port]`; `localUser` when there is no user.
    private static func parseAddress(_ token: String, localUser: String) -> (user: String, host: String, port: Int)? {
        var text = token
        if text.lowercased().hasPrefix("ssh://") { text.removeFirst(6) }
        var user = localUser
        var host = text
        if let at = text.lastIndex(of: "@") {
            user = String(text[..<at])
            host = String(text[text.index(after: at)...])
        }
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
