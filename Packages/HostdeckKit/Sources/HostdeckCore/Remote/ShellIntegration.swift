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

    /// One line of at most 700 bytes, well under the 1024-byte line limit of a terminal in
    /// canonical mode on macOS (no newline or control characters; it goes
    /// after a leading space, see `RemoteShellCommand.openingLine`), adding the hook to what the user's startup files set up:
    /// - bash: the hook is text added to `PROMPT_COMMAND` (not a function, so a child bash that
    ///   inherits an exported PROMPT_COMMAND runs it too instead of failing), after the user's
    ///   commands and before bash-preexec's trailing `__bp_interactive_mode`; a read-only
    ///   PROMPT_COMMAND is left alone without an error. The line then deletes its own history
    ///   entry when the shell recorded it (`HISTCONTROL` without `ignorespace`), found by the
    ///   token so that no other entry can go.
    /// - zsh: a function added to `precmd_functions`.
    /// - fish: a function on the `fish_prompt` event.
    /// `token` must be hex digits (`makeToken`): it is written into shell code unquoted.
    public static func setupLine(_ kind: ShellKind, token: String) -> String {
        precondition(isHex(token), "the token must be hex digits")
        switch kind {
        case .bash:
            let hook = #"printf "\e]1337;CurrentDir=%s\a\e]133;A;hostdeck=\#(token)\a" "$PWD""#
            // The hook goes into the last element of PROMPT_COMMAND (bash 5.1+ runs every element
            // of an array; older bash only the first, so there it is the string or element 0):
            // after the user's commands, so they still see `$?`, but before a trailing
            // `__bp_interactive_mode`, which arms bash-preexec's DEBUG trap for the next command
            // line. A string stays a string (no subscript for element 0). `printf -v` fails
            // quietly on a read-only PROMPT_COMMAND, where an assignment would stop the whole
            // line. `${…+x}` and the copy because `set -u` rejects `${#PROMPT_COMMAND[@]}`. The
            // line's own history entry is found by the token (`$HISTCMD` is off by one in bash
            // 3.2), its number taken off `history 1`'s line.
            return #"__hd_c='\#(hook)'; __hd_n=0; __hd_v=PROMPT_COMMAND; "#
                + #"((BASH_VERSINFO*100+BASH_VERSINFO[1]>500)) && [[ ${PROMPT_COMMAND+x} ]] && "#
                + #"__hd_p=("${PROMPT_COMMAND[@]}") && __hd_n=$((${#__hd_p[@]}-1)) && ((__hd_n)) && __hd_v+="[$__hd_n]"; "#
                + #"__hd_p=${PROMPT_COMMAND[__hd_n]-}; __hd_q=${__hd_p%__bp_interactive_mode}; "#
                + #"printf -v "$__hd_v" '%s\n%s\n%s' "$__hd_q" "$__hd_c" "${__hd_p#"$__hd_q"}" 2>/dev/null; "#
                + #"__hd_h=$(HISTTIMEFORMAT= history 1); "#
                + #"[[ $__hd_h == *hostdeck=\#(token)* ]] && history -d $((${__hd_h%%[^0-9 ]*})); "#
                + "unset __hd_c __hd_n __hd_v __hd_p __hd_q __hd_h"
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
    /// What is written into a new shell, in one write: ` <setup>\n` followed by exactly `cd(path)`;
    /// ` <setup>; clear\n` without a path; exactly `cd(path)` without a setup; nil when there is
    /// nothing to type or the path is not safe for the terminal (`isSafeForTerminal`). The `cd`
    /// is a line of its own so that its length never adds to the setup's: a terminal still in
    /// canonical mode (the shell not yet reading) cuts a line at its limit, 1024 bytes on macOS.
    /// The leading spaces keep the lines out of the history where the shell ignores such lines;
    /// `clear` wipes them off the screen.
    public static func openingLine(cd path: String?, setup: String?) -> String? {
        guard let setup else { return path.flatMap(cd) }
        guard let path else { return " \(setup); clear\n" }
        return cd(path).map { " \(setup)\n" + $0 }
    }
}
