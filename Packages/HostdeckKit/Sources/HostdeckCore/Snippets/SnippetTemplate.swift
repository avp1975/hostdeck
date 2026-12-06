import Foundation

public enum SnippetError: Error, Equatable, Sendable, LocalizedError {
    case noSelection
    case noFolder
    case pathHasControlCharacter(String)
    case answerHasControlCharacter(String)
    case missingAnswer(String)

    public var errorDescription: String? {
        switch self {
        case .noSelection: loc("The command needs selected files, but nothing is selected.")
        case .noFolder: loc("The command needs the current folder, but it is not known.")
        case let .pathHasControlCharacter(path):
            loc("The path \(path.debugDescription) contains a line break or control character, which Hostdeck does not type into the terminal.")
        case let .answerHasControlCharacter(name): loc("The answer for «\(name)» contains a line break or control character, which Hostdeck does not type into the terminal.")
        case let .missingAnswer(name): loc("No answer for «\(name)».")
        }
    }
}

/// Placeholders in a snippet command: `{folder}`, `{selection}` and `{?Name}`.
///
/// `{{` gives `{` and `}}` gives `}`. A question name is any text without `{`, `}` or a line
/// break, trimmed and not empty; `{?}` and every other `{…}` stay as written.
public enum SnippetTemplate {
    private enum Token {
        case text(String)
        case folder, selection
        case question(String)
    }

    public static func questions(in command: String) -> [String] {
        var seen: [String] = []
        for case let .question(name) in tokens(command) where !seen.contains(name) { seen.append(name) }
        return seen
    }

    public static func usesSelection(_ command: String) -> Bool {
        tokens(command).contains { if case .selection = $0 { true } else { false } }
    }

    /// `shell` nil (unknown) quotes the POSIX way; fish only when the shell is known to be fish.
    /// Line ends at the end of the text, and lines of only spaces or tabs after the last one with
    /// anything else, are dropped: a Return left at the end of the command must not make a one-line
    /// command a multi-line paste.
    public static func expand(
        _ command: String, folder: String?, selection: [String], answers: [String: String], shell: ShellKind?
    ) throws(SnippetError) -> String {
        func quote(_ path: String) throws(SnippetError) -> String {
            if hasControlCharacter(path) { throw .pathHasControlCharacter(path) }
            return shell == .fish ? RemotePath.fishQuote(path) : RemotePath.shellQuote(path)
        }
        var out = ""
        for token in tokens(command) {
            switch token {
            case let .text(text): out += text
            case .folder:
                guard let folder else { throw .noFolder }
                out += try quote(folder)
            case .selection:
                guard !selection.isEmpty else { throw .noSelection }
                var quoted: [String] = []
                for path in selection { quoted.append(try quote(path)) }
                out += quoted.joined(separator: " ")
            case let .question(name):
                guard let answer = answers[name] else { throw .missingAnswer(name) }
                if hasControlCharacter(answer) { throw .answerHasControlCharacter(name) }
                out += answer
            }
        }
        return trimmingTrailingBlankLines(out)
    }

    /// The line ends a shell or a line editor may act on.
    private static let lineEnds: Set<Unicode.Scalar> = ["\n", "\r", "\u{2028}", "\u{2029}"]

    /// `text` cut at the line end that follows its last character other than a space, a tab or a
    /// line end (or at its first line end, when it has no such character).
    private static func trimmingTrailingBlankLines(_ text: String) -> String {
        let scalars = text.unicodeScalars
        let lastContent = scalars.lastIndex { !lineEnds.contains($0) && $0 != " " && $0 != "\t" }
        let rest = lastContent.map { scalars.index(after: $0) } ?? scalars.startIndex
        guard let cut = scalars[rest...].firstIndex(where: lineEnds.contains) else { return text }
        return String(scalars[..<cut])
    }

    /// Controls (including tab), DEL, C1 controls and line separators: the terminal or readline
    /// acts on them even inside quotes, and remote file names are not trusted.
    private static func hasControlCharacter(_ text: String) -> Bool {
        text.unicodeScalars.contains {
            $0.value < 0x20 || (0x7f...0x9f).contains($0.value) || $0.value == 0x2028 || $0.value == 0x2029
        }
    }

    private static func tokens(_ command: String) -> [Token] {
        var result: [Token] = []
        var text = ""
        func flush() { if !text.isEmpty { result.append(.text(text)); text = "" } }
        let chars = Array(command)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            let next = i + 1 < chars.count ? chars[i + 1] : nil
            if c == "{", next == "{" { text.append("{"); i += 2; continue }
            if c == "}", next == "}" { text.append("}"); i += 2; continue }
            if c == "{", let close = chars[(i + 1)...].firstIndex(where: { $0 == "}" || $0 == "{" || $0.isNewline }),
               chars[close] == "}" {
                let body = String(chars[(i + 1)..<close])
                if body == "folder" {
                    flush(); result.append(.folder); i = close + 1; continue
                } else if body == "selection" {
                    flush(); result.append(.selection); i = close + 1; continue
                } else if body.hasPrefix("?") {
                    let name = body.dropFirst().trimmingCharacters(in: .whitespaces)
                    if !name.isEmpty { flush(); result.append(.question(name)); i = close + 1; continue }
                }
            }
            text.append(c)
            i += 1
        }
        flush()
        return result
    }
}
