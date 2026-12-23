import Foundation
import Synchronization
import Testing
@testable import HostdeckCore

/// `ServerCopy` with its commands run on this Mac, in a temporary folder that is removed again.
@Suite("Copying on the server", .english, .serialized)
struct CopyScriptTests {
    private let q = RemotePath.shellQuote

    /// Runs `body` with a fresh folder; afterwards the folder is removed, whatever modes are in it.
    private func withFolder(_ body: (URL) async throws -> Void) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hostdeck-copy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { _ = try? sh("chmod -R u+rwx \(q(dir.path)); rm -rf \(q(dir.path))") }
        try await body(dir)
    }

    /// Prepares and looks at files; fails the test on a non-zero status.
    @discardableResult
    private func sh(_ script: String, in dir: URL? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        process.currentDirectoryURL = dir
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        // Not `waitUntilExit()`: it can miss the end of a process started on another thread.
        while process.isRunning { usleep(1000) }
        #expect(process.terminationStatus == 0, "\(script)")
        return String(decoding: data, as: UTF8.self)
    }

    private func names(_ dir: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
    }

    private func copy(_ source: String, to destination: String, in dir: URL, replacing: Bool = false,
                      shell: String = "/bin/sh", tools: URL? = nil) async throws -> ServerCopy.Outcome {
        try await ServerCopy.run(
            source: dir.path + "/" + source, temporary: dir.path + "/.copy-tmp",
            destination: dir.path + "/" + destination, replacingFile: replacing,
            on: LocalCommands(shell: shell, tools: tools))
    }

    /// Folder `tools` in `dir` with shell scripts that stand in for the server's programs.
    private func tools(_ scripts: [String: String], in dir: URL) throws -> URL {
        let bin = dir.appendingPathComponent("tools")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for (name, body) in scripts {
            let url = bin.appendingPathComponent(name)
            try ("#!/bin/sh\n" + body).write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        return bin
    }

    /// A folder `big` whose copy takes many seconds: one small file under very many names.
    private func makeBig(in dir: URL) throws {
        try sh("""
            mkdir big && head -c 65536 /dev/zero > big/0
            i=0; while [ $i -lt 40 ]; do i=$((i+1)); mkdir big/d$i; done
            perl -e 'for my $d (1..40) { for my $f (1..300) { link("big/0", "big/d$d/$f") or die $! } }'
            """, in: dir)
    }

    /// The processes that have `text` in their arguments.
    private func processes(with text: String) throws -> [String] {
        try sh("ps -A -ww -o pid=,args=").split(separator: "\n").map(String.init).filter { $0.contains(text) }
    }

    // MARK: Copies

    @Test(arguments: ["/bin/sh", "/bin/dash", "/bin/bash", "/bin/zsh"])
    func copiesAFile(loginShell: String) async throws {
        try await withFolder { dir async throws in
            try sh("printf hello > a; chmod 640 a; touch -t 202001020304 a", in: dir)
            let started = ContinuousClock.now
            #expect(try await copy("a", to: "b", in: dir, shell: loginShell) == .done)
            // Nothing keeps the output open after the end, such as a `sleep` still running.
            #expect(ContinuousClock.now - started < .milliseconds(900))
            #expect(try names(dir) == ["a", "b"])
            #expect(try sh("cat b; stat -f ' %Lp %m' b; stat -f '%m' a", in: dir)
                    .hasPrefix("hello 640 1577"))
        }
    }

    /// The script itself under each shell that is `sh` somewhere.
    @Test(arguments: ["/bin/dash", "/bin/bash"])
    func otherShells(shell: String) async throws {
        try await withFolder { dir async throws in
            let bin = dir.appendingPathComponent("tools")
            try sh("mkdir tools; ln -s \(shell) tools/sh; mkdir src; echo x > src/f; mkdir taken", in: dir)
            #expect(try await copy("src", to: "dst", in: dir, tools: bin) == .done)
            #expect(try await copy("src", to: "taken", in: dir, tools: bin) == .destinationTaken)
            #expect(try await copy("none", to: "new", in: dir, tools: bin) != .done)
            #expect(try names(dir) == ["dst", "src", "taken", "tools"])
        }
    }

    @Test func copiesATreeWithModesAndLinks() async throws {
        try await withFolder { dir async throws in
            try sh("""
                mkdir -p src/sub/ro outside; echo 1 > src/f; echo 2 > src/sub/ro/g; echo 3 > outside/x
                ln -s ../f src/sub/link; ln -s \(q(dir.path))/outside src/out; ln -s nowhere src/broken
                chmod 750 src/sub; chmod 600 src/f; chmod 555 src/sub/ro
                """, in: dir)
            #expect(try await copy("src", to: "dst", in: dir) == .done)
            #expect(try names(dir) == ["dst", "outside", "src"])
            let list = "find . -exec stat -f '%N %Sp %Y' {} + | sort"
            #expect(try sh(list, in: dir.appendingPathComponent("dst")) == sh(list, in: dir.appendingPathComponent("src")))
            #expect(try sh("cat dst/sub/ro/g", in: dir) == "2\n")
        }
    }

    @Test func copiesALinkAsALink() async throws {
        try await withFolder { dir async throws in
            try sh("mkdir folder; ln -s folder a; ln -s nowhere b", in: dir)
            #expect(try await copy("a", to: "a2", in: dir) == .done)
            #expect(try await copy("b", to: "b2", in: dir) == .done)
            #expect(try sh("readlink a2 b2", in: dir) == "folder\nnowhere\n")
            #expect(try names(dir.appendingPathComponent("folder")).isEmpty)
        }
    }

    @Test(arguments: [
        "-rf", "--", "a b", " lead and trail ", "new\nline", "ends with newline\n", "it's", "\"double\"", "$HOME",
        "$(touch pwned)", "`touch pwned`", "back\\slash", "end\\", "*", "?[a]", "~", "#x", "a;touch pwned", "%s",
        "\u{41e}\u{442}\u{447}\u{451}\u{442}", "quote'\u{301}s'\u{301}; touch pwned",
    ])
    func oddNames(name: String) async throws {
        try await withFolder { dir async throws in
            try FileManager.default.createDirectory(atPath: dir.path + "/" + name, withIntermediateDirectories: false)
            try Data("x".utf8).write(to: URL(fileURLWithPath: dir.path + "/" + name + "/" + name))
            let base = dir.path + "/" + name
            // The name as a source, as a destination and in the parent folder's path.
            for (source, target) in [("/" + name, "/copy"), ("/copy", "/copy of " + name)] {
                let outcome = try await ServerCopy.run(
                    source: base + source, temporary: base + "/.tmp" + name, destination: base + target,
                    replacingFile: false, on: LocalCommands(folder: dir))
                #expect(outcome == .done)
            }
            #expect(try Set(FileManager.default.contentsOfDirectory(atPath: base).map(\.decomposedStringWithCanonicalMapping))
                    == Set([name, "copy", "copy of " + name].map(\.decomposedStringWithCanonicalMapping)))
            #expect(try names(dir).count == 1)
        }
    }

    /// A path that is not absolute and starts with a dash is still a path, not an option.
    @Test func pathsStartingWithADash() async throws {
        try await withFolder { dir async throws in
            try sh("mkdir ./-R; echo x > ./-R/f", in: dir)
            let outcome = try await ServerCopy.run(source: "-R", temporary: "-tmp", destination: "-n",
                                                   replacingFile: false, on: LocalCommands(folder: dir))
            #expect(outcome == .done)
            #expect(try names(dir) == ["-R", "-n"])
            #expect(try names(dir.appendingPathComponent("-n")) == ["f"])
        }
    }

    // MARK: The destination

    @Test func takenDestinationIsLeftAlone() async throws {
        try await withFolder { dir async throws in
            try sh("echo new > a; echo old > file; mkdir folder; ln -s nowhere broken; ln -s folder tofolder", in: dir)
            for name in ["file", "folder", "broken", "tofolder"] {
                #expect(try await copy("a", to: name, in: dir) == .destinationTaken, "\(name)")
            }
            // Only a file may be replaced: a folder, or a link to one, would swallow the copy.
            for name in ["folder", "tofolder"] {
                #expect(try await copy("a", to: name, in: dir, replacing: true) == .destinationTaken, "\(name)")
            }
            #expect(try names(dir) == ["a", "broken", "file", "folder", "tofolder"])
            #expect(try names(dir.appendingPathComponent("folder")).isEmpty)
            #expect(try sh("cat file", in: dir) == "old\n")
        }
    }

    @Test func replacesAFile() async throws {
        try await withFolder { dir async throws in
            try sh("echo new > a; echo old > file; chmod 444 file; ln -s file link; ln -s nowhere broken", in: dir)
            #expect(try await copy("a", to: "file", in: dir, replacing: true) == .done)
            #expect(try await copy("a", to: "broken", in: dir, replacing: true) == .done)
            #expect(try await copy("a", to: "absent", in: dir, replacing: true) == .done)
            #expect(try sh("cat file broken absent", in: dir) == "new\nnew\nnew\n")
            #expect(try names(dir) == ["a", "absent", "broken", "file", "link"])
        }
    }

    /// The destination appears while the copy runs.
    @Test func destinationTakenMeanwhile() async throws {
        try await withFolder { dir async throws in
            try sh("echo new > a", in: dir)
            let bin = try tools(["cp": "/bin/cp \"$@\"; mkdir \(q(dir.path + "/b"))"], in: dir)
            #expect(try await copy("a", to: "b", in: dir, tools: bin) == .destinationTaken)
            #expect(try names(dir) == ["a", "b", "tools"])
            #expect(try names(dir.appendingPathComponent("b")).isEmpty)
        }
    }

    /// A folder appears at the destination between the last check and the `mv`, which moves the
    /// copy into it: it is taken out again.
    @Test func copyNeverStaysInsideAnotherFolder() async throws {
        try await withFolder { dir async throws in
            try sh("mkdir a; echo x > a/f; chmod 500 a", in: dir)
            let bin = try tools(["mv": "mkdir \(q(dir.path + "/b")); chmod 700 \(q(dir.path + "/.copy-tmp")); exec /bin/mv \"$@\""], in: dir)
            #expect(try await copy("a", to: "b", in: dir, tools: bin) == .destinationTaken)
            #expect(try names(dir) == ["a", "b", "tools"])
            #expect(try names(dir.appendingPathComponent("b")).isEmpty)
        }
    }

    @Test func existingTemporaryIsNotTouched() async throws {
        try await withFolder { dir async throws in
            try sh("echo new > a; mkdir .copy-tmp; echo keep > .copy-tmp/f", in: dir)
            #expect(try await copy("a", to: "b", in: dir) == .failed(ServerCopy.failedMessage))
            #expect(try names(dir) == [".copy-tmp", "a"])
            #expect(try names(dir.appendingPathComponent(".copy-tmp")) == ["f"])
        }
    }

    // MARK: Failures

    private func failure(_ outcome: ServerCopy.Outcome) -> String? {
        if case .failed(let message) = outcome { message } else { nil }
    }

    @Test func missingSource() async throws {
        try await withFolder { dir async throws in
            #expect(try await copy("none", to: "b", in: dir) == .failed("cp: \(dir.path)/none: No such file or directory"))
            #expect(try names(dir).isEmpty)
        }
    }

    @Test func unreadableFileInAFolder() async throws {
        try await withFolder { dir async throws in
            // `ro` is copied, with its mode, before the failure shows: the clean-up must get into it.
            try sh("mkdir -p src/ro/deep outside; echo 1 > src/ro/deep/f; echo 2 > src/secret; echo 3 > outside/x; " +
                   "ln -s ../../outside src/ro/out; chmod 000 src/secret; chmod 500 outside src/ro/deep src/ro", in: dir)
            let message = try #require(failure(try await copy("src", to: "dst", in: dir)))
            #expect(message.contains("src/secret: Permission denied"))
            #expect(!message.contains(".copy-tmp"))
            #expect(try names(dir) == ["outside", "src"])
            // The clean-up does not follow links.
            #expect(try sh("stat -f %Lp outside; cat outside/x", in: dir) == "500\n3\n")
        }
    }

    @Test func folderWithoutWritePermission() async throws {
        try await withFolder { dir async throws in
            try sh("echo 1 > a; mkdir ro; chmod 500 ro", in: dir)
            let outcome = try await ServerCopy.run(source: dir.path + "/a", temporary: dir.path + "/ro/.copy-tmp",
                                                   destination: dir.path + "/ro/b", replacingFile: false, on: LocalCommands())
            #expect(failure(outcome) == "cp: \(dir.path)/ro/b: Permission denied")
        }
    }

    /// Far more errors than a command may write: only the first lines come.
    @Test func manyErrorsAreCut() async throws {
        try await withFolder { dir async throws in
            try sh("echo 1 > a", in: dir)
            let bin = try tools(["cp": "i=0; while [ $i -lt 30000 ]; do i=$((i+1)); echo \"cp: cannot open 'f$i' for reading: Permission denied\"; done >&2; exit 1"], in: dir)
            let connection = LocalCommands(tools: bin)
            let outcome = try await ServerCopy.run(source: dir.path + "/a", temporary: dir.path + "/.copy-tmp",
                                                   destination: dir.path + "/b", replacingFile: false, on: connection)
            #expect(failure(outcome) == (1...3).map { "cp: cannot open 'f\($0)' for reading: Permission denied" }
                .joined(separator: "\n"))
            #expect(try #require(connection.results.first).stderr.count < 9000)
        }
    }

    /// Only the owner could not be kept, which some `cp`s mention: a copy like any other.
    @Test func ownerNotKeptIsSuccess() async throws {
        try await withFolder { dir async throws in
            try sh("echo 1 > a", in: dir)
            let bin = try tools(["cp": "echo \"cp: can't preserve ownership of 'x'\" >&2; exec /bin/cp \"$@\""], in: dir)
            #expect(try await copy("a", to: "b", in: dir, tools: bin) == .done)
            #expect(try names(dir) == ["a", "b", "tools"])
        }
    }

    @Test func messagesDoNotShowTheTemporaryName() {
        func message(_ errors: String) -> String {
            ServerCopy.message("noise of the login shell\n\(ServerCopy.errorsMarker)\n" + errors,
                               source: "/s/a", temporary: "/d/.tmp-1", destination: "/d/b")
        }
        #expect(message("cp: cannot create regular file '/d/.tmp-1/x': No space left on device\n")
                == "cp: cannot create regular file '/d/b/x': No space left on device")
        #expect(message("mv: cannot move '/d/.tmp-1' to '/d/b': Permission denied\n")
                == "mv: cannot move '/s/a' to '/d/b': Permission denied")
        // The name written in a way that is not recognised: only the reason is left.
        #expect(message("cp: cannot create '/d'$'\\303''/.tmp-1/x': No space left on device\n")
                == "No space left on device")
        #expect(message("cp: '/d'$'\\303''/.tmp-1'\n") == ServerCopy.failedMessage)
        #expect(message("") == ServerCopy.failedMessage)
        #expect(message("cp: \(String(repeating: "x", count: 5000))\n").count <= 301)
        #expect(ServerCopy.message("bash: cannot set locale\n", source: "/s", temporary: "/t", destination: "/d")
                == ServerCopy.failedMessage)
    }

    // MARK: No commands, lost connections

    @Test func noCommands() async throws {
        let connection = FakeConnection(fileSystem: FakeFileSystem())
        func run() async throws -> ServerCopy.Outcome {
            try await ServerCopy.run(source: "/a", temporary: "/t", destination: "/b", replacingFile: false, on: connection)
        }
        #expect(try await run() == .noCommands)  // .shellUnavailable
        connection.commandHandler = { _ in .failure(.commandRefused) }
        #expect(try await run() == .noCommands)
        connection.commandHandler = { _ in .success(CommandResult(exitStatus: 0, stdout: Array("SFTP only\n".utf8), stderr: [])) }
        #expect(try await run() == .noCommands)
        // It ran, but its end is missing.
        connection.commandHandler = { _ in
            .success(CommandResult(exitStatus: 137, stdout: Array("\(ServerCopy.ranMarker)\n...".utf8), stderr: []))
        }
        #expect(try await run() == .failed(ServerCopy.failedMessage))
        for error in [RemoteError.connectionLost, .cancelled, .other("x")] {
            connection.commandHandler = { _ in .failure(error) }
            await #expect(throws: error) { try await run() }
        }
        #expect(connection.commandRuns.allSatisfy { $0.timeout == .seconds(24 * 60 * 60) && $0.input.isEmpty })
    }

    // MARK: Stops

    enum Stop: CaseIterable {
        case closedOutput, hangUp, terminate, kill
        /// The shell that waits for `cp`, one of those the main shell starts.
        case terminateCopyingShell
    }

    /// The copy ends, and so does everything it started, when nobody reads its output any more or
    /// the shell that runs it gets a signal.
    @Test(arguments: Stop.allCases)
    func stops(how: Stop) async throws {
        try await withFolder { dir async throws in
            try makeBig(in: dir)
            let command = ServerCopy.command(ServerCopy.script(
                source: dir.path + "/big", temporary: dir.path + "/.copy-tmp", destination: dir.path + "/b",
                replacingFile: false))
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", "exec " + command]
            let out = Pipe(), errors = Pipe()
            process.standardOutput = out
            process.standardError = errors
            process.standardInput = FileHandle.nullDevice
            try process.run()
            try out.fileHandleForWriting.close()
            try errors.fileHandleForWriting.close()
            try await eventually("the copy to run") { try names(dir).contains(".copy-tmp") }
            try await Task.sleep(for: .milliseconds(300))
            #expect(try processes(with: "cp -RPp").contains { $0.contains(dir.path) })
            switch how {
            case .closedOutput:
                try out.fileHandleForReading.close()
                try errors.fileHandleForReading.close()
            case .hangUp: kill(process.processIdentifier, SIGHUP)
            case .terminate: process.terminate()
            case .kill: kill(process.processIdentifier, SIGKILL)
            case .terminateCopyingShell:
                let cp = try #require(try processes(with: "cp -RPp").first { $0.contains(dir.path) }?
                    .split(separator: " ").first)
                let parent = try sh("ps -o ppid= -p \(cp)").trimmingCharacters(in: .whitespacesAndNewlines)
                kill(try #require(pid_t(parent)), SIGTERM)
            }
            let stopped = ContinuousClock.now
            try await eventually("cp to end") { try !processes(with: "cp -RPp").contains { $0.contains(dir.path) } }
            #expect(ContinuousClock.now - stopped < .seconds(3))
            try await eventually("the clean-up") {
                try names(dir) == ["big"] && processes(with: String(command.dropFirst(40).prefix(400))).isEmpty
            }
            try await eventually("the shell to end") { !process.isRunning }
        }
    }

    /// A `cp` that does not listen to TERM is killed.
    @Test func stubbornCopyIsKilled() async throws {
        try await withFolder { dir async throws in
            try sh("echo 1 > a", in: dir)
            let id = UUID().uuidString
            let bin = try tools(["cp": "trap '' TERM; : \(id); echo part > \(q(dir.path + "/.copy-tmp")); while :; do /bin/sleep 0.1; done"], in: dir)
            let connection = LocalCommands(tools: bin)
            let task = Task {
                try await ServerCopy.run(source: dir.path + "/a", temporary: dir.path + "/.copy-tmp",
                                         destination: dir.path + "/b", replacingFile: false, on: connection)
            }
            try await eventually("the copy to run") { try names(dir).contains(".copy-tmp") }
            task.cancel()
            await #expect(throws: RemoteError.cancelled) { try await task.value }
            try await eventually("the clean-up") {
                try names(dir) == ["a", "tools"] && processes(with: bin.path + "/cp").isEmpty
            }
        }
    }

    /// The output is closed just when `cp` ends well: no copy appears after the caller gave up.
    @Test func nothingAppearsAfterTheEnd() async throws {
        try await withFolder { dir async throws in
            try sh("echo 1 > a", in: dir)
            let flag = dir.path + "/go"
            let bin = try tools(["cp": "/bin/cp \"$@\"; while ! [ -e \(q(flag)) ]; do /bin/sleep 0.02; done"], in: dir)
            let task = Task {
                try await ServerCopy.run(source: dir.path + "/a", temporary: dir.path + "/.copy-tmp",
                                         destination: dir.path + "/b", replacingFile: false, on: LocalCommands(tools: bin))
            }
            try await eventually("the copy to run") { try names(dir).contains(".copy-tmp") }
            task.cancel()
            _ = await task.result
            try sh("echo > \(q(flag))")
            try await eventually("the clean-up") { try names(dir) == ["a", "go", "tools"] }
            try await Task.sleep(for: .milliseconds(1200))
            #expect(try names(dir) == ["a", "go", "tools"])
        }
    }

    private struct TookTooLong: Error { let what: String }

    private func eventually(_ what: String, _ condition: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while try !condition() {
            guard ContinuousClock.now < deadline else { throw TookTooLong(what: what) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// Runs commands on this Mac the way a server does: by the login shell, with pipes for its output
/// that are closed when the calling task is cancelled.
private final class LocalCommands: RemoteConnection {
    private let shell: String
    private let tools: URL?
    private let folder: URL?
    private let finished = Mutex<[CommandResult]>([])

    /// `tools`: a folder looked into before the system's. `folder`: where the commands start.
    init(shell: String = "/bin/sh", tools: URL? = nil, folder: URL? = nil) {
        self.shell = shell
        self.tools = tools
        self.folder = folder
    }

    var results: [CommandResult] { finished.withLock { $0 } }

    func runCommand(_ command: String, input: [UInt8], timeout: Duration) async throws(RemoteError) -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-c", command]
        process.environment = ["PATH": (tools.map { $0.path + ":" } ?? "") + "/usr/bin:/bin"]
        process.currentDirectoryURL = folder
        process.standardInput = FileHandle.nullDevice
        let out = Collected(), errors = Collected()
        process.standardOutput = out.pipe
        process.standardError = errors.pipe
        do { try process.run() } catch { throw .other("\(error)") }
        try? out.pipe.fileHandleForWriting.close()
        try? errors.pipe.fileHandleForWriting.close()
        while !(out.isClosed && errors.isClosed) {
            do { try await Task.sleep(for: .milliseconds(5)) } catch {
                out.stop()
                errors.stop()
                throw .cancelled
            }
        }
        while process.isRunning { try? await Task.sleep(for: .milliseconds(1)) }
        let result = CommandResult(exitStatus: Int(process.terminationStatus), stdout: out.bytes, stderr: errors.bytes)
        finished.withLock { $0.append(result) }
        return result
    }

    /// What came through a pipe so far.
    private final class Collected: Sendable {
        let pipe = Pipe()
        private let state = Mutex<(bytes: [UInt8], isClosed: Bool)>(([], false))

        init() {
            pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                if data.isEmpty { handle.readabilityHandler = nil }
                self?.state.withLock { state in
                    state.bytes += data
                    if data.isEmpty { state.isClosed = true }
                }
            }
        }

        var bytes: [UInt8] { state.withLock { $0.bytes } }
        var isClosed: Bool { state.withLock { $0.isClosed } }

        func stop() {
            pipe.fileHandleForReading.readabilityHandler = nil
            try? pipe.fileHandleForReading.close()
        }
    }

    // Only commands are used.
    let lastActivity: ContinuousClock.Instant? = nil
    func fileSystem() async throws(RemoteError) -> RemoteFileSystem { throw .connectionLost }
    func transferFileSystem() async throws(RemoteError) -> RemoteFileSystem { throw .connectionLost }
    func openShell(cols: Int, rows: Int) async throws(RemoteError) -> RemoteShell { throw .connectionLost }
    func keepAlive() async throws(RemoteError) {}
    func setOnDisconnect(_ handler: @escaping @Sendable () -> Void) {}
    func close() async {}
}
