import AppKit
import HostdeckCore

/// The search palette (⌘K) over the main window: showing and hiding it, what it searches and
/// what choosing a result does.
extension AppModel {
    /// File › Search Everywhere… and Connections › Go to Connection…. The main window comes
    /// forward first (from an editor window, say). Not while a sheet or a prompt is up.
    func showPalette() {
        guard !isPresentingSheet else { return }
        if let window = mainWindow, window.isVisible, !window.isKeyWindow {
            window.makeKeyAndOrderFront(nil)
            // The menus follow the key window (an editor window has its own Close and Save):
            // they are read once they have.
            DispatchQueue.main.async { [weak self] in self?.presentPalette() }
        } else {
            presentPalette()
        }
    }

    /// Esc, a click beside the panel, or a sheet or a prompt coming up: the palette goes and the
    /// keyboard goes back where it was.
    func hidePalette() {
        guard isPaletteShown else { return }
        dismissPalette()
        restorePaletteFocus()
    }

    /// Chooses a result (↩, or ⌥↩ with `newTab`). The palette is gone before the action runs, so a
    /// sheet or a prompt the action brings up opens as usual.
    func perform(_ action: PaletteAction, newTab: Bool) {
        // Taken before hiding the palette forgets it.
        var password: String?
        if case .quickConnect(let address) = action { password = palettePassword.take(for: address) }
        dismissPalette()
        switch action {
        case .connect(let server):
            connect(server, forceNew: newTab)
        case .switchToTab(let id):
            select(id)
        case .quickConnect(var address):
            address.password = password
            connectQuick(address)
        case .openFolder(let folder):
            openRecentFolder(folder, newTab: newTab)
        case .runSnippet(let id):
            guard let session = terminalSession,
                  let snippet = offeredSnippets(in: session).first(where: { $0.id == id }) else { return }
            runSnippet(snippet, in: session)
        case .command(let command):
            // The item acts where the keyboard was, as it would when chosen from the menu.
            restorePaletteFocus()
            MainMenuReader.perform(command)
        }
    }

    // MARK: Showing and hiding

    private func presentPalette() {
        guard !isPresentingSheet, !isPaletteShown else { return }
        paletteReturnFocus = mainWindow.flatMap(Self.focusedResponder(in:))
        palettePassword = QuickConnectPassword()
        paletteInput = makePaletteInput()
        isPaletteShown = true
    }

    private func dismissPalette() {
        isPaletteShown = false
        paletteInput = nil
        palettePassword = QuickConnectPassword()
    }

    private func restorePaletteFocus() {
        guard let responder = paletteReturnFocus else { return }
        paletteReturnFocus = nil
        guard let view = responder as? NSView, let window = view.window, window === mainWindow else { return }
        window.makeFirstResponder(view)
    }

    /// The window's first responder; for a text field being edited, the field (not its shared
    /// field editor, which the palette's own field takes over).
    private static func focusedResponder(in window: NSWindow) -> NSResponder? {
        guard let responder = window.firstResponder else { return nil }
        if let editor = responder as? NSTextView, editor.isFieldEditor {
            return editor.delegate as? NSView
        }
        return responder is NSView ? responder : nil
    }

    // MARK: What the palette searches

    private func makePaletteInput() -> PaletteInput {
        let tree = tree
        let now = Date()
        let recent = recentServers.recent(in: tree, limit: 5).map { server in
            (server: server, lastUsed: LastUsedText.text(
                recentServers.lastUsed(server.id), now: now, calendar: .current, locale: FileTableView.Style.locale))
        }
        // In sidebar order: a server row switches to the first tab with its connection, as `open` does.
        let tabs = manager.sessions.map { session in
            PaletteTab(id: session.id, server: session.server, title: session.server.displayName,
                       folder: session.path, state: PaletteTabState(session.state))
        }
        let snippetSession = canShowSnippetPicker ? terminalSession : nil
        return PaletteInput(
            tree: tree, tabs: tabs, recentServers: recent,
            recentFolders: recentFolders.recent(in: tree, limit: RecentFolders.totalLimit),
            snippets: snippetSession.map(offeredSnippets(in:)),
            snippetTabTitle: snippetSession?.server.displayName ?? "",
            commands: MainMenuReader.commands())
    }

    // MARK: Recent folders

    /// Opens the folder in the saved server's tab (the shown one if it is one, else the first in
    /// the sidebar with the same connection), connecting it again if it has dropped. Without such
    /// a tab, or with `newTab`, a new tab of the saved server starts in the folder.
    private func openRecentFolder(_ folder: RecentFolder, newTab: Bool) {
        guard let saved = tree.server(folder.serverID) else { return }
        let tabs = manager.sessions.filter { $0.server.sameConnection(as: saved) }
        guard !newTab, let tab = tabs.first(where: { $0 === shownSession }) ?? tabs.first else {
            connect(saved, forceNew: true, startFolder: folder.path)
            return
        }
        select(tab.id)
        let state = tab.state
        Task {
            do throws(RemoteError) {
                // Not connected: the tab opens it once it is.
                try await tab.showFolder(folder.path)
            } catch {
                if case .cancelled = error { return } // a newer load took over
                alert = AppAlert(title: String(localized: "Could not open the folder"), message: error.userMessage)
            }
            if state != .connected, state != .connecting { reconnect(tab) }
        }
    }
}

extension PaletteTabState {
    init(_ state: Session.State) {
        switch state {
        case .connecting: self = .connecting
        case .connected: self = .connected
        case .failed: self = .failed
        case .disconnected: self = .disconnected
        }
    }
}
