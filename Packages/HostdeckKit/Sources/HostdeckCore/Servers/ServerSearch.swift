import Foundation

public struct SearchHit: Equatable, Sendable {
    public var server: Server
    public var path: [String]
    public var score: Int

    public init(server: Server, path: [String], score: Int) {
        self.server = server
        self.path = path
        self.score = score
    }
}

public enum ServerSearch {
    static let prefixScore = 300
    static let substringScore = 200
    static let subsequenceScore = 100

    /// Case-insensitive match against `name`, `host` and `user@host`.
    /// Name prefix > substring (any field) > subsequence (any field); ties by name.
    /// An empty (or whitespace-only) query returns no hits.
    public static func search(_ q: String, in tree: ServerTree) -> [SearchHit] {
        let query = q.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return [] }
        var hits: [SearchHit] = []
        for (server, path) in tree.allServers() {
            let name = server.name.lowercased()
            let fields = [name, server.host.lowercased(), "\(server.user)@\(server.host)".lowercased()]
            let score: Int
            if name.hasPrefix(query) {
                score = prefixScore
            } else if fields.contains(where: { $0.contains(query) }) {
                score = substringScore
            } else if fields.contains(where: { isSubsequence(query, of: $0) }) {
                score = subsequenceScore
            } else {
                continue
            }
            hits.append(SearchHit(server: server, path: path, score: score))
        }
        return hits.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            let c = $0.server.name.localizedCaseInsensitiveCompare($1.server.name)
            return c == .orderedSame ? $0.server.id.uuidString < $1.server.id.uuidString : c == .orderedAscending
        }
    }

    private static func isSubsequence(_ needle: String, of haystack: String) -> Bool {
        var it = haystack.makeIterator()
        for ch in needle {
            var found = false
            while let c = it.next() {
                if c == ch { found = true; break }
            }
            if !found { return false }
        }
        return true
    }
}
