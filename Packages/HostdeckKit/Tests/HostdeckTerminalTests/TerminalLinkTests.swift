import Foundation
import HostdeckCore
@testable import HostdeckTerminal
import SwiftTerm
import Testing

/// Links in the terminal's output: web and mail links open on this Mac; a path names a file on
/// the server, so it is never looked up or opened here.
@MainActor
@Suite(.english)
struct TerminalLinkTests {
    /// A controller whose opened links are collected instead of reaching the system.
    private func makeController() async throws -> (SessionManager, TerminalController, () -> [String]) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hostdeck-kh-\(UUID().uuidString)")
        let manager = SessionManager(
            factory: StubConnectionFactory(), credentials: InMemoryCredentialStore(),
            knownHosts: KnownHostsStore(appFile: dir.appendingPathComponent("known_hosts"), userFile: nil))
        let server = Server(name: "k", host: "k.example", port: 22, user: "u",
                            auth: .keyFile(path: "/keys/id_ed25519"), initialPath: "/")
        await manager.connect(server, forceNew: false)
        let controller = TerminalController(session: try #require(manager.sessions.first))
        var opened: [String] = []
        controller.openURL = { opened.append($0.absoluteString) }
        return (manager, controller, { opened })
    }

    @Test(arguments: [
        "https://example.com/a?b=c#d", "http://203.0.113.5:8080/", "HTTPS://example.com", "mailto:me@example.com",
    ])
    func webAndMailLinksOpen(_ link: String) {
        #expect(TerminalLink.url(for: link)?.absoluteString == link)
    }

    @Test(arguments: [
        "/etc/hosts", "~/notes.txt", "./run.sh", "main.swift:12", "Makefile:3", "", "www.example.com",
        "file:///etc/hosts", "ssh://example.com", "javascript:alert(1)", "x-apple.systempreferences:",
        "https://", "https:///path", "mailto:",
        // A line break, a right-to-left override and a zero-width space hide the real target.
        "https://example.com/\n", "https://example.com/\u{202E}gpj.exe", "https://exa\u{200B}mple.com",
    ])
    func everythingElseDoesNot(_ link: String) {
        #expect(TerminalLink.url(for: link) == nil)
    }

    /// Through the protocol, as SwiftTerm calls it: its own handling would look a path up on this
    /// Mac and show an alert.
    @Test func clickOpensOnlyWebLinks() async throws {
        let (manager, controller, opened) = try await makeController()
        let delegate: TerminalViewDelegate = controller
        for link in ["/etc/hosts", "https://example.com/", "file:///etc/hosts"] {
            for isExplicit in [false, true] {
                delegate.requestOpenLink(
                    source: controller.view,
                    request: TerminalLinkRequest(link: link, params: [:], isExplicit: isExplicit))
            }
        }
        #expect(opened() == ["https://example.com/", "https://example.com/"])
        withExtendedLifetime(manager) {}
    }

    @Test func pointerAndPreviewAgreeWithTheClick() async throws {
        let (manager, controller, _) = try await makeController()
        let view: TerminalView = controller.view
        #expect(view.pointerShowsHand(overLink: "https://example.com/", isExplicit: false))
        // Exists on every Mac; the output means the server's.
        #expect(!view.pointerShowsHand(overLink: "/etc/hosts", isExplicit: false))
        #expect(!view.pointerShowsHand(overLink: "file:///etc/hosts", isExplicit: true))
        #expect(view.resolveLocalLink("/etc/hosts", shellDirectory: nil) == .blocked)
        withExtendedLifetime(manager) {}
    }
}
