import Foundation
import Testing
@testable import HostdeckCore

@Suite(.english)
struct SSHAgentChoiceTests {
    private let home = "/Users/me"
    private let onePassword = "/Users/me/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock"
    private let secretive = "/Users/me/Library/Containers/com.maxgoedjen.Secretive.SecretAgent/Data/socket.ssh"

    @Test func detectedListsOnlyExistingSockets() {
        #expect(SSHAgentChoice.detected(home: home, fileExists: { _ in false }) == [.system])
        #expect(SSHAgentChoice.detected(home: home, fileExists: { $0 == onePassword }) == [.system, .onePassword])
        #expect(SSHAgentChoice.detected(home: home, fileExists: { $0 == secretive }) == [.system, .secretive])
        #expect(SSHAgentChoice.detected(home: home, fileExists: { _ in true })
            == [.system, .onePassword, .secretive])
    }

    @Test func systemFallsBackToLaunchctl() {
        #expect(SSHAgentChoice.system.socketPath(home: home, environment: ["SSH_AUTH_SOCK": "/tmp/env.sock"],
                                                 launchctlSocket: { "/tmp/launchd.sock" }) == "/tmp/env.sock")
        #expect(SSHAgentChoice.system.socketPath(home: home, environment: [:],
                                                 launchctlSocket: { "/tmp/launchd.sock" }) == "/tmp/launchd.sock")
        #expect(SSHAgentChoice.system.socketPath(home: home, environment: [:], launchctlSocket: { nil }) == nil)
        #expect(SSHAgentChoice.system.socketPath(home: home, environment: ["SSH_AUTH_SOCK": ""],
                                                 launchctlSocket: { nil }) == nil)
    }

    @Test func knownAgentsUseTheirSockets() {
        #expect(SSHAgentChoice.onePassword.socketPath(home: home, environment: [:], launchctlSocket: { nil }) == onePassword)
        #expect(SSHAgentChoice.secretive.socketPath(home: home, environment: [:], launchctlSocket: { nil }) == secretive)
    }

    @Test func customPathIsUsedAsIs() {
        #expect(SSHAgentChoice.custom(path: "/x/my agent.sock")
            .socketPath(home: home, environment: [:], launchctlSocket: { nil }) == "/x/my agent.sock")
    }

    /// "Custom…" without a path: no socket, and a message saying to enter one.
    @Test func emptyCustomPathIsNoSocket() {
        for path in ["", "  "] {
            #expect(SSHAgentChoice.custom(path: path)
                .socketPath(home: home, environment: [:], launchctlSocket: { "/tmp/launchd.sock" }) == nil)
        }
        #expect(SSHAgentChoice.custom(path: "").missingSocketError == .agentPathNotSet)
        #expect(SSHAgentChoice.system.missingSocketError == .agentUnavailable(path: "$SSH_AUTH_SOCK"))
        #expect(SSHAgentChoice.onePassword.missingSocketError == .agentUnavailable(path: "$SSH_AUTH_SOCK"))
    }

    @Test func codableRoundTrip() throws {
        for choice: SSHAgentChoice in [.system, .onePassword, .secretive, .custom(path: "/a b/c.sock")] {
            let data = try JSONEncoder().encode(choice)
            #expect(try JSONDecoder().decode(SSHAgentChoice.self, from: data) == choice)
        }
    }

    @MainActor @Test func preferencesStoreTheChoice() throws {
        let suite = "hostdeck-agent-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        #expect(preferences.sshAgent == .system)
        preferences.sshAgent = .custom(path: "/tmp/a.sock")
        #expect(Preferences(defaults: defaults).sshAgent == .custom(path: "/tmp/a.sock"))
        defaults.set(Data("garbage".utf8), forKey: "settings.sshAgent")
        #expect(Preferences(defaults: defaults).sshAgent == .system)
    }

    @Test func agentErrorMessages() {
        #expect(RemoteError.agentUnavailable(path: "/s").userMessage
            == "The SSH agent is not running at /s. Choose the agent in Settings → SSH.")
        #expect(RemoteError.agentKeyMissing(name: "k").userMessage == "The key k is not in the SSH agent.")
        #expect(RemoteError.agentPathNotSet.userMessage
            == "No socket path is set for the SSH agent. Enter it in Settings → SSH.")
        #expect(RemoteError.agentHasNoUsableKeys.userMessage
            == "The SSH agent has no key Hostdeck can use. Add an ed25519, ECDSA or RSA key with ssh-add.")
        #expect(RemoteError.agentSignRefused.userMessage
            == "The SSH agent did not sign in (the request was cancelled or refused).")
        #expect(RemoteError.agentKeyRejected(name: "k", user: "u").userMessage
            == "The server did not accept the key k for user u. Choose another key in the server settings.")
    }
}
