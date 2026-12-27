import Foundation

/// POSIX absolute-path helpers. `/` is looked for in the UTF-8 bytes: with a combining mark after
/// it, it is another character to Swift, but still a separator to the server.
public enum RemotePath {
    private static let slash = UInt8(ascii: "/")

    public static func isAbsolute(_ path: String) -> Bool { path.utf8.first == slash }

    public static func join(_ base: String, _ name: String) -> String {
        let folder = withoutTrailingSlashes(base)
        return folder.utf8.elementsEqual([slash]) ? "/" + name : folder + "/" + name
    }

    public static func parent(_ path: String) -> String {
        let path = withoutTrailingSlashes(path)
        guard let last = path.utf8.lastIndex(of: slash), last != path.startIndex else { return "/" }
        return String(path[..<last])
    }

    /// The path without the slashes at its end; `/` stays.
    private static func withoutTrailingSlashes(_ path: String) -> Substring {
        var rest = path[...]
        while rest.utf8.last == slash, rest.utf8.count > 1 { rest = rest[..<rest.utf8.index(before: rest.endIndex)] }
        return rest
    }

    /// The names between the slashes; empty ones are left out.
    static func names(in path: String) -> [String] {
        path.utf8.split(separator: slash).map { String(Substring($0)) }
    }

    /// The last name of `path`; `/` for the root.
    public static func lastName(_ path: String) -> String {
        path.utf8.split(separator: slash).last.map { String(Substring($0)) } ?? "/"
    }

    /// Whether an entry of a folder can have this name: not empty, not `.` or `..`, no `/` and no NUL in it. No file
    /// system has other names, but a server may list what it likes. Such a "name" is a path (`../../x`), and joined to
    /// a folder, on the Mac or on the server, it would lead out of it; a NUL ends a path early. Listings leave these
    /// entries out.
    public static func isEntryName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.utf8.contains { $0 == slash || $0 == 0 }
    }

    /// The name of a folder in a listing without the "/" that some servers put after it, as `ls -p` and `ls -F` do. Just
    /// one, and only for folders; whether the rest is a name is for `isEntryName` to say.
    public static func folderName<Bytes: BidirectionalCollection<UInt8>>(_ listed: Bytes) -> Bytes.SubSequence {
        listed.last == slash ? listed.dropLast() : listed[...]
    }

    public static func components(_ path: String) -> [(name: String, path: String)] {
        var result: [(name: String, path: String)] = [("/", "/")]
        var current = "/"
        for name in names(in: path) {
            current = join(current, name)
            result.append((name, current))
        }
        return result
    }

    /// Always single-quoted; `'` becomes `'\''`. Compared literally: with a combining mark after it
    /// a quote is another character to Swift, but not to the shell.
    public static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''", options: .literal) + "'"
    }

    /// Single-quoted for fish, where `\\` and `\'` are escapes inside single quotes: `\`
    /// becomes `\\` and `'` becomes `\'`.
    public static func fishQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "\\", with: "\\\\", options: .literal)
            .replacingOccurrences(of: "'", with: "\\'", options: .literal) + "'"
    }

    /// A typed path («Go to Folder…», «Start Folder»): absolute, `~` or `~/…` (with
    /// `home`), or relative to `base`; `.` and `..` are resolved, repeated and trailing slashes
    /// dropped. Spaces are part of the name and kept; only a trailing line break (from a paste)
    /// is removed. nil for an empty or blank string, and for `~` without `home`.
    public static func resolve(_ typed: String, relativeTo base: String, home: String? = nil) -> String? {
        var text = typed
        while let last = text.last, last.isNewline { text.removeLast() }
        guard !text.allSatisfy(\.isWhitespace) else { return nil }
        let start: String
        if text == "~" || text.utf8.starts(with: "~/".utf8) {
            guard let home else { return nil }
            start = join(home, String(text.unicodeScalars.dropFirst(2)))
        } else {
            start = isAbsolute(text) ? text : join(base, text)
        }
        var parts: [String] = []
        for name in names(in: start) {
            switch name {
            case ".": continue
            case "..": if !parts.isEmpty { parts.removeLast() }
            default: parts.append(name)
            }
        }
        return "/" + parts.joined(separator: "/")
    }
}
