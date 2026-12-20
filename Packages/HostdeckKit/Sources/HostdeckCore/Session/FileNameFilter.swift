import Foundation

/// The text a person types to narrow a folder listing by name.
///
/// Plain text is a part of the name, which is the mask `*text*`. With `*` or `?` the text is a
/// mask over the whole name: `*` stands for any run of characters (also none), `?` for exactly
/// one character (a grapheme cluster). Everything else, square brackets and backslashes
/// included, is an ordinary character. Case, diacritics and the normal form of the text are
/// ignored on both sides, the same way whatever language the Mac is set to.
///
/// The text is parsed once, when the filter is made. A mask is matched segment by segment
/// between its stars, each segment at the leftmost place it fits, so the work grows with the
/// product of the lengths and never exponentially.
public struct FileNameFilter: Equatable, Sendable {
    /// Marks "one character" inside a segment; no folded scalar can equal it.
    fileprivate static let anyCharacter = UInt32.max

    /// The folded scalars between the stars, `anyCharacter` for each `?`.
    private let segments: [[UInt32]]
    private let startsWithStar: Bool
    private let endsWithStar: Bool
    public let isEmpty: Bool

    /// Spaces around `text` are ignored; text of spaces only is no filter.
    public init(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        isEmpty = trimmed.isEmpty
        let isMask = trimmed.contains { $0 == "*" || $0 == "?" }
        startsWithStar = !isMask || trimmed.first == "*"
        endsWithStar = !isMask || trimmed.last == "*"
        // The text is split before it is folded, so that folding cannot make a wildcard of
        // another character.
        var cache = FoldCache()
        var parsed: [[UInt32]] = [[]]
        for character in trimmed {
            if character == "*" {
                parsed.append([])
            } else if character == "?" {
                parsed[parsed.count - 1].append(Self.anyCharacter)
            } else {
                parsed[parsed.count - 1].append(contentsOf: cache.fold(character).scalars)
            }
        }
        segments = parsed.filter { !$0.isEmpty }
    }

    public func matches(_ name: String) -> Bool {
        var cache = FoldCache()
        return matches(cache.folded(name))
    }

    /// For a name folded once, so that typing the next letter only matches.
    func matches(_ name: FoldedName) -> Bool {
        if segments.isEmpty { return true } // no text, or only stars
        return name.scalars.withUnsafeBufferPointer { scalars in
            guard let starts = name.starts else { return matchesMask(scalars, starts: nil) }
            return starts.withUnsafeBufferPointer { matchesMask(scalars, starts: $0) }
        }
    }

    // MARK: Matching

    /// The index just after `segment` if it fits `name` at `start`, else nil. `starts` is nil
    /// when every scalar is a character of its own.
    private static func end(of segment: [UInt32], in name: UnsafeBufferPointer<UInt32>,
                            starts: UnsafeBufferPointer<Bool>?, at start: Int) -> Int? {
        var at = start
        let count = name.count
        for unit in segment {
            guard at < count else { return nil }
            if unit == anyCharacter {
                if let starts {
                    guard starts[at] else { return nil } // `?` never starts inside a character
                    at += 1
                    while at < count, !starts[at] { at += 1 }
                } else {
                    at += 1
                }
            } else if name[at] == unit {
                at += 1
            } else {
                return nil
            }
        }
        return at
    }

    private func matchesMask(_ name: UnsafeBufferPointer<UInt32>, starts: UnsafeBufferPointer<Bool>?) -> Bool {
        let count = name.count
        var position = 0
        var first = 0
        var last = segments.count - 1
        if !startsWithStar {
            guard let after = Self.end(of: segments[0], in: name, starts: starts, at: 0) else { return false }
            if segments.count == 1 { return endsWithStar || after == count }
            position = after
            first = 1
        }
        var anchoredLast: [UInt32]?
        if !endsWithStar, last >= first {
            anchoredLast = segments[last]
            last -= 1
        }
        if first <= last {
            for index in first...last {
                let segment = segments[index]
                let head = segment[0]
                var found: Int?
                var start = position
                while start < count {
                    // Most places fail on the first scalar: skip them without a call.
                    if head == Self.anyCharacter || name[start] == head,
                       let after = Self.end(of: segment, in: name, starts: starts, at: start) {
                        found = after
                        break
                    }
                    start += 1
                }
                guard let found else { return false }
                position = found
            }
        }
        guard let tail = anchoredLast else { return true }
        // The last segment must end exactly at the end of the name. Without `?` it has a fixed
        // length, so only one place can fit.
        if !tail.contains(Self.anyCharacter) {
            let start = count - tail.count
            return start >= position && Self.end(of: tail, in: name, starts: starts, at: start) == count
        }
        var start = position
        while start < count {
            if Self.end(of: tail, in: name, starts: starts, at: start) == count { return true }
            start += 1
        }
        return false
    }
}

/// A name as folded scalars, with where each original character (grapheme cluster) starts so
/// that `?` can take a whole one.
struct FoldedName {
    var scalars: [UInt32] = []
    /// nil: every scalar starts a character, as in plain ASCII.
    var starts: [Bool]?
}

/// Folds characters, asking Foundation once per distinct character: a folder uses a small
/// alphabet. Folding is canonical decomposition first, so that composed and decomposed forms
/// (Hangul, kana, accents) become the same scalars, then case and diacritics are dropped, with
/// no locale so that the result is the same on every Mac.
struct FoldCache {
    private var ofScalar: [UInt32: [UInt32]] = [:]
    private var ofCluster: [String: [UInt32]] = [:]

    mutating func fold(_ character: Character) -> FoldedName {
        var name = FoldedName()
        append(character, to: &name)
        return name
    }

    mutating func folded(_ text: String) -> FoldedName {
        // A name of plain ASCII (the usual one) is lower-cased byte by byte. A carriage return is
        // left to the general path, where it may join a line feed.
        var plain = true
        let quick = text.utf8.withContiguousStorageIfAvailable { bytes in
            [UInt32](unsafeUninitializedCapacity: bytes.count) { buffer, count in
                var index = 0
                while index < bytes.count {
                    let byte = bytes[index]
                    if byte >= 0x80 || byte == 0x0D { plain = false; break }
                    buffer[index] = UInt32(byte >= 0x41 && byte <= 0x5A ? byte &+ 0x20 : byte)
                    index += 1
                }
                count = plain ? bytes.count : 0
            }
        }
        if plain, let quick { return FoldedName(scalars: quick, starts: nil) }
        var name = FoldedName()
        name.scalars.reserveCapacity(text.utf8.count)
        for character in text { append(character, to: &name) }
        return name
    }

    private mutating func append(_ character: Character, to name: inout FoldedName) {
        let scalars = character.unicodeScalars
        let single = scalars.count == 1 ? scalars.first!.value : nil
        if let single, single < 0x80 { // ASCII: no Foundation, no cache
            name.scalars.append(single >= 0x41 && single <= 0x5A ? single + 0x20 : single)
            name.starts?.append(true)
            return
        }
        let folded: [UInt32]
        if let single, let known = ofScalar[single] {
            folded = known
        } else if single == nil, let known = ofCluster[String(character)] {
            folded = known
        } else {
            let decomposed = String(character).decomposedStringWithCanonicalMapping
            let key = decomposed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            folded = (key.isEmpty ? decomposed : key).unicodeScalars.map { $0.value }
            if let single { ofScalar[single] = folded } else { ofCluster[String(character)] = folded }
        }
        if folded.count > 1, name.starts == nil {
            name.starts = [Bool](repeating: true, count: name.scalars.count)
        }
        name.scalars.append(contentsOf: folded)
        if name.starts != nil {
            name.starts?.append(true)
            for _ in 1..<max(folded.count, 1) { name.starts?.append(false) }
        }
    }
}

/// The shown listing in display order, with its names folded for the filter. Both are made when
/// first needed and dropped when the listing changes, so that each further letter typed only
/// matches: sorting thousands of names costs far more than matching them, and filtering keeps
/// the order, so the sort is done once.
final class FilterListing {
    private var cache = FoldCache()
    private var sortedItems: [RemoteItem]?
    private var foldedNames: [FoldedName]?

    /// Folders first, then Finder-like name order.
    func sorted(_ items: [RemoteItem]) -> [RemoteItem] {
        if let sortedItems { return sortedItems }
        let made = items.sorted { a, b in
            if a.opensAsFolder != b.opensAsFolder { return a.opensAsFolder }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        sortedItems = made
        return made
    }

    /// The names of `sorted(items)`, folded, in the same order.
    func names(for items: [RemoteItem]) -> [FoldedName] {
        if let foldedNames { return foldedNames }
        let made = sorted(items).map { cache.folded($0.name) }
        foldedNames = made
        return made
    }

    func invalidate() {
        sortedItems = nil
        foldedNames = nil
    }
}
