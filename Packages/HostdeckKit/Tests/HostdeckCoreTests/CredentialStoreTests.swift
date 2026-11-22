import Foundation
import Testing
@testable import HostdeckCore

@Suite(.english) struct CredentialStoreTests {
    @Test func keychainRoundTrip() throws {
        let service = "io.github.avp1975.hostdeck.tests.\(UUID().uuidString)"
        let store = KeychainCredentialStore(service: service)
        let id = UUID()
        let key = CredentialKey(serverID: id, kind: .password, identity: "u@h:22")
        let key2 = CredentialKey(serverID: id, kind: .passphrase, identity: "u@h:22")
        defer { try? store.deleteAll(serverID: id) }
        try store.setSecret("one", for: key)
        try store.setSecret("two", for: key) // upsert
        try store.setSecret("pp", for: key2)
        #expect(try store.secret(key) == "two")
        #expect(try store.secret(key2) == "pp")
        try store.deleteAll(serverID: id)
        #expect(try store.secret(key) == nil)
        #expect(try store.secret(key2) == nil)
    }

    @Test func accountFormat() {
        let id = UUID()
        let k = CredentialKey(serverID: id, kind: .passphrase, identity: "u@h:22")
        #expect(k.account == "passphrase:\(id.uuidString):u@h:22")
    }

    @Test func inMemoryDeleteAllOnlyAffectsOneServer() throws {
        let s = InMemoryCredentialStore()
        let a = CredentialKey(serverID: UUID(), kind: .password, identity: "u@h:22")
        let b = CredentialKey(serverID: UUID(), kind: .password, identity: "u@h:22")
        try s.setSecret("x", for: a)
        try s.setSecret("y", for: b)
        try s.deleteAll(serverID: a.serverID)
        #expect(try s.secret(a) == nil)
        #expect(try s.secret(b) == "y")
    }
}
