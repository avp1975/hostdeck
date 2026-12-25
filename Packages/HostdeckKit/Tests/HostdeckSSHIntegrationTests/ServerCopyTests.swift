import Foundation
import HostdeckSSH
import Testing
@testable import HostdeckCore

/// `ServerCopy` against the stand. Every test works in its own folder in the account's home (or
/// /config/rw) and removes it.
@Suite("Copying on the server (stand)", .english, .enabled(if: itEnabled), .serialized,
       .timeLimit(.minutes(3)))
final class ServerCopyTests {
    /// The servers and tools the script meets.
    enum Setup: CaseIterable {
        /// Alpine: busybox `sh`, GNU `cp` and `mv`.
        case alpine
        /// The same server, with busybox's `cp`, `mv`, `rm`, `find` and the others too.
        case busybox
        /// The same server, with bash as `sh`.
        case bash
        /// Debian: dash as `sh`, GNU tools.
        case debian
    }

    let stand = Stand()
    let knownHosts = TempKnownHosts()
    private let q = RemotePath.shellQuote

    deinit { knownHosts.remove() }

    private func connect(_ setup: Setup) async throws -> SSHConnection {
        var server = stand.server()
        var password = stand.password
        if setup == .debian {
            server.host = stand.twoFactorHost
            server.port = stand.twoFactorPort
            server.user = "kbdpw"
            password = stand.kbdpwPassword
        }
        return try await SSHConnection.open(
            server: server, credentials: Credentials(password: password, questions: QuestionAsker().questions),
            knownHosts: knownHosts.store, decide: { _, _ in true })
    }

    /// Runs `command` with `sh`; fails the test on a non-zero status.
    @discardableResult
    private func sh(_ connection: SSHConnection, _ command: String) async throws -> String {
        let result = try await connection.runCommand(AttributeScript.wrapped(command, sudo: .none), input: [],
                                                     timeout: .seconds(60))
        #expect(result.exitStatus == 0, "\(command): \(String(decoding: result.stderr, as: UTF8.self))")
        return String(decoding: result.stdout, as: UTF8.self)
    }

    private struct Place {
        /// Copies; `helper` prepares and looks at files.
        let connection: RewrittenCommands
        let helper: SSHConnection
        let base: String
    }

    /// Runs `body` with a new folder; afterwards it is removed and the connections are closed.
    private func withPlace(_ setup: Setup, _ body: (Place) async throws -> Void) async throws {
        let helper = try await connect(setup)
        let connection = try await connect(setup)
        let home = setup == .debian ? "/home/kbdpw" : "/config/rw"
        let base = "\(home)/copy-\(UUID().uuidString)"
        let tools = base + "-tools"
        var failure: Error?
        do {
            try await sh(helper, "mkdir -- \(q(base)) \(q(tools))")
            switch setup {
            case .busybox:
                try await sh(helper, "for t in sh cp mv rm find chmod env sleep grep head cat; do " +
                             "ln -s /bin/busybox \(q(tools))/$t; done")
            case .bash: try await sh(helper, "ln -s /bin/bash \(q(tools))/sh")
            case .alpine, .debian: break
            }
            // The server's programs are looked for in `tools` first. The login shell leads the
            // process group of all that the command starts; its number is noted for `processes`.
            let prefix = "echo $$ >> \(q(tools))/groups; PATH=\(q(tools)):$PATH; export PATH; "
            try await body(Place(connection: RewrittenCommands(connection) { prefix + $0 }, helper: helper, base: base))
        } catch {
            failure = error
        }
        _ = try? await sh(helper, "chmod -R u+rwx \(q(base)); rm -rf -- \(q(base)) \(q(tools))")
        await connection.close()
        await helper.close()
        if let failure { throw failure }
    }

    private func copy(_ source: String, to destination: String, at place: Place,
                      replacing: Bool = false) async throws -> ServerCopy.Outcome {
        try await ServerCopy.run(
            source: source.hasPrefix("/") ? source : place.base + "/" + source, temporary: place.base + "/.copy-tmp",
            destination: place.base + "/" + destination, replacingFile: replacing, on: place.connection)
    }

    private func names(_ place: Place) async throws -> [String] {
        try await sh(place.helper, "ls -A \(q(place.base))").split(separator: "\n").map(String.init).sorted()
    }

    /// The server's processes that belong to a copy in `place`: those in the process group of one of
    /// its commands (a process stays in it when its parent is gone, as a left `sleep` would be) and
    /// any with its paths or the encoded script in their arguments. One that has ended and was not
    /// waited for yet does not count.
    private func processes(_ place: Place) async throws -> [String] {
        let shells = String(ServerCopy.command("s='" + place.base).dropFirst(40).prefix(120))
        let output = try await sh(place.helper, "cat \(q(place.base))-tools/groups; echo; ps -eo pid,pgid,stat,args")
        let groups = Set(output.split(separator: "\n", omittingEmptySubsequences: false).prefix { !$0.isEmpty })
        try #require(!groups.isEmpty, "no command has noted its process group")
        return output.split(separator: "\n").map(String.init).filter { line in
            let fields = line.split(separator: " ", maxSplits: 3)
            guard fields.count == 4, !fields[2].hasPrefix("Z") else { return false }
            return groups.contains(fields[1]) || line.contains(place.base + "/") || line.contains(shells)
        }
    }

    /// Nothing of the copies in `place` runs any more, except a `sleep` of a watcher that has ended:
    /// that goes within its second.
    private func expectEnded(_ place: Place) async throws {
        let left = try await processes(place)
        #expect(left.allSatisfy { $0.hasSuffix("sleep 1") }, "\(left)")
        try await Task.sleep(for: .milliseconds(left.isEmpty ? 0 : 1500))
        #expect(try await processes(place).isEmpty)
    }

    @Test(arguments: Setup.allCases)
    func copies(setup: Setup) async throws {
        try await withPlace(setup) { place async throws in
            let started = ContinuousClock.now
            try await sh(place.helper, """
                cd \(q(place.base)); mkdir -p src/sub/ro outside; echo 1 > src/f; echo 2 > src/sub/ro/g
                ln -s ../f src/sub/link; ln -s ../outside src/out; ln -s nowhere src/broken
                chmod 750 src/sub; chmod 600 src/f; chmod 555 src/sub/ro; touch -d '2020-01-02 03:04:05' src/f src/sub/ro/g src
                chmod 555 src
                """)
            #expect(try await copy("src", to: "dst", at: place) == .done)
            #expect(try await names(place) == ["dst", "outside", "src"])
            // busybox's `cp` does not keep the times of links.
            let list = setup == .busybox
                ? "{ find . ! -type l -exec stat -c '%n %A %Y' {} +; find . -type l -exec stat -c '%n %A %N' {} +; } | sort"
                : "find . -exec stat -c '%n %A %Y %N' {} + | sort"
            let copied = try await sh(place.helper, "cd \(q(place.base))/dst; \(list)")
            let original = try await sh(place.helper, "cd \(q(place.base))/src; \(list)")
            #expect(copied == original)

            #expect(try await copy("src/f", to: "file", at: place) == .done)
            #expect(try await copy("src/f", to: "file", at: place) == .destinationTaken)
            #expect(try await copy("src/sub/ro/g", to: "file", at: place, replacing: true) == .done)
            #expect(try await sh(place.helper, "cat \(q(place.base))/file") == "2\n")
            #expect(try await copy("src/f", to: "outside", at: place, replacing: true) == .destinationTaken)
            #expect(try await copy("src/broken", to: "broken", at: place) == .done)
            #expect(try await copy("src/f", to: "broken", at: place) == .destinationTaken)
            #expect(try await names(place) == ["broken", "dst", "file", "outside", "src"])
            #expect(try await sh(place.helper, "ls -A \(q(place.base))/outside").isEmpty)
            // Eight copies; none waited for the watching loop's second.
            #expect(ContinuousClock.now - started < .seconds(6))
            try await expectEnded(place)
        }
    }

    @Test(arguments: Setup.allCases)
    func oddNames(setup: Setup) async throws {
        try await withPlace(setup) { place async throws in
            let odd = ["-rf", " a b ", "new\nline\n", "it's", "\"q\"", "$HOME", "$(touch pwned)", "back\\slash\\", "*",
                       "\u{41e}\u{442}\u{447}\u{451}\u{442}"]
            for name in odd {
                let folder = place.base + "/" + name
                try await sh(place.helper, "mkdir -- \(q(folder)); echo x > \(q(folder + "/" + name))")
                let outcome = try await ServerCopy.run(
                    source: folder, temporary: folder + ".tmp" + name, destination: folder + " copy" + name,
                    replacingFile: false, on: place.connection)
                #expect(outcome == .done, "\(name)")
                #expect(try await sh(place.helper, "cat \(q(folder + " copy" + name + "/" + name))") == "x\n")
            }
            let count = try await sh(place.helper, "cd \(q(place.base)); set -- * .[!.]*; echo $#")
            #expect(count == "\(odd.count * 2 + 1)\n")  // and the pattern that matches nothing
        }
    }

    /// Files of another owner, which an ordinary account cannot give away.
    @Test(arguments: Setup.allCases)
    func ownerThatCannotBeKept(setup: Setup) async throws {
        try await withPlace(setup) { place async throws in
            let source = setup == .debian ? "/etc/pam.d" : "/config/fixtures/text"
            #expect(try await sh(place.helper, "stat -c %U \(source)") == "root\n")
            #expect(try await copy(source, to: "copy", at: place) == .done)
            #expect(try await sh(place.helper, "diff -r \(source) \(q(place.base))/copy; stat -c %u \(q(place.base))/copy")
                    == "1000\n")
        }
    }

    @Test(arguments: Setup.allCases)
    func failures(setup: Setup) async throws {
        try await withPlace(setup) { place async throws in
            let odd = "\u{41f}\u{430}\u{43f}\u{43a}\u{430}"
            try await sh(place.helper, """
                cd \(q(place.base)); mkdir -p src/ro/deep outside closed \(odd); echo 1 > src/ro/deep/f; echo 2 > src/secret
                echo 3 > outside/x; ln -s ../../outside src/ro/out
                chmod 000 src/secret; chmod 500 outside src/ro/deep src/ro \(odd) closed
                """)
            guard case .sourceMissing(let missing) = try await copy("none", to: "b", at: place),
                  case .failed(let secret) = try await copy("src", to: "dst", at: place)
            else {
                Issue.record("the copies did not fail")
                return
            }
            #expect(missing.contains("\(place.base)/none") && missing.hasSuffix("No such file or directory"), "\(missing)")
            #expect(secret.contains("src/secret") && secret.hasSuffix("Permission denied"), "\(secret)")
            for folder in ["closed", odd] {
                let outcome = try await ServerCopy.run(
                    source: place.base + "/outside/x", temporary: "\(place.base)/\(folder)/.copy-tmp",
                    destination: "\(place.base)/\(folder)/x", replacingFile: false, on: place.connection)
                guard case .failed(let message) = outcome else {
                    Issue.record("\(outcome)")
                    continue
                }
                #expect(message.contains("\(place.base)/\(folder)/x") && message.hasSuffix("Permission denied"), "\(message)")
                #expect(!message.contains(".copy-tmp"))
            }
            #expect(try await names(place) == ["closed", "outside", "src", odd].sorted())
            #expect(try await sh(place.helper, "cd \(q(place.base))/outside; stat -c %a .; cat x") == "500\n3\n")
            try await expectEnded(place)
        }
    }

    enum Stop: CaseIterable { case cancel, closeConnection }

    /// Cancelling the task and closing the connection both end `cp` on the server, and everything
    /// else the copy started; then its unfinished copy goes.
    @Test(arguments: Setup.allCases, Stop.allCases)
    func stops(setup: Setup, how: Stop) async throws {
        try await withPlace(setup) { place async throws in
            // Very many small files: big ones may be cloned at once by the server's file system.
            try await sh(place.helper, """
                cd \(q(place.base)); mkdir -p big/0; (cd big/0; seq 1 2000 | xargs touch)
                for i in $(seq 1 60); do cp -Rl big/0 big/$i; done
                """)
            let connection = place.connection, base = place.base
            let task = Task {
                try await ServerCopy.run(source: base + "/big", temporary: base + "/.copy-tmp", destination: base + "/b",
                                         replacingFile: false, on: connection)
            }
            try await eventually { try await self.names(place).contains(".copy-tmp") }
            try await Task.sleep(for: .milliseconds(1300))
            let running = try await processes(place)
            #expect(running.contains { $0.contains("cp -RPp") } && running.contains { $0.hasSuffix("sleep 1") }, "\(running)")

            let stopped = ContinuousClock.now
            switch how {
            case .cancel: task.cancel()
            case .closeConnection: await connection.close()
            }
            await #expect(throws: how == .cancel ? RemoteError.cancelled : .connectionLost) { try await task.value }
            #expect(ContinuousClock.now - stopped < .milliseconds(500))
            try await eventually { try await !self.processes(place).contains { $0.contains("cp -RPp") } }
            #expect(ContinuousClock.now - stopped < .seconds(3))
            try await eventually {
                guard try await self.names(place) == ["big"] else { return false }
                return try await self.processes(place).isEmpty
            }
            // Nothing comes back.
            try await Task.sleep(for: .seconds(1))
            #expect(try await names(place) == ["big"])
        }
    }

    /// The copying shell is killed: the command still ends (here with a `cp` that ends by itself)
    /// and nothing is left.
    @Test(arguments: Setup.allCases)
    func killedCopyingShell(setup: Setup) async throws {
        try await withPlace(setup) { place async throws in
            try await sh(place.helper, "cd \(q(place.base)); mkdir -p a/0; cd a; (cd 0; seq 1 2000 | xargs touch); " +
                         "for i in $(seq 1 20); do cp -Rl 0 $i; done")
            let connection = place.connection, base = place.base
            let task = Task {
                try await ServerCopy.run(source: base + "/a", temporary: base + "/.copy-tmp", destination: base + "/b",
                                         replacingFile: false, on: connection)
            }
            try await eventually { try await self.names(place).contains(".copy-tmp") }
            let copying = try await processes(place).filter { $0.contains("cp -RPp") }
            let cp = try #require(copying.first?.split(separator: " ").first)
            try await sh(place.helper, "kill -KILL $(sed 's/.*) //' /proc/\(cp)/stat | cut -d ' ' -f 2)")
            #expect(try await task.value == .failed(ServerCopy.failedMessage))
            #expect(try await names(place) == ["a"])
            try await eventually { try await self.processes(place).isEmpty }
        }
    }

    /// The account may start only so many processes: wherever the script runs into that, it ends
    /// at once, either with a whole copy or with nothing. (bash is left out: it tries again for a
    /// quarter of a minute each time.)
    @Test(arguments: [Setup.busybox, .debian])
    func processLimit(setup: Setup) async throws {
        try await withPlace(setup) { place async throws in
            try await sh(place.helper, "mkdir \(q(place.base))/a; echo x > \(q(place.base))/a/f")
            var failed = 0, done = 0
            for limit in (1...40).reversed() {
                let connection = RewrittenCommands(place.connection) { "ulimit -u \(limit); exec " + $0 }
                let outcome = try await ServerCopy.run(
                    source: place.base + "/a", temporary: place.base + "/.copy-tmp", destination: place.base + "/b",
                    replacingFile: false, on: connection)
                #expect(try await names(place) == (outcome == .done ? ["a", "b"] : ["a"]), "\(limit): \(outcome)")
                try await eventually { try await self.processes(place).isEmpty }
                if outcome == .noCommands { break }
                if outcome == .done { done += 1 } else { failed += 1 }
                try await sh(place.helper, "rm -rf \(q(place.base))/b")
            }
            #expect(done > 0 && failed > 2, "\(done) done, \(failed) failed")
        }
    }

    /// Root copies another user's set-id files where it may not set the owner (GNU's message and
    /// status come from a stand-in; the copies are made by the real `cp`). busybox's `cp` keeps the
    /// bits even without `-p`: left so, the copies would run as root.
    @Test(arguments: ["/bin/busybox cp", "/bin/coreutils --coreutils-prog=cp"])
    func rootDoesNotGetSetIDCopies(cp: String) async throws {
        var server = stand.keyServer(stand.keyPath)
        server.user = stand.nopasswdUser
        let root = try await SSHConnection.open(server: server, credentials: Credentials(), knownHosts: knownHosts.store,
                                                decide: { _, _ in true })
        try await withPlace(.alpine) { place async throws in
            let base = place.base, tools = base + "-tools"
            let stub = """
                #!/bin/sh
                echo "$1" >> \(tools)/log
                \(cp) "$@" || exit 1
                [ "$1" = -RPp ] || exit 0
                echo "cp: failed to preserve ownership for '$4': Operation not permitted" >&2
                exit 1
                """
            try await sh(place.helper, """
                printf '%s\\n' \(q(stub)) > \(q(tools))/cp; chmod 755 \(q(tools))/cp
                cd \(q(base)); mkdir -p a/d; echo 1 > a/f; echo 1 > a/d/g; echo 1 > out; ln -s \(q(base))/out a/link
                chmod 6755 a/f a/d/g; chmod 2755 a/d; chmod 4755 out
                """)
            let asRoot = RewrittenCommands(root) { "sudo -n env PATH=\(tools):/usr/bin:/bin " + $0 }
            let outcome = try await ServerCopy.run(source: base + "/a", temporary: base + "/.copy-tmp",
                                                   destination: base + "/b", replacingFile: false, on: asRoot)
            #expect(outcome == .done)
            #expect(try await sh(place.helper, "cat \(q(tools))/log") == "-RPp\n-RP\n")
            #expect(try await sh(place.helper, "cd \(q(base)); stat -c '%U %a' b b/f b/d b/d/g out")
                    == "root 755\nroot 755\nroot \(cp.contains("busybox") ? "2755" : "755")\nroot 755\ntester 4755\n")
            let removed = try await root.runCommand("sudo -n rm -rf -- \(q(base + "/b"))", input: [], timeout: .seconds(20))
            #expect(removed.exitStatus == 0)
        }
        await root.close()
    }

    /// Accounts that get something else run than what was asked for: the SFTP server
    /// (`ForceCommand`) or a shell that only refuses. The stand has none, so the command is
    /// replaced on the way.
    @Test(arguments: ["/usr/lib/ssh/sftp-server", "/sbin/nologin"])
    func accountWithoutCommands(forced: String) async throws {
        try await withPlace(.alpine) { place async throws in
            try await sh(place.helper, "test -x \(forced); echo x > \(q(place.base))/a")
            let outcome = try await ServerCopy.run(
                source: place.base + "/a", temporary: place.base + "/.copy-tmp", destination: place.base + "/b",
                replacingFile: false, on: RewrittenCommands(place.connection.connection) { _ in forced })
            #expect(outcome == .noCommands)
            #expect(try await names(place) == ["a"])
        }
    }
}

/// A connection whose commands are changed by `rewrite` before the server gets them.
/// None may take longer than two minutes.
final class RewrittenCommands: RemoteConnection {
    let connection: any RemoteConnection
    private let rewrite: @Sendable (String) -> String

    init(_ connection: any RemoteConnection, rewrite: @escaping @Sendable (String) -> String) {
        self.connection = connection
        self.rewrite = rewrite
    }

    func runCommand(_ command: String, input: [UInt8], timeout: Duration) async throws(RemoteError) -> CommandResult {
        try await connection.runCommand(rewrite(command), input: input, timeout: min(timeout, .seconds(120)))
    }

    var lastActivity: ContinuousClock.Instant? { connection.lastActivity }
    func fileSystem() async throws(RemoteError) -> RemoteFileSystem { try await connection.fileSystem() }
    func transferFileSystem() async throws(RemoteError) -> RemoteFileSystem { try await connection.transferFileSystem() }
    func openShell(cols: Int, rows: Int) async throws(RemoteError) -> RemoteShell {
        try await connection.openShell(cols: cols, rows: rows)
    }
    func keepAlive() async throws(RemoteError) { try await connection.keepAlive() }
    func setOnDisconnect(_ handler: @escaping @Sendable () -> Void) { connection.setOnDisconnect(handler) }
    func close() async { await connection.close() }
}
