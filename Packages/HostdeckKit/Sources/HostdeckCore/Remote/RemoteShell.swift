import Foundation

public protocol RemoteShell: AnyObject, Sendable {
    /// Finishes on exit, close or connection loss.
    var output: AsyncStream<[UInt8]> { get }
    func write(_ bytes: [UInt8]) async throws(RemoteError)
    func resize(cols: Int, rows: Int) async throws(RemoteError)
    func close() async
}

public enum RemoteShellCommand {
    /// Shown instead of a `cd` into a folder whose path is not safe for the terminal.
    public static var unsafeFolderNotice: String { loc("The folder name contains control characters — open it manually.") }

    /// Whether `path` may be typed into a terminal. Quoting protects it from the shell parser,
    /// but not from the terminal's line discipline or readline: a C0 control character
    /// (U+0000–U+001F: ^C, ^U, Esc, newline…) or DEL would act as a key press.
    public static func isSafeForTerminal(_ path: String) -> Bool {
        !path.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    /// The line written into a new shell to enter `path`; nil when the path is not safe for the
    /// terminal (`isSafeForTerminal`) — then nothing may be written. `shell`: the login shell
    /// when known (fish quotes differently); nil quotes for sh, bash and zsh.
    public static func cd(_ path: String, shell: ShellKind? = nil) -> String? {
        guard isSafeForTerminal(path) else { return nil }
        return " cd -- \(quote(path, for: shell)) && clear\n"
    }

    /// The command «Open in Terminal» copies for the user to paste, or types for `shell`; nil
    /// like `cd`.
    public static func copyableCd(_ path: String, shell: ShellKind? = nil) -> String? {
        guard isSafeForTerminal(path) else { return nil }
        return "cd -- \(quote(path, for: shell))"
    }

    private static func quote(_ path: String, for shell: ShellKind?) -> String {
        shell == .fish ? RemotePath.fishQuote(path) : RemotePath.shellQuote(path)
    }
}
