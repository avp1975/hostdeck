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

    /// Paths as text for other apps, one per line. It is likely to be pasted into a terminal, where
    /// each line may run at once:
    /// - A control character, a line break above all, is written as `?`, as `ls` does. A path that
    ///   had one is for reading, not for use.
    /// - One path is otherwise as it is on the server. Of several, those with a character that a
    ///   shell may take for more than itself are quoted, for POSIX shells and fish alike.
    public static func text(for paths: [String]) -> String {
        let paths = paths.map(withoutControls)
        guard paths.count > 1 else { return paths.first ?? "" }
        return paths.map { isPlain($0) ? $0 : quoted($0) }.joined(separator: "\n")
    }

    /// In single quotes, with quotes and backslashes written outside them as `\'` and `\\`: inside, fish
    /// takes a backslash for an escape and POSIX shells do not.
    private static func quoted(_ path: String) -> String {
        var text = "'"
        for scalar in path.unicodeScalars {
            if scalar == "'" || scalar == "\\" { text += "'\\" + String(scalar) + "'" } else { text.unicodeScalars.append(scalar) }
        }
        return text + "'"
    }

    /// Scalar by scalar: a `Character` may hide a control character among others.
    private static func withoutControls(_ path: String) -> String {
        var text = String.UnicodeScalarView()
        for scalar in path.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: text.append("?")
            default: text.append(scalar)
            }
        }
        return String(text)
    }

    private static let plainSigns: Set<Unicode.Scalar> = ["_", "@", "%", "+", "=", ":", ",", ".", "/", "-"]

    /// Nothing in `path` means anything to a shell.
    private static func isPlain(_ path: String) -> Bool {
        var isAfterPlain = false
        for scalar in path.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .decimalNumber:
                isAfterPlain = true
            case .nonspacingMark, .spacingMark, .enclosingMark:
                guard isAfterPlain else { return false }
            default:
                guard plainSigns.contains(scalar) else { return false }
                isAfterPlain = true
            }
        }
        return true
    }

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

    /// More than this is not read.
    static let maxSize = 16 << 20

    /// nil for anything `encoded` would not have made: any app can put data there.
    public init?(_ data: Data) {
        guard data.count <= Self.maxSize,
              let content = try? JSONDecoder().decode(Content.self, from: data), !content.items.isEmpty else { return nil }
        var items: [RemoteItem] = []
        for item in content.items {
            guard Self.isItemPath(item.path), let kind = Self.kind(item.kind) else { return nil }
            items.append(RemoteItem(path: item.path, name: RemotePath.lastName(item.path), kind: kind))
        }
        self.items = items
        isCut = content.isCut
        origin = Origin(withoutKeys: content.server)
    }

    /// The path of something in a folder, as a listing gives it: absolute, and it leads nowhere else.
    private static func isItemPath(_ path: String) -> Bool {
        let names = RemotePath.names(in: path)
        return RemotePath.isAbsolute(path) && !path.utf8.contains(0) && !names.isEmpty
            && !names.contains { $0 == "." || $0 == ".." }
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

    /// The rows that a paste has selected, as long as nothing else was selected after that. They are not
    /// the person's choice, so the next paste may select its own instead.
    public struct Selection: Sendable {
        private var ids: Set<ExactText>?

        public init() {}

        public mutating func pasteSelected(_ items: [RemoteItem]) {
            ids = items.isEmpty ? nil : Set(items.map(\.id))
        }

        /// The selected items are now `now`. Those of the paste that are not `listed` any more have
        /// lost their selection by themselves.
        public mutating func changed(to now: Set<ExactText>, listed: [RemoteItem]) {
            guard let old = ids, old != now else { return }
            ids = !now.isEmpty && old.intersection(listed.map(\.id)) == now ? now : nil
        }

        /// `PastedItems.maySelect`, or a paste has selected `now` meanwhile.
        public func maySelect(start: Set<ExactText>, now: Set<ExactText>, listed: [RemoteItem]) -> Bool {
            ids == now || PastedItems.maySelect(start: start, now: now, listed: listed)
        }
    }

    /// Whether they may be selected when the paste ends: the person has selected nothing else since it
    /// began. `start` and `now` are the selected items; those of `start` that are not `listed` any
    /// more do not count.
    public static func maySelect(start: Set<ExactText>, now: Set<ExactText>, listed: [RemoteItem]) -> Bool {
        start == now || start.intersection(listed.map(\.id)) == now
    }

    /// `name` is one of `names` with a space and something more before its extension (`UniqueName`).
    private static func isMade(_ name: String, from names: Set<ExactText>) -> Bool {
        let (stem, ext) = UniqueName.split(name)
        return stem.indices.contains { stem[$0] == " " && names.contains(ExactText(stem[..<$0] + ext)) }
    }
}
