import Foundation

/// A case-insensitive match of a query inside a text, with the matched character ranges.
public struct FuzzyMatch: Equatable, Sendable {
    public enum Kind: Int, Comparable, Sendable {
        case subsequence = 100, substring = 200, wordStart = 300

        public static func < (a: Kind, b: Kind) -> Bool { a.rawValue < b.rawValue }
    }

    public var kind: Kind
    /// Character offsets (`Character`, not UTF-16) in the text; ascending and merged.
    public var ranges: [Range<Int>]
    public var score: Int { kind.rawValue }

    private static let separators: Set<Character> = [" ", "-", "_", ".", "@", "/", ":"]

    /// Prefers the earliest word-start occurrence of the whole query, then the earliest
    /// occurrence anywhere, then a greedy left-to-right subsequence. The query is trimmed;
    /// an empty query matches nothing.
    public static func match(_ query: String, in text: String) -> FuzzyMatch? {
        let needle = folded(query.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !needle.isEmpty else { return nil }
        let chars = Array(text)
        let hay = folded(text)
        guard needle.count <= hay.count else { return nil }

        var firstInside: Int?
        for start in 0...(hay.count - needle.count) {
            guard hay[start..<start + needle.count].elementsEqual(needle) else { continue }
            if start == 0 || separators.contains(chars[start - 1]) {
                return FuzzyMatch(kind: .wordStart, ranges: [start..<start + needle.count])
            }
            if firstInside == nil { firstInside = start }
        }
        if let start = firstInside {
            return FuzzyMatch(kind: .substring, ranges: [start..<start + needle.count])
        }

        var ranges: [Range<Int>] = []
        var position = 0
        for ch in needle {
            while position < hay.count, hay[position] != ch { position += 1 }
            guard position < hay.count else { return nil }
            if let last = ranges.last, last.upperBound == position {
                ranges[ranges.count - 1] = last.lowerBound..<position + 1
            } else {
                ranges.append(position..<position + 1)
            }
            position += 1
        }
        return FuzzyMatch(kind: .subsequence, ranges: ranges)
    }

    /// One lowercased string per `Character`, so offsets stay character offsets.
    private static func folded(_ s: String) -> [String] {
        s.map { $0.lowercased() }
    }
}
