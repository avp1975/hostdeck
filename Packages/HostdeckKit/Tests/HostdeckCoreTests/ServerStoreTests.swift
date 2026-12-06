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

    /// Sign-in methods saved by earlier versions decode and encode as before; the agent method
    /// round-trips with and without a chosen key.
    @Test func authKindEncoding() throws {
        let legacy: [(String, AuthKind)] = [
            (#"{"password":{}}"#, .password),
            (#"{"keyFile":{"path":"\/k"}}"#, .keyFile(path: "/k")),
        ]
        for (json, auth) in legacy {
            #expect(try JSONDecoder().decode(AuthKind.self, from: Data(json.utf8)) == auth)
            #expect(String(decoding: try JSONEncoder().encode(auth), as: UTF8.self) == json)
        }
        for auth in [AuthKind.agent(publicKey: nil), .agent(publicKey: Data([0, 1, 254, 255]))] {
            #expect(try JSONDecoder().decode(AuthKind.self, from: JSONEncoder().encode(auth)) == auth)
        }
        #expect(String(decoding: try JSONEncoder().encode(AuthKind.agent(publicKey: nil)), as: UTF8.self)
                == #"{"agent":{}}"#)
    }

    /// A `servers.json` written by 0.5.0 (password, key file, FTP with an encoding, in a group)
    /// loads without jump servers and is written back with exactly the same keys.
    @Test func legacyCatalogRoundTrips() throws {
        let legacy = #"""
        {
          "roots" : [
            { "folder" : {
                "_0" : { "id" : "0C6B1E7A-3F1D-4C55-9B8E-0A4E2D9C1F01", "isExpanded" : true, "name" : "Work" },
                "children" : [
                  { "server" : { "_0" : {
                      "auth" : { "password" : {} }, "host" : "web.example", "id" : "0C6B1E7A-3F1D-4C55-9B8E-0A4E2D9C1F02",
                      "initialPath" : "/srv", "name" : "web", "port" : 22, "proto" : "sftp", "user" : "deploy" } } }
                ] } },
            { "server" : { "_0" : {
                "auth" : { "keyFile" : { "path" : "/Users/me/.ssh/id_ed25519" } }, "host" : "db.example",
                "id" : "0C6B1E7A-3F1D-4C55-9B8E-0A4E2D9C1F03", "name" : "", "port" : 2222, "proto" : "sftp", "user" : "root" } } },
            { "server" : { "_0" : {
                "auth" : { "password" : {} }, "host" : "ftp.example", "id" : "0C6B1E7A-3F1D-4C55-9B8E-0A4E2D9C1F04",
                "name" : "files", "nameEncoding" : "windows1251", "port" : 21, "proto" : "ftp", "user" : "u" } } }
          ],
          "version" : 1
        }
        """#
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(legacy.utf8).write(to: url)
        let store = ServerStore(fileURL: url)
        let tree = try store.load()
        let servers = tree.allServers().map(\.server)
        #expect(servers.map(\.name) == ["web", "", "files"])
        #expect(servers.allSatisfy { $0.jumpServerID == nil })
        #expect(servers[2].nameEncoding == .windows1251)

        try store.save(tree)
        let written = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? NSDictionary
        let original = try JSONSerialization.jsonObject(with: Data(legacy.utf8)) as? NSDictionary
        #expect(written != nil && written == original)
        #expect(try !String(contentsOf: url, encoding: .utf8).contains("jumpServerID"))
    }

    @Test func jumpServerRoundTrips() throws {
        let jump = UUID()
        let server = Server(name: "db", host: "db.internal", user: "u", jumpServerID: jump)
        let decoded = try JSONDecoder().decode(Server.self, from: JSONEncoder().encode(server))
        #expect(decoded.jumpServerID == jump)
        #expect(decoded == server)
    }

    /// Every field of a server survives the round trip, and each one has its own key: a field
    /// added later without a key in the hand-written coding fails here.
    @Test func everyFieldRoundTrips() throws {
        let server = Server(
            name: "db", proto: .sftp, host: "db.internal", port: 2222, user: "deploy",
            auth: .agent(publicKey: Data([1, 2, 3])), initialPath: "/srv", nameEncoding: .utf8,
            jumpServerID: UUID(),
            portForwards: [PortForward(localPort: 13306, port: 3306),
                           PortForward(localPort: 16379, host: "cache.internal", port: 6379, startOnConnect: false)])
        let data = try JSONEncoder().encode(server)
        #expect(try JSONDecoder().decode(Server.self, from: data) == server)

        let keys = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any]).keys
        let fields = Mirror(reflecting: server).children.compactMap(\.label)
        #expect(Set(keys) == Set(fields))
        #expect(fields.count == 11)
    }

    /// A server saved before jump servers and port forwards decodes without them and is written
    /// back with exactly its old keys.
    @Test func oldServerReencodesWithoutNewFields() throws {
        let json = #"{ "id" : "0C6B1E7A-3F1D-4C55-9B8E-0A4E2D9C1F01", "name" : "w", "proto" : "sftp", "host" : "h", "port" : 22, "user" : "u", "auth" : { "password" : {} }, "initialPath" : "/srv" }"#
        let server = try JSONDecoder().decode(Server.self, from: Data(json.utf8))
        #expect(server.jumpServerID == nil && server.portForwards.isEmpty && server.nameEncoding == nil)
        let written = try JSONSerialization.jsonObject(with: JSONEncoder().encode(server)) as? NSDictionary
        let original = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? NSDictionary
        #expect(written != nil && written == original)
    }

    @Test func oldCatalogDecodesWithoutForwards() throws {
        let json = #"{ "id" : "0C6B1E7A-3F1D-4C55-9B8E-0A4E2D9C1F01", "name" : "w", "proto" : "sftp", "host" : "h", "port" : 22, "user" : "u", "auth" : { "password" : {} } }"#
        let server = try JSONDecoder().decode(Server.self, from: Data(json.utf8))
        #expect(server.portForwards.isEmpty)
    }

    @Test func emptyForwardsLeftOutOfJSON() throws {
        var server = Server(name: "w", host: "h", user: "u")
        #expect(try !String(decoding: JSONEncoder().encode(server), as: UTF8.self).contains("portForwards"))
        server.portForwards = [PortForward(localPort: 13306, port: 3306)]
        let decoded = try JSONDecoder().decode(Server.self, from: JSONEncoder().encode(server))
        #expect(decoded == server)
        #expect(decoded.portForwards[0].host == "localhost" && decoded.portForwards[0].startOnConnect)
    }

    @Test func forwardsDoNotMakeServerEdited() {
        let a = Server(name: "w", host: "h", user: "u")
        var b = a
        b.portForwards = [PortForward(localPort: 1, port: 2)]
        #expect(a != b && a.sameConnection(as: b) && b.sameConnection(as: a))
        b.host = "other"
        #expect(!a.sameConnection(as: b))
    }

    @Test func forwardValidity() {
        #expect(PortForward(localPort: 1, port: 65535).isValid)
        #expect(!PortForward(localPort: 0, port: 80).isValid)
        #expect(!PortForward(localPort: 80, port: 65536).isValid)
        #expect(!PortForward(localPort: 80, host: "", port: 80).isValid)
        #expect(!PortForward(localPort: 80, host: "a b", port: 80).isValid)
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
        #expect(Set(fields) == ["id", "name", "proto", "host", "port", "user", "auth", "initialPath", "nameEncoding",
                                "jumpServerID", "portForwards"])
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
