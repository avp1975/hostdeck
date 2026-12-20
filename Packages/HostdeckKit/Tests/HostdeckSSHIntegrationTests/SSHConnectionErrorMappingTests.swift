import Foundation
import HostdeckCore
import HostdeckTestSupport
import NIOSSH
import Testing
@testable import HostdeckSSH

/// Messages for servers that are not SSH or drop the connection. Local TCP servers only:
/// these run without the Docker stand.
@Suite("SSHConnection errors (no stand)", .english, .serialized)
struct SSHConnectionErrorMappingTests {
    private func openError(port: Int) async -> RemoteError? {
        let knownHosts = TempKnownHosts()
        defer { knownHosts.remove() }
        do {
            let connection = try await SSHConnection.open(
                server: Server(host: "127.0.0.1", port: port, user: "u"),
                credentials: Credentials(password: "p"), knownHosts: knownHosts.store,
                decide: { _, _ in true }, timeout: .seconds(5))
            await connection.close()
            return nil
        } catch {
            return error
        }
    }

    private static let notSSH = "The server did not answer with SSH — check the port."

    @Test func httpServerIsNotSSH() async throws {
        let http = try await ScriptedTCPServer.start(
            reply: "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        let error = await openError(port: http.port)
        await http.stop()
        #expect(error?.userMessage == Self.notSSH)
    }

    @Test func longNonSSHBannerIsNotSSH() async throws {
        // Longer than NIOSSH's 4 KiB limit for the lines before the version.
        let body = String(repeating: "<p>Hello</p>\r\n", count: 400)
        let http = try await ScriptedTCPServer.start(reply: "HTTP/1.1 200 OK\r\n\r\n" + body)
        let error = await openError(port: http.port)
        await http.stop()
        #expect(error?.userMessage == Self.notSSH)
    }

    @Test func resetDuringHandshakeIsConnectionReset() async throws {
        let server = try await ScriptedTCPServer.start(reply: "", reset: true)
        let error = await openError(port: server.port)
        await server.stop()
        #expect(error?.userMessage == "The server closed the connection.")
    }

    // MARK: Which login refusal (a refusal lists what the server still offers)

    /// The error after the server answered the `none` request with `methods`, and then refused
    /// the login if there was one to try.
    private func refusal(of login: SignInPlan.Login, available methods: NIOSSHAvailableUserAuthenticationMethods) -> RemoteError? {
        var plan = SignInPlan(login: login, canAsk: false)
        for _ in 0..<4 {
            if case .fail(let error) = plan.next(available: methods, partialSuccess: false) { return error }
        }
        return nil
    }

    @Test func passwordRefusedWhilePasswordIsOfferedIsAuthFailed() {
        #expect(refusal(of: .password, available: [.password, .publicKey]) == .authFailed)
    }

    @Test func passwordNotOfferedIsAuthMethodNotOffered() {
        #expect(refusal(of: .password, available: [.publicKey])
            == .authMethodNotOffered(method: .password, offered: ["publickey"]))
        // Only methods NIOSSH does not know.
        let error = refusal(of: .password, available: [])
        #expect(error == .authMethodNotOffered(method: .password, offered: []))
        #expect(error?.userMessage.hasPrefix("The server does not accept password login") == true)
    }

    @Test func keyRefusedWhilePublicKeyIsOfferedIsKeyRejected() {
        #expect(refusal(of: .key(path: "/k/id", user: "deploy"), available: [.publicKey, .password])
            == .keyRejected(path: "/k/id", user: "deploy"))
    }

    @Test func publicKeyNotOfferedIsAuthMethodNotOffered() {
        let error = refusal(of: .key(path: "/k/id", user: "u"), available: [.password, .hostBased, .keyboardInteractive])
        #expect(error == .authMethodNotOffered(method: .publicKey, offered: ["password", "hostbased", "keyboard-interactive"]))
        #expect(error?.userMessage
            == "The server does not accept key login (it offers: password, hostbased, keyboard-interactive).")
    }

    @Test func greetingDetection() {
        #expect(ConnectAttempt.containsSSHLine(Array("SSH-2.0-OpenSSH_9.6\r\n".utf8)))
        #expect(ConnectAttempt.containsSSHLine(Array("banner line\r\nSSH-2.0-x\r\n".utf8)))
        #expect(ConnectAttempt.containsSSHLine(Array("SS".utf8))) // may still become SSH-
        #expect(!ConnectAttempt.containsSSHLine(Array("HTTP/1.1 400 Bad Request\r\n".utf8)))
        #expect(!ConnectAttempt.containsSSHLine(Array("220 mail ESMTP\r\n".utf8)))
    }

    @Test func messagesNeverNameSwiftTypes() async throws {
        for reply in ["HTTP/1.1 400 Bad Request\r\n\r\n", "SSH-2.0-x\r\n\u{0}\u{0}\u{0}\u{5}garbage"] {
            let server = try await ScriptedTCPServer.start(reply: reply)
            let error = await openError(port: server.port)
            await server.stop()
            let message = try #require(error?.userMessage)
            #expect(!message.contains("Error"), "\(message)")
            #expect(!message.contains("NIO"), "\(message)")
        }
    }
}
