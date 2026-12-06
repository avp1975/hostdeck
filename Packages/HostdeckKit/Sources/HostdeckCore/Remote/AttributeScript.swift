import Foundation

public enum SudoMode: Sendable { case none, noPassword, withPassword }

/// POSIX scripts that change permissions and ownership on the server. Symbolic links are
/// never followed or changed.
///
/// The tools' error messages are bounded: a refused `chown -R` on a big tree writes a line per
/// file, more than a command may write. They are collected in a temporary file (descriptor 3),
/// and only the first `errorLines` lines (at most `errorBytes` bytes), followed by the first
/// permission refusal, reach standard error. Without a temporary file they go to standard error
/// as they are. Standard input is never read (sudo reads its password from it).
public enum AttributeScript {
    static let errorLines = 20
    static let errorBytes = 8192

    public static func script(for change: AttributeChange, items: [RemoteItem]) -> String {
        var lines = ["rc=0", #"e=$(mktemp 2>/dev/null) && [ -n "$e" ] && exec 3>"$e" || { e=; exec 3>&2; }"#]
        for item in items { lines += self.lines(for: change, item: item) }
        lines.append("exec 3>&-")
        lines.append(#"if [ -n "$e" ]; then head -n \#(errorLines) "$e" | head -c \#(errorBytes) >&2; "# +
                     #"grep -E 'Operation not permitted|Permission denied' "$e" | head -n 1 >&2; rm -f -- "$e"; fi"#)
        lines.append("[ \"$rc\" = 0 ]")
        return lines.joined(separator: "\n")
    }

    /// The lines `script` has for `item` (none when there is nothing to change on it).
    static func lines(for change: AttributeChange, item: RemoteItem) -> [String] {
        // chmod and chown follow links, so a link item is left alone entirely.
        if case .symlink = item.kind { return [] }
        var lines: [String] = []
        let owner = change.owner.flatMap { OwnerName.isValid($0) ? $0 : nil }
        let group = change.group.flatMap { OwnerName.isValid($0) ? $0 : nil }
        let path = RemotePath.shellQuote(item.path)
        let isDir = item.kind == .directory
        let r = change.recursive && isDir ? "-R " : ""
        if let owner {
            let spec = group.map { "\(owner):\($0)" } ?? owner
            lines.append("chown \(r)-- \(spec) \(path) 2>&3 || rc=1")
        } else if let group {
            lines.append("chgrp \(r)-- \(group) \(path) 2>&3 || rc=1")
        }
        // chown clears setuid/setgid, so chmod runs after it.
        if let edit = change.permissions, edit.isChanged {
            // Without known permissions the result of a bit edit cannot be computed;
            // only a whole-mode octal override can still be applied.
            if item.permissions != nil || edit.octal != nil {
                let old = item.permissions ?? Permissions(mode: 0)
                let new = edit.applied(to: old)
                if item.permissions == nil || new != old {
                    lines.append("chmod -- \(chmodMode(new, directory: isDir)) \(path) 2>&3 || rc=1")
                }
            }
        }
        if change.recursive && isDir {
            if let m = change.innerFileMode {
                lines.append("find -P -- \(path) -mindepth 1 ! -type l -type f -exec chmod -- \(chmodMode(m, directory: false)) {} + 2>&3 || rc=1")
            }
            if let m = change.innerFolderMode {
                lines.append("find -P -- \(path) -mindepth 1 ! -type l -type d -exec chmod -- \(chmodMode(m, directory: true)) {} + 2>&3 || rc=1")
            }
        }
        return lines
    }

    /// Files: three digits when no special bit is set, four otherwise. Directories: always
    /// five digits, because GNU chmod keeps a directory's setuid/setgid bits for any
    /// shorter numeric mode.
    private static func chmodMode(_ p: Permissions, directory: Bool) -> String {
        let s = p.octalString
        if directory { return "0" + s }
        return p.mode & 0o7000 == 0 ? String(s.dropFirst()) : s
    }

    /// `sh -c 'eval "$(printf %s <base64> | base64 -d)"'`: the login shell only ever sees
    /// base64 characters, whatever shell it is. The sudo password is never part of the text;
    /// it is written to the channel's stdin.
    ///
    /// Both the outer shell and the one sudo starts set `LC_ALL=C` (sudo's `env_keep` may drop
    /// it), so sudo's and the tools' messages are the C locale's. `marker`, when given, is
    /// printed on standard output by the outer shell before anything else (before sudo): a
    /// command whose output lacks it never ran.
    public static func wrapped(_ script: String, sudo: SudoMode, marker: String? = nil) -> String {
        envelope(body(script, sudo: sudo, marker: marker))
    }

    /// The text `wrapped` encodes: what the outer shell runs.
    static func body(_ script: String, sudo: SudoMode, marker: String? = nil) -> String {
        let locale = "LC_ALL=C; export LC_ALL; "
        let command: String
        switch sudo {
        case .none: command = script
        case .noPassword: command = "sudo -n -- sh -c \(RemotePath.shellQuote(locale + script))"
        case .withPassword: command = "sudo -S -p '' -- sh -c \(RemotePath.shellQuote(locale + script))"
        }
        let announce = marker.map { "printf '%s\\n' \(RemotePath.shellQuote($0))\n" } ?? ""
        return locale + announce + command
    }

    /// The length in bytes of `wrapped` for a body of `bodyBytes` bytes.
    static func wrappedBytes(bodyBytes: Int) -> Int {
        envelope("").utf8.count + (bodyBytes + 2) / 3 * 4
    }

    private static func envelope(_ body: String) -> String {
        "sh -c 'eval \"$(printf %s \(Data(body.utf8).base64EncodedString()) | base64 -d)\"'"
    }
}
