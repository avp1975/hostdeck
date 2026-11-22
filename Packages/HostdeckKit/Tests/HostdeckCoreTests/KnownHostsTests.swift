import Foundation
import Testing
@testable import HostdeckCore

// Fixtures generated with `ssh-keygen -t ed25519`, `ssh-keygen -lf`, `ssh-keygen -H`.
private let keyA = HostKey(algorithm: "ssh-ed25519", base64: "AAAAC3NzaC1lZDI1NTE5AAAAIMqPmyIxehOoI/GEZ9exGL/sQYTZp/CjiGr5o/PdTR/b")
private let fpA = "SHA256:Axv69J7CE4lyw1v+x+ziAysYUBftLnri82RgGvWytlU"
private let keyB = HostKey(algorithm: "ssh-ed25519", base64: "AAAAC3NzaC1lZDI1NTE5AAAAIN404wlC8XFNssbPapiWhPH5P0pZ9thX26/WWFB634rr")
private let fpB = "SHA256:Kna71BhJSVtsy1yrlv7u1zm+MFL5BUwoUtKyL4Di0B8"
// `ssh-keygen -H` output for host "hashed.example.com" with key A.
private let hashedLineA = "|1|dKbsHHgRv+a5AqGtiSGBcSHaLB0=|/SQrtElkzYev5YG+rQsFTrHBToQ= ssh-ed25519 \(keyA.base64)"

@Suite(.english) struct KnownHostsTests {
    let dir: URL
    let appFile: URL
    let userFile: URL

    init() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("hostdeck-kh-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        appFile = dir.appendingPathComponent("app/known_hosts")
        userFile = dir.appendingPathComponent("user_known_hosts")
    }

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func store() -> KnownHostsStore { KnownHostsStore(appFile: appFile, userFile: userFile) }

    @Test func fingerprintMatchesSshKeygen() {
        #expect(keyA.fingerprintSHA256 == fpA)
        #expect(keyB.fingerprintSHA256 == fpB)
    }

    @Test func knownHostsPlainEntryTrusted() throws {
        try write("# comment\n\nbad line\nexample.com ssh-ed25519 \(keyA.base64)\n", to: userFile)
        #expect(store().check(host: "example.com", port: 22, key: keyA) == .trusted)
    }

    @Test func knownHostsNonDefaultPortBracketed() throws {
        try write("[example.com]:2222 ssh-ed25519 \(keyA.base64)\n", to: userFile)
        #expect(store().check(host: "example.com", port: 2222, key: keyA) == .trusted)
        #expect(store().check(host: "example.com", port: 22, key: keyA) == .unknown(fingerprint: fpA))
    }

    @Test func knownHostsHashedEntryMatches() throws {
        try write(hashedLineA + "\n", to: userFile)
        #expect(store().check(host: "hashed.example.com", port: 22, key: keyA) == .trusted)
        #expect(store().check(host: "other.example.com", port: 22, key: keyA) == .unknown(fingerprint: fpA))
    }

    @Test func knownHostsMismatchReported() throws {
        try write("example.com ssh-ed25519 \(keyA.base64)\n", to: userFile)
        #expect(store().check(host: "example.com", port: 22, key: keyB) == .mismatch(expected: fpA, got: fpB))
    }

    @Test func unknownHostReturnsFingerprint() {
        #expect(store().check(host: "nowhere.test", port: 22, key: keyA) == .unknown(fingerprint: fpA))
    }

    @Test func revokedKeyBlocksEvenIfTrustedInOtherFile() throws {
        try write("example.com ssh-ed25519 \(keyA.base64)\n", to: appFile)
        try write("@revoked example.com ssh-ed25519 \(keyA.base64)\n", to: userFile)
        #expect(store().check(host: "example.com", port: 22, key: keyA) == .revoked(fingerprint: fpA))
    }

    @Test func revokedWildcardLineBlocksAnyHost() throws {
        try write("anyhost.test ssh-ed25519 \(keyA.base64)\n", to: appFile)
        try write("@revoked * ssh-ed25519 \(keyA.base64)\n", to: userFile)
        #expect(store().check(host: "anyhost.test", port: 22, key: keyA) == .revoked(fingerprint: fpA))
        #expect(store().check(host: "else.test", port: 2200, key: keyA) == .revoked(fingerprint: fpA))
        #expect(store().check(host: "else.test", port: 22, key: keyB) == .unknown(fingerprint: fpB))
    }

    @Test func differentAlgorithmIsUnknownNotMismatch() throws {
        try write("example.com ecdsa-sha2-nistp256 \(keyA.base64)\n", to: userFile)
        #expect(store().check(host: "example.com", port: 22, key: keyB) == .unknown(fingerprint: fpB))
    }

    @Test func certAuthorityIgnored() throws {
        try write("@cert-authority example.com ssh-ed25519 \(keyA.base64)\n", to: userFile)
        #expect(store().check(host: "example.com", port: 22, key: keyA) == .unknown(fingerprint: fpA))
    }

    @Test func appFileOverridesUserFile() throws {
        try write("example.com ssh-ed25519 \(keyA.base64)\n", to: userFile)
        try write("example.com ssh-ed25519 \(keyB.base64)\n", to: appFile)
        #expect(store().check(host: "example.com", port: 22, key: keyB) == .trusted)
        #expect(store().check(host: "example.com", port: 22, key: keyA) == .mismatch(expected: fpB, got: fpA))
    }

    @Test func trustAfterMismatchPersists() throws {
        let userText = "example.com ssh-ed25519 \(keyA.base64)\n"
        try write(userText, to: userFile)
        try write("example.com ssh-ed25519 \(keyA.base64)\nunrelated.test ssh-ed25519 \(keyA.base64)\n", to: appFile)
        let s = store()
        #expect(s.check(host: "example.com", port: 22, key: keyB) == .mismatch(expected: fpA, got: fpB))
        try s.trust(host: "example.com", port: 22, key: keyB)
        #expect(s.check(host: "example.com", port: 22, key: keyB) == .trusted)
        let lines = try String(contentsOf: appFile, encoding: .utf8).split(separator: "\n")
        #expect(lines.filter { $0.hasPrefix("example.com ") }.count == 1)
        #expect(lines.contains { $0.hasPrefix("unrelated.test ") })
        #expect(try String(contentsOf: userFile, encoding: .utf8) == userText)
    }

    @Test func trustCreatesDirectoryAndReplacesHashedEntry() throws {
        try write(hashedLineA + "\n", to: appFile)
        let s = store()
        try s.trust(host: "hashed.example.com", port: 22, key: keyB)
        let text = try String(contentsOf: appFile, encoding: .utf8)
        #expect(!text.contains("|1|"))
        #expect(s.check(host: "hashed.example.com", port: 22, key: keyB) == .trusted)

        let fresh = KnownHostsStore(appFile: dir.appendingPathComponent("new/sub/known_hosts"), userFile: nil)
        try fresh.trust(host: "h", port: 2022, key: keyA)
        #expect(fresh.check(host: "h", port: 2022, key: keyA) == .trusted)
    }
}
