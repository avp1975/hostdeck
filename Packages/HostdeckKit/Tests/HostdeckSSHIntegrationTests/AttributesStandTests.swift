import Foundation
import HostdeckCore
import Testing
@testable import HostdeckSSH

/// `Session.changeAttributes` against the stand, as tester (no sudo): permissions over SFTP,
/// recursively, never past a symbolic link; the group by a server command. Then
/// `changeAttributesWithSudo` as the stand's sudo users. Every test works in its own
/// /config/rw/attr-<UUID> (and a sibling folder outside it), made by tester, and removes them
/// as root (items may belong to others by then).
///
/// The sudo password goes only into the call: no expectation expression carries it.
@MainActor @Suite("Changing attributes", .english, .enabled(if: itEnabled), .serialized)
final class AttributesStandTests {
    let stand = Stand()
    let knownHosts = TempKnownHosts()

    deinit { knownHosts.remove() }

    private static func text(_ bytes: [UInt8]) -> String { String(decoding: bytes, as: UTF8.self) }

    /// Runs `command` as tester on `connection`; fails the test on a non-zero status.
    @discardableResult
    private func sh(_ connection: SSHConnection, _ command: String) async throws -> String {
        let result = try await connection.runCommand(command, input: [], timeout: .seconds(20))
        #expect(result.exitStatus == 0, "\(command): \(Self.text(result.stderr))")
        return Self.text(result.stdout)
    }

    /// A tab (a `Session` over a real SSH connection, signed in as `user`, tester when nil)
    /// showing the scratch folder, a helper connection as tester and the scratch folders; both
    /// are closed and the folders removed (by root) afterwards.
    private func withSession(as user: String? = nil,
                             _ body: (Session, SSHConnection, _ base: String, _ outside: String) async throws -> Void)
        async throws {
        let helper = try await SSHConnection.open(
            server: stand.server(), credentials: Credentials(password: stand.password),
            knownHosts: knownHosts.store, decide: { _, _ in true })
        let base = "/config/rw/attr-\(UUID().uuidString)"
        let outside = base + "-outside"
        let manager = SessionManager(factory: SSHConnectionFactory(), credentials: InMemoryCredentialStore(),
                                     knownHosts: knownHosts.store)
        manager.decideHostKey = { _, _ in true }
        var failure: Error?
        do {
            try await sh(helper, "mkdir -- \(RemotePath.shellQuote(base)) \(RemotePath.shellQuote(outside))")
            var server = stand.keyServer(stand.keyPath)
            if let user { server.user = user }
            server.initialPath = base
            await manager.connect(server, forceNew: true)
            let session = try #require(manager.sessions.first)
            try #require(session.state == .connected, "\(session.state)")
            try await body(session, helper, base, outside)
        } catch {
            failure = error
        }
        for session in manager.sessions { await manager.close(session.id) }
        await helper.close()
        _ = try? await asRoot("rm -rf -- \(RemotePath.shellQuote(base)) \(RemotePath.shellQuote(outside))")
        if let failure { throw failure }
    }

    /// Runs `command` as root (`sudo -n` as the stand's NOPASSWD user); fails the test on a
    /// non-zero status.
    @discardableResult
    private func asRoot(_ command: String) async throws -> String {
        var server = stand.keyServer(stand.keyPath)
        server.user = stand.nopasswdUser
        let root = try await SSHConnection.open(server: server, credentials: Credentials(),
                                                knownHosts: knownHosts.store, decide: { _, _ in true })
        defer { Task { await root.close() } }
        let result = try await root.runCommand(AttributeScript.wrapped(command, sudo: .noPassword), input: [],
                                               timeout: .seconds(20))
        #expect(result.exitStatus == 0, "\(command): \(Self.text(result.stderr))")
        return Self.text(result.stdout)
    }

    /// `stat -c '%a %n'` of every path in `paths` (`-L` not given: a link shows itself).
    private func modes(_ helper: SSHConnection, _ paths: [String]) async throws -> [String] {
        let quoted = paths.map(RemotePath.shellQuote).joined(separator: " ")
        return try await sh(helper, "stat -c '%a %n' -- \(quoted)").split(separator: "\n").map(String.init)
    }

    @Test func recursiveChmodOnStand() async throws {
        try await withSession { session, helper, base, outside in
            let q = RemotePath.shellQuote
            try await sh(helper, """
                set -e; cd -- \(q(base))
                mkdir -p "top/sub dir"; : > top/f; : > "top/sub dir/g"; : > \(q(outside))/x
                chmod 700 top "top/sub dir"; chmod 600 top/f "top/sub dir/g"; chmod 700 \(q(outside)); chmod 600 \(q(outside))/x
                ln -s \(q(outside)) top/out
                """)
            try await session.refresh()
            let top = try #require(session.items.first { $0.name == "top" })
            var edit = PermissionsEdit(originals: [top.permissions])
            edit.set(.group, .read, on: true)
            edit.set(.group, .execute, on: true)
            let change = AttributeChange(permissions: edit, recursive: true, innerFileMode: Permissions(mode: 0o644),
                                         innerFolderMode: Permissions(mode: 0o755))
            let progress = Recorder<Int>()
            let outcome = try await session.changeAttributes([top], change) { progress.append($0) }
            #expect(outcome == .done)
            // top, f, sub dir, g and the link (visited, left alone).
            #expect(progress.all == [1, 2, 3, 4, 5])
            #expect(try await modes(helper, ["\(base)/top", "\(base)/top/f", "\(base)/top/sub dir",
                                             "\(base)/top/sub dir/g", outside, "\(outside)/x"]) == [
                "750 \(base)/top", "644 \(base)/top/f", "755 \(base)/top/sub dir", "644 \(base)/top/sub dir/g",
                "700 \(outside)", "600 \(outside)/x",
            ])
            // The listing was refreshed.
            #expect(session.items.first { $0.name == "top" }?.permissions?.mode == 0o750)
        }
    }

    /// Folders: 644 takes the owner's search permission away: each folder gets it only after its
    /// contents, else the walk would lock itself out. With sudo the same change goes through too.
    @Test func folderModeWithoutSearchOnStand() async throws {
        try await withSession { session, helper, base, _ in
            let q = RemotePath.shellQuote
            try await sh(helper, """
                set -e; cd -- \(q(base))
                mkdir -p top/sub/deep; : > top/sub/deep/f; chmod 755 top top/sub top/sub/deep; chmod 600 top/sub/deep/f
                """)
            try await session.refresh()
            let top = try #require(session.items.first { $0.name == "top" })
            var edit = PermissionsEdit(originals: [top.permissions])
            edit.setOctalText("644")
            let change = AttributeChange(permissions: edit, recursive: true, innerFolderMode: Permissions(mode: 0o644))
            #expect(try await session.changeAttributes([top], change, progress: { _ in }) == .done)
            #expect(try await asRoot("cd -- \(q(base)) && stat -c '%a %n' top top/sub top/sub/deep top/sub/deep/f") ==
                    "644 top\n644 top/sub\n644 top/sub/deep\n600 top/sub/deep/f\n")
        }
        try await withSession(as: stand.nopasswdUser) { session, helper, base, _ in
            let q = RemotePath.shellQuote
            try await sh(helper, "set -e; cd -- \(q(base)); mkdir -p top/sub/deep; chmod 755 top top/sub top/sub/deep")
            try await session.refresh()
            let top = try #require(session.items.first { $0.name == "top" })
            let change = AttributeChange(recursive: true, innerFolderMode: Permissions(mode: 0o644))
            #expect(try await session.changeAttributesWithSudo([top], change, password: nil) == .done)
            #expect(try await asRoot("cd -- \(q(base)) && stat -c '%a %n' top top/sub top/sub/deep") ==
                    "755 top\n644 top/sub\n644 top/sub/deep\n")
        }
    }

    @Test func chgrpOwnGroupWithoutSudo() async throws {
        try await withSession { session, helper, base, _ in
            let q = RemotePath.shellQuote
            try await sh(helper, "set -e; cd -- \(q(base)); mkdir -p d/in; : > d/in/f; : > a; chmod 2755 d; chmod 640 a")
            try await session.refresh()
            #expect(session.canChangeOwner)
            let items = session.items.filter { ["a", "d"].contains($0.name) }
            #expect(items.count == 2)
            var edit = PermissionsEdit(originals: items.map(\.permissions))
            edit.set(.others, .read, on: true)
            let change = AttributeChange(permissions: edit, group: stand.testerSecondGroup, recursive: true)
            #expect(try await session.changeAttributes(items, change, progress: { _ in }) == .done)
            let group = stand.testerSecondGroup
            #expect(try await sh(helper, "cd -- \(q(base)) && stat -c '%G %a %n' a d d/in d/in/f") ==
                    "\(group) 644 a\n\(group) 2755 d\n\(group) 755 d/in\n\(group) 644 d/in/f\n")
            #expect(session.items.first { $0.name == "a" }?.group == group)

            // A group tester is not in: the server says "Operation not permitted", which asks for sudo.
            let refused = AttributeChange(group: stand.sudoUser)
            #expect(try await session.changeAttributes(items, refused, progress: { _ in }) == .needsSudo)
            #expect(try await sh(helper, "cd -- \(q(base)) && stat -c '%G' a") == "\(group)\n")

            // An unknown group is a plain failure, reported for the items.
            let unknown = AttributeChange(group: "nosuchgroup")
            let outcome = try await session.changeAttributes(items, unknown, progress: { _ in })
            guard case .partial(let failures) = outcome else {
                Issue.record("expected .partial, got \(outcome)")
                return
            }
            #expect(Set(failures.map(\.path)) == Set(items.map(\.path)))
            #expect(failures.first?.reason.userMessage.contains("nosuchgroup") == true, "\(failures)")
        }
    }

    /// `chown -R` refused on a big tree writes a line per file: far more than a command may
    /// write (1 MiB). The script keeps only the first lines, so the refusal still asks for sudo.
    @Test func refusedChownOfBigTreeAsksForSudo() async throws {
        try await withSession { session, helper, base, _ in
            let q = RemotePath.shellQuote
            // 5000 files with 200-character names: about 1.4 MiB of "Operation not permitted" lines.
            try await sh(helper, """
                set -e; mkdir -- \(q(base))/big; cd -- \(q(base))/big
                i=0; while [ $i -lt 5000 ]; do i=$((i+1)); : > "$(printf '%0200d' $i)"; done
                """)
            try await session.refresh()
            let big = try #require(session.items.first { $0.name == "big" })
            let change = AttributeChange(owner: stand.sudoUser, recursive: true)
            #expect(try await session.changeAttributes([big], change, progress: { _ in }) == .needsSudo)
            #expect(session.canChangeOwner)
            #expect(try await sh(helper, "stat -c '%U' -- \(q(base))/big") == "\(stand.user)\n")
            // Nothing left behind in the temporary folder.
            #expect(try await sh(helper, "find /tmp -maxdepth 1 -user \(stand.user) -name 'tmp.*' | wc -l")
                .trimmingCharacters(in: .whitespacesAndNewlines) == "0")
        }
    }

    // MARK: Sudo

    @Test func chownWithSudoPassword() async throws {
        try await withSession(as: stand.sudoUser) { session, helper, base, _ in
            let q = RemotePath.shellQuote
            try await sh(helper, "set -e; cd -- \(q(base)); : > f; mkdir -p d/in; : > d/in/g; chmod 644 f d/in/g; chmod 755 d d/in")
            try await session.refresh()
            let items = session.items.filter { ["f", "d"].contains($0.name) }
            #expect(items.count == 2)
            let password = stand.sudoPassword

            // As sudoer itself: refused, so sudo is offered; it wants a password.
            #expect(try await session.changeAttributes(items, AttributeChange(owner: "nobody"), progress: { _ in })
                    == .needsSudo)
            #expect(!session.hasSudoPassword)
            let probed = try await session.changeAttributesWithSudo(items, AttributeChange(owner: "nobody"), password: nil)
            #expect(probed == .passwordRequired)

            var edit = PermissionsEdit(originals: items.map(\.permissions))
            edit.setOctalText("750")
            let change = AttributeChange(permissions: edit, owner: "nobody", recursive: true,
                                         innerFileMode: Permissions(mode: 0o640))
            let outcome = try await session.changeAttributesWithSudo(items, change, password: password)
            #expect(outcome == .done)
            #expect(session.hasSudoPassword)
            #expect(try await sh(helper, "cd -- \(q(base)) && stat -c '%U %a %n' f d d/in d/in/g") ==
                    "nobody 750 f\nnobody 750 d\nnobody 755 d/in\nnobody 640 d/in/g\n")
            // The listing was refreshed.
            #expect(session.items.first { $0.name == "f" }?.owner == "nobody")

            // Remembered for this connection: the next run needs no password.
            let again = try await session.changeAttributesWithSudo(items, AttributeChange(group: "root"), password: nil)
            #expect(again == .done)
            #expect(try await sh(helper, "cd -- \(q(base)) && stat -c '%G' f d") == "root\nroot\n")
        }
    }

    @Test func chownWithNopasswd() async throws {
        try await withSession(as: stand.nopasswdUser) { session, helper, base, _ in
            let q = RemotePath.shellQuote
            try await sh(helper, "cd -- \(q(base)) && : > f")
            try await session.refresh()
            let f = try #require(session.items.first { $0.name == "f" })
            let outcome = try await session.changeAttributesWithSudo([f], AttributeChange(owner: "nobody"), password: nil)
            #expect(outcome == .done)
            #expect(!session.hasSudoPassword)
            #expect(try await sh(helper, "stat -c '%U' -- \(q(base))/f") == "nobody\n")
        }
    }

    @Test func wrongPasswordReturnsQuickly() async throws {
        try await withSession(as: stand.sudoUser) { session, helper, base, _ in
            let q = RemotePath.shellQuote
            try await sh(helper, "cd -- \(q(base)) && : > f")
            try await session.refresh()
            let f = try #require(session.items.first { $0.name == "f" })
            let started = ContinuousClock.now
            let outcome = try await session.changeAttributesWithSudo(
                [f], AttributeChange(owner: "nobody"), password: "not the password")
            let elapsed = ContinuousClock.now - started
            #expect(outcome == .wrongPassword)
            #expect(elapsed < .seconds(10), "\(elapsed)")
            #expect(!session.hasSudoPassword)
            #expect(try await sh(helper, "stat -c '%U' -- \(q(base))/f") == "\(stand.user)\n")
        }
    }

    @Test func userWithoutSudo() async throws {
        try await withSession { session, helper, base, _ in
            let q = RemotePath.shellQuote
            try await sh(helper, "cd -- \(q(base)) && : > f")
            try await session.refresh()
            let f = try #require(session.items.first { $0.name == "f" })
            let change = AttributeChange(owner: "nobody")
            var outcome = try await session.changeAttributesWithSudo([f], change, password: nil)
            if outcome == .passwordRequired {
                // tester's own login password: right, but tester may not use sudo.
                let password = stand.password
                outcome = try await session.changeAttributesWithSudo([f], change, password: password)
            }
            #expect(outcome == .notPermitted)
            #expect(!session.hasSudoPassword)
            #expect(try await sh(helper, "stat -c '%U' -- \(q(base))/f") == "\(stand.user)\n")
        }
    }

    @Test func recursiveChownSkipsLinksOnStand() async throws {
        try await withSession(as: stand.nopasswdUser) { session, helper, base, outside in
            let q = RemotePath.shellQuote
            try await sh(helper, """
                set -e; cd -- \(q(base))
                mkdir -p "top/sub dir"; : > top/f; : > "top/sub dir/g"; : > \(q(outside))/x
                chmod 700 top "top/sub dir"; chmod 600 top/f "top/sub dir/g"; chmod 711 \(q(outside)); chmod 604 \(q(outside))/x
                ln -s \(q(outside)) top/out
                """)
            try await session.refresh()
            let top = try #require(session.items.first { $0.name == "top" })
            let change = AttributeChange(owner: "nobody", group: "nobody", recursive: true,
                                         innerFileMode: Permissions(mode: 0o640), innerFolderMode: Permissions(mode: 0o750))
            let outcome = try await session.changeAttributesWithSudo([top], change, password: nil)
            #expect(outcome == .done)
            #expect(try await asRoot("cd -- \(q(base)) && stat -c '%U %a %n' top top/f 'top/sub dir' 'top/sub dir/g'") ==
                    "nobody 700 top\nnobody 640 top/f\nnobody 750 top/sub dir\nnobody 640 top/sub dir/g\n")
            // What the link points to is untouched.
            #expect(try await sh(helper, "stat -c '%U %a' -- \(q(outside)) \(q(outside))/x") ==
                    "\(stand.user) 711\n\(stand.user) 604\n")
        }
    }
}
