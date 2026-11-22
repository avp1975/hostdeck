import AppKit
import Foundation
import HostdeckCore
import Testing
@testable import HostdeckTerminal

@MainActor @Suite(.english) struct TerminalFontTests {
    private func connected() async throws -> (StubConnectionFactory, Session) {
        let factory = StubConnectionFactory()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hostdeck-kh-\(UUID().uuidString)")
        let manager = SessionManager(
            factory: factory, credentials: InMemoryCredentialStore(),
            knownHosts: KnownHostsStore(appFile: dir.appendingPathComponent("known_hosts"), userFile: nil))
        let server = Server(name: "k", host: "k.example", port: 22, user: "u",
                            auth: .keyFile(path: "/keys/id_ed25519"), initialPath: "/")
        await manager.connect(server, forceNew: false)
        let session = try #require(manager.sessions.first)
        try #require(session.state == .connected)
        return (factory, session)
    }

    @Test func preferredFontFallsBack() {
        let font = TerminalController.preferredFont(name: "NoSuchFont", size: 13)
        #expect(font.pointSize == 13)
        #expect(font.isFixedPitch)
    }

    @Test func preferredFontRejectsProportionalFont() {
        let font = TerminalController.preferredFont(name: "Helvetica", size: 13)
        #expect(font.isFixedPitch)
        #expect(font.fontName != "Helvetica")
    }

    @Test func preferredFontUsesName() {
        let font = TerminalController.preferredFont(name: "Menlo-Regular", size: 14)
        #expect(font.fontName == "Menlo-Regular")
        #expect(font.pointSize == 14)
    }

    @Test func setFontUpdatesCellSize() async throws {
        let (_, session) = try await connected()
        let controller = TerminalController(session: session)
        let before = controller.view.cellSize
        controller.setFont(TerminalController.preferredFont(name: nil, size: 20))
        #expect(controller.view.font.pointSize == 20)
        #expect(controller.view.cellSize.height > before.height)
        #expect(controller.view.cellSize.width > before.width)
    }

    @Test func setFontResizesOpenShellOnce() async throws {
        let (factory, session) = try await connected()
        let controller = TerminalController(session: session)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 320),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = controller.view
        controller.view.frame = NSRect(x: 0, y: 0, width: 640, height: 320)

        controller.open()
        for _ in 0..<200 where session.shell == nil { try await Task.sleep(for: .milliseconds(10)) }
        try #require(session.shell != nil)
        try await Task.sleep(for: .milliseconds(100))
        let shell = factory.connection.shell
        let baseline = shell.resizes.count

        controller.setFont(TerminalController.preferredFont(name: nil, size: 24))
        for _ in 0..<200 where shell.resizes.count == baseline { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(100))

        #expect(shell.resizes.count == baseline + 1)
        let size = controller.view.terminalDimensions
        #expect(shell.resizes.last?.cols == size.cols)
        #expect(shell.resizes.last?.rows == size.rows)
    }
}
