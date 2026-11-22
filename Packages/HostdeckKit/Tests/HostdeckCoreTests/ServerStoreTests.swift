import Foundation
import Testing
@testable import HostdeckCore

@Suite(.english) struct ServerStoreTests {
    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("hostdeck-\(UUID().uuidString)")
            .appendingPathComponent("servers.json")
    }

    @Test func roundTripPreservesTreeAndOrder() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var t = ServerTree(roots: [])
        let f = t.addFolder(name: "F", parent: nil)
        t.addServer(Server(name: "b", host: "b", port: 22, user: "u", auth: .keyFile(path: "/k"), initialPath: "/srv"), parent: f)
        t.addServer(Server(name: "a", host: "a", port: 2222, user: "u"), parent: f)
        t.addServer(Server(name: "c", host: "c", port: 22, user: "u"), parent: nil)
        let store = ServerStore(fileURL: url)
        try store.save(t)
        #expect(try store.load() == t)
    }

    @Test func missingFileLoadsEmptyTree() throws {
        let store = ServerStore(fileURL: tempURL())
        let t = try store.load()
        #expect(t.roots.isEmpty)
        #expect(t.version == 1)
    }

    @Test func jsonNeverContainsSecretValue() throws {
        let secret = "S3cr3t-Value-42"
        let server = Server(name: "n", host: "h", port: 22, user: "u")
        #expect(!server.name.contains(secret) && !server.host.contains(secret))
        let fields = Mirror(reflecting: server).children.compactMap(\.label)
        #expect(Set(fields) == ["id", "name", "proto", "host", "port", "user", "auth", "initialPath", "nameEncoding"])
        var t = ServerTree(roots: [])
        t.addServer(server, parent: nil)
        let json = String(decoding: try JSONEncoder().encode(t), as: UTF8.self)
        #expect(!json.contains(secret))
        #expect(!json.contains("identity"))
    }

    @Test func defaultFileURLIsInApplicationSupport() {
        #expect(ServerStore.defaultFileURL.path.hasSuffix("Application Support/Hostdeck/servers.json"))
    }
}
