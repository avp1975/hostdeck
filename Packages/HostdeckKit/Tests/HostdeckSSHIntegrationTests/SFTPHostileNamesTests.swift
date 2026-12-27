import Citadel
import Foundation
import HostdeckCore
import Testing
@testable import HostdeckSSH

/// A server whose folder has paths for names: they are no entries of it, neither in a listing nor for a delete.
@Suite("SFTP listings with paths for names (no stand)", .english, .timeLimit(.minutes(1)))
struct SFTPHostileNamesTests {
    private static let odd = ["..a", "...", ".hidden", "a\\b", "a:b", "line\nbreak", "a -> b"]

    private static func entry(_ name: String, folder: Bool = false) -> SFTPPathComponent {
        var attributes = SFTPFileAttributes.none
        attributes.permissions = folder ? 0o040755 : 0o100644
        return SFTPPathComponent(filename: name, longname: name, attributes: attributes)
    }

    private func with(_ folders: [String: [SFTPPathComponent]],
                      _ body: (MemorySFTPServer, SFTPFileSystem) async throws -> Void) async throws {
        let knownHosts = TempKnownHosts()
        defer { knownHosts.remove() }
        let server = MemorySFTPServer(size: 4, folders: folders)
        let port = try await server.start()
        let connection = try await SSHConnection.open(
            server: Server(host: "127.0.0.1", port: port, user: "u"), credentials: Credentials(password: "p"),
            knownHosts: knownHosts.store, decide: { _, _ in true })
        var failure: Error?
        do { try await body(server, connection.makeFileSystem()) } catch { failure = error }
        await connection.close()
        await server.stop()
        if let failure { throw failure }
    }

    @Test func pathsAreLeftOutAndOddNamesStay() async throws {
        let paths = ["../evil.txt", "../../evil", "a/b", "/etc/x", "..", ".", "", "x\0y", "/\u{301}x"]
        try await with(["/d": (paths + Self.odd).map { Self.entry($0) }]) { _, fs in
            let items = try await fs.list("/d")
            #expect(items.map(\.name) == Self.odd)
            #expect(items.map(\.path) == Self.odd.map { "/d/" + $0 })
        }
    }

    @Test func aDeletedFolderTakesNothingElseWithIt() async throws {
        try await with([
            "/d/site": [Self.entry("good.txt"), Self.entry("../evil.txt"), Self.entry("../other", folder: true), Self.entry("sub", folder: true)],
            "/d/site/sub": [Self.entry("fine.txt"), Self.entry("../../evil")],
            "/d/site/../other": [Self.entry("precious.txt")],
        ]) { server, fs in
            try await fs.delete(RemoteItem(path: "/d/site", name: "site", kind: .directory))
            #expect(server.removed == ["/d/site/good.txt", "/d/site/sub/fine.txt", "/d/site/sub", "/d/site"])
        }
    }

    /// A folder may be listed with a "/" at the end, as `ls -p` does it; the paths then go without it.
    @Test func theSlashAfterAFolderIsNoPartOfItsName() async throws {
        try await with([
            "/d": [Self.entry("www/", folder: true)]
                + ["../", "./", "/", "a/b/", "www//"].map { Self.entry($0, folder: true) } + [Self.entry("file/")],
            "/d/www": [Self.entry("in.txt")],
        ]) { server, fs in
            let items = try await fs.list("/d")
            #expect(items.map(\.name) == ["www"])
            #expect(items.map(\.path) == ["/d/www"])
            #expect(try await fs.list("/d/www").map(\.path) == ["/d/www/in.txt"])
            try await fs.delete(RemoteItem(path: "/d", name: "d", kind: .directory))
            #expect(server.removed == ["/d/www/in.txt", "/d/www", "/d"])
        }
    }
}
