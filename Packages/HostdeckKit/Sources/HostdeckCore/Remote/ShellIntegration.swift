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
            let hook = #"printf "\033]1337;CurrentDir=%s\007\033]133;A;hostdeck=\#(token)\007" "$PWD""#
            // An array (run element by element since bash 5.1): the hook becomes an element of
            // its own. A string (or an array of one, which older bash also runs): a line of its
            // own. Either way after the user's commands, so they still see `$?`, but before a
            // trailing `__bp_interactive_mode`, which arms bash-preexec's DEBUG trap for the next
            // command line. `eval`/`printf -v` fail quietly on a read-only PROMPT_COMMAND (a
            // plain assignment would stop the whole line, its `cd` included). `${…+x}` before
            // `${#…[@]}`, which `set -u` rejects for an unset variable.
            return #"__hostdeck_c='\#(hook)'; "#
                + #"if ((BASH_VERSINFO[0]*100+BASH_VERSINFO[1]>500)) && [[ ${PROMPT_COMMAND+x} ]] && "#
                + #"__hostdeck_p=("${PROMPT_COMMAND[@]}") && ((${#__hostdeck_p[@]}>1)); then "#
                + #"__hostdeck_n=${#__hostdeck_p[@]}; "#
                + #"[[ ${__hostdeck_p[__hostdeck_n-1]} == __bp_interactive_mode ]] || __hostdeck_n=$((__hostdeck_n+1)); "#
                + #"eval 'PROMPT_COMMAND=("${__hostdeck_p[@]:0:__hostdeck_n-1}" "$__hostdeck_c" "${__hostdeck_p[@]:__hostdeck_n-1}")' 2>/dev/null; "#
                + #"else __hostdeck_p=${PROMPT_COMMAND-}; __hostdeck_q=${__hostdeck_p%__bp_interactive_mode}; "#
                + #"printf -v PROMPT_COMMAND '%s\n%s\n%s' "$__hostdeck_q" "$__hostdeck_c" "${__hostdeck_p#"$__hostdeck_q"}" 2>/dev/null; fi; "#
                // The line's own history entry, found by the token (`$HISTCMD` is off by one in
                // bash 3.2); its number is taken off `history 1`'s line.
                + #"__hostdeck_h=$(HISTTIMEFORMAT= history 1); "#
                + #"[[ $__hostdeck_h == *hostdeck=\#(token)* ]] && history -d $((${__hostdeck_h%%[^0-9 ]*})); "#
                + "unset __hostdeck_c __hostdeck_p __hostdeck_n __hostdeck_q __hostdeck_h"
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
