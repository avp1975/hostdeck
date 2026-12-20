import Foundation

/// The text a person types to narrow a folder listing by name.
///
/// Without `*` or `?` the text is a part of the name. With either it is a mask over the whole
/// name: `*` stands for any run of characters (also none), `?` for exactly one character (a
/// grapheme cluster). Everything else, square brackets and backslashes included, is an ordinary
/// character. Case, diacritics and the normal form of the text are ignored on both sides, the
/// same way whatever language the Mac is set to.
///
/// The text is parsed once, when the filter is made; `matches` only folds the name it is given.
/// A mask is matched segment by segment between its stars, each segment at the leftmost place
/// it fits, so the work grows with the product of the lengths and never exponentially.
public struct FileNameFilter: Equatable, Sendable {
    /// Marks "one character" inside a segment; no folded scalar can equal it.
    private static let anyCharacter = UInt32.max

    /// Plain text: its folded scalars. Mask: nil.
    private let part: [UInt32]?
    /// Plain text that is ASCII, lower-cased: names that are ASCII too are searched as bytes,
    /// without folding them first.
    private let asciiPart: [UInt8]?
    /// Mask: the folded scalars between the stars, `anyCharacter` for each `?`.
    private let segments: [[UInt32]]
    private let startsWithStar: Bool
    private let endsWithStar: Bool
    /// The mask has a `?`, so a name must be folded keeping where its characters start.
    private let hasQuestionMark: Bool
    public let isEmpty: Bool

    /// Spaces around `text` are ignored; text of spaces only is no filter.
    public init(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        isEmpty = trimmed.isEmpty
        guard trimmed.contains(where: { $0 == "*" || $0 == "?" }) else {
            let folded = Self.fold(trimmed).scalars
            part = folded
            hasQuestionMark = false
            asciiPart = folded.allSatisfy { $0 < 0x80 } ? folded.map { UInt8($0) } : nil
            segments = []
            startsWithStar = false
            endsWithStar = false
            return
        }
        // The text is split before it is folded, so that folding cannot make a wildcard of
        // another character.
        var parsed: [[UInt32]] = [[]]
        var literal = ""
        func flushLiteral() {
            guard !literal.isEmpty else { return }
            parsed[parsed.count - 1].append(contentsOf: Self.fold(literal).scalars)
            literal = ""
        }
        for character in trimmed {
            if character == "*" {
                flushLiteral()
                parsed.append([])
            } else if character == "?" {
                flushLiteral()
                parsed[parsed.count - 1].append(Self.anyCharacter)
            } else {
                literal.append(character)
            }
        }
        flushLiteral()
        part = nil
        hasQuestionMark = parsed.contains { $0.contains(Self.anyCharacter) }
        asciiPart = nil
        startsWithStar = trimmed.first == "*"
        endsWithStar = trimmed.last == "*"
        segments = parsed.filter { !$0.isEmpty }
    }

    public func matches(_ name: String) -> Bool {
        if isEmpty { return true }
        // A string bridged from Objective-C has no contiguous bytes to scan until it is copied.
        var name = name
        if !name.isContiguousUTF8 { name.makeContiguousUTF8() }
        if let asciiPart,
           let found = name.utf8.withContiguousStorageIfAvailable({ Self.searchASCII($0, for: asciiPart) }),
           let found {
            return found
        }
        let folded = Self.fold(name, clusters: hasQuestionMark)
        if let part { return Self.contains(folded.scalars, part) }
        return matchesMask(folded)
    }

    // MARK: Folding

    /// The name as folded scalars, and where each original character (grapheme cluster)
    /// starts, so that `?` can take a whole one.
    private struct Folded {
        var scalars: [UInt32] = []
        /// nil: every scalar starts a character (plain ASCII).
        var starts: [Bool]?

        func startsCharacter(_ index: Int) -> Bool { starts?[index] ?? true }
    }

    private static func fold(_ text: String, clusters: Bool = false) -> Folded {
        // Plain ASCII (the usual file name) needs no Foundation: lower-case the bytes. A
        // carriage return is left to the general path, where it may join a line feed.
        var plain = true
        let quick: [UInt32]? = text.utf8.withContiguousStorageIfAvailable { bytes in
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
        if plain, let quick { return Folded(scalars: quick, starts: nil) }
        if !clusters {
            // Where characters start only matters to `?`; one call for the whole name is much
            // cheaper than one per character.
            let key = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            return Folded(scalars: key.unicodeScalars.map { $0.value }, starts: nil)
        }
        var folded = Folded(scalars: [], starts: [])
        for character in text {
            // Foundation is slow in a folder of thousands of names: ASCII characters, even in
            // a name that has others, are lower-cased here.
            if character.isASCII, let ascii = character.asciiValue, ascii != 0x0D, ascii != 0x0A {
                folded.scalars.append(UInt32(ascii >= 0x41 && ascii <= 0x5A ? ascii + 0x20 : ascii))
                folded.starts?.append(true)
                continue
            }
            let one = String(character)
            // No locale: the result is the same on every Mac.
            let key = one.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            let scalars = (key.isEmpty ? one : key).unicodeScalars
            for (index, scalar) in scalars.enumerated() {
                folded.scalars.append(scalar.value)
                folded.starts?.append(index == 0)
            }
        }
        return folded
    }

    // MARK: Matching

    /// Whether `part` (lower-case) is in `bytes` ignoring ASCII case; nil if `bytes` is not
    /// all ASCII, which needs the general path.
    private static func searchASCII(_ bytes: UnsafeBufferPointer<UInt8>, for part: [UInt8]) -> Bool? {
        for byte in bytes where byte >= 0x80 { return nil }
        let count = part.count
        if count == 0 { return true }
        if count > bytes.count { return false }
        return part.withUnsafeBufferPointer { part in
            let first = part[0]
            var start = 0
            let last = bytes.count - count
            while start <= last {
                var byte = bytes[start]
                if byte >= 0x41, byte <= 0x5A { byte &+= 0x20 }
                if byte == first {
                    var offset = 1
                    while offset < count {
                        var other = bytes[start + offset]
                        if other >= 0x41, other <= 0x5A { other &+= 0x20 }
                        if other != part[offset] { break }
                        offset += 1
                    }
                    if offset == count { return true }
                }
                start += 1
            }
            return false
        }
    }

    private static func contains(_ text: [UInt32], _ part: [UInt32]) -> Bool {
        if part.isEmpty { return true }
        if part.count > text.count { return false }
        let first = part[0]
        for start in 0...(text.count - part.count) where text[start] == first {
            var offset = 1
            while offset < part.count, text[start + offset] == part[offset] { offset += 1 }
            if offset == part.count { return true }
        }
        return false
    }

    /// The index just after `segment` if it fits `name` at `start`, else nil. `starts` is nil
    /// when every scalar is a character of its own.
    private static func end(of segment: [UInt32], in name: UnsafeBufferPointer<UInt32>,
                            starts: UnsafeBufferPointer<Bool>?, at start: Int) -> Int? {
        var at = start
        let count = name.count
        for unit in segment {
            guard at < count else { return nil }
            if unit == anyCharacter {
                at += 1
                if let starts { while at < count, !starts[at] { at += 1 } }
            } else if name[at] == unit {
                at += 1
            } else {
                return nil
            }
        }
        return at
    }

    private func matchesMask(_ folded: Folded) -> Bool {
        guard !segments.isEmpty else { return true } // only stars
        return folded.scalars.withUnsafeBufferPointer { name in
            if let starts = folded.starts {
                return starts.withUnsafeBufferPointer { matchesMask(name, starts: $0) }
            }
            return matchesMask(name, starts: nil)
        }
    }

    private func matchesMask(_ name: UnsafeBufferPointer<UInt32>, starts: UnsafeBufferPointer<Bool>?) -> Bool {
        let count = name.count
        var position = 0
        var first = 0
        var last = segments.count - 1 // the segments in between are searched for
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
                var found: Int?
                var start = position
                let segment = segments[index]
                let head = segment[0]
                while start < count {
                    // Most places fail on the first scalar: skip them without a call.
                    if head != Self.anyCharacter, name[start] != head { start += 1; continue }
                    if let after = Self.end(of: segment, in: name, starts: starts, at: start) {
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
