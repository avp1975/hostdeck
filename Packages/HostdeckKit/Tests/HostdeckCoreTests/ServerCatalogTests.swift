import Foundation
import Testing
@testable import HostdeckCore

@MainActor @Suite(.english) struct ServerCatalogTests {
    private func makeURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("hostdeck-\(UUID().uuidString)")
            .appendingPathComponent("servers.json")
    }

    @Test func secretNotReturnedAfterHostChange() throws {
        let url = makeURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let creds = InMemoryCredentialStore()
        let catalog = try ServerCatalog(store: ServerStore(fileURL: url), credentials: creds)
        var s = Server(name: "n", host: "a", user: "u")
        try catalog.mutate { $0.addServer(s, parent: nil) }
        let oldKey = CredentialKey(serverID: s.id, kind: .password, identity: "u@a:22")
        try creds.setSecret("pw", for: oldKey)
        s.host = "b"
        try catalog.update(s)
        #expect(try creds.secret(CredentialKey(serverID: s.id, kind: .password, identity: "u@b:22")) == nil)
        #expect(try creds.secret(oldKey) == nil)
        #expect(catalog.tree.server(s.id)?.host == "b")
    }

    @Test func updateKeepsSecretWhenIdentityAndAuthUnchanged() throws {
        let url = makeURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let creds = InMemoryCredentialStore()
        let catalog = try ServerCatalog(store: ServerStore(fileURL: url), credentials: creds)
        var s = Server(name: "n", host: "a", user: "u")
        try catalog.mutate { $0.addServer(s, parent: nil) }
        let key = CredentialKey(serverID: s.id, kind: .password, identity: s.identity)
        try creds.setSecret("pw", for: key)
        s.name = "renamed"
        try catalog.update(s)
        #expect(try creds.secret(key) == "pw")
    }

    @Test func deleteServerDeletesSecrets() throws {
        let url = makeURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let creds = InMemoryCredentialStore()
        let catalog = try ServerCatalog(store: ServerStore(fileURL: url), credentials: creds)
        let s = Server(name: "n", host: "a", user: "u")
        try catalog.mutate { $0.addServer(s, parent: nil) }
        let key = CredentialKey(serverID: s.id, kind: .password, identity: s.identity)
        try creds.setSecret("pw", for: key)
        try catalog.deleteServer(s.id)
        #expect(try creds.secret(key) == nil)
        #expect(catalog.tree.server(s.id) == nil)
    }

    @Test func catalogJsonNeverContainsSecret() throws {
        let url = makeURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let creds = InMemoryCredentialStore()
        let catalog = try ServerCatalog(store: ServerStore(fileURL: url), credentials: creds)
        let s = Server(name: "n", host: "a", user: "u")
        try catalog.mutate { $0.addServer(s, parent: nil) }
        try creds.setSecret("S3cr3t-Value-42", for: CredentialKey(serverID: s.id, kind: .password, identity: s.identity))
        try catalog.update(s)
        let text = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        #expect(!text.contains("S3cr3t-Value-42"))
        #expect(text.contains("\"host\""))
    }

    private func seeded() throws -> (ServerCatalog, InMemoryCredentialStore, Server, UUID, CredentialKey, URL) {
        let url = makeURL()
        let creds = InMemoryCredentialStore()
        let catalog = try ServerCatalog(store: ServerStore(fileURL: url), credentials: creds)
        let s = Server(name: "n", host: "a", user: "u")
        var folder = UUID()
        try catalog.mutate { folder = $0.addFolder(name: "F", parent: nil); $0.addServer(s, parent: folder) }
        let key = CredentialKey(serverID: s.id, kind: .password, identity: s.identity)
        try creds.setSecret("pw", for: key)
        return (catalog, creds, s, folder, key, url)
    }

    @Test func mutateRemovingServerDeletesSecrets() throws {
        let (catalog, creds, s, _, key, url) = try seeded()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try catalog.mutate { $0.deleteServer(s.id) }
        #expect(try creds.secret(key) == nil)
    }

    @Test func mutateChangingHostDeletesSecrets() throws {
        let (catalog, creds, s, _, key, url) = try seeded()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var changed = s
        changed.host = "elsewhere"
        try catalog.mutate { $0.update(changed) }
        #expect(try creds.secret(key) == nil)
    }

    @Test func mutateRenamingFolderKeepsSecrets() throws {
        let (catalog, creds, _, folder, key, url) = try seeded()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try catalog.mutate { $0.rename(folder: folder, to: "G") }
        #expect(try creds.secret(key) == "pw")
    }

    @Test func reloadsPersistedTree() throws {
        let url = makeURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = ServerStore(fileURL: url)
        let c1 = try ServerCatalog(store: store, credentials: InMemoryCredentialStore())
        try c1.mutate { $0.addServer(Server(name: "n", host: "a", user: "u"), parent: nil) }
        let c2 = try ServerCatalog(store: store, credentials: InMemoryCredentialStore())
        #expect(c2.tree == c1.tree)
    }
}
