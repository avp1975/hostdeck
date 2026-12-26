import Foundation
import Synchronization
import Testing
@testable import HostdeckCore

/// `ServerCopy` with its commands run on this Mac, in a temporary folder that is removed again.
@Suite("Copying on the server", .english, .serialized, .timeLimit(.minutes(2)))
struct CopyScriptTests {
    private let q = RemotePath.shellQuote

    /// Runs `body` with a fresh folder; afterwards the folder is removed, whatever modes are in it,
    /// and so is every process a failed test left in it.
    private func withFolder(_ body: (URL) async throws -> Void) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hostdeck-copy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { _ = try? sh("pkill -KILL -f \(dir.lastPathComponent.dropFirst(9)) || :; chmod -R u+rwx \(q(dir.path)); rm -rf \(q(dir.path))") }
        try await body(dir)
    }

    /// Prepares and looks at files; fails the test on a non-zero status. Ended after a minute.
    @discardableResult
    private func sh(_ script: String, in dir: URL? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        process.currentDirectoryURL = dir
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        let limit = DispatchWorkItem { kill(process.processIdentifier, SIGKILL) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: limit)
        defer { limit.cancel() }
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

    /// The connection is lost and back while the script still copies: what it has so far is taken away,
    /// and it must not give the rest the name of the copy.
    @Test func lostCopyIsNeverPublishedInPart() async throws {
        try await withFolder { dir async throws in
            try sh("mkdir -p src/a src/b dst", in: dir)
            // Closed folders are the source's too: the leftover must go all the same.
            let bin = try tools(["cp": """
                mkdir "$4" "$4/a" "$4/b" "$4/closed"; rc=0; i=0
                echo 1 > "$4/a/1"; echo 2 > "$4/a/2"; echo 3 > "$4/closed/3"; chmod 500 "$4/closed"
                while [ $i -lt 150 ]; do echo x > "$4/b/$i" || rc=1; i=$((i + 1)); sleep 0.01; done
                exit $rc
                """], in: dir)
            let fs = DiskFileSystem(), server = LocalCommands(tools: bin)
            let running = Mutex<Task<ServerCopy.Outcome?, Never>?>(nil)
            let copier = ServerCopier(copy: { (source, temporary, destination, replacing) async throws(RemoteError) in
                let task = Task.detached {
                    try? await ServerCopy.run(source: source, temporary: temporary, destination: destination,
                                              replacingFile: replacing, on: server)
                }
                running.withLock { $0 = task }
                while !fs.disconnected { try? await Task.sleep(for: .milliseconds(5)) }
                throw .connectionLost
            })
            let target = dir.appendingPathComponent("dst")
            try await loseConnection(copying: dir.path + "/src", to: target, fs, copier)
            let outcome = await running.withLock { $0 }?.value
            #expect(outcome != .done)
            #expect(try names(target).isEmpty)
        }
    }

    /// Drops the connection during the copy and cleans up once it is back, while the script still runs.
    @MainActor
    private func loseConnection(copying source: String, to target: URL, _ fs: DiskFileSystem, _ copier: ServerCopier) async throws {
        let manager = TransferManager(fileSystem: { fs }, local: InMemoryLocalFileSystem(), maxParallelFiles: 3,
                                      localPaths: LocalPathRegistry())
        manager.leftoverPause = .milliseconds(300)
        let job = manager.paste([RemoteItem(path: source, name: "src", kind: .directory)], to: target.path, move: false, via: copier)
        #expect(await waitUntil { ((try? names(target)) ?? []).count == 1 })
        try await Task.sleep(for: .milliseconds(300))
        fs.disconnected = true
        manager.connectionLost()
        #expect(await waitDone(job))
        fs.disconnected = false
        manager.connectionRestored()
        #expect(await waitUntil { manager.leftovers.isEmpty })
    }

    // MARK: Failures

    private func failure(_ outcome: ServerCopy.Outcome) -> String? {
        if case .failed(let message) = outcome { message } else { nil }
    }

    @Test func missingSource() async throws {
        try await withFolder { dir async throws in
            #expect(try await copy("none", to: "b", in: dir) == .sourceMissing("cp: \(dir.path)/none: No such file or directory"))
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

    /// GNU `cp` run by root on a file system without owners: the copy is whole, but only its
    /// messages tell that from a failure. The copy is made anew without the owner.
    @Test func ownerRefusedToRootIsCopiedAgain() async throws {
        try await withFolder { dir async throws in
            try sh("umask 0; mkdir a; echo 1 > a/f; chmod 666 a/f; chmod 777 a", in: dir)
            let log = dir.path + "/log"
            let bin = try tools(["cp": """
                umask >> \(q(log)); echo "$*" >> \(q(log)); /bin/cp "$@"
                [ "$1" = -RP ] && exit 0
                i=0; while [ $i -lt 100 ]; do i=$((i+1)); echo "cp: failed to preserve ownership for '$4': Operation not permitted" >&2; done
                exit 1
                """], in: dir)
            #expect(try await copy("a", to: "b", in: dir, tools: bin) == .done)
            #expect(try names(dir) == ["a", "b", "log", "tools"])
            #expect(try sh("stat -f %Lp b b/f", in: dir) == "777\n666\n")
            let runs = try sh("cat log", in: dir).split(separator: "\n")
            #expect(runs.count == 4 && runs[1].hasPrefix("-RPp ") && runs[2] == "0000" && runs[3].hasPrefix("-RP "))
        }
    }

    /// A `cp` that fails with `-p` as GNU's does for root where the owner cannot be set, and then
    /// runs `after` when it copies without it.
    private func ownerRefused(in dir: URL, after: String = ":") -> String {
        """
        echo "$1" >> \(q(dir.path + "/log")); /bin/cp "$@" || exit 1
        if [ "$1" = -RP ]; then \(after); exit 0; fi
        echo "cp: failed to preserve ownership for '$4': Operation not permitted" >&2; exit 1
        """
    }

    /// The first copy cannot be removed: a second one would go into it.
    @Test func notCopiedAgainIntoALeftCopy() async throws {
        try await withFolder { dir async throws in
            try sh("mkdir a; echo 1 > a/f", in: dir)
            let bin = try tools(["cp": ownerRefused(in: dir), "rm": "exit 1"], in: dir)
            #expect(try await copy("a", to: "b", in: dir, tools: bin) == .failed(ServerCopy.failedMessage))
            #expect(try sh("cat log", in: dir) == "-RPp\n")
            #expect(try names(dir) == [".copy-tmp", "a", "log", "tools"])
            #expect(try names(dir.appendingPathComponent(".copy-tmp")) == ["f"])
        }
    }

    /// A copy that belongs to somebody else than its source must not run as its new owner.
    @Test func copyWithoutOwnerHasNoSetIDBits() async throws {
        try await withFolder { dir async throws in
            try sh("mkdir -p a/d; echo 1 > a/f; echo 1 > a/d/g; echo 1 > out; ln -s \(q(dir.path))/out a/link; " +
                   "chmod 755 a a/d a/f; chmod 750 a/d/g; chmod 4755 out", in: dir)
            let setID = "chmod 6755 \"$4\" \"$4\"/f; chmod 2755 \"$4\"/d; chmod 4750 \"$4\"/d/g"
            var bin = try tools(["cp": ownerRefused(in: dir, after: setID)], in: dir)
            #expect(try await copy("a", to: "b", in: dir, tools: bin) == .done)
            #expect(try sh("cat log", in: dir) == "-RPp\n-RP\n")
            #expect(try sh("stat -f %Mp%Lp b b/f b/d b/d/g out", in: dir) == "6755\n0755\n2755\n0750\n4755\n")

            // They cannot be taken away, or that cannot be checked: no copy.
            for broken in ["chmod", "find"] {
                try sh("rm -r b tools log", in: dir)
                bin = try tools(["cp": ownerRefused(in: dir, after: setID.replacingOccurrences(of: "chmod", with: "/bin/chmod")),
                                 broken: "echo '\(broken): no' >&2; exit 1"], in: dir)
                #expect(failure(try await copy("a", to: "b", in: dir, tools: bin)) != nil, "\(broken)")
                #expect(try sh("cat log", in: dir) == "-RPp\n-RP\n")
                #expect(try names(dir) == ["a", "log", "out", "tools"])
                try sh("mkdir b", in: dir)
            }
        }
    }

    /// Folders keep their bits, also where they cannot be taken away (a mount with fixed modes).
    @Test func foldersKeepTheirSetGID() async throws {
        try await withFolder { dir async throws in
            try sh("mkdir -p a/d; echo 1 > a/d/g; chmod 755 a a/d; chmod 644 a/d/g", in: dir)
            let bin = try tools(["cp": ownerRefused(in: dir, after: "/bin/chmod 2755 \"$4\" \"$4\"/d"), "chmod": "exit 0"], in: dir)
            #expect(try await copy("a", to: "b", in: dir, tools: bin) == .done)
            #expect(try sh("stat -f %Mp%Lp b b/d b/d/g", in: dir) == "2755\n2755\n0644\n")
        }
    }

    /// One other error among those about the owner: a failure, told by that error, not repeated.
    @Test func ownerRefusedAndAnotherErrorIsAFailure() async throws {
        try await withFolder { dir async throws in
            try sh("echo 1 > a", in: dir)
            let bin = try tools(["cp": """
                echo run >> \(q(dir.path + "/log")); /bin/cp "$@"
                echo "cp: failed to preserve ownership for 'x': Operation not permitted" >&2
                echo "cp: error writing 'y': No space left on device" >&2; exit 1
                """], in: dir)
            #expect(try await copy("a", to: "b", in: dir, tools: bin)
                    == .failed("cp: error writing 'y': No space left on device"))
            #expect(try names(dir) == ["a", "log", "tools"])
            #expect(try sh("cat log", in: dir) == "run\n")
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
        // What a login shell writes after the outcome does not hide it.
        for (line, outcome) in [("done", ServerCopy.Outcome.done), ("taken", .destinationTaken)] {
            connection.commandHandler = { _ in
                let output = "hi\n\(ServerCopy.ranMarker)\n..\nhostdeck-copy-failed\n.\nhostdeck-copy-\(line)\nbye\nbye\n"
                return .success(CommandResult(exitStatus: 0, stdout: Array(output.utf8), stderr: []))
            }
            #expect(try await run() == outcome)
        }
        for error in [RemoteError.connectionLost, .cancelled, .other("x")] {
            connection.commandHandler = { _ in .failure(error) }
            await #expect(throws: error) { try await run() }
        }
        #expect(connection.commandRuns.allSatisfy { $0.timeout == .seconds(24 * 60 * 60) && $0.input.isEmpty })
    }

    // MARK: Stops

    enum Stop: CaseIterable {
        case closedOutput, hangUp, terminate, kill
        /// Every process of the script at once, `cp` and `sleep` included.
        case terminateAll
        /// The shell that waits for `cp`, one of those the main shell starts.
        case terminateCopyingShell
    }

    /// The copy ends, and so does everything it started, when nobody reads its output any more or
    /// the shell that runs it gets a signal.
    @Test(arguments: Stop.allCases, ["/bin/sh", "/bin/dash"])
    func stops(how: Stop, shell: String) async throws {
        try await withFolder { dir async throws in
            try sh("echo 1 > a", in: dir)
            let bin = try tools(["cp": endlessCopy(in: dir, obeys: how != .terminateAll)], in: dir)
            try sh("ln -s \(shell) tools/sh", in: dir)
            let command = ServerCopy.command(ServerCopy.script(
                source: dir.path + "/a", temporary: dir.path + "/.copy-tmp", destination: dir.path + "/b",
                replacingFile: false))
            let (process, out, errors) = try launch(command, tools: bin)
            try await eventually("the copy to run") { try names(dir).contains(".copy-tmp") }
            try await Task.sleep(for: .milliseconds(300))
            #expect(try processes(with: "cp -RPp").contains { $0.contains(dir.path) })
            switch how {
            case .closedOutput:
                try out.fileHandleForReading.close()
                try errors.fileHandleForReading.close()
            case .hangUp: kill(process.processIdentifier, SIGHUP)
            case .terminate: kill(process.processIdentifier, SIGTERM)
            case .terminateAll: try terminateAll(from: process)
            case .kill: kill(process.processIdentifier, SIGKILL)
            case .terminateCopyingShell:
                kill(try copyingShell(in: dir), SIGTERM)
            }
            let stopped = ContinuousClock.now
            try await eventually("cp to end") { try !processes(with: "cp -RPp").contains { $0.contains(dir.path) } }
            #expect(ContinuousClock.now - stopped < .seconds(how == .terminateAll ? 5 : 3))
            try await cleanedUp(dir, left: ["a", "log", "tools"])
            #expect(try processes(with: String(command.dropFirst(40).prefix(400))).isEmpty)
            try await eventually("the shell to end") { !process.isRunning }
        }
    }

    private func launch(_ command: String, tools bin: URL) throws -> (process: Process, out: Pipe, errors: Pipe) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "exec " + command]
        process.environment = ["PATH": bin.path + ":/usr/bin:/bin"]
        let out = Pipe(), errors = Pipe()
        process.standardOutput = out
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        try process.run()
        try out.fileHandleForWriting.close()
        try errors.fileHandleForWriting.close()
        return (process, out, errors)
    }

    /// TERM to a process this test started and its descendants, nothing else.
    private func terminateAll(from process: Process) throws {
        var own = [process.processIdentifier], next = 0
        while next < own.count {
            own += try children(of: own[next])
            next += 1
        }
        for pid in own { kill(pid, SIGTERM) }
    }

    /// A `cp` for `tools` that begins a copy, notes each TERM in `dir`/log and goes on until KILL,
    /// or, with `obeys`, until the first TERM.
    private func endlessCopy(in dir: URL, obeys: Bool = false) -> String {
        """
        trap 'echo TERM >> \(q(dir.path + "/log"))\(obeys ? "; exit 1" : "")' TERM
        echo part > \(q(dir.path + "/.copy-tmp")); i=0; while [ $i -lt 600 ]; do i=$((i+1)); /bin/sleep 0.1; done
        """
    }

    /// Starts a copy of `a` with the given tools; returns once it has begun.
    private func startCopy(in dir: URL, tools bin: URL, prefix: String = "") async throws
        -> Task<ServerCopy.Outcome, Error> {
        try sh("echo 1 > a", in: dir)
        let task = Task {
            try await ServerCopy.run(source: dir.path + "/a", temporary: dir.path + "/.copy-tmp",
                                     destination: dir.path + "/b", replacingFile: false,
                                     on: LocalCommands(tools: bin, prefix: prefix))
        }
        try await eventually("the copy to run") { try names(dir).contains(".copy-tmp") }
        return task
    }

    /// Waits until only `left` is in `dir` and no process of the copy is there any more.
    private func cleanedUp(_ dir: URL, left: [String]) async throws {
        do {
            try await eventually("the clean-up") { try names(dir) == left && processes(with: dir.path).isEmpty }
        } catch {
            Issue.record("left: \(try names(dir)), \(try processes(with: dir.path).map { $0.suffix(300) })")
            throw error
        }
    }

    /// The number of the shell that started `cp`.
    private func copyingShell(in dir: URL) throws -> pid_t {
        let cp = try #require(try processes(with: "cp -RPp").first { $0.contains(dir.path) }?.split(separator: " ").first)
        return try #require(pid_t(try sh("ps -o ppid= -p \(cp)").trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    /// The numbers of the processes `parent` started.
    private func children(of parent: pid_t) throws -> [pid_t] {
        try sh("ps -A -o pid=,ppid=").split(separator: "\n").compactMap { line in
            let numbers = line.split(separator: " ").compactMap { pid_t($0) }
            return numbers.count == 2 && numbers[1] == parent ? numbers[0] : nil
        }
    }

    /// `cp` is asked to end first; one that does not listen is killed.
    @Test(arguments: [true, false])
    func copyIsAskedThenKilled(obeys: Bool) async throws {
        try await withFolder { dir async throws in
            let task = try await startCopy(in: dir, tools: try tools(["cp": endlessCopy(in: dir, obeys: obeys)], in: dir))
            task.cancel()
            await #expect(throws: RemoteError.cancelled) { try await task.value }
            try await cleanedUp(dir, left: ["a", "log", "tools"])
            #expect(try sh("cat log", in: dir) == (obeys ? "TERM\n" : "TERM\nTERM\n"))
        }
    }

    /// TERM ignored since before the script: a shell cannot listen to it again.
    @Test(arguments: ["/bin/sh", "/bin/dash"])
    func ignoredTerm(shell: String) async throws {
        try await withFolder { dir async throws in
            let bin = try tools([:], in: dir)
            try sh("ln -s \(shell) tools/sh; echo 1 > a", in: dir)
            let connection = LocalCommands(tools: bin, prefix: "trap '' TERM; ")
            let started = ContinuousClock.now
            let outcome = try await ServerCopy.run(source: dir.path + "/a", temporary: dir.path + "/.copy-tmp",
                                                   destination: dir.path + "/b", replacingFile: false, on: connection)
            #expect(outcome == .done)
            #expect(ContinuousClock.now - started < .milliseconds(900))
            try await cleanedUp(dir, left: ["a", "b", "tools"])

            try sh("rm a b", in: dir)
            _ = try tools(["cp": "echo part > \(q(dir.path + "/.copy-tmp")); exec /bin/sleep 50"], in: dir)
            let task = try await startCopy(in: dir, tools: bin, prefix: "trap '' TERM; ")
            task.cancel()
            _ = await task.result
            try await cleanedUp(dir, left: ["a", "tools"])
        }
    }

    /// Signals ignored since before the script, among them the one that ends the watcher.
    @Test(arguments: ["ALRM", "PROF", "USR1 USR2 URG"], ["/bin/sh", "/bin/dash"])
    func ignoredSignals(signals: String, shell: String) async throws {
        try await withFolder { dir async throws in
            let bin = try tools([:], in: dir)
            try sh("ln -s \(shell) tools/sh; echo 1 > a", in: dir)
            let script = ServerCopy.script(source: dir.path + "/a", temporary: dir.path + "/.copy-tmp",
                                           destination: dir.path + "/b", replacingFile: false)
            let result = try await LocalCommands(tools: bin, prefix: "trap '' \(signals); ")
                .runCommand(ServerCopy.command(script), input: [], timeout: .seconds(10))
            #expect(String(decoding: result.stdout, as: UTF8.self).contains("hostdeck-copy-done"))
            try await cleanedUp(dir, left: ["a", "b", "tools"])
        }
    }

    /// Without `sleep` nothing can be watched: the copy stops with an error.
    @Test(arguments: ["exit 127", "exit 1", "kill -KILL $$"], ["/bin/sh", "/bin/dash"])
    func noSleep(body: String, shell: String) async throws {
        try await withFolder { dir async throws in
            let bin = try tools(["sleep": "echo >> \(q(dir.path + "/tries")); " + body, "cp": endlessCopy(in: dir)], in: dir)
            try sh("ln -s \(shell) tools/sh; echo 1 > a", in: dir)
            #expect(try await copy("a", to: "b", in: dir, tools: bin) == .failed(ServerCopy.failedMessage))
            // Never a busy loop; a `sleep` that was killed may have been hit by a stop meant for all.
            #expect(try sh("cat tries", in: dir).count <= (body.hasPrefix("exit") ? 1 : 4))
            try await cleanedUp(dir, left: ["a", "tools", "tries"])
        }
    }

    /// KILL to the shell that waits for `cp`: nothing can stop `cp` safely then, but the command
    /// ends with it, and the copy is removed.
    @Test(arguments: ["/bin/sh", "/bin/dash", "/bin/bash"])
    func killedCopyingShell(shell: String) async throws {
        try await withFolder { dir async throws in
            let go = dir.path + "/go"
            let bin = try tools(["cp": "echo part > \(q(dir.path + "/.copy-tmp")); while ! [ -e \(q(go)) ]; do /bin/sleep 0.05; done"], in: dir)
            try sh("ln -s \(shell) tools/sh", in: dir)
            let task = try await startCopy(in: dir, tools: bin)
            let parent = try copyingShell(in: dir)
            let watcher = try #require(try children(of: parent).first { pid in
                try !sh("ps -o args= -p \(pid)").contains("tools/cp")
            })
            // The watcher has the output, but not the errors that end the command.
            func pipes(_ pid: pid_t) throws -> Set<Substring> {
                Set(try sh("/usr/sbin/lsof -n -P -a -p \(pid) -d 0-255 -F tn").split(separator: "\n").filter { $0.hasPrefix("n->") })
            }
            #expect(try pipes(parent).count == 2)
            #expect(try pipes(watcher).count == 1)

            kill(parent, SIGKILL)
            try await eventually("the watcher to end") { kill(watcher, 0) != 0 }
            try sh("echo > \(q(go))")
            #expect(try await task.value == .failed(ServerCopy.failedMessage))
            try await cleanedUp(dir, left: ["a", "go", "tools"])
        }
    }

    /// A watcher somebody killed: whether anybody still wants the copy is not known.
    @Test(arguments: ["/bin/sh", "/bin/dash"])
    func killedWatcher(shell: String) async throws {
        try await withFolder { dir async throws in
            let go = dir.path + "/go"
            let bin = try tools(["cp": "/bin/cp \"$@\"; while ! [ -e \(q(go)) ]; do /bin/sleep 0.05; done"], in: dir)
            try sh("ln -s \(shell) tools/sh", in: dir)
            let task = try await startCopy(in: dir, tools: bin)
            let watcher = try #require(try children(of: copyingShell(in: dir)).first { pid in
                try !sh("ps -o args= -p \(pid)").contains("tools/cp")
            })
            kill(watcher, SIGKILL)
            try await Task.sleep(for: .milliseconds(100))
            try sh("echo > \(q(go))")
            #expect(try await task.value == .failed(ServerCopy.failedMessage))
            try await cleanedUp(dir, left: ["a", "go", "tools"])
        }
    }

    /// Starts a copy of `a` whose watcher is stopped as soon as it is forked, before the shell in it
    /// has forgotten the traps of its parent. Returns the watcher's number too. (A deadly signal may
    /// get to it before the stop does: then the copy ends at once.)
    private func startCopyWithHeldWatcher(in dir: URL, tools bin: URL) async throws
        -> (copy: Task<CommandResult, Error>, watcher: pid_t) {
        try sh("echo 1 > a", in: dir)
        let script = ServerCopy.script(source: dir.path + "/a", temporary: dir.path + "/.copy-tmp",
                                       destination: dir.path + "/b", replacingFile: false)
        let parts = script.components(separatedBy: "\nw=$!\n")
        try #require(parts.count == 2)
        let held = parts.joined(separator: "\nw=$!; kill -STOP \"$w\"; echo \"$w\" > \"\(dir.path)/watcher\"\n")
        let task = Task {
            try await LocalCommands(tools: bin).runCommand(ServerCopy.command(held), input: [], timeout: .seconds(10))
        }
        try await eventually("the copy to run") { try names(dir).contains { [".copy-tmp", "b"].contains($0) } }
        let watcher = try #require(pid_t(try sh("cat watcher", in: dir).trimmingCharacters(in: .whitespacesAndNewlines)))
        return (task, watcher)
    }

    /// `cp` ends before the watcher has set its traps: the watcher ends all the same, and the copy
    /// is not taken for an unfinished one. Only dash loses a signal its parent has a trap for; the
    /// `/bin/sh` here (bash 3.2) shows that the watcher does not run the EXIT trap of its parent.
    @Test(arguments: ["/bin/sh", "/bin/dash"])
    func copyQuickerThanItsWatcher(shell: String) async throws {
        try await withFolder { dir async throws in
            let bin = try tools([:], in: dir)
            try sh("ln -s \(shell) tools/sh", in: dir)
            let (task, watcher) = try await startCopyWithHeldWatcher(in: dir, tools: bin)
            try await eventually("cp to end") { try !processes(with: "cp -RPp").contains { $0.contains(dir.path) } }
            try await Task.sleep(for: .milliseconds(200))  // The copying shell tells the watcher to end.
            if try processes(with: dir.path).contains(where: { $0.split(separator: " ").first == "\(watcher)" }) {
                kill(watcher, SIGCONT)
            }
            let result = try await task.value
            #expect(String(decoding: result.stdout, as: UTF8.self).contains("hostdeck-copy-done"))
            try await cleanedUp(dir, left: ["a", "b", "tools", "watcher"])
        }
    }

    /// The copying shell is asked to stop before the watcher has set its traps: a `cp` that does not
    /// listen to TERM still gets KILL.
    @Test(arguments: ["/bin/sh", "/bin/dash"])
    func stoppedBeforeTheWatcherIsReady(shell: String) async throws {
        try await withFolder { dir async throws in
            let bin = try tools(["cp": endlessCopy(in: dir)], in: dir)
            try sh("ln -s \(shell) tools/sh", in: dir)
            let (task, watcher) = try await startCopyWithHeldWatcher(in: dir, tools: bin)
            kill(try copyingShell(in: dir), SIGTERM)
            try await Task.sleep(for: .milliseconds(200))
            kill(watcher, SIGCONT)
            let result = try await task.value
            #expect(String(decoding: result.stdout, as: UTF8.self).contains("hostdeck-copy-failed"))
            try await cleanedUp(dir, left: ["a", "log", "tools", "watcher"])
            #expect(try sh("cat log", in: dir) == "TERM\nTERM\n")
        }
    }

    /// TERM reaches `cp` and the copying shell together, and `cp` ends at once: bash 3.2 (`/bin/sh`
    /// here) then waits for a process that is gone.
    @Test(arguments: ["/bin/sh", "/bin/dash"])
    func copyEndsJustAsTheStopComes(shell: String) async throws {
        try await withFolder { dir async throws in
            let bin = try tools(["cp": endlessCopy(in: dir, obeys: true)], in: dir)
            try sh("ln -s \(shell) tools/sh; echo 1 > a", in: dir)
            let (process, _, _) = try launch(ServerCopy.command(ServerCopy.script(
                source: dir.path + "/a", temporary: dir.path + "/.copy-tmp", destination: dir.path + "/b",
                replacingFile: false)), tools: bin)
            try await eventually("the copy to run") { try names(dir).contains(".copy-tmp") }
            try await Task.sleep(for: .milliseconds(300))
            let parent = try copyingShell(in: dir)
            let cp = try #require(try children(of: parent).first { try sh("ps -o args= -p \($0)").contains("tools/cp") })
            kill(parent, SIGSTOP)
            kill(cp, SIGTERM)
            try await eventually("cp to end") { try !processes(with: "cp -RPp").contains { $0.contains(dir.path) } }
            kill(parent, SIGTERM)
            kill(parent, SIGCONT)
            try await cleanedUp(dir, left: ["a", "log", "tools"])
            try await eventually("the shell to end") { !process.isRunning }
        }
    }

    /// As above, with the main shell gone too, so only the copying shell can remove the copy, and with
    /// a finished folder in it that nobody may write to. `again`: TERM comes once more while that
    /// folder is being opened, to the `find` that does it as well.
    @Test(arguments: ["/bin/sh", "/bin/dash"], [false, true])
    func closedFolderGoesWhenTheCopyEndsJustAsTheStopComes(shell: String, again: Bool) async throws {
        try await withFolder { dir async throws in
            let bin = try tools([
                "cp": """
                    mkdir -p "$4/closed"; echo part > "$4/closed/f"; chmod 555 "$4/closed"; echo > \(q(dir.path + "/ready"))
                    i=0; while [ $i -lt 600 ]; do i=$((i+1)); /bin/sleep 0.1; done
                    """,
                "find": """
                    echo >> \(q(dir.path + "/finding"))
                    i=0; while [ -e \(q(dir.path + "/hold")) ] && [ $i -lt 200 ]; do i=$((i+1)); /bin/sleep 0.05; done
                    exec /usr/bin/find "$@"
                    """,
            ], in: dir)
            try sh("ln -s \(shell) tools/sh; echo 1 > a\(again ? "; echo > hold" : "")", in: dir)
            let (process, _, _) = try launch(ServerCopy.command(ServerCopy.script(
                source: dir.path + "/a", temporary: dir.path + "/.copy-tmp", destination: dir.path + "/b",
                replacingFile: false)), tools: bin)
            try await eventually("the copy to run") { try names(dir).contains("ready") }
            let parent = try copyingShell(in: dir)
            let cp = try #require(try children(of: parent).first { try sh("ps -o args= -p \($0)").contains("tools/cp") })
            kill(parent, SIGSTOP)
            // `cp` first: once the main shell is gone the watcher sends signals of its own.
            kill(cp, SIGTERM)
            try await eventually("cp to end") { try !processes(with: "cp -RPp").contains { $0.contains(dir.path) } }
            kill(process.processIdentifier, SIGTERM)
            try await eventually("the main shell to end") { !process.isRunning }
            kill(parent, SIGTERM)
            kill(parent, SIGCONT)
            if again {
                try await eventually("the folder to be opened") { try names(dir).contains("finding") }
                for find in try children(of: parent) { kill(find, SIGTERM) }
                kill(parent, SIGTERM)
                try await Task.sleep(for: .milliseconds(200))
                try sh("rm hold", in: dir)
            }
            try await cleanedUp(dir, left: ["a", "finding", "ready", "tools"])
        }
    }

    /// Every process gets TERM while the watcher has no traps yet: it stays, so a `cp` that does not
    /// listen to TERM still gets KILL.
    @Test(arguments: ["/bin/sh", "/bin/dash"])
    func allTerminatedBeforeTheWatcherIsReady(shell: String) async throws {
        try await withFolder { dir async throws in
            let bin = try tools(["cp": endlessCopy(in: dir)], in: dir)
            try sh("ln -s \(shell) tools/sh; echo 1 > a", in: dir)
            let script = ServerCopy.script(source: dir.path + "/a", temporary: dir.path + "/.copy-tmp",
                                           destination: dir.path + "/b", replacingFile: false)
            let parts = script.components(separatedBy: "  exec 3>&-\n")
            try #require(parts.count == 2)
            let starting = "\"\(dir.path)/starting\""
            let slow = parts.joined(separator: "  exec 3>&-; echo > \(starting); while [ -e \(starting) ]; do /bin/sleep 0.05; done\n")
            let (process, _, _) = try launch(ServerCopy.command(slow), tools: bin)
            try await eventually("the copy to run") { try Set(names(dir)).isSuperset(of: [".copy-tmp", "starting"]) }
            try terminateAll(from: process)
            try sh("rm starting", in: dir)
            try await cleanedUp(dir, left: ["a", "log", "tools"])
            try await eventually("the shell to end") { !process.isRunning }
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
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}

/// The files of this Mac as a server's, for the calls that cleaning up needs.
private final class DiskFileSystem: RemoteFileSystem {
    let user = "u"
    private let state = Mutex(false)
    var disconnected: Bool {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }

    private func check(_ path: String, _ result: Int32) throws(RemoteError) {
        if disconnected { throw .connectionLost }
        guard result != 0 else { return }
        switch errno {
        case ENOENT: throw .notFound(path: path)
        case EEXIST: throw .alreadyExists(path: path)
        default: throw .other(String(cString: strerror(errno)))
        }
    }

    func home() async throws(RemoteError) -> String { "/" }
    func stat(_ path: String) async throws(RemoteError) -> RemoteItem {
        var info = Darwin.stat()
        try check(path, lstat(path, &info))
        let kind: RemoteItemKind = switch info.st_mode & S_IFMT {
        case S_IFDIR: .directory
        case S_IFLNK: .symlink(target: nil)
        case S_IFREG: .file
        default: .other
        }
        return RemoteItem(path: path, name: RemotePath.lastName(path), kind: kind, size: UInt64(info.st_size),
                          modified: Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)),
                          permissions: Permissions(mode: info.st_mode & 0o7777))
    }
    func list(_ path: String) async throws(RemoteError) -> [RemoteItem] {
        try check(path, access(path, R_OK))
        var items: [RemoteItem] = []
        for name in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] {
            do throws(RemoteError) { items.append(try await stat(RemotePath.join(path, name))) } catch .notFound {}
        }
        return items
    }
    func realpath(_ path: String) async throws(RemoteError) -> String {
        guard let real = Darwin.realpath(path, nil) else { throw .notFound(path: path) }
        defer { free(real) }
        return String(cString: real)
    }
    func mkdir(_ path: String) async throws(RemoteError) { try check(path, Darwin.mkdir(path, 0o755)) }
    func rename(_ from: String, to: String) async throws(RemoteError) {
        if disconnected { throw .connectionLost }
        try check(from, renamex_np(from, to, UInt32(RENAME_EXCL)))
    }
    func remove(_ path: String) async throws(RemoteError) {
        if disconnected { throw .connectionLost }
        try check(path, unlink(path))
    }
    func removeEmptyFolder(_ path: String) async throws(RemoteError) {
        if disconnected { throw .connectionLost }
        try check(path, rmdir(path))
    }
    func delete(_ item: RemoteItem) async throws(RemoteError) {
        guard item.kind == .directory else { return try await remove(item.path) }
        for child in try await list(item.path) { try await delete(child) }
        try await removeEmptyFolder(item.path)
    }
    func chmod(_ path: String, _ p: Permissions) async throws(RemoteError) { try check(path, Darwin.chmod(path, p.mode)) }
    func setModified(_ path: String, _ date: Date) async throws(RemoteError) -> Bool { throw .other("unused") }
    func openRead(_ path: String) async throws(RemoteError) -> RemoteFileReader { throw .other("unused") }
    func openRead(_ path: String, from offset: UInt64) async throws(RemoteError) -> RemoteFileReader { throw .other("unused") }
    func openWrite(_ path: String, continuingAt offset: UInt64) async throws(RemoteError) -> RemoteFileWriter { throw .other("unused") }
    func openWrite(_ path: String, mode: WriteMode, permissions: Permissions?) async throws(RemoteError) -> RemoteFileWriter {
        throw .other("unused")
    }
}

/// Runs commands on this Mac the way a server does: by the login shell, with pipes for its output
/// that are closed when the calling task is cancelled.
private final class LocalCommands: RemoteConnection {
    private let shell: String
    private let tools: URL?
    private let folder: URL?
    private let prefix: String
    private let finished = Mutex<[CommandResult]>([])

    /// `tools`: a folder looked into before the system's. `folder`: where the commands start.
    /// `prefix`: run by the login shell first.
    init(shell: String = "/bin/sh", tools: URL? = nil, folder: URL? = nil, prefix: String = "") {
        self.prefix = prefix
        self.shell = shell
        self.tools = tools
        self.folder = folder
    }

    var results: [CommandResult] { finished.withLock { $0 } }

    func runCommand(_ command: String, input: [UInt8], timeout: Duration) async throws(RemoteError) -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-c", prefix + command]
        process.environment = ["PATH": (tools.map { $0.path + ":" } ?? "") + "/usr/bin:/bin"]
        process.currentDirectoryURL = folder
        process.standardInput = FileHandle.nullDevice
        let out = Collected(), errors = Collected()
        process.standardOutput = out.pipe
        process.standardError = errors.pipe
        do { try process.run() } catch { throw .other("\(error)") }
        try? out.pipe.fileHandleForWriting.close()
        try? errors.pipe.fileHandleForWriting.close()
        let deadline = ContinuousClock.now + min(timeout, .seconds(60))
        while !(out.isClosed && errors.isClosed) {
            guard ContinuousClock.now < deadline else {
                process.terminate()
                out.stop()
                errors.stop()
                throw .timeout
            }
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
