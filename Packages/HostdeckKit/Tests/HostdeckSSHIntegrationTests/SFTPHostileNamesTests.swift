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

    @Test func aListingSaysThatSomethingWasLeftOut() async throws {
        func isIncomplete(_ entry: SFTPPathComponent) async throws -> Bool {
            var answer = false
            try await with(["/d": [Self.entry("good"), entry]]) { _, fs in answer = try await fs.contents(of: "/d").isIncomplete }
            return answer
        }
        for name in ["../../evil", "a/b", "", "x\0y"] { #expect(try await isIncomplete(Self.entry(name))) }
        for name in ["../a/", "a/b ../", "www//"] { #expect(try await isIncomplete(Self.entry(name, folder: true))) }
        #expect(try await isIncomplete(Self.entry("file/")))
        for name in [".", "..", "./", "../", "www/", "www"] { #expect(try await !isIncomplete(Self.entry(name, folder: true))) }
        #expect(try await !isIncomplete(Self.entry("..")))
    }

    /// The source has `www/in.txt` as well as the Mac. In `bad`, and nowhere else, there may be more than is known.
    @Test func aComparisonDeletesNothingWhereANameWasLeftOut() async throws {
        let mac = FileManager.default.temporaryDirectory.appending(path: "hostdeck-sftp-names-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: mac) }
        for path in ["www/in.txt", "www/extra", "bad/extra", "bad/sub/deep"] {
            let url = mac.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("ZZZZ".utf8).write(to: url)
        }
        func file(_ name: String) -> SFTPPathComponent {
            var attributes = Self.entry(name).attributes
            attributes.size = 4
            return SFTPPathComponent(filename: name, longname: name, attributes: attributes)
        }
        try await with(["/d": [Self.entry("www/", folder: true), Self.entry("bad/", folder: true), Self.entry("../", folder: true)],
                        "/d/www": [file("in.txt")], "/d/bad": [file("../../evil")]]) { _, fs in
            let manager = await TransferManager(fileSystem: { () async throws(RemoteError) in fs }, local: RealLocalFileSystem())
            let comparison = try await manager.compare(mac: mac, server: "/d", direction: .toMac, skip: SkipRules("")) { _ in }
            #expect(comparison.unchanged == 1)
            #expect(comparison.entries.map(\.relative) == [["www", "extra"]])
            #expect(comparison.unreadable.map(\.name) == ["bad"])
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
