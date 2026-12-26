import Foundation

/// An item of the person's own that may still have a temporary name (`.hostdeck-…`) on the server. It gets a proper one
/// as soon as that is possible, but only while its tab stays open and connected to that server.
public struct HiddenItem: Equatable, Sendable {
    public let name: String
    public let hiddenName: String
    public let folder: String

    /// `path`: where it may be now; `original`: where it was.
    init(path: String, original: String) {
        name = RemotePath.lastName(original)
        hiddenName = RemotePath.lastName(path)
        folder = RemotePath.parent(path)
    }

    /// More are only counted.
    private static let mostNamed = 5

    /// Names the items and says what leaving them means; nil when there are none.
    public static func warning(_ items: [HiddenItem]) -> String? {
        guard !items.isEmpty else { return nil }
        var lines = items.prefix(mostNamed).map { item in
            loc("“\(DisplayedName.text(for: item.name))” in the folder \(DisplayedName.text(for: item.folder)) may now be called “\(item.hiddenName)”.")
        }
        if items.count > mostNamed { lines.append(loc("and \(items.count - mostNamed) more")) }
        lines.append(loc("Hostdeck puts this right as soon as it can, but only while the tab stays open."))
        return lines.joined(separator: "\n")
    }
}
