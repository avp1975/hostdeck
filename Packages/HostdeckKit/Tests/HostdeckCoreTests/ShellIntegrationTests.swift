import Foundation
import Testing
@testable import HostdeckCore

/// The prompt setup typed into new shells, run in this Mac's own shells (`/bin/bash` is bash 3.2,
/// the oldest bash a server may have; `/bin/zsh`; fish when installed): their output is fed to a
/// `TerminalFolderTracker` the way the terminal would.
@Suite(.english) struct ShellIntegrationTests {
    private static let token = "0123456789abcdef"
    /// "Report" in Ukrainian (written with escapes: no Cyrillic in the sources).
    private static let cyrillicName = "\u{0417}\u{0432}\u{0456}\u{0442}"
    /// The last one has a backslash before a quote and at the end (escapes in fish's quotes).
    private static let folderNames = ["my site", "it's", "100%done", cyrillicName, #"a\'b\"#]

    // MARK: ShellKind

    @Test func shellKindFromLoginShell() {
        #expect(ShellKind(loginShellPath: "/bin/bash") == .bash)
        #expect(ShellKind(loginShellPath: "/usr/bin/zsh") == .zsh)
        #expect(ShellKind(loginShellPath: "/usr/local/bin/fish") == .fish)
        #expect(ShellKind(loginShellPath: "/bin/bash\n") == .bash)
        #expect(ShellKind(loginShellPath: "/bin/sh") == nil)
        #expect(ShellKind(loginShellPath: "/bin/dash") == nil)
        #expect(ShellKind(loginShellPath: "") == nil)
    }

    // MARK: The lines

    @Test func detectCommandPrintsTheLoginShell() {
        #expect(ShellIntegration.detectCommand == #"printf '%s' "$SHELL""#)
    }

    @Test func tokenIsSixteenHexDigits() {
        let token = ShellIntegration.makeToken()
        #expect(token.count == 16)
        #expect(token.allSatisfy { "0123456789abcdef".contains($0) })
        #expect(ShellIntegration.makeToken() != token)
    }

    @Test(arguments: [ShellKind.bash, .zsh, .fish])
    func setupIsOneSafeLineWithTheToken(_ kind: ShellKind) {
        let setup = ShellIntegration.setupLine(kind, token: Self.token)
        #expect(RemoteShellCommand.isSafeForTerminal(setup))  // no newline, no control characters
        #expect(setup.contains("hostdeck=\(Self.token)"))
        // The prompt mark and the command mark, both keyed.
        #expect(setup.contains("133;A;hostdeck=\(Self.token)"))
        #expect(setup.contains("133;C;hostdeck=\(Self.token)"))
        #expect(!setup.hasPrefix(" "))  // the opening line adds the leading space
        // `!` would be history expansion in interactive bash and zsh.
        #expect(!setup.contains("!"))
    }

    /// A terminal in canonical mode (the shell not reading yet) cuts a line at 1024 bytes on macOS.
    @Test(arguments: [ShellKind.bash, .zsh, .fish])
    func setupLineFitsATerminalLine(_ kind: ShellKind) {
        let setup = ShellIntegration.setupLine(kind, token: ShellIntegration.makeToken())
        #expect(setup.utf8.count <= 700, "\(setup.utf8.count) bytes")
    }

    @Test func openingLineWithoutSetupIsTodaysCd() {
        #expect(RemoteShellCommand.openingLine(cd: "/var/www/it's", setup: nil)
                == RemoteShellCommand.cd("/var/www/it's"))
        #expect(RemoteShellCommand.openingLine(cd: nil, setup: nil) == nil)
    }

    @Test func openingLineWithSetup() {
        // The `cd` is today's line, on a line of its own after the setup.
        #expect(RemoteShellCommand.openingLine(cd: "/var/www/it's", setup: "SETUP")
                == " SETUP\n cd -- '/var/www/it'\\''s' && clear\n")
        #expect(RemoteShellCommand.openingLine(cd: "/var/www/it's", setup: "SETUP")
                == " SETUP\n" + RemoteShellCommand.cd("/var/www/it's")!)
        #expect(RemoteShellCommand.openingLine(cd: nil, setup: "SETUP") == " SETUP; clear\n")
        // An unsafe folder: nothing is typed at all, as for `cd`.
        #expect(RemoteShellCommand.openingLine(cd: "/tmp/a\nb", setup: "SETUP") == nil)
        #expect(RemoteShellCommand.openingLine(cd: "/tmp/a\u{1B}b", setup: nil) == nil)
    }

    // MARK: bash

    @Test(arguments: folderNames)
    func bashReportsFolder(_ name: String) throws {
        try reportsFolder(.bash, name)
    }

    @Test func bashKeepsExistingPromptCommand() throws {
        let dir = try TempDir()
        let line = try #require(RemoteShellCommand.openingLine(
            cd: dir.path, setup: ShellIntegration.setupLine(.bash, token: Self.token)))
        let run = try LocalShell.bash.run(line + "true\nexit\n", in: dir,
                                          environment: ["PROMPT_COMMAND": #"printf 'PC_RAN\n'"#])
        let tracker = run.tracker(token: Self.token)
        #expect(tracker.folder == dir.path)
        #expect(tracker.isAtPrompt)
        // The user's command still runs before every prompt after the setup.
        #expect(run.textAfterFirstFolderReport.contains("PC_RAN"))
        #expect(run.errors.isEmpty, "\(run.errors)")
    }

    /// The setup removes its own line from the session history; earlier entries stay. Covers
    /// `HISTCONTROL=` (the line was recorded), `ignorespace` (it was not: nothing else may go) and
    /// timestamps in the listing.
    @Test(arguments: [["HISTCONTROL": ""], ["HISTCONTROL": "ignorespace"],
                      ["HISTCONTROL": "", "HISTTIMEFORMAT": "%F %T "]])
    func bashLineNotInHistory(_ environment: [String: String]) throws {
        let dir = try TempDir()
        let history = dir.url.appendingPathComponent("history")
        try "echo earlier\n".write(to: history, atomically: true, encoding: .utf8)
        let line = try #require(RemoteShellCommand.openingLine(
            cd: dir.path, setup: ShellIntegration.setupLine(.bash, token: Self.token)))
        var environment = environment
        environment["HISTFILE"] = history.path
        let run = try LocalShell.bash.run(line + "echo after\nexit\n", in: dir, environment: environment)
        #expect(run.tracker(token: Self.token).folder == dir.path)
        let saved = try String(contentsOf: history, encoding: .utf8)
        #expect(!saved.contains("hostdeck="), "\(saved)")
        // Only the setup's entry goes: the `cd` line is kept or not as the shell decides, as today.
        #expect(saved.contains(" cd -- ") == (environment["HISTCONTROL"] == ""), "\(saved)")
        #expect(saved.contains("echo earlier"))
        #expect(saved.contains("echo after"))
    }

    /// Audit setups make `PROMPT_COMMAND` read-only: there is no tracking, but the rest of the line
    /// (`cd`, `clear`, the history clean-up) still runs, and no error shows.
    @Test func bashReadonlyPromptCommandStillEntersFolder() throws {
        let dir = try TempDir()
        let folder = dir.url.appendingPathComponent("it's").path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
        let history = dir.url.appendingPathComponent("history")
        let line = try #require(RemoteShellCommand.openingLine(
            cd: folder, setup: ShellIntegration.setupLine(.bash, token: Self.token)))
        let rc = #"readonly PROMPT_COMMAND='printf "AUDIT\n"'"# + "\n"
        let run = try LocalShell.bash.run(rc + line + #"printf 'PWD=[%s]\n' "$PWD""# + "\nexit\n", in: dir,
                                          environment: ["HISTCONTROL": "", "HISTFILE": history.path])
        #expect(run.tracker(token: Self.token).folder == nil)
        #expect(run.visibleText.contains("PWD=[\(folder)]"), "\(run.visibleText)")
        #expect(run.visibleText.contains("AUDIT"))  // the server's own prompt command is untouched
        #expect(String(decoding: run.output, as: UTF8.self).contains("\u{1B}[H"))  // clear ran
        #expect(!run.errorText.contains("readonly variable"), "\(run.errorText)")
        #expect(run.errors.isEmpty, "\(run.errors)")
        #expect(!(try String(contentsOf: history, encoding: .utf8)).contains("hostdeck="))
    }

    /// The command mark goes in front of the server's own PS0, which stays. (This Mac's bash 3.2
    /// has no PS0 and prints no command marks; the value is still set.)
    @Test func bashKeepsExistingPS0() throws {
        let dir = try TempDir()
        let line = try #require(RemoteShellCommand.openingLine(
            cd: dir.path, setup: ShellIntegration.setupLine(.bash, token: Self.token)))
        let run = try LocalShell.bash.run(line + #"printf 'PS0=[%s]\n' "$PS0""# + "\nexit\n", in: dir,
                                          environment: ["PS0": "KEEP"])
        #expect(run.visibleText.contains(#"PS0=[\e]133;C;hostdeck=\#(Self.token)\aKEEP]"#), "\(run.visibleText)")
        #expect(run.tracker(token: Self.token).folder == dir.path)
        #expect(run.errors.isEmpty, "\(run.errors)")
    }

    /// A read-only PS0: no command marks, but the rest of the line runs, without an error.
    @Test func bashReadonlyPS0StillTracksTheFolder() throws {
        let dir = try TempDir()
        let line = try #require(RemoteShellCommand.openingLine(
            cd: dir.path, setup: ShellIntegration.setupLine(.bash, token: Self.token)))
        let run = try LocalShell.bash.run("readonly PS0=x\n" + line + "true\nexit\n", in: dir)
        let tracker = run.tracker(token: Self.token)
        #expect(tracker.folder == dir.path)
        #expect(tracker.isAtPrompt)
        #expect(!run.errorText.contains("readonly variable"), "\(run.errorText)")
        #expect(run.errors.isEmpty, "\(run.errors)")
    }

    /// bash-preexec (atuin, iTerm2's shell integration…) arms its DEBUG trap with
    /// `__bp_interactive_mode`, the last prompt command: the hook must run before it, or the trap
    /// fires for the hook instead of the next real command. The user's hooks still see `$?`.
    @Test func bashPreexecSeesTheRealCommand() throws {
        let dir = try TempDir()
        let line = try #require(RemoteShellCommand.openingLine(
            cd: dir.path, setup: ShellIntegration.setupLine(.bash, token: Self.token)))
        let run = try LocalShell.bash.run(Self.bashPreexecSimulation + line + "false\necho real\nexit\n", in: dir,
                                          environment: ["PROMPT_COMMAND": Self.userStatusHook])
        let tracker = run.tracker(token: Self.token)
        #expect(tracker.folder == dir.path)
        #expect(tracker.isAtPrompt)
        let text = run.visibleText
        #expect(text.contains("PREEXEC[false]"), "\(text)")
        #expect(text.contains("PREEXEC[echo real]"), "\(text)")
        // Never for the prompt hook (the setup line itself is a command line like any other).
        #expect(!text.contains(#"PREEXEC[printf "\e]1337"#), "\(text)")
        #expect(text.contains("STATUS=1"), "\(text)")  // after `false`
        #expect(run.errors.isEmpty, "\(run.errors)")
    }

    /// The user's own prompt command: prints the status it sees.
    static let userStatusHook = #"printf 'STATUS=%s\n' "$?""#

    /// A minimal bash-preexec as its install leaves it: `PROMPT_COMMAND` starts with
    /// `__bp_precmd_invoke_cmd` and ends with `__bp_interactive_mode`, which arms a DEBUG trap that
    /// reports the next command once. Typed lines, as a .bashrc would have run them.
    static let bashPreexecSimulation = """
        __bp_armed=; __bp_interactive_mode() { __bp_armed=on; }; __bp_precmd_invoke_cmd() { return $?; }
        __bp_preexec() { [[ -n $__bp_armed ]] || return; __bp_armed=; printf 'PREEXEC[%s]\\n' "$BASH_COMMAND"; }; trap __bp_preexec DEBUG
        PROMPT_COMMAND=$'__bp_precmd_invoke_cmd\\n'"$PROMPT_COMMAND"$'\\n__bp_interactive_mode'

        """

    // MARK: zsh

    @Test(arguments: folderNames)
    func zshReportsFolder(_ name: String) throws {
        try reportsFolder(.zsh, name)
    }

    /// zsh marks every command line it runs: the opening `cd`, `true` and `exit`, each after a
    /// prompt mark.
    @Test func zshMarksCommands() throws {
        let dir = try TempDir()
        let line = try #require(RemoteShellCommand.openingLine(
            cd: dir.path, setup: ShellIntegration.setupLine(.zsh, token: Self.token)))
        let run = try LocalShell.zsh.run(line + "true\nexit\n", in: dir)
        #expect(run.keyedMarks(token: Self.token) == ["A", "C", "A", "C", "A", "C"])
        #expect(run.errors.isEmpty, "\(run.errors)")
    }

    @Test func zshKeepsExistingPrecmd() throws {
        let dir = try TempDir()
        let line = try #require(RemoteShellCommand.openingLine(
            cd: dir.path, setup: ShellIntegration.setupLine(.zsh, token: Self.token)))
        // What a .zshrc would have done before Hostdeck types its line.
        let rc = "mine() { print PRECMD_RAN }; precmd_functions=(mine)\n"
        let run = try LocalShell.zsh.run(rc + line + "true\nexit\n", in: dir)
        let tracker = run.tracker(token: Self.token, beforeExit: true)
        #expect(tracker.folder == dir.path)
        #expect(tracker.isAtPrompt)
        #expect(run.textAfterFirstFolderReport.contains("PRECMD_RAN"))
        #expect(run.errors.isEmpty, "\(run.errors)")
    }

    // MARK: fish

    @Test(.enabled(if: LocalShell.fish != nil), arguments: folderNames)
    func fishReportsFolder(_ name: String) throws {
        try reportsFolder(.fish, name)
    }

    // MARK: Helpers

    /// Types the opening line (setup and `cd`) into a new shell and checks what the tracker sees.
    private func reportsFolder(_ kind: ShellKind, _ name: String) throws {
        let shell = try #require(LocalShell.shell(kind))
        let dir = try TempDir()
        let folder = dir.url.appendingPathComponent(name).path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
        let line = try #require(RemoteShellCommand.openingLine(
            cd: folder, setup: ShellIntegration.setupLine(kind, token: Self.token), shell: kind))
        // fish fires `fish_prompt` only when reading from a terminal; fed from a pipe, the event is
        // raised by hand (the setup's handler is what runs either way).
        let prompt = kind == .fish ? "emit fish_prompt\n" : ""
        let run = try shell.run(line + prompt + "exit\n", in: dir)
        let tracker = run.tracker(token: Self.token, beforeExit: true)
        #expect(tracker.folder == folder)
        #expect(tracker.isAtPrompt)
        #expect(run.errors.isEmpty, "\(run.errors)")
        // Nothing visible besides the escape sequences (the prompt itself goes to stderr).
        #expect(run.visibleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                "\(run.visibleText)")
    }
}

/// A temporary folder removed when the value is dropped.
private final class TempDir {
    let url: URL
    var path: String { url.path }

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hostdeck-shell-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}

/// An interactive local shell with a clean environment and no startup files, fed from stdin.
private struct LocalShell {
    let executable: String
    let arguments: [String]

    static let bash = LocalShell(executable: "/bin/bash", arguments: ["--norc", "--noprofile", "-i"])
    static let zsh = LocalShell(executable: "/bin/zsh", arguments: ["-f", "-i"])
    static let fish: LocalShell? = ["/opt/homebrew/bin/fish", "/usr/local/bin/fish", "/usr/bin/fish"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }
        .map { LocalShell(executable: $0, arguments: ["--no-config", "-i"]) }

    static func shell(_ kind: ShellKind) -> LocalShell? {
        switch kind {
        case .bash: bash
        case .zsh: zsh
        case .fish: fish
        }
    }

    struct Run {
        let output: [UInt8]
        let errorText: String

        /// Every OSC sequence of the output, in order.
        var oscs: [(code: Int, payload: ArraySlice<UInt8>)] { OSCScanner.sequences(in: output) }

        /// A tracker fed every OSC sequence; `beforeExit`: without the command mark of the final
        /// `exit` (shells with command marks print one for it).
        func tracker(token: String, beforeExit: Bool = false) -> TerminalFolderTracker {
            var sequences = oscs
            if beforeExit, let last = sequences.last, last.code == 133,
               String(decoding: last.payload, as: UTF8.self) == "C;hostdeck=\(token)" {
                sequences.removeLast()
            }
            var tracker = TerminalFolderTracker(token: token)
            for (code, payload) in sequences { tracker.handleOSC(code: code, payload: payload) }
            return tracker
        }

        /// The kinds (`A`, `C`) of the OSC 133 marks carrying `token`, in order.
        func keyedMarks(token: String) -> [String] {
            oscs.filter { $0.code == 133 }
                .map { String(decoding: $0.payload, as: UTF8.self) }
                .filter { $0.hasSuffix(";hostdeck=\(token)") }
                .map { String($0.prefix(1)) }
        }

        /// The output with escape sequences removed.
        var visibleText: String { String(decoding: OSCScanner.strippingEscapes(output), as: UTF8.self) }

        /// The visible output after the first folder report.
        var textAfterFirstFolderReport: String {
            let marker = Array("\u{1B}]1337;".utf8)
            guard let start = output.indices.first(where: { output[$0...].starts(with: marker) }) else { return "" }
            return String(decoding: OSCScanner.strippingEscapes(Array(output[start...])), as: UTF8.self)
        }

        /// Shell error messages on stderr (which also carries the prompts and the echoed input).
        var errors: [String] {
            errorText.components(separatedBy: "\n").filter { line in
                ["syntax error", "not found", "out of range", "unbound variable", "bad substitution",
                 "parse error", "Unknown command", "Error"].contains { line.contains($0) }
            }
        }
    }

    /// Runs the shell in `dir`, types `input`, and waits (at most 10 s) for it to exit.
    func run(_ input: String, in dir: TempDir, environment: [String: String] = [:]) throws -> Run {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = dir.url
        process.environment = [
            "HOME": dir.path, "PATH": "/usr/bin:/bin", "TERM": "xterm-256color", "LANG": "en_US.UTF-8",
            "HISTFILE": dir.url.appendingPathComponent("default-history").path,
            "BASH_SILENCE_DEPRECATION_WARNING": "1",
        ].merging(environment) { $1 }
        let outURL = dir.url.appendingPathComponent("stdout")
        let errURL = dir.url.appendingPathComponent("stderr")
        FileManager.default.createFile(atPath: outURL.path, contents: nil)
        FileManager.default.createFile(atPath: errURL.path, contents: nil)
        let out = try FileHandle(forWritingTo: outURL)
        let err = try FileHandle(forWritingTo: errURL)
        defer {
            try? out.close()
            try? err.close()
        }
        let stdin = Pipe()
        process.standardInput = stdin
        process.standardOutput = out
        process.standardError = err
        try process.run()
        // SIGKILL: an interactive shell ignores SIGTERM.
        let pid = process.processIdentifier
        let watchdog = DispatchWorkItem { if process.isRunning { kill(pid, SIGKILL) } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: watchdog)
        try stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
        try stdin.fileHandleForWriting.close()
        process.waitUntilExit()
        watchdog.cancel()
        return Run(output: Array(try Data(contentsOf: outURL)),
                   errorText: String(decoding: try Data(contentsOf: errURL), as: UTF8.self))
    }
}

/// Finds OSC sequences (`ESC ] code ; payload BEL` or `… ESC \`) in raw terminal output, the way
/// the terminal hands them to its OSC handlers.
private enum OSCScanner {
    static func sequences(in bytes: [UInt8]) -> [(code: Int, payload: ArraySlice<UInt8>)] {
        var result: [(Int, ArraySlice<UInt8>)] = []
        var index = 0
        while index + 1 < bytes.count {
            guard bytes[index] == 0x1B, bytes[index + 1] == UInt8(ascii: "]") else { index += 1; continue }
            let start = index + 2
            guard let end = terminator(in: bytes, from: start) else { break }
            let body = bytes[start..<end.body]
            if let semicolon = body.firstIndex(of: UInt8(ascii: ";")),
               let code = Int(String(decoding: body[..<semicolon], as: UTF8.self)) {
                result.append((code, body[(semicolon + 1)...]))
            }
            index = end.next
        }
        return result
    }

    /// Removes OSC and CSI sequences and other two-byte escapes, and `\r`.
    static func strippingEscapes(_ bytes: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 0x1B, index + 1 < bytes.count {
                let kind = bytes[index + 1]
                if kind == UInt8(ascii: "]") {
                    index = terminator(in: bytes, from: index + 2)?.next ?? bytes.count
                } else if kind == UInt8(ascii: "[") {
                    index += 2
                    while index < bytes.count, !(0x40...0x7E).contains(bytes[index]) { index += 1 }
                    index += 1
                } else {
                    index += 2
                }
                continue
            }
            if byte != UInt8(ascii: "\r") { out.append(byte) }
            index += 1
        }
        return out
    }

    private static func terminator(in bytes: [UInt8], from start: Int) -> (body: Int, next: Int)? {
        var index = start
        while index < bytes.count {
            if bytes[index] == 0x07 { return (index, index + 1) }
            if bytes[index] == 0x1B, index + 1 < bytes.count, bytes[index + 1] == UInt8(ascii: "\\") {
                return (index, index + 2)
            }
            index += 1
        }
        return nil
    }
}
