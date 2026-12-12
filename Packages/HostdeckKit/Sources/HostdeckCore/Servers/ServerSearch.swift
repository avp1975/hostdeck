import Foundation

public struct SearchHit: Equatable, Sendable {
    public var server: Server
    public var path: [String]
    public var score: Int
    /// Matched character ranges in the server name; empty when the name did not match.
    public var nameRanges: [Range<Int>]
    /// Matched character ranges in `user@host`; empty when it did not match.
    public var addressRanges: [Range<Int>]

    public init(server: Server, path: [String], score: Int,
                nameRanges: [Range<Int>] = [], addressRanges: [Range<Int>] = []) {
        self.server = server
        self.path = path
        self.score = score
        self.nameRanges = nameRanges
        self.addressRanges = addressRanges
    }
}

public enum ServerSearch {
    /// Fuzzy match against `name`, `host` and `user@host`; the best match of the three scores.
    /// Word start > substring > subsequence; ties by name.
    /// An empty (or whitespace-only) query returns no hits.
    public static func search(_ q: String, in tree: ServerTree) -> [SearchHit] {
        var hits: [SearchHit] = []
        for (server, path) in tree.allServers() {
            let nameMatch = FuzzyMatch.match(q, in: server.name)
            let hostMatch = FuzzyMatch.match(q, in: server.host)
            let addressMatch = FuzzyMatch.match(q, in: "\(server.user)@\(server.host)")
            guard let score = [nameMatch, hostMatch, addressMatch].compactMap({ $0?.score }).max() else { continue }
            hits.append(SearchHit(server: server, path: path, score: score,
                                  nameRanges: nameMatch?.ranges ?? [],
                                  addressRanges: addressMatch?.ranges ?? []))
        }
        return hits.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            let c = $0.server.name.localizedCaseInsensitiveCompare($1.server.name)
            return c == .orderedSame ? $0.server.id.uuidString < $1.server.id.uuidString : c == .orderedAscending
        }
    }
}
