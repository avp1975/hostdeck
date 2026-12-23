import Foundation

/// POSIX absolute-path helpers.
public enum RemotePath {
    public static func join(_ base: String, _ name: String) -> String {
        var b = base
        while b.count > 1, b.hasSuffix("/") { b.removeLast() }
        return b == "/" ? "/" + name : b + "/" + name
    }

    public static func parent(_ path: String) -> String {
        var p = path
        while p.count > 1, p.hasSuffix("/") { p.removeLast() }
        guard let idx = p.lastIndex(of: "/"), p != "/" else { return "/" }
        return idx == p.startIndex ? "/" : String(p[..<idx])
    }

    public static func components(_ path: String) -> [(name: String, path: String)] {
        var result: [(name: String, path: String)] = [("/", "/")]
        var current = "/"
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            current = join(current, String(part))
            result.append((String(part), current))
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
        if text == "~" || text.hasPrefix("~/") {
            guard let home else { return nil }
            start = text == "~" ? home : join(home, String(text.dropFirst(2)))
        } else {
            start = text.hasPrefix("/") ? text : join(base, text)
        }
        var parts: [Substring] = []
        for part in start.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..": if !parts.isEmpty { parts.removeLast() }
            default: parts.append(part)
            }
        }
        return "/" + parts.joined(separator: "/")
    }
}
