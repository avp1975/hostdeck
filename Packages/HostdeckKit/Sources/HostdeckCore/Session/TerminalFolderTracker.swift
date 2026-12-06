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
/// - Type-ahead: after a keyed mark the first line end the user sends is the line the shell
///   reads (its command starts). Any line ended after that, before the next keyed mark, waits
///   in the terminal's input and is read at a later prompt, by the shell or by the program it
///   starts. Each keyed mark consumes one such line and does not set `isAtPrompt` while one is
///   left, nor while text after the last line end is on the line. Ctrl-C drops everything (the
///   terminal flushes its input on an interrupt); Ctrl-U drops only the text after the last
///   line end. A program reading lines itself (an editor, a password prompt) is counted as
///   type-ahead too: typing then stays blocked until Ctrl-C or the shell has drained the count.
public struct TerminalFolderTracker: Sendable {
    private let token: String?
    public private(set) var folder: String?
    /// The last event was a prompt mark with this token, and nothing was typed since.
    public private(set) var isAtPrompt = false
    /// The shell is reading the user's line at a keyed prompt: the next line end starts a command.
    private var readingLine = false
    /// Lines ended while no keyed prompt was reading one: they wait in the terminal's input.
    private var queuedLines: Int
    /// Text typed after the last line end.
    private var partialLine = false

    /// `queuedLines`: lines already written to the shell before its first keyed prompt that it
    /// reads at a later one (a command queued behind a setup line).
    public init(token: String?, queuedLines: Int = 0) {
        self.token = token
        self.queuedLines = max(queuedLines, 0)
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
    /// at its prompt. The first line end after a keyed prompt is the line the shell reads; later
    /// ones are queued (type-ahead), as is text after the last line end.
    public mutating func userTyped(_ bytes: some Sequence<UInt8>) {
        isAtPrompt = false
        for byte in bytes {
            switch byte {
            case 0x0D, 0x0A:  // Return, newline
                if readingLine { readingLine = false } else { queuedLines += 1 }
                partialLine = false
            case 0x03:  // Ctrl-C: the terminal flushes its input; a prompt keeps reading
                queuedLines = 0
                partialLine = false
            case 0x15:  // Ctrl-U: clears the line being typed, not lines already ended
                partialLine = false
            default:
                partialLine = true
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
            guard let key, keys.contains(where: { $0 == key }) else {
                isAtPrompt = false
                return
            }
            if queuedLines > 0 {  // the shell reads a line typed ahead
                queuedLines -= 1
                readingLine = false
                isAtPrompt = false
            } else {
                readingLine = true
                isAtPrompt = !partialLine
            }
        case "C":
            isAtPrompt = false
        default:
            break
        }
    }
}
