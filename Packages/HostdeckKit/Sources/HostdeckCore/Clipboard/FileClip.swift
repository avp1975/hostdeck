import Foundation

/// Files and folders of one server that were cut or copied.
public struct FileClip: Sendable {
    /// Read back from the pasteboard they have only a path, a name and a kind (see `encoded`).
    public let items: [RemoteItem]
    public let isCut: Bool
    private let origin: Origin

    public init(_ items: [RemoteItem], of server: Server, isCut: Bool) {
        self.items = items
        self.isCut = isCut
        origin = Origin(server)
    }

    /// Whether `server` is the one the items are on, unchanged since then.
    public func isFrom(_ server: Server) -> Bool { origin.isSame(as: server) }

    public var text: String { Self.text(for: items.map(\.path)) }

    /// Paths as text for other apps: one per line, as they are on the server.
    public static func text(for paths: [String]) -> String { paths.joined(separator: "\n") }

    // MARK: On the pasteboard

    private struct Content: Codable {
        struct Item: Codable {
            var path: String
            var kind: String
        }

        var server: Server
        var isCut: Bool
        var items: [Item]
    }

    /// What goes on the pasteboard, where any app can read it: the server's address without its
    /// keys, the paths and the kinds of the items, cut or copied. Nothing secret.
    public func encoded() throws -> Data {
        try JSONEncoder().encode(Content(
            server: origin.withoutKeys, isCut: isCut,
            items: items.map { .init(path: $0.path, kind: Self.code(for: $0.kind)) }))
    }

    /// nil for data that `encoded` did not make.
    public init?(_ data: Data) {
        guard let content = try? JSONDecoder().decode(Content.self, from: data), !content.items.isEmpty else { return nil }
        var items: [RemoteItem] = []
        for item in content.items {
            guard RemotePath.isAbsolute(item.path), let kind = Self.kind(item.kind) else { return nil }
            items.append(RemoteItem(path: item.path, name: RemotePath.lastName(item.path), kind: kind))
        }
        self.items = items
        isCut = content.isCut
        origin = Origin(withoutKeys: content.server)
    }

    private static let kinds: [(code: String, kind: RemoteItemKind)] = [
        ("file", .file), ("folder", .directory), ("other", .other), ("link", .symlink(target: nil)),
        ("link to file", .symlink(target: .file)), ("link to folder", .symlink(target: .directory)),
        ("link to other", .symlink(target: .other)),
    ]

    private static func code(for kind: RemoteItemKind) -> String {
        kinds.first { $0.kind == kind }?.code ?? "link"
    }

    private static func kind(_ code: String) -> RemoteItemKind? {
        kinds.first { $0.code == code }?.kind
    }

    /// The server the items are on. Which key it signs in with stays in this process; read back from
    /// the pasteboard, a server is the same with any key.
    private struct Origin: Sendable {
        private let server: Server
        private let knowsKeys: Bool

        init(_ server: Server) {
            self.server = server
            knowsKeys = true
        }

        init(withoutKeys server: Server) {
            self.server = Self.withoutKeys(server)
            knowsKeys = false
        }

        var withoutKeys: Server { Self.withoutKeys(server) }

        func isSame(as other: Server) -> Bool {
            server.sameConnection(as: knowsKeys ? other : Self.withoutKeys(other))
        }

        private static func withoutKeys(_ server: Server) -> Server {
            var server = server
            server.portForwards = []
            switch server.auth {
            case .password: break
            case .keyFile: server.auth = .keyFile(path: "")
            case .agent: server.auth = .agent(publicKey: nil)
            }
            return server
        }
    }
}

/// The items of a folder that a paste has put there.
public enum PastedItems {
    /// Looks for the pasted `names` in the folder's listings from `before` and `after` the paste: what
    /// is new under one of them or a name made from it («a copy.txt», «a 2.txt»), and what was
    /// replaced. An item that was skipped is none.
    public static func find(_ names: [String], before: [RemoteItem], after: [RemoteItem]) -> [RemoteItem] {
        let names = Set(names.map(ExactText.init))
        let old = Dictionary(before.map { ($0.id, $0) }) { first, _ in first }
        return after.filter { item in
            if names.contains(ExactText(item.name)) { return old[item.id] != item }
            return old[item.id] == nil && isMade(item.name, from: names)
        }
    }

    /// `name` is one of `names` with a space and something more before its extension.
    private static func isMade(_ name: String, from names: Set<ExactText>) -> Bool {
        var stem = name[...], ext = ""
        if let dot = name.lastIndex(of: "."), dot != name.startIndex, name.index(after: dot) != name.endIndex {
            stem = name[..<dot]
            ext = String(name[dot...])
        }
        return stem.indices.contains { stem[$0] == " " && names.contains(ExactText(stem[..<$0] + ext)) }
    }
}
