import Foundation

/// The names left out when two folders are compared: a person types them, separated by commas.
///
/// In a mask `*` stands for any run of characters (also none) and `?` for exactly one. A name is compared as a whole,
/// in whatever folder it is; letter case and the spelling of a letter (composed, decomposed) make no difference.
/// Letters with and without a mark on them do: these rules decide what is kept from being deleted.
public struct SkipRules: Equatable, Sendable {
    public static let standard = ".git, node_modules"

    private let masks: [[Character]]

    public init(_ text: String) {
        masks = Self.names(in: text).map(Self.characters)
    }

    private static func names(in text: String) -> [String] {
        text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// `text` as it is, and at its end the names of `other` that it does not have.
    static func text(_ text: String, adding other: String) -> String {
        var known = Set(names(in: text).map(characters))
        let missing = names(in: other).filter { known.insert(characters($0)).inserted }
        return missing.isEmpty ? text : (names(in: text) + missing).joined(separator: ", ")
    }

    public func skips(_ name: String) -> Bool {
        guard !masks.isEmpty else { return false }
        let name = Self.characters(name)
        return masks.contains { Self.fits(name, $0) }
    }

    /// `Character` compares both spellings of a letter as equal.
    private static func characters(_ text: String) -> [Character] { Array(text.lowercased()) }

    private static func fits(_ name: [Character], _ mask: [Character]) -> Bool {
        var n = 0, m = 0
        /// The latest star, and how far into the name it reaches.
        var star: (mask: Int, name: Int)?
        while n < name.count {
            if m < mask.count, mask[m] == "*" {
                star = (m, n)
                m += 1
            } else if m < mask.count, mask[m] == "?" || mask[m] == name[n] {
                m += 1
                n += 1
            } else if let last = star {
                // An earlier star need not be tried again: what follows it was found at the first possible place.
                star = (last.mask, last.name + 1)
                m = last.mask + 1
                n = last.name + 1
            } else {
                return false
            }
        }
        return mask[m...].allSatisfy { $0 == "*" }
    }
}
