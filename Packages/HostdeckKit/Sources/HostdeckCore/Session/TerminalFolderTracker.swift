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
/// - Type-ahead: the hook also prints a keyed `C` when the shell starts a command line it read.
///   The non-empty lines the user sends (a line end after other bytes since the last line end
///   or mark) are counted; each keyed `C` takes one off. A keyed `A` sets `isAtPrompt` only when
///   none is left and no text follows the last line end, then starts the count afresh: a line
///   that a program read itself (a `sudo` password, vim's `:wq`, a here-doc line, newlines of a
///   bracketed paste) blocks the prompt after it, and the next one waits the longer delay below. Ctrl-C drops the count and the text
///   (the terminal flushes its input on an interrupt); Ctrl-U drops the text only.
/// - A shell without command marks (bash before 4.4 has no `PS0`): after the user's first line
///   `isAtPrompt` is never set, as a line typed ahead could not be told from an idle prompt.
///   A keyed `A` that drops lines the user sent also counts as a shell without command marks
///   until the next keyed `C`: a child shell that inherited the exported `PROMPT_COMMAND` but
///   not `PS0` prints keyed `A`s and no `C`s.
/// - `canTypeCommand` also waits `settleDelay` after the prompt: a line typed ahead is read at
///   once, and its `C` follows the `A` within that time. After a keyed `A` that dropped lines
///   the user sent, it waits `typeAheadSettleDelay` instead, until the user sends a line begun
///   at a settled prompt: a further line typed ahead is read only once the prompt is drawn, which a
///   slow prompt (a git status, a fish prompt) may delay, and a line sent while others still wait
///   is typed ahead too.
public struct TerminalFolderTracker: Sendable {
    /// How long a prompt must stay quiet before a command may be typed into it.
    public static let settleDelay: Duration = .milliseconds(300)
    /// How long a prompt must stay quiet while lines typed ahead may still wait to be read.
    public static let typeAheadSettleDelay: Duration = .seconds(2)

    private let token: String?
    private let clock: @Sendable () -> ContinuousClock.Instant
    public private(set) var folder: String?
    /// The last event was a prompt mark with this token, with no line left to read, and nothing
    /// was typed since.
    public private(set) var isAtPrompt = false
    /// When `isAtPrompt` was set.
    private var promptStart: ContinuousClock.Instant?
    /// Non-empty lines sent since the last keyed prompt mark that no keyed command mark has
    /// taken off yet.
    private var pendingLines: Int
    /// Bytes other than line ends since the last line end or mark: the next line end counts.
    private var lineHasText = false
    /// Text after the last line end that was not cleared (Ctrl-C, Ctrl-U): it is still on the
    /// line the shell reads next.
    private var textOnLine = false
    /// The user has sent a non-empty line.
    private var userSentLine = false
    /// A command mark with this token was seen since the last prompt mark that dropped lines
    /// the user sent: the shell reports its commands.
    private var sawCommandMark = false
    /// Lines Hostdeck itself wrote that wait behind the setup line: the first keyed prompt
    /// drops them without suspecting the user's type-ahead.
    private var openingLines: Int
    /// A prompt mark dropped lines the user sent, and the user has sent no line begun at an idle
    /// prompt since: the prompt must stay quiet for `typeAheadSettleDelay`.
    private var droppedTypeAhead = false
    /// The line being typed was begun at a settled prompt (`canTypeCommand`): no line typed ahead
    /// waits before it.
    private var lineBegunAtPrompt = false

    /// `pendingLines`: lines Hostdeck wrote that the shell reads after its first keyed prompt
    /// (the opening `cd`, behind the setup line). `clock`: the time source for `settleDelay`.
    public init(token: String?, pendingLines: Int = 0,
                clock: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.token = token
        self.pendingLines = max(pendingLines, 0)
        self.openingLines = max(pendingLines, 0)
        self.clock = clock
    }

    /// `isAtPrompt`, and the prompt has been quiet for `settleDelay`: a command may be typed.
    public var canTypeCommand: Bool {
        guard isAtPrompt, let promptStart else { return false }
        return clock() - promptStart >= (droppedTypeAhead ? Self.typeAheadSettleDelay : Self.settleDelay)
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
        guard let slash = afterScheme.utf8.firstIndex(of: UInt8(ascii: "/")),
              let path = afterScheme[slash...].removingPercentEncoding else { return }
        setFolder(path)
    }

    /// The user typed or pasted `bytes` into the terminal: the shell is no longer known to wait
    /// at its prompt, and each non-empty line counts (type-ahead).
    public mutating func userTyped(_ bytes: some Sequence<UInt8>) {
        if canTypeCommand { lineBegunAtPrompt = true }
        isAtPrompt = false
        for byte in bytes {
            switch byte {
            case 0x0D, 0x0A:  // Return, newline
                if lineHasText {
                    pendingLines += 1
                    userSentLine = true
                    if lineBegunAtPrompt { droppedTypeAhead = false }
                }
                lineHasText = false
                textOnLine = false
                lineBegunAtPrompt = false
            case 0x03:  // Ctrl-C: the terminal flushes its input
                pendingLines = 0
                openingLines = 0
                lineHasText = false
                textOnLine = false
                lineBegunAtPrompt = false
            case 0x15:  // Ctrl-U: clears the line being typed
                lineHasText = false
                textOnLine = false
                lineBegunAtPrompt = false
            default:
                lineHasText = true
                textOnLine = true
            }
        }
    }

    private mutating func setFolder(_ path: String) {
        guard RemotePath.isAbsolute(path), RemoteShellCommand.isSafeForTerminal(path) else { return }
        folder = path
    }

    /// `A[;key=value…]` starts a prompt; `C[;key=value…]` starts a command. Other kinds change
    /// nothing.
    private mutating func promptMark(_ text: String) {
        let fields = text.split(separator: ";", omittingEmptySubsequences: false)
        let keys = fields.dropFirst().filter { $0.hasPrefix("hostdeck=") }
        let keyed = token.map { token in keys.contains { $0 == "hostdeck=\(token)" } } ?? false
        switch fields.first {
        case "A":
            if keys.isEmpty { return }  // unkeyed: never sets, keeps a prompt already reached
            guard keyed else {
                isAtPrompt = false
                return
            }
            isAtPrompt = pendingLines == 0 && !textOnLine && (sawCommandMark || !userSentLine)
            promptStart = isAtPrompt ? clock() : nil
            if pendingLines > openingLines {
                // Lines the user sent were not all reported: a shell (or child shell) without
                // command marks, or lines a program read; more may still wait.
                sawCommandMark = false
                droppedTypeAhead = true
            }
            pendingLines = 0
            openingLines = 0
            lineHasText = false
            lineBegunAtPrompt = false
        case "C":
            isAtPrompt = false
            guard keyed else { return }
            pendingLines = max(pendingLines - 1, 0)
            openingLines = max(openingLines - 1, 0)
            lineHasText = false
            lineBegunAtPrompt = false
            sawCommandMark = true
        default:
            break
        }
    }
}
