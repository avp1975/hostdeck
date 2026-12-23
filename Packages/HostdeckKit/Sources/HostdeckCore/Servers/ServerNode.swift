import Foundation

public enum AuthKind: Codable, Hashable, Sendable {
    case password
    case keyFile(path: String)
    /// A key held by the SSH agent: `publicKey` is its blob (SSH wire format); nil = the agent's
    /// first key of a type Hostdeck supports. Like `keyFile`, only where `ServerProtocol.supportsKeyAuth`.
    case agent(publicKey: Data?)
}

public enum ServerProtocol: String, Codable, Sendable, CaseIterable {
    case sftp, ftp, ftps

    public var defaultPort: Int { self == .sftp ? 22 : 21 }
    public var supportsTerminal: Bool { self == .sftp }
    /// Why a protocol without `supportsTerminal` has no terminal (tooltips, `openShell` error).
    public static var terminalUnsupportedReason: String { loc("FTP does not support a terminal") }
    public var supportsKeyAuth: Bool { self == .sftp }

    public var displayName: String {
        switch self {
        case .sftp: "SFTP"
        case .ftp: "FTP"
        case .ftps: "FTPS"
        }
    }

    /// The port after the protocol is switched in the editor: it follows the
    /// protocol only while it still holds the old protocol's default.
    public static func port(afterSwitchingFrom old: ServerProtocol, to new: ServerProtocol, current: Int) -> Int {
        current == old.defaultPort ? new.defaultPort : current
    }
}

/// How FTP file names are decoded.
public enum NameEncoding: String, Codable, Sendable, CaseIterable {
    case auto, utf8, windows1251

    public var displayName: String {
        switch self {
        case .auto: loc("Auto")
        case .utf8: "UTF-8"
        case .windows1251: "Windows-1251"
        }
    }
}

/// A saved server. Deliberately has no secret fields: passwords and
/// passphrases live only in Keychain.
public struct Server: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var proto: ServerProtocol
    public var host: String
    public var port: Int
    public var user: String
    public var auth: AuthKind
    public var initialPath: String?
    /// nil for SFTP and for records saved before FTP existed; FTP without a value means `.auto`.
    public var nameEncoding: NameEncoding?
    /// The saved SFTP server this one is reached through (`ProxyJump`); nil = directly. Left out
    /// of the JSON when nil, so catalogs read by earlier versions stay as they were.
    public var jumpServerID: UUID?
    /// Local port forwards (`-L`) of this server; left out of the JSON when empty.
    public var portForwards: [PortForward]

    public init(
        id: UUID = UUID(),
        name: String = "",
        proto: ServerProtocol = .sftp,
        host: String,
        port: Int = 22,
        user: String,
        auth: AuthKind = .password,
        initialPath: String? = nil,
        nameEncoding: NameEncoding? = nil,
        jumpServerID: UUID? = nil,
        portForwards: [PortForward] = []
    ) {
        self.id = id
        self.name = name
        self.proto = proto
        self.host = host
        self.port = port
        self.user = user
        self.auth = auth
        self.initialPath = initialPath
        self.nameEncoding = nameEncoding
        self.jumpServerID = jumpServerID
        self.portForwards = portForwards
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, proto, host, port, user, auth, initialPath, nameEncoding, jumpServerID, portForwards
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        proto = try c.decode(ServerProtocol.self, forKey: .proto)
        host = try c.decode(String.self, forKey: .host)
        port = try c.decode(Int.self, forKey: .port)
        user = try c.decode(String.self, forKey: .user)
        auth = try c.decode(AuthKind.self, forKey: .auth)
        initialPath = try c.decodeIfPresent(String.self, forKey: .initialPath)
        nameEncoding = try c.decodeIfPresent(NameEncoding.self, forKey: .nameEncoding)
        jumpServerID = try c.decodeIfPresent(UUID.self, forKey: .jumpServerID)
        portForwards = try c.decodeIfPresent([PortForward].self, forKey: .portForwards) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(proto, forKey: .proto)
        try c.encode(host, forKey: .host)
        try c.encode(port, forKey: .port)
        try c.encode(user, forKey: .user)
        try c.encode(auth, forKey: .auth)
        try c.encodeIfPresent(initialPath, forKey: .initialPath)
        try c.encodeIfPresent(nameEncoding, forKey: .nameEncoding)
        try c.encodeIfPresent(jumpServerID, forKey: .jumpServerID)
        if !portForwards.isEmpty { try c.encode(portForwards, forKey: .portForwards) }
    }

    /// Whether `other` is the same server as far as the connection goes: equal in everything but
    /// the forward rules, which are applied to open tabs without reconnecting.
    public func sameConnection(as other: Server) -> Bool {
        var copy = other
        copy.portForwards = portForwards
        return self == copy
    }

    /// `user@host:port`; computed, never encoded.
    public var identity: String { "\(user)@\(host):\(port)" }

    /// The name, or `user@host` for an unnamed server.
    public var displayName: String { name.isEmpty ? "\(user)@\(host)" : name }

    /// `user@host`, with `:port` only when it is not the protocol's default.
    public var address: String { port == proto.defaultPort ? "\(user)@\(host)" : "\(user)@\(host):\(port)" }
}

public struct Folder: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var isExpanded: Bool

    public init(id: UUID = UUID(), name: String, isExpanded: Bool = true) {
        self.id = id
        self.name = name
        self.isExpanded = isExpanded
    }
}

public indirect enum ServerNode: Codable, Identifiable, Hashable, Sendable {
    case folder(Folder, children: [ServerNode])
    case server(Server)

    public var id: UUID {
        switch self {
        case .folder(let folder, _): folder.id
        case .server(let server): server.id
        }
    }
}

public enum ServerTreeError: Error, Equatable, Sendable {
    case notFound
    case moveIntoOwnDescendant
}

public struct ServerTree: Codable, Equatable, Sendable {
    public var version: Int = 1
    public var roots: [ServerNode]

    public init(version: Int = 1, roots: [ServerNode] = []) {
        self.version = version
        self.roots = roots
    }

    // MARK: Mutations

    /// Appends a new folder under `parent` (nil = root). An unknown parent
    /// leaves the tree unchanged; the new id is still returned.
    @discardableResult
    public mutating func addFolder(name: String, parent: UUID?) -> UUID {
        let folder = Folder(name: name)
        _ = Self.insert(.folder(folder, children: []), into: &roots, parent: parent, index: Int.max)
        return folder.id
    }

    /// Appends the server under `parent` (nil = root). Unknown parent: no-op.
    public mutating func addServer(_ server: Server, parent: UUID?) {
        _ = Self.insert(.server(server), into: &roots, parent: parent, index: Int.max)
    }

    public mutating func update(_ server: Server) {
        Self.transform(&roots, id: server.id) { node in
            if case .server = node { node = .server(server) }
        }
    }

    public mutating func rename(folder id: UUID, to name: String) {
        Self.transform(&roots, id: id) { node in
            if case .folder(var f, let children) = node {
                f.name = name
                node = .folder(f, children: children)
            }
        }
    }

    public mutating func setExpanded(_ id: UUID, _ expanded: Bool) {
        Self.transform(&roots, id: id) { node in
            if case .folder(var f, let children) = node {
                f.isExpanded = expanded
                node = .folder(f, children: children)
            }
        }
    }

    /// Moves a node to `toParent` (nil = root). `index` is the position among the
    /// destination's children after the node has been removed from its old place;
    /// out-of-range values are clamped.
    public mutating func move(_ id: UUID, toParent: UUID?, index: Int) throws(ServerTreeError) {
        guard let node = Self.find(id, in: roots) else { throw .notFound }
        if let toParent {
            guard let target = Self.find(toParent, in: roots), case .folder = target else {
                throw .notFound
            }
            if Self.find(toParent, in: [node]) != nil { throw .moveIntoOwnDescendant }
        }
        var copy = roots
        _ = Self.remove(id, from: &copy)
        guard Self.insert(node, into: &copy, parent: toParent, index: index) else { throw .notFound }
        roots = copy
    }

    /// Removes a folder; its children take its place, in order.
    public mutating func deleteFolder(_ id: UUID) {
        Self.lift(id, in: &roots)
    }

    public mutating func deleteServer(_ id: UUID) {
        guard case .server? = Self.find(id, in: roots) else { return }
        _ = Self.remove(id, from: &roots)
    }

    // MARK: Queries

    public func server(_ id: UUID) -> Server? {
        if case .server(let s)? = Self.find(id, in: roots) { return s }
        return nil
    }

    /// Folder names from the root down to the item's parent; empty for roots or unknown ids.
    public func path(of id: UUID) -> [String] {
        Self.path(of: id, in: roots, prefix: []) ?? []
    }

    /// Direct server children of a folder only.
    public func servers(inFolder id: UUID) -> [Server] {
        guard case .folder(_, let children)? = Self.find(id, in: roots) else { return [] }
        return children.compactMap { if case .server(let s) = $0 { s } else { nil } }
    }

    public func allServers() -> [(server: Server, path: [String])] {
        var result: [(server: Server, path: [String])] = []
        Self.collect(roots, prefix: [], into: &result)
        return result
    }

    // MARK: Helpers

    private static func find(_ id: UUID, in nodes: [ServerNode]) -> ServerNode? {
        for node in nodes {
            if node.id == id { return node }
            if case .folder(_, let children) = node, let hit = find(id, in: children) { return hit }
        }
        return nil
    }

    private static func transform(_ nodes: inout [ServerNode], id: UUID, _ body: (inout ServerNode) -> Void) {
        for i in nodes.indices {
            if nodes[i].id == id {
                body(&nodes[i])
                return
            }
            if case .folder(let f, var children) = nodes[i] {
                nodes[i] = .folder(f, children: [])
                transform(&children, id: id, body)
                nodes[i] = .folder(f, children: children)
            }
        }
    }

    private static func remove(_ id: UUID, from nodes: inout [ServerNode]) -> ServerNode? {
        if let i = nodes.firstIndex(where: { $0.id == id }) { return nodes.remove(at: i) }
        for i in nodes.indices {
            if case .folder(let f, var children) = nodes[i] {
                nodes[i] = .folder(f, children: [])
                let removed = remove(id, from: &children)
                nodes[i] = .folder(f, children: children)
                if removed != nil { return removed }
            }
        }
        return nil
    }

    /// Returns false if `parent` is non-nil and not found as a folder.
    private static func insert(_ node: ServerNode, into nodes: inout [ServerNode], parent: UUID?, index: Int) -> Bool {
        guard let parent else {
            nodes.insert(node, at: min(max(index, 0), nodes.count))
            return true
        }
        for i in nodes.indices {
            guard case .folder(let f, var children) = nodes[i] else { continue }
            if f.id == parent {
                children.insert(node, at: min(max(index, 0), children.count))
                nodes[i] = .folder(f, children: children)
                return true
            }
            nodes[i] = .folder(f, children: [])
            let done = insert(node, into: &children, parent: parent, index: index)
            nodes[i] = .folder(f, children: children)
            if done { return true }
        }
        return false
    }

    private static func lift(_ id: UUID, in nodes: inout [ServerNode]) {
        if let i = nodes.firstIndex(where: { $0.id == id }) {
            if case .folder(_, let children) = nodes[i] {
                nodes.replaceSubrange(i...i, with: children)
            }
            return
        }
        for i in nodes.indices {
            if case .folder(let f, var children) = nodes[i] {
                nodes[i] = .folder(f, children: [])
                lift(id, in: &children)
                nodes[i] = .folder(f, children: children)
            }
        }
    }

    private static func path(of id: UUID, in nodes: [ServerNode], prefix: [String]) -> [String]? {
        for node in nodes {
            if node.id == id { return prefix }
            if case .folder(let f, let children) = node,
               let hit = path(of: id, in: children, prefix: prefix + [f.name]) { return hit }
        }
        return nil
    }

    private static func collect(_ nodes: [ServerNode], prefix: [String], into out: inout [(server: Server, path: [String])]) {
        for node in nodes {
            switch node {
            case .server(let s): out.append((s, prefix))
            case .folder(let f, let children): collect(children, prefix: prefix + [f.name], into: &out)
            }
        }
    }
}
