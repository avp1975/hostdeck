import Foundation

public enum SudoMode: Sendable { case none, noPassword, withPassword }

/// POSIX scripts that change permissions and ownership on the server. Symbolic links are
/// never followed or changed.
public enum AttributeScript {
    public static func script(for change: AttributeChange, items: [RemoteItem]) -> String {
        var lines = ["rc=0"]
        let q = RemotePath.shellQuote
        let owner = change.owner.flatMap { OwnerName.isValid($0) ? $0 : nil }
        let group = change.group.flatMap { OwnerName.isValid($0) ? $0 : nil }
        for item in items {
            // chmod and chown follow links, so a link item is left alone entirely.
            if case .symlink = item.kind { continue }
            let path = q(item.path)
            let isDir = item.kind == .directory
            let r = change.recursive && isDir ? "-R " : ""
            if let owner {
                let spec = group.map { "\(owner):\($0)" } ?? owner
                lines.append("chown \(r)-- \(spec) \(path) || rc=1")
            } else if let group {
                lines.append("chgrp \(r)-- \(group) \(path) || rc=1")
            }
            // chown clears setuid/setgid, so chmod runs after it.
            if let edit = change.permissions, edit.isChanged {
                // Without known permissions the result of a bit edit cannot be computed;
                // only a whole-mode octal override can still be applied.
                if item.permissions != nil || edit.octal != nil {
                    let old = item.permissions ?? Permissions(mode: 0)
                    let new = edit.applied(to: old)
                    if item.permissions == nil || new != old {
                        lines.append("chmod -- \(chmodMode(new, directory: item.kind == .directory)) \(path) || rc=1")
                    }
                }
            }
            if change.recursive && isDir {
                if let m = change.innerFileMode {
                    lines.append("find -P -- \(path) -mindepth 1 ! -type l -type f -exec chmod -- \(chmodMode(m, directory: false)) {} + || rc=1")
                }
                if let m = change.innerFolderMode {
                    lines.append("find -P -- \(path) -mindepth 1 ! -type l -type d -exec chmod -- \(chmodMode(m, directory: true)) {} + || rc=1")
                }
            }
        }
        lines.append("[ \"$rc\" = 0 ]")
        return lines.joined(separator: "\n")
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
    public static func wrapped(_ script: String, sudo: SudoMode) -> String {
        let prefix: String
        switch sudo {
        case .none: prefix = ""
        case .noPassword: prefix = "sudo -n -- sh -c \(RemotePath.shellQuote(script))"
        case .withPassword: prefix = "sudo -S -p '' -- sh -c \(RemotePath.shellQuote(script))"
        }
        let body = "LC_ALL=C; export LC_ALL; " + (sudo == .none ? script : prefix)
        let b64 = Data(body.utf8).base64EncodedString()
        return "sh -c 'eval \"$(printf %s \(b64) | base64 -d)\"'"
    }
}
