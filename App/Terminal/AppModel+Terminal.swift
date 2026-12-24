import AppKit
import HostdeckCore
import HostdeckTerminal

/// The terminal panel's commands. Like the file commands they act on the shown
/// tab. Each tab has one terminal; its view lives in `terminalControllers` until the tab closes.
/// An FTP tab has none: its terminal commands are off and say why (`terminalUnavailableReason`).
extension AppModel {
    func terminal(for session: Session) -> TerminalController {
        if let terminal = terminalControllers[session.id] { return terminal }
        terminalControllers = terminalControllers.filter { id, _ in manager.session(id) != nil }
        let terminal = TerminalController(session: session, font: preferredTerminalFont)
        terminal.onShowFolderInFiles = { [weak self, weak session] in
            if let session { self?.showTerminalFolderInFiles(session) }
        }
        // Files cut in a list are not cut any more then.
        terminal.view.onCopy = { [weak self] in self?.clipboard.refresh() }
        terminalControllers[session.id] = terminal
        return terminal
    }

    /// The tab is closed (its shell already is): drop its terminal view and scrollback.
    func releaseTerminal(_ id: UUID) {
        guard manager.session(id) == nil, let terminal = terminalControllers.removeValue(forKey: id) else { return }
        terminal.detachFromSession()
        terminal.view.removeFromSuperview()
    }

    /// The tab terminal commands act on: shown, its protocol has a terminal, past its first
    /// listing, no sheet up and no name being edited.
    var terminalSession: Session? {
        guard let session = shownSession, session.server.proto.supportsTerminal, !session.path.isEmpty,
              !isPresentingSheet, !(shownBrowser?.isEditing ?? false) else { return nil }
        return session
    }

    /// The tooltip of the terminal commands while the shown tab can never have a terminal (FTP).
    var terminalUnavailableReason: String? {
        guard let session = shownSession, !session.server.proto.supportsTerminal else { return nil }
        return ServerProtocol.terminalUnsupportedReason
    }

    /// "New Terminal" in the menu: only while there is no shell and one can be opened.
    var canOpenNewTerminal: Bool {
        guard let session = terminalSession else { return false }
        return session.state == .connected && session.shell == nil && !session.isOpeningTerminal
    }

    /// ⌃`: shows or hides the panel. The shell keeps running while it is hidden.
    func toggleTerminal() {
        guard let session = terminalSession else { return }
        if session.terminalVisible {
            let hadFocus = session.terminalFocused || session.terminalMaximized
            session.terminalVisible = false
            session.terminalMaximized = false
            // Otherwise the window itself would be left as the first responder.
            if hadFocus { shownBrowser?.focusTable() }
        } else {
            showTerminal(session)
        }
    }

    /// ⇧⌘↩: the terminal fills the tab (files hidden), and back.
    func toggleTerminalMaximized() {
        guard let session = terminalSession else { return }
        if session.terminalVisible, session.terminalMaximized {
            session.terminalMaximized = false
            terminal(for: session).focus()
            return
        }
        if !session.terminalVisible { showTerminal(session) }
        session.terminalMaximized = true
        terminal(for: session).focus()
    }

    func newTerminal() {
        guard canOpenNewTerminal, let session = terminalSession else { return }
        session.terminalVisible = true
        let terminal = terminal(for: session)
        terminal.open()
        terminal.focus()
    }

    /// The first time the panel is shown a shell opens in the shown folder; later (after
    /// `exit`, a refusal or a drop) the panel offers "New Terminal" with the reason instead.
    func showTerminal(_ session: Session) {
        let terminal = terminal(for: session)
        session.terminalVisible = true
        if session.shell == nil, !terminal.hasOpened { terminal.open() }
        terminal.focus()
    }

    /// "Show in Files" in the Terminal menu: for the shown tab's terminal.
    func showTerminalFolderInFiles() {
        guard let session = terminalSession else { return }
        showTerminalFolderInFiles(session)
    }

    /// "Show in Files": the tab's file panel goes to the folder its shell reported last, the way
    /// "Go to Folder" goes (with its errors if the folder is gone or not readable). A maximized
    /// terminal makes room for the files.
    func showTerminalFolderInFiles(_ session: Session) {
        guard let folder = session.terminalFolder else { return }
        let browser = browser(for: session)
        guard browser.canOperate else { return }
        session.terminalMaximized = false
        browser.open(folder)
        browser.focusTable()
    }

    /// "Open in Terminal" on a folder. Without a shell, one opens right in `folder`. With a
    /// shell waiting at Hostdeck's prompt with nothing typed since, the `cd` is typed into it.
    /// Otherwise nothing is typed (it may be running `vi`): the `cd` command is copied for the
    /// user to paste — unless the path has control characters: then nothing is copied and the
    /// hint says to go there by hand.
    func openInTerminal(_ folder: String, in session: Session) {
        guard session.state == .connected, session.server.proto.supportsTerminal else { return }
        let terminal = terminal(for: session)
        session.terminalVisible = true
        if session.shell == nil, !session.isOpeningTerminal {
            terminal.open(at: folder)
        } else if session.typeCdIntoTerminal(folder) {
            // Typed at the prompt; the terminal gets the focus below.
        } else if let command = session.cdCommand(for: folder) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
            clipboard.refresh()
            showHint(String(localized: "The cd command was copied — paste it into the terminal (⌘V)"))
        } else {
            showHint(RemoteShellCommand.unsafeFolderNotice, systemImage: "exclamationmark.triangle")
        }
        terminal.focus()
    }

    /// The shown tab reconnected by itself after a drop (`Session.connectionRestoredCount`);
    /// its terminal, if a shell was running, reopens on its own (`TerminalController`).
    func showConnectionRestored() {
        showHint(String(localized: "Connection restored"), systemImage: "checkmark.circle")
    }

    /// Shows `text` at the bottom of the tab for about 3 seconds (also read by VoiceOver).
    func showHint(_ text: String, systemImage: String = "doc.on.clipboard") {
        hintGeneration += 1
        let generation = hintGeneration
        hint = text
        hintSystemImage = systemImage
        NSAccessibility.post(
            element: NSApp as Any, notification: .announcementRequested,
            userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        Task {
            try? await Task.sleep(for: .seconds(3))
            if generation == hintGeneration { hint = nil }
        }
    }
}
