import AppKit
import HostdeckCore

/// The search palette (⌘K) over the main window: showing and hiding it, what it searches and
/// what choosing a result does.
extension AppModel {
    /// File › Search Everywhere… and Connections › Go to Connection…. The main window comes
    /// forward first (from an editor window, say; the menu command opens it again if it was
    /// closed or minimized), and the palette appears once it is key. Not while a sheet or a
    /// prompt is up.
    func showPalette() {
        guard !isPresentingSheet else { return }
        if let window = mainWindow, window.isKeyWindow {
            presentPalette()
            return
        }
        paletteRequested = Date()
        if let window = mainWindow, window.isVisible { window.makeKeyAndOrderFront(nil) }
    }

    /// The main window became key: shows the palette if it was asked for just before. Something may
    /// have been copied in another window of the app, and then files cut here are not cut any more.
    func mainWindowDidBecomeKey() {
        clipboard.refresh()
        guard let requested = paletteRequested else { return }
        paletteRequested = nil
        // A request the window never answered (it stayed behind a sheet, say) is dropped.
        guard Date().timeIntervalSince(requested) < 2 else { return }
        // The menus follow the key window (an editor window has its own Close and Save): they
        // are read once they have.
        DispatchQueue.main.async { [weak self] in self?.presentPalette() }
    }

    /// Esc, a click beside the panel, a sheet or a prompt coming up, or another tab shown
    /// underneath: the palette goes and the keyboard goes back where it was (unless
    /// `restoringFocus` is false: the focus was already taken elsewhere, or its view is gone).
    func hidePalette(restoringFocus: Bool = true) {
        guard isPaletteShown else { return }
        dismissPalette()
        if restoringFocus { restorePaletteFocus() } else { paletteReturnFocus = nil }
    }

    /// The palette's field lost the keyboard. When another view in the window took it (the
    /// toolbar's filter, say), the palette goes and the focus stays there. A click in the palette
    /// itself, or the window losing key, leaves it.
    func paletteFieldEndedEditing(_ field: NSView) {
        // The new first responder is set after the field has ended editing.
        DispatchQueue.main.async { [weak self, weak field] in
            guard let self, let field, self.isPaletteShown, let window = field.window,
                  let responder = window.firstResponder as? NSView else { return }
            if let editor = responder as? NSTextView, editor.isFieldEditor, editor.delegate === field { return }
            guard !field.isDescendant(of: responder) else { return }
            self.hidePalette(restoringFocus: false)
        }
    }

    /// Chooses a result (↩, or ⌥↩ with `newTab`). The palette is gone and the keyboard back where
    /// it was before the action runs, so a sheet or a prompt the action brings up opens as usual,
    /// and a menu command acts where the user was (as when chosen from the menu); a view the
    /// action brings up takes the focus itself.
    func perform(_ action: PaletteAction, newTab: Bool) {
        // Taken before hiding the palette forgets them.
        var password: String?
        if case .quickConnect(let address) = action { password = palettePassword.take(for: address) }
        let snippetTabID = paletteInput?.snippetTabID
        hidePalette()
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
            // Only in the tab the row named, still shown (`runSnippet` reports a lost connection).
            guard let session = terminalSession, session.id == snippetTabID,
                  let snippet = offeredSnippets(in: session).first(where: { $0.id == id }) else { return }
            runSnippet(snippet, in: session)
        case .command(let command):
            MainMenuReader.perform(command)
        }
    }

    // MARK: Showing and hiding

    private func presentPalette() {
        guard !isPresentingSheet, !isPaletteShown else { return }
        paletteRequested = nil
        paletteReturnFocus = mainWindow.flatMap(Self.focusedResponder(in:))
        palettePassword = QuickConnectPassword()
        paletteInput = makePaletteInput()
        isPaletteShown = true
        // The palette's field takes the keyboard a moment later: until then no key may act on
        // what is behind the palette (↩ would open the selected file).
        mainWindow?.makeFirstResponder(nil)
    }

    private func dismissPalette() {
        isPaletteShown = false
        paletteRequested = nil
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
        // Not capped here: the palette drops servers with an open tab, then shows up to its limit.
        let recent = recentServers.recent(in: tree, limit: .max).map { server in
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
            snippetTabTitle: snippetSession?.server.displayName ?? "", snippetTabID: snippetSession?.id,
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
