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
        /// `cp` failed, and the shell sees nothing at the source (what `cp` said). Commands and the
        /// file system may show different trees.
        case sourceMissing(String)
    }

    /// Printed first on standard output: a command whose output lacks it never ran.
    static let ranMarker = "hostdeck-copy-ran"
    /// Printed on standard error before the tools' own messages (a login shell may write there too).
    static let errorsMarker = "hostdeck-copy-errors"
    private static let errorLines = 20, errorBytes = 8192
    private static let doneLine = "hostdeck-copy-done"
    private static let takenLine = "hostdeck-copy-taken"
    private static let failedLine = "hostdeck-copy-failed"
    private static let missingLine = "hostdeck-copy-no-source"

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
        guard let ran = output.range(of: ranMarker) else { return .noCommands }
        // The last one counts: a copy made anew (see `script`) has two.
        let outcomes = [doneLine, takenLine, failedLine, missingLine]
        switch output[ran.upperBound...].split(separator: "\n").last(where: { outcomes.contains(String($0)) }).map(String.init) {
        case doneLine: return .done
        case takenLine: return .destinationTaken
        case let line:
            let message = message(String(decoding: result.stderr, as: UTF8.self), source: source,
                                  temporary: temporary, destination: destination)
            return line == missingLine ? .sourceMissing(message) : .failed(message)
        }
    }

    static func command(_ script: String) -> String {
        AttributeScript.wrapped(script, sudo: .none, marker: ranMarker)
    }

    /// The POSIX script. The processes at work and what each is for:
    ///
    /// - The main shell runs a round: the copying shell, with the errors of `cp` and `mv` piped
    ///   through a filter that keeps the first lines and swallows the rest (no temporary file: the
    ///   disk may be full). The round is over when nobody holds that pipe any more, so `cp` is gone
    ///   too, however the copying shell ended; what is left of the copy is removed then.
    /// - The copying shell (`copyingShell`) is a `sh` of its own, so `$$` is its number and
    ///   `$PPID` the main shell's. It is the parent of `cp` and the only one that sends it signals:
    ///   as long as it has not waited for `cp`, that number belongs to nobody else.
    /// - Its watcher prints a byte each second. Closing an SSH channel does not stop the command on
    ///   the server; it only makes writing fail. Then, or when the main shell is gone, the watcher
    ///   tells the copying shell, again each second, until that ends it: the first two times `cp`
    ///   gets TERM, then KILL.
    ///
    /// GNU `cp -p` run by root fails when a file system does not let it set the owner. When
    /// nothing but that was wrong, a second round copies without `-p`: modes are kept (no umask),
    /// times are not. It needs the first copy to be gone, or it would copy into that. The new copy
    /// belongs to whoever copies, so its files must not have set-id bits, which busybox's `cp`
    /// keeps: they are taken away before the copy gets its name (`plain`). Folders keep theirs: on a
    /// folder they run nothing, set-gid only passes the group on, and some mounts show every folder
    /// with it. An ordinary user's `cp` does not fail for the owner; busybox only mentions it.
    ///
    /// The tools' messages are English, but names in them are UTF-8 (in the C locale GNU tools
    /// write other letters as numbers).
    static func script(source: String, temporary: String, destination: String, replacingFile: Bool) -> String {
        let temporary = argument(temporary)
        let name = temporary.unicodeScalars.split(separator: "/").last.map(String.init) ?? ""
        let quote = RemotePath.shellQuote
        let functions = functions(replacingFile: replacingFile)
        return """
            s=\(quote(argument(source)))
            t=\(quote(temporary))
            d=\(quote(argument(destination)))
            n=\(quote(name))
            c=\(quote(functions + copyingShell))
            \(functions)
            """ + #"""
            again() { return 9; }
            round() {
              sh -c "$c" sh "$1" "$s" "$t" "$d" "$n" 3>&1 >&4 4>&- 2>/dev/null </dev/null | {
                e=$(grep -v -e "^cp: can't preserve ownership of " -e '^cp: failed to preserve ownership for ' | {
                  head -n \#(errorLines) | head -c \#(errorBytes)
                  cat >/dev/null
                })
                if [ "$e" = \#(copyFailed) ]; then
                  again
                else
                  printf '%s\n' \#(errorsMarker) "${e%\#(copyFailed)}" >&2
                fi
              }
            }
            exec 4>&1
            if taken; then
              say \#(takenLine)
            elif there "$t"; then
              say \#(failedLine)
            else
              round -RPp
              if [ "$?" = 9 ] && ! there "$t"; then
                umask 0
                round -RP
              fi
              trap 'exec rm -rf -- "$t" 2>/dev/null' EXIT
              unlock
            fi
            """#
    }

    /// Ends the errors of a `cp` that failed by itself (it was not stopped).
    private static let copyFailed = "hostdeck-copy-cp-failed"

    /// What both shells use. `unlock` opens the folders of the copy that would refuse `rm`; like
    /// `rm`, `find` does not follow links.
    private static func functions(replacingFile: Bool) -> String {
        #"""
        there() { [ -e "$1" ] || [ -L "$1" ]; }
        taken() { \#(replacingFile ? #"[ -d "$d" ]"# : #"there "$d""#); }
        say() { printf '\n%s\n' "$1"; }
        unlock() { there "$t" && find "$t" -type d ! -perm -700 -exec chmod u+rwx {} \; 2>/dev/null; }

        """#
    }

    /// The copying shell and, in `watch`, its watcher. Descriptor 3 takes the errors.
    ///
    /// - However this shell ends, its EXIT trap ends `cp` and the watcher and turns into `rm`:
    ///   nothing of that needs a new process. It is set after the watcher is started: a bash that
    ///   gets a deadly signal right after a fork runs the EXIT trap of its parent, and the watcher
    ///   would remove a copy that is whole. When not even the watcher can be started, this shell
    ///   ends without that trap; there is nothing to clean up yet.
    /// - The watcher is started first, so `cp` never runs without one. It leaves by itself only
    ///   when it cannot go on (no `sleep`, no new process), and says so with USR2: `cp` is killed
    ///   at once then, as there is nobody left to count seconds. A watcher that somebody else
    ///   killed (137, 143) makes the copy count as stopped.
    /// - A signal to all processes of the script reaches the watcher (or its `sleep`) too: it stays,
    ///   so that a `cp` which does not listen to TERM still gets KILL. It speaks up only after a
    ///   whole second, however many signals come, so `cp` always has the time to end by itself.
    ///   Until its traps are set it ignores such signals, as this shell does while starting it. If
    ///   the main shell ended with one, the watcher sees that after its first second.
    /// - A new child first has the handlers of its parent, then forgets them and whatever they
    ///   noted: a signal this shell has a trap for may be lost on the way to a new watcher. A quick
    ///   `cp` ends within that time. Later a shell may be slow to run a trap, or never do it.
    /// - So the watcher is ended by a signal that neither shell has a trap for when it is sent: the
    ///   system does it, at any moment. That is PROF, as bash has a handler of its own for most
    ///   others, and KILL would look like somebody else's. If PROF does not get through (ignored or
    ///   blocked since before the script; this shell tries it on itself), it is KILL all the same,
    ///   and a watcher that somebody else killed goes unnoticed.
    /// - The watcher's `sleep` may outlive it, by a second at most, and holds nothing the command
    ///   waits for. The watcher must not hold descriptor 3, or a round would not end without this
    ///   shell; closed by `exec`, as dash keeps a duplicate for a redirection.
    ///   Should somebody kill the watcher, its number may already be another process's when this
    ///   shell signals it: a shell cannot tell.
    /// - URG tells the watcher that this shell was asked to stop. Without a trap URG does nothing,
    ///   so an early one is lost but does not leave `cp` unwatched. Therefore the watcher sends URG
    ///   itself once its traps are set, and a shell that was asked to stop before that tells it
    ///   again (`tell`). Any other shell has no trap for URG, and its `wait` is not disturbed.
    /// - bash 3.2 may wait for ever for a `cp` that ended just when a signal came. It has taken
    ///   note of that end, so the number is free: `halt` looks first and then ends this shell.
    ///   The main shell may be gone, so the folders are opened for `rm` here; `finish` comes before
    ///   that, as signals are ignored from then on, by the `find` in `unlock` too.
    /// - `mv` moves INTO an existing folder. That is checked right before; should a folder appear
    ///   even after that, the copy is looked for inside it and removed.
    private static let copyingShell = #"""
        o=$1 s=$2 t=$3 d=$4 n=$5
        p= w= left= stop=0 heard=
        alive() { printf . && kill -0 "$PPID"; }
        halt() {
          stop=$((stop + 1))
          [ -n "$p" ] || return 0
          kill -0 "$p" || { p=; finish; unlock; exit 0; }
          if [ "$stop" -gt 2 ]; then kill -KILL "$p"; else kill -TERM "$p"; fi
        }
        plain() {
          [ "$o" = -RP ] || return 0
          find "$t" -type f \( -perm -4000 -o -perm -2000 \) -exec chmod u-s,g-s {} + 2>&3
          kept=$(find "$t" -type f \( -perm -4000 -o -perm -2000 \) -print 2>&1) && [ -z "$kept" ]
        }
        finish() {
          trap '' HUP INT TERM URG USR1 USR2
          [ -z "$p" ] || { kill -KILL "$p"; wait "$p"; p=; }
          if [ -n "$w" ]; then
            kill -"$end" "$w"
            wait "$w"
            case $?$end in 137PROF|143*) stop=1;; esac
            w=
          fi
        }
        tell() { heard=$heard.; [ -z "$w" ] || kill -URG "$w"; }
        watch() {
          exec 3>&-
          gone= woken= over=$!
          wake() { woken=1; [ "$!" = "$over" ] || kill -KILL "$!"; }
          trap 'kill -0 "$$" && kill -USR2 "$$"' EXIT
          trap 'gone=1; wake' HUP INT TERM URG USR1 USR2
          kill -URG "$$"
          while :; do
            sleep 1 >/dev/null &
            wait "$!"
            r=$? over=$!
            if [ "$r" = 0 ]; then
              alive || gone=1
              kill -0 "$$" || break
              [ -z "$gone" ] || kill -USR1 "$$"
            elif [ -n "$woken" ]; then
              woken=
            elif [ "$r" -gt 128 ] && [ -z "$gone" ]; then
              gone=1
            else
              exit 1
            fi
          done
          trap - EXIT
        }
        trap '' PIPE
        end=KILL
        trap end=PROF PROF
        kill -PROF "$$"
        trap - PROF
        trap halt USR1
        trap 'left=1 w= stop=2; halt' USR2
        trap '' HUP INT TERM
        watch &
        w=$!
        trap '[ "$stop" != 0 ] || halt; trap tell URG; tell' HUP INT TERM
        trap 'finish; exec rm -rf -- "$t"' EXIT
        [ -z "$left" ] || w=
        \#(tool) cp "$o" -- "$s" "$t" >/dev/null 2>&3 3>&- &
        p=$!
        [ "$stop" = 0 ] || halt
        while
          before=$stop$heard
          wait "$p"
          rc=$?
          [ "$stop$heard" != "$before" ]
        do :; done
        p=
        finish
        if [ "$rc" != 0 ] || [ "$stop" != 0 ] || ! plain || ! alive; then
          [ "$rc" != 1 ] || [ "$stop" != 0 ] || printf %s \#(copyFailed) >&3
          if there "$s"; then say \#(failedLine); else say \#(missingLine); fi
        elif taken; then
          say \#(takenLine)
        elif ! \#(tool) mv -f -- "$t" "$d" 2>&3; then
          say \#(failedLine)
        elif there "$d/$n"; then
          t=$d/$n
          say \#(takenLine)
        else
          say \#(doneLine)
        fi
        unlock
        exit 0
        """#

    private static let tool = "env LC_ALL= LC_MESSAGES=C LC_CTYPE=C.UTF-8"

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
        guard let marker = errors.range(of: errorsMarker + "\n", options: .backwards) else { return failedMessage }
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
