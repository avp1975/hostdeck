import AppKit
import Foundation
import HostdeckCore
import SwiftTerm
import Testing
@testable import HostdeckTerminal

/// The terminal view's part of folder tracking: the shell's reports in its output reach the
/// session, and only what the user types counts as typing.
@MainActor @Suite(.english) struct TerminalFolderTests {
    /// The session's prompt tracking runs on this clock, which moves only when told to.
    private let clock = StepClock()

    /// A connected session (bash login shell) with its terminal controller and an open shell,
    /// past the prompt drawn after the setup line and the shell reading the opening `cd` line.
    private func openShell() async throws -> (SessionManager, TerminalController, RecordingShell, String) {
        let factory = StubConnectionFactory()
        factory.connection.answerLoginShell("/bin/bash")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hostdeck-kh-\(UUID().uuidString)")
        let manager = SessionManager(
            factory: factory, credentials: InMemoryCredentialStore(),
            knownHosts: KnownHostsStore(appFile: dir.appendingPathComponent("known_hosts"), userFile: nil))
        let server = Server(name: "k", host: "k.example", port: 22, user: "u",
                            auth: .keyFile(path: "/keys/id_ed25519"), initialPath: "/")
        await manager.connect(server, forceNew: false)
        let session = try #require(manager.sessions.first)
        try #require(session.state == .connected)
        let clock = clock
        session.terminalClock = { clock.now }
        let controller = TerminalController(session: session)
        controller.open()
        #expect(await waitUntil { session.shell != nil })
        let shell = factory.connection.shell
        let text = shell.writtenText
        let range = try #require(text.range(of: "hostdeck=[0-9a-f]+", options: .regularExpression))
        let token = String(text[range].dropFirst("hostdeck=".count))
        controller.view.feed(text: Self.mark(token) + Self.commandMark(token))
        clock.advance(TerminalFolderTracker.settleDelay)
        #expect(!session.canTypeIntoTerminal)
        return (manager, controller, shell, token)
    }

    private static func mark(_ token: String) -> String { "\u{1B}]133;A;hostdeck=\(token)\u{7}" }
    private static func commandMark(_ token: String) -> String { "\u{1B}]133;C;hostdeck=\(token)\u{7}" }

    /// Hostdeck's prompt mark in the output, and the prompt then staying quiet long enough.
    private func settledPrompt(_ controller: TerminalController, _ token: String) {
        controller.view.feed(text: Self.mark(token))
        clock.advance(TerminalFolderTracker.settleDelay)
    }

    @Test func promptMarkIsHandledWhileTheOutputIsParsed() async throws {
        let (manager, controller, _, token) = try await openShell()
        let session = controller.session
        controller.view.feed(text: "abc" + Self.mark(token))
        clock.advance(TerminalFolderTracker.settleDelay)
        // At once: the mark is handled during parsing, not later on another queue.
        #expect(session.canTypeIntoTerminal)
        // Hostdeck's handling replaces SwiftTerm's own (which starts a new line before a prompt).
        #expect(controller.view.terminalStateSnapshot().cursor.col == 3)
        controller.view.feed(text: "\u{1B}]133;C\u{7}")
        #expect(!session.canTypeIntoTerminal)
        withExtendedLifetime(manager) {}
    }

    @Test func folderReportsReachTheSession() async throws {
        let (manager, controller, _, _) = try await openShell()
        let session = controller.session
        controller.view.feed(text: "\u{1B}]1337;CurrentDir=/srv/it's dir\u{7}")
        #expect(await waitUntil { session.terminalFolder == "/srv/it's dir" })
        controller.view.feed(text: "\u{1B}]7;file://host/var/www/a%20b\u{1B}\\")
        #expect(await waitUntil { session.terminalFolder == "/var/www/a b" })
        withExtendedLifetime(manager) {}
    }

    @Test func otherITermSequencesKeepWorking() async throws {
        let (manager, controller, _, _) = try await openShell()
        let session = controller.session
        // An inline image (`imgcat`) is still drawn by SwiftTerm, not taken for a folder report.
        let png = NSImage(size: NSSize(width: 2, height: 2), flipped: false) { _ in
            NSColor.red.setFill()
            NSRect(x: 0, y: 0, width: 2, height: 2).fill()
            return true
        }
        let data = try #require(png.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) }?
            .representation(using: .png, properties: [:]))
        let before = controller.view.terminalStateSnapshot().cursor
        controller.view.feed(text: "\u{1B}]1337;File=inline=1;width=3;height=2:\(data.base64EncodedString())\u{7}")
        try await Task.sleep(for: .milliseconds(50))
        // The image took its cells: the cursor moved past it.
        #expect(controller.view.terminalStateSnapshot().cursor != before)
        #expect(session.terminalFolder == nil)
        withExtendedLifetime(manager) {}
    }

    @Test func terminalAnswersAreNotTyping() async throws {
        let (manager, controller, shell, token) = try await openShell()
        let session = controller.session
        settledPrompt(controller, token)
        let before = shell.writes.count
        // Queries a shell like fish sends at every prompt: device attributes, cursor position.
        controller.view.feed(text: "\u{1B}[c\u{1B}[6n")
        #expect(await waitUntil { shell.writes.count >= before + 2 })
        #expect(shell.writes.dropFirst(before).allSatisfy { $0.first == 0x1B })
        #expect(session.canTypeIntoTerminal)
        withExtendedLifetime(manager) {}
    }

    @Test func userInputIsTyping() async throws {
        let (manager, controller, shell, token) = try await openShell()
        let session = controller.session
        settledPrompt(controller, token)
        try #require(session.canTypeIntoTerminal)
        controller.view.send(txt: "l")
        #expect(!session.canTypeIntoTerminal)
        #expect(await waitUntil { shell.writes.last == Array("l".utf8) })
        withExtendedLifetime(manager) {}
    }

    @Test func pasteIsTyping() async throws {
        let (manager, controller, shell, token) = try await openShell()
        let session = controller.session
        settledPrompt(controller, token)
        try #require(session.canTypeIntoTerminal)
        // SwiftTerm's own paste route (the general pasteboard is left alone in tests).
        controller.view.asPaste { controller.view.pasteText("rm -rf ") }
        #expect(!session.canTypeIntoTerminal)
        #expect(await waitUntil { shell.writtenText.hasSuffix("rm -rf ") })
        // The pasted text is still on the line at the next prompt.
        settledPrompt(controller, token)
        #expect(!session.canTypeIntoTerminal)
        withExtendedLifetime(manager) {}
    }

    @Test func snippetIsPastedThenRun() async throws {
        let (manager, controller, shell, token) = try await openShell()
        let session = controller.session
        settledPrompt(controller, token)
        let before = shell.writes.count

        #expect(await session.deliverSnippet("ls -la", run: true) == .ran)
        #expect(!session.canTypeIntoTerminal)
        // The paste reaches the shell before the Enter typed after it.
        #expect(await waitUntil { shell.writes.count == before + 2 })
        #expect(Array(shell.writes.dropFirst(before)) == [Array("ls -la".utf8), Array("\r".utf8)])
        withExtendedLifetime(manager) {}
    }

    @Test func snippetIsBracketedWhenTheProgramAskedForIt() async throws {
        let (manager, controller, shell, token) = try await openShell()
        let session = controller.session
        controller.view.feed(text: "\u{1B}[?2004h")  // the shell's line editor turns bracketed paste on
        settledPrompt(controller, token)

        #expect(await session.deliverSnippet("echo a\necho b", run: false) == .inserted)
        #expect(await waitUntil { shell.writtenText.hasSuffix("\u{1B}[200~echo a\necho b\u{1B}[201~") })
        // The pasted lines are still on the line at the next prompt.
        settledPrompt(controller, token)
        #expect(!session.canTypeIntoTerminal)
        withExtendedLifetime(manager) {}
    }

    /// Without bracketed paste every line end would run what is before it: text with lines is
    /// refused (nothing sent, not counted as typing) instead of being run line by line.
    @Test(arguments: ["echo a\necho b", "echo a\r\necho b", "echo a\recho b", "echo a\u{2028}echo b",
                      "echo a\u{2029}echo b", "ls\n"])
    func linesAreRefusedWithoutBracketedPaste(_ text: String) async throws {
        let (manager, controller, shell, token) = try await openShell()
        let session = controller.session
        settledPrompt(controller, token)
        let before = shell.writes.count

        #expect(await session.deliverSnippet(text, run: false) == .refusedMultiline)
        #expect(await session.deliverSnippet(text, run: true) == .refusedMultiline)
        try await Task.sleep(for: .milliseconds(30))
        #expect(shell.writes.count == before)
        #expect(session.canTypeIntoTerminal)
        withExtendedLifetime(manager) {}
    }

    @Test func singleLineIsPastedWithoutBracketedPaste() async throws {
        let (manager, controller, shell, token) = try await openShell()
        let session = controller.session
        settledPrompt(controller, token)
        let before = shell.writes.count

        #expect(await session.deliverSnippet("df -h", run: false) == .inserted)
        #expect(await waitUntil { shell.writes.count == before + 1 })
        #expect(shell.writes.last == Array("df -h".utf8))
        #expect(!session.canTypeIntoTerminal)
        withExtendedLifetime(manager) {}
    }

    @Test func snippetsStopWhenTheViewIsReleased() async throws {
        let (manager, controller, shell, token) = try await openShell()
        let session = controller.session
        settledPrompt(controller, token)
        #expect(session.terminalPaste != nil)
        let before = shell.writes.count

        controller.detachFromSession()
        #expect(session.terminalPaste == nil)
        #expect(await session.deliverSnippet("ls", run: true) == .cancelled)
        try await Task.sleep(for: .milliseconds(20))
        #expect(shell.writes.count == before)
        withExtendedLifetime(manager) {}
    }

    @Test func pasteCommandsGoThroughThePasteScope() {
        // ⌘V, Edit → Paste and the context menu's Paste all call `paste(_:)`, which wraps
        // SwiftTerm's in `asPaste`.
        let paste = #selector(TerminalView.paste(_:))
        #expect(class_getMethodImplementation(HostdeckTerminalView.self, paste)
            != class_getMethodImplementation(TerminalView.self, paste))
    }

    @Test func typeAheadKeystrokesKeepTheNextPrompt() async throws {
        let (manager, controller, _, token) = try await openShell()
        let session = controller.session
        settledPrompt(controller, token)
        controller.view.send(txt: "sleep 5\r")
        controller.view.feed(text: Self.commandMark(token))
        controller.view.send(txt: "rm -rf ") // typed while `sleep` runs
        settledPrompt(controller, token)
        #expect(!session.canTypeIntoTerminal)
        controller.view.send(txt: "\u{3}") // Ctrl-C clears the line
        settledPrompt(controller, token)
        #expect(session.canTypeIntoTerminal)
        withExtendedLifetime(manager) {}
    }

    @Test func contextMenuOffersShowInFiles() async throws {
        let (manager, controller, _, _) = try await openShell()
        let session = controller.session
        var shown = 0
        controller.onShowFolderInFiles = { shown += 1 }
        let event = try #require(NSEvent.mouseEvent(
            with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))

        var menu = try #require(controller.view.menu(for: event))
        #expect(menu.items.map(\.title) == ["Copy", "Paste", "", "Show in Files"])
        var item = try #require(menu.items.last)
        #expect(!controller.validateMenuItem(item))
        #expect(item.toolTip == "The shell hasn't reported its folder yet.")

        controller.view.feed(text: "\u{1B}]1337;CurrentDir=/srv\u{7}")
        #expect(await waitUntil { session.terminalFolder == "/srv" })
        menu = try #require(controller.view.menu(for: event))
        item = try #require(menu.items.last)
        #expect(controller.validateMenuItem(item))
        #expect(item.toolTip == nil)
        _ = (item.target as? NSObject)?.perform(item.action, with: item)
        #expect(shown == 1)
        withExtendedLifetime(manager) {}
    }
}

/// A clock that moves only when told to.
private final class StepClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = ContinuousClock.now

    var now: ContinuousClock.Instant { lock.withLock { current } }
    func advance(_ duration: Duration) { lock.withLock { current += duration } }
}

@MainActor
private func waitUntil(timeout: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now > deadline { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}
