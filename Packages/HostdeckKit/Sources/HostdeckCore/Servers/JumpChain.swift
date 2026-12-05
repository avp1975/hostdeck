import Foundation

/// The jump servers (`ProxyJump`) a server is reached through: its own jump server, that one's
/// jump server, and so on.
public enum JumpChain {
    /// At most this many jump servers in front of a server.
    public static let maxLinks = 5

    /// Jump servers for `target`, outermost first (target excluded); [] when it has none.
    ///
    /// Throws `.jumpServerMissing` (naming the server whose jump server is gone), `.jumpLoop`
    /// (naming the server reached a second time), `.jumpServerNotSFTP` and `.jumpChainTooLong`.
    public static func resolve(_ target: Server, lookup: (UUID) -> Server?) throws(RemoteError) -> [Server] {
        var chain: [Server] = []
        var seen: Set<UUID> = [target.id]
        var current = target
        // Followed to its end before the length is checked, so that a loop is always named.
        while let id = current.jumpServerID {
            guard let jump = lookup(id) else { throw .jumpServerMissing(server: current.displayName) }
            guard seen.insert(jump.id).inserted else { throw .jumpLoop(name: jump.displayName) }
            guard jump.proto == .sftp else { throw .jumpServerNotSFTP(name: jump.displayName) }
            chain.append(jump)
            current = jump
        }
        guard chain.count <= maxLinks else { throw .jumpChainTooLong }
        return chain.reversed()
    }

    /// SFTP servers `server` may use as its jump server: not itself, not one whose chain reaches it.
    public static func candidates(for server: Server, among servers: [Server]) -> [Server] {
        let byID = Dictionary(servers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return servers.filter { candidate in
            guard candidate.proto == .sftp, candidate.id != server.id else { return false }
            // Walk the candidate's own chain; a loop among the others ends the walk.
            var seen: Set<UUID> = [candidate.id]
            var next = candidate.jumpServerID
            while let id = next {
                if id == server.id { return false }
                guard seen.insert(id).inserted, let jump = byID[id] else { break }
                next = jump.jumpServerID
            }
            return true
        }
    }
}
