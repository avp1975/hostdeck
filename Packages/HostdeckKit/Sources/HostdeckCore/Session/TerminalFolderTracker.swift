import Foundation

/// What the terminal's shell has reported about itself: its folder, and whether it is waiting at
/// Hostdeck's prompt.
///
/// - The folder comes from any report: OSC 7 (`file://host/path`, percent-encoded) or OSC 1337
///   `CurrentDir=path` (as is), from Hostdeck's prompt hook (`ShellIntegration`) or from the
///   server's own setup. A path that is not absolute or holds control characters is ignored.
/// - `isAtPrompt` is set only by an OSC 133 `A` mark (prompt start) carrying this session's token
///   (`hostdeck=<token>`); a command start (`C`), typing and a mark with another token clear it.
///   A mark without any token never sets it, but leaves it set: the shell's own mark for the same
///   prompt (fish 4, terminal integrations) is drawn after Hostdeck's, while output that could
///   carry a mark (`cat` of a file) always follows typing or a `C`. Folder reports leave it as
///   it is. Without a token it is never set.
/// - Type-ahead: text typed while a command runs stays in the shell's line editor and shows up
///   at the next prompt. So a keyed mark does not set `isAtPrompt` while the input since the
///   last keyed mark left text on the line: bytes after its last line end (`\r`, `\n`) or line
///   clear (Ctrl-C, Ctrl-U), or no line end at all. Input that ends with one (`ls\r`) is clean.
public struct TerminalFolderTracker: Sendable {
    private let token: String?
    public private(set) var folder: String?
    /// The last event was a prompt mark with this token, and nothing was typed since.
    public private(set) var isAtPrompt = false
    /// The user's input since the last keyed prompt mark left text on the line.
    private var inputPending = false

    public init(token: String?) {
        self.token = token
    }

    /// An OSC sequence with its payload (the bytes after `code;`): 7, 1337 and 133; others are ignored.
    public mutating func handleOSC(code: Int, payload: ArraySlice<UInt8>) {
        guard let text = String(validating: payload, as: UTF8.self) else { return }
        switch code {
        case 7:
            hostDirectory(text)
        case 1337:
            let key = "CurrentDir="
            if text.hasPrefix(key) { setFolder(String(text.dropFirst(key.count))) }
        case 133:
            promptMark(text)
        default:
            break
        }
    }

    /// The OSC 7 text (`file://host/path`), as SwiftTerm reports it for the host's current directory.
    public mutating func hostDirectory(_ url: String) {
        let scheme = "file://"
        guard url.lowercased().hasPrefix(scheme) else { return }
        let afterScheme = url.dropFirst(scheme.count)
        guard let slash = afterScheme.firstIndex(of: "/"),
              let path = afterScheme[slash...].removingPercentEncoding else { return }
        setFolder(path)
    }

    /// The user typed or pasted `bytes` into the terminal: the shell is no longer known to wait
    /// at its prompt, and text left after the last line end stays on the line (type-ahead).
    public mutating func userTyped(_ bytes: some Sequence<UInt8>) {
        isAtPrompt = false
        for byte in bytes {
            switch byte {
            case 0x0D, 0x0A, 0x03, 0x15: inputPending = false  // Return, newline, Ctrl-C, Ctrl-U
            default: inputPending = true
            }
        }
    }

    private mutating func setFolder(_ path: String) {
        guard path.hasPrefix("/"), RemoteShellCommand.isSafeForTerminal(path) else { return }
        folder = path
    }

    /// `A[;key=value…]` starts a prompt; `C` starts a command. Other kinds change nothing.
    private mutating func promptMark(_ text: String) {
        let fields = text.split(separator: ";", omittingEmptySubsequences: false)
        switch fields.first {
        case "A":
            let keys = fields.dropFirst().filter { $0.hasPrefix("hostdeck=") }
            if keys.isEmpty { return }  // unkeyed: never sets, keeps a prompt already reached
            let key = token.map { "hostdeck=\($0)" }
            let keyed = key.map { key in keys.contains { $0 == key } } ?? false
            isAtPrompt = keyed && !inputPending
        case "C":
            isAtPrompt = false
        default:
            break
        }
    }
}
