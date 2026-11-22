import Foundation
import Testing

@testable import HostdeckCore

@Suite(.english) struct LegacyHarborMigrationTests {
    struct Env {
        let root: URL
        let old: URL
        let new: URL
        let defaults: UserDefaults
        let suite: String
        let oldSecrets = InMemoryCredentialStore()
        let newSecrets = InMemoryCredentialStore()
        static let validServers = String(
            decoding: (try? JSONEncoder().encode(ServerTree())) ?? Data(), as: UTF8.self)

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            old = root.appendingPathComponent("Harbor")
            new = root.appendingPathComponent("Hostdeck")
            suite = "migration-test-\(UUID().uuidString)"
            defaults = UserDefaults(suiteName: suite)!
        }

        func writeOld(_ name: String, _ text: String, mode: Int = 0o644) throws {
            try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
            let url = old.appendingPathComponent(name)
            try Data(text.utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }

        func read(_ dir: URL, _ name: String) -> String? {
            (try? Data(contentsOf: dir.appendingPathComponent(name))).flatMap { String(data: $0, encoding: .utf8) }
        }

        func run(old oldStore: (any RawSecretStore)? = nil) -> LegacyHarborMigration.Report {
            LegacyHarborMigration.run(
                oldDirectory: old, newDirectory: new,
                oldSecrets: oldStore ?? oldSecrets, newSecrets: newSecrets, defaults: defaults)
        }

        func cleanup() {
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
        }
    }

    struct FlakyStore: RawSecretStore {
        let base: InMemoryCredentialStore
        let failing: String
        func accounts() throws -> [String] { try base.accounts() }
        func secret(account: String) throws -> String? {
            if account == failing { throw CredentialStoreError(status: -25293) }
            return try base.secret(account: account)
        }
        func setSecret(_ s: String, account: String) throws { try base.setSecret(s, account: account) }
    }

    struct ListFailingStore: RawSecretStore {
        let base: InMemoryCredentialStore
        func accounts() throws -> [String] { throw CredentialStoreError(status: -25308) }
        func secret(account: String) throws -> String? { try base.secret(account: account) }
        func setSecret(_ s: String, account: String) throws { try base.setSecret(s, account: account) }
    }

    struct NilSecretStore: RawSecretStore {
        let names: [String]
        func accounts() throws -> [String] { names }
        func secret(account: String) throws -> String? { nil }
        func setSecret(_ s: String, account: String) throws {}
    }

    @Test func oldStoreListingFailureLeavesFlagUnset() throws {
        let e = try Env(); defer { e.cleanup() }
        try e.writeOld("servers.json", Env.validServers)
        let report = e.run(old: ListFailingStore(base: e.oldSecrets))
        #expect(report.copiedFiles == ["servers.json"])
        #expect(!e.defaults.bool(forKey: LegacyHarborMigration.doneKey))
    }

    @Test func newStoreListingFailureWritesNoSecrets() throws {
        let e = try Env(); defer { e.cleanup() }
        try e.oldSecrets.setSecret("A", account: "password:1")
        try e.newSecrets.setSecret("B", account: "password:1")
        let report = LegacyHarborMigration.run(
            oldDirectory: e.old, newDirectory: e.new,
            oldSecrets: e.oldSecrets, newSecrets: ListFailingStore(base: e.newSecrets), defaults: e.defaults)
        #expect(report.copiedSecrets == 0)
        #expect(try e.newSecrets.secret(account: "password:1") == "B")
        #expect(!e.defaults.bool(forKey: LegacyHarborMigration.doneKey))
    }

    @Test func nilSecretIsSkipped() throws {
        let e = try Env(); defer { e.cleanup() }
        let report = e.run(old: NilSecretStore(names: ["password:1"]))
        #expect(report.skippedSecrets == 1)
        #expect(report.copiedSecrets == 0)
        #expect(e.defaults.bool(forKey: LegacyHarborMigration.doneKey))
    }

    @Test func copiesAllFilesIntoAbsentFolder() throws {
        let e = try Env(); defer { e.cleanup() }
        try e.writeOld("servers.json", Env.validServers, mode: 0o600)
        try e.writeOld("trusted_certificates.json", "T")
        try e.writeOld("known_hosts", "K")
        let report = e.run()
        #expect(report.copiedFiles == ["servers.json", "trusted_certificates.json", "known_hosts"])
        #expect(e.read(e.new, "servers.json") == Env.validServers)
        #expect(e.read(e.new, "trusted_certificates.json") == "T")
        #expect(e.read(e.new, "known_hosts") == "K")
        let mode = try FileManager.default.attributesOfItem(
            atPath: e.new.appendingPathComponent("servers.json").path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func undecodableServersFileIsNotCopiedAndDoesNotBlockTheOthers() throws {
        let e = try Env(); defer { e.cleanup() }
        try e.writeOld("servers.json", "not a server tree")
        try e.writeOld("trusted_certificates.json", "T")
        try e.writeOld("known_hosts", "K")
        let report = e.run()
        #expect(report.copiedFiles == ["trusted_certificates.json", "known_hosts"])
        #expect(e.read(e.new, "servers.json") == nil)
        #expect(e.read(e.new, "known_hosts") == "K")
    }

    @Test func fillsPartialNewFolderWithoutOverwriting() throws {
        let e = try Env(); defer { e.cleanup() }
        try e.writeOld("servers.json", Env.validServers)
        try e.writeOld("trusted_certificates.json", "T")
        try e.writeOld("known_hosts", "K")
        try FileManager.default.createDirectory(at: e.new, withIntermediateDirectories: true)
        try Data("NEW".utf8).write(to: e.new.appendingPathComponent("servers.json"))
        let report = e.run()
        #expect(e.read(e.new, "servers.json") == "NEW")
        #expect(report.copiedFiles == ["trusted_certificates.json", "known_hosts"])
    }

    @Test func copiesSecretsAndKeepsOldOnes() throws {
        let e = try Env(); defer { e.cleanup() }
        try e.oldSecrets.setSecret("A", account: "password:1")
        try e.oldSecrets.setSecret("B", account: "passphrase:2")
        let report = e.run()
        #expect(report.copiedSecrets == 2)
        #expect(try e.newSecrets.secret(account: "password:1") == "A")
        #expect(try e.newSecrets.secret(account: "passphrase:2") == "B")
        #expect(try e.oldSecrets.secret(account: "password:1") == "A")
        #expect(try e.oldSecrets.accounts().count == 2)
    }

    @Test func doesNotOverwriteExistingSecret() throws {
        let e = try Env(); defer { e.cleanup() }
        try e.oldSecrets.setSecret("A", account: "password:1")
        try e.newSecrets.setSecret("B", account: "password:1")
        let report = e.run()
        #expect(try e.newSecrets.secret(account: "password:1") == "B")
        #expect(report.copiedSecrets == 0)
    }

    @Test func skipsUnreadableSecret() throws {
        let e = try Env(); defer { e.cleanup() }
        try e.oldSecrets.setSecret("A", account: "password:1")
        try e.oldSecrets.setSecret("B", account: "password:2")
        let report = e.run(old: FlakyStore(base: e.oldSecrets, failing: "password:1"))
        #expect(report.copiedSecrets == 1)
        #expect(report.skippedSecrets == 1)
        #expect(try e.newSecrets.secret(account: "password:2") == "B")
        #expect(try e.newSecrets.secret(account: "password:1") == nil)
    }

    @Test func runsOnlyOnce() throws {
        let e = try Env(); defer { e.cleanup() }
        _ = e.run()
        try e.writeOld("servers.json", Env.validServers)
        try e.oldSecrets.setSecret("A", account: "password:1")
        let report = e.run()
        #expect(report == LegacyHarborMigration.Report())
        #expect(e.read(e.new, "servers.json") == nil)
        #expect(try e.newSecrets.accounts().isEmpty)
    }

    @Test func noLegacyDataIsANoOp() throws {
        let e = try Env(); defer { e.cleanup() }
        let report = e.run()
        #expect(report == LegacyHarborMigration.Report())
        #expect(e.defaults.bool(forKey: LegacyHarborMigration.doneKey))
        #expect(!FileManager.default.fileExists(atPath: e.new.path))
    }
}
