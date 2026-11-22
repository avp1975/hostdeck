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
    /// terminal (`isSafeForTerminal`) — then nothing may be written.
    public static func cd(_ path: String) -> String? {
        guard isSafeForTerminal(path) else { return nil }
        return " cd -- \(RemotePath.shellQuote(path)) && clear\n"
    }

    /// The command «Open in Terminal» copies for the user to paste; nil like `cd`.
    public static func copyableCd(_ path: String) -> String? {
        guard isSafeForTerminal(path) else { return nil }
        return "cd -- \(RemotePath.shellQuote(path))"
    }
}
