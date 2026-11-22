import Foundation
import Observation

/// Observable owner of the server tree. Every change is persisted through
/// `ServerStore`; secrets are never part of the tree and are tied to a server's
/// identity and auth kind, so changing either drops them.
@MainActor @Observable
public final class ServerCatalog {
    public private(set) var tree: ServerTree

    @ObservationIgnored private let store: ServerStore
    @ObservationIgnored private let credentials: any CredentialStore

    /// Loads the tree from `store` (a missing file gives an empty tree).
    /// A corrupt or unreadable file throws, so the caller can decide rather
    /// than silently overwrite the user's data with an empty tree on next save.
    public init(store: ServerStore, credentials: any CredentialStore) throws {
        self.store = store
        self.credentials = credentials
        self.tree = try store.load()
    }

    /// Applies `body` to a copy, deletes the secrets of every server that was
    /// removed or whose identity/auth changed, saves, and only then publishes.
    /// This is the single cleanup path: no mutation can leave a secret bound to
    /// a server it no longer belongs to. If `body`, cleanup or the save throws,
    /// the visible tree is unchanged.
    public func mutate(_ body: (inout ServerTree) throws -> Void) throws {
        var copy = tree
        try body(&copy)
        let before = Dictionary(tree.allServers().map { ($0.server.id, $0.server) }, uniquingKeysWith: { a, _ in a })
        let after = Dictionary(copy.allServers().map { ($0.server.id, $0.server) }, uniquingKeysWith: { a, _ in a })
        for (id, old) in before {
            if let new = after[id], new.identity == old.identity, new.auth == old.auth { continue }
            try credentials.deleteAll(serverID: id)
        }
        try store.save(copy)
        tree = copy
    }

    /// Replaces the server; secrets are dropped if identity or auth changed.
    public func update(_ server: Server) throws {
        try mutate { $0.update(server) }
    }

    public func deleteServer(_ id: UUID) throws {
        try mutate { $0.deleteServer(id) }
    }

    public func deleteFolder(_ id: UUID) throws {
        try mutate { $0.deleteFolder(id) }
    }
}
