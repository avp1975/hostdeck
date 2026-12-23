import Foundation

/// Copies on the server itself, with its own `cp` run in one SSH command: nothing travels through
/// this Mac.
enum ServerCopy {
    enum Outcome: Equatable {
        case done
        /// Something is at the destination already (with `replacingFile`: a folder, or a link to
        /// one); it was left alone.
        case destinationTaken
        /// The server runs no commands for this account.
        case noCommands
        /// What `cp` or `mv` said, or `failedMessage`.
        case failed(String)
    }

    /// Printed first on standard output: a command whose output lacks it never ran.
    static let ranMarker = "hostdeck-copy-ran"
    /// Printed on standard error before the tools' own messages (a login shell may write there too).
    static let errorsMarker = "hostdeck-copy-errors"
    private static let errorLines = 20, errorBytes = 8192
    private static let doneLine = "hostdeck-copy-done"
    private static let takenLine = "hostdeck-copy-taken"
    private static let failedLine = "hostdeck-copy-failed"

    static var failedMessage: String { loc("The server could not copy the item.") }

    /// The longest a copy may take. The command writes a byte a second, so even then its output
    /// stays far below what a command may write.
    static let timeout: Duration = .seconds(24 * 60 * 60)

    /// Copies `source` (a file, a link as a link, or a folder with all it has) to `destination`,
    /// keeping modes and times, and the owner where the account may set it.
    ///
    /// The copy is made as `temporary` and then renamed, so `destination` never holds a part of
    /// it. `temporary` must be a name nobody else uses, in the folder of `destination`. An
    /// existing destination is replaced only with `replacingFile`, and then never a folder.
    ///
    /// Cancelling throws `.cancelled` at once; the server notices within about a second, ends
    /// `cp` and only then removes `temporary`, so that may still be there for a while. The same
    /// goes for a lost connection, once the server knows about it.
    static func run(source: String, temporary: String, destination: String, replacingFile: Bool,
                    on connection: RemoteConnection) async throws(RemoteError) -> Outcome {
        let script = script(source: source, temporary: temporary, destination: destination, replacingFile: replacingFile)
        let result: CommandResult
        do {
            result = try await connection.runCommand(command(script), input: [], timeout: timeout)
        } catch {
            if case .shellUnavailable = error { return .noCommands }
            if error == .commandRefused { return .noCommands }
            throw error
        }
        let output = String(decoding: result.stdout, as: UTF8.self)
        guard output.contains(ranMarker) else { return .noCommands }
        switch output.split(separator: "\n").last.map(String.init) {
        case doneLine: return .done
        case takenLine: return .destinationTaken
        default:
            return .failed(message(String(decoding: result.stderr, as: UTF8.self), source: source,
                                   temporary: temporary, destination: destination))
        }
    }

    static func command(_ script: String) -> String {
        AttributeScript.wrapped(script, sudo: .none, marker: ranMarker)
    }

    /// The POSIX script. Three parts work side by side:
    ///
    /// - the copying shell (the braces before the pipe) runs `cp`, waits for it, renames or
    ///   removes the copy and prints the outcome;
    /// - its `watch` prints a byte each second. Closing an SSH channel does not stop the command
    ///   on the server; it only makes writing fail (SIGPIPE is ignored for that). Then, or when the
    ///   main shell (`$$`) is gone, `watch` ends `cp`: TERM, and KILL two seconds later. The
    ///   copying shell sees `cp` end and cleans up;
    /// - the part after the pipe lets only the first lines of the errors through and swallows the
    ///   rest, without a temporary file (the disk may be full). That the owner was not kept is no
    ///   error for an ordinary user; busybox mentions it for every file.
    ///
    /// A signal to the copying shell stops `cp` in the same way. The channel closes when nobody
    /// holds its output any more, so `cp` and `sleep` never get it.
    ///
    /// `mv` moves INTO an existing folder. That is checked right before; should a folder appear
    /// even after that, the copy is looked for inside it and removed. The clean-up opens the
    /// folders of the copy that refuse it; `find` and `rm` do not follow links.
    ///
    /// The tools' messages are English, but names in them are UTF-8 (in the C locale GNU tools
    /// write other letters as numbers).
    static func script(source: String, temporary: String, destination: String, replacingFile: Bool) -> String {
        let temporary = argument(temporary)
        let name = temporary.unicodeScalars.split(separator: "/").last.map(String.init) ?? ""
        let quote = RemotePath.shellQuote
        let tool = "env LC_ALL= LC_MESSAGES=C LC_CTYPE=C.UTF-8"
        return """
            s=\(quote(argument(source)))
            t=\(quote(temporary))
            d=\(quote(argument(destination)))
            n=\(quote(name))

            """ + #"""
            there() { [ -e "$1" ] || [ -L "$1" ]; }
            taken() { \#(replacingFile ? #"[ -d "$d" ]"# : #"there "$d""#); }
            say() { printf '\n%s\n' "$1"; }
            alive() { printf . && kill -0 "$$"; }
            clean() {
              rm -rf -- "$t"
              there "$t" || return 0
              find "$t" -type d ! -perm -700 -exec chmod u+rwx {} \;
              rm -rf -- "$t"
            }
            halt() {
              stop=1
              [ -z "$p" ] || kill -TERM "$p"
              [ -z "$w" ] || kill -HUP "$w"
            }
            watch() {
              gone=
              trap 'kill "$!"; exit 0' TERM
              trap 'gone=1; kill "$!"' HUP
              while [ -z "$gone" ]; do
                sleep 1 >/dev/null &
                wait "$!"
                alive || gone=1
              done
              kill -TERM "$p"
              sleep 2 >/dev/null &
              wait "$!"
              kill -KILL "$p"
            }
            exec 4>&1
            {
              p= w= stop=
              trap '' PIPE
              trap halt HUP INT TERM
              if taken; then
                say \#(takenLine)
              elif there "$t"; then
                say \#(failedLine)
              else
                \#(tool) cp -RPp -- "$s" "$t" >/dev/null 2>&3 3>&- &
                p=$!
                watch 3>&- &
                w=$!
                [ -z "$stop" ] || halt
                while :; do
                  wait "$p"
                  rc=$?
                  [ "$rc" -gt 128 ] && kill -0 "$p" || break
                done
                kill -TERM "$w"
                wait "$w"
                trap '' HUP INT TERM
                if [ "$rc" != 0 ] || [ -n "$stop" ] || ! alive; then
                  clean
                  say \#(failedLine)
                elif taken; then
                  clean
                  say \#(takenLine)
                elif \#(tool) mv -f -- "$t" "$d" 2>&3; then
                  if there "$d/$n"; then
                    t=$d/$n
                    clean
                    say \#(takenLine)
                  else
                    say \#(doneLine)
                  fi
                else
                  clean
                  say \#(failedLine)
                fi
              fi
            } 3>&1 >&4 4>&- 2>/dev/null </dev/null | {
              printf '%s\n' \#(errorsMarker)
              grep -v "can't preserve ownership of" 2>/dev/null | head -n \#(errorLines) | head -c \#(errorBytes)
              cat >/dev/null
            } >&2 4>&-
            """#
    }

    /// `path` as an argument that is never taken for an option, and without the slashes at its end
    /// (with one, a link would mean the folder it points to).
    private static func argument(_ path: String) -> String {
        var scalars = path.unicodeScalars[...]
        while scalars.count > 1, scalars.last == "/" { scalars.removeLast() }
        return (scalars.first == "/" ? "" : "./") + String(scalars)
    }

    /// The first lines the tools wrote (`errors`: the command's standard error), as the person
    /// should see them: the temporary path becomes the one it stands for. A line that still has
    /// the temporary name in some other spelling is cut down to its reason.
    static func message(_ errors: String, source: String, temporary: String, destination: String) -> String {
        guard let marker = errors.range(of: errorsMarker + "\n") else { return failedMessage }
        var text = String(errors[marker.upperBound...])
        var stand = destination
        // `mv` runs only after a `cp` that succeeded: whatever that one mentioned does not matter.
        if let move = text.range(of: #"(^|\n)mv: "#, options: .regularExpression) {
            text = String(text[move.lowerBound...])
            stand = source
        }
        text = text.replacingOccurrences(of: temporary, with: stand, options: .literal)
        let name = temporary.unicodeScalars.split(separator: "/").last.map(String.init) ?? temporary
        let lines = text.split(separator: "\n").compactMap { line -> String? in
            guard line.contains(name) else { return line.trimmingCharacters(in: .whitespaces) }
            guard let colon = line.range(of: ": ", options: .backwards) else { return nil }
            let reason = String(line[colon.upperBound...])
            return reason.contains(name) ? nil : reason
        }.filter { !$0.isEmpty }
        let message = lines.prefix(3).joined(separator: "\n")
        if message.isEmpty { return failedMessage }
        return message.count > 300 ? String(message.prefix(300)) + "…" : message
    }
}
