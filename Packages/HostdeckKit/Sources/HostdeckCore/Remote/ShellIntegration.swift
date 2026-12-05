import Foundation

/// A login shell whose prompt Hostdeck can set up to report the terminal's folder.
public enum ShellKind: Sendable {
    case bash, zsh, fish

    /// From the login shell's path (`$SHELL`), by its last component; nil for any other shell.
    public init?(loginShellPath: String) {
        let path = loginShellPath.trimmingCharacters(in: .whitespacesAndNewlines)
        switch path.split(separator: "/").last {
        case "bash": self = .bash
        case "zsh": self = .zsh
        case "fish": self = .fish
        default: return nil
        }
    }
}

/// The per-session prompt hook typed into a new shell (never written to a file on the server).
///
/// Before every prompt the shell prints two invisible sequences: its folder as
/// `ESC ] 1337;CurrentDir=<$PWD> BEL` (iTerm2's form: the path as is, no encoding) and a prompt mark
/// `ESC ] 133;A;hostdeck=<token> BEL` carrying the session's random token, so a mark printed by
/// anything else (`cat` of a file) is not taken for Hostdeck's prompt. `$PWD` is always an
/// argument of `printf '%s'`, never part of the format: `%`, quotes and any bytes pass unchanged.
public enum ShellIntegration {
    /// Asks the server for the login shell; run with `RemoteConnection.runCommand`.
    public static let detectCommand = #"printf '%s' "$SHELL""#

    /// One line (no newline or control characters; it goes after a leading space, see
    /// `RemoteShellCommand.openingLine`), adding the hook to what the user's startup files set up:
    /// - bash: appended to `PROMPT_COMMAND` on a new line of its own (for an array, bash 5.1+, of
    ///   its first element, so the hook still runs among the prompt commands, before ones that
    ///   mark the start of the next command line such as bash-preexec's). The line then deletes
    ///   its own history entry when the shell recorded it (`HISTCONTROL` without `ignorespace`),
    ///   found by the token so that no other entry can go.
    /// - zsh: a function added to `precmd_functions`.
    /// - fish: a function on the `fish_prompt` event.
    /// `token` must be hex digits (`makeToken`): it is written into shell code unquoted.
    public static func setupLine(_ kind: ShellKind, token: String) -> String {
        precondition(isHex(token), "the token must be hex digits")
        switch kind {
        case .bash:
            // The hook is text in PROMPT_COMMAND, not a function: a child bash that inherits an
            // exported PROMPT_COMMAND runs it as well instead of failing on a missing function.
            // `${…-}` for `set -u`; `$((…))` takes the entry number off `history 1`'s line.
            let hook = #"printf "\033]1337;CurrentDir=%s\007\033]133;A;hostdeck=\#(token)\007" "$PWD""#
            return #"PROMPT_COMMAND="${PROMPT_COMMAND-}"$'\n''\#(hook)'; "#
                + #"__hostdeck_h=$(HISTTIMEFORMAT= history 1); "#
                + #"[[ $__hostdeck_h == *hostdeck=\#(token)* ]] && history -d $((${__hostdeck_h%%[^0-9 ]*})); "#
                + "unset __hostdeck_h"
        case .zsh:
            return #"__hostdeck_prompt() { printf '\033]1337;CurrentDir=%s\007\033]133;A;hostdeck=\#(token)\007' "$PWD"; }; "#
                + "precmd_functions+=(__hostdeck_prompt)"
        case .fish:
            return "function __hostdeck_prompt --on-event fish_prompt; "
                + #"printf '\e]1337;CurrentDir=%s\a\e]133;A;hostdeck=\#(token)\a' "$PWD"; end"#
        }
    }

    private static func isHex(_ token: String) -> Bool {
        !token.isEmpty && token.utf8.allSatisfy {
            (0x30...0x39).contains($0) || (0x41...0x46).contains($0) || (0x61...0x66).contains($0)
        }
    }

    /// A new session token: 16 random hex digits.
    public static func makeToken() -> String {
        String(format: "%016llx", UInt64.random(in: .min ... .max))
    }
}

extension RemoteShellCommand {
    /// The line written into a new shell: ` <setup>; cd -- '<path>' && clear\n`, without
    /// `cd -- '<path>' &&` when `path` is nil and without `<setup>; ` when `setup` is nil (then it
    /// is exactly `cd(path)`); nil when there is nothing to type or the path is not safe for the
    /// terminal (`isSafeForTerminal`). The leading space keeps the line out of the history where
    /// the shell ignores such lines; `clear` wipes the typed line off the screen.
    public static func openingLine(cd path: String?, setup: String?) -> String? {
        guard let setup else { return path.flatMap(cd) }
        guard let path else { return " \(setup); clear\n" }
        return copyableCd(path).map { " \(setup); \($0) && clear\n" }
    }
}
