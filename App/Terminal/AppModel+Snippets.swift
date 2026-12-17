import AppKit
import HostdeckCore
import HostdeckTerminal

/// Command snippets (Settings → Snippets): the ones a tab offers, the list over the terminal
/// header, the questions for `{?Name}` and the paste into the tab's terminal
/// (`Session.deliverSnippet`, which adds Enter only at a settled prompt).
extension AppModel {
    /// What a snippet's `{folder}` and `{selection}` stand for, taken when it is chosen.
    struct SnippetContext {
        /// The terminal's folder, or the file panel's while the shell has not reported one.
        let folder: String?
        /// The selected items' absolute paths: a bare name such as `-rf` would be read as an
        /// option even when quoted.
        let selection: [String]
    }

    /// The snippets a tab offers: those bound to its saved server first, then those for every
    /// server. A quick-connect tab (not a saved server) offers only the latter.
    func offeredSnippets(in session: Session) -> [Snippet] {
        snippetStore.snippets(for: isSaved(session.server) ? session.server.id : nil)
    }

    /// "Run Snippet" in the file context menu: the tab's snippets that use `{selection}`.
    func selectionSnippets(in session: Session) -> [Snippet] {
        guard session.server.proto.supportsTerminal else { return [] }
        return offeredSnippets(in: session).filter { SnippetTemplate.usesSelection($0.command) }
    }

    /// The snippet list can be opened for the shown tab (an SSH tab, connected).
    var canShowSnippetPicker: Bool {
        terminalSession?.state == .connected
    }

    /// The Terminal menu's "Choose Snippet…": shows the tab's terminal (its first showing opens
    /// the shell) and the snippet list over its header.
    func showSnippetPicker() {
        guard canShowSnippetPicker, let session = terminalSession else { return }
        if session.terminalVisible {
            snippetPickerSessionID = session.id
            return
        }
        showTerminal(session)
        // The header, which the list hangs from, appears with the panel.
        DispatchQueue.main.async { [weak self] in
            guard let self, session.terminalVisible, self.shownSession === session else { return }
            self.snippetPickerSessionID = session.id
        }
    }

    /// The header's Snippets button: opens or closes the list.
    func toggleSnippetPicker(_ session: Session) {
        if snippetPickerSessionID == session.id {
            snippetPickerSessionID = nil
        } else if session.state == .connected {
            snippetPickerSessionID = session.id
        }
    }

    /// Runs a chosen snippet in `session`'s terminal. The folder and the selection are taken
    /// now; a missing selection or an unusable path is reported before any question is asked.
    /// With `{?Name}` placeholders a sheet asks for their values first.
    func runSnippet(_ snippet: Snippet, in session: Session) {
        guard session.server.proto.supportsTerminal, !isPresentingSheet else { return }
        guard session.state == .connected else {
            reportNoConnectionForSnippet(in: session)
            return
        }
        let context = SnippetContext(
            folder: session.terminalFolder ?? (session.path.isEmpty ? nil : session.path),
            selection: browser(for: session).selectedItems.map(\.path))
        let questions = SnippetTemplate.questions(in: snippet.command)
        let blanks = Dictionary(uniqueKeysWithValues: questions.map { ($0, "") })
        do throws(SnippetError) {
            _ = try SnippetTemplate.expand(
                snippet.command, folder: context.folder, selection: context.selection, answers: blanks,
                shell: session.terminalShellKind)
        } catch {
            reportSnippetError(error)
            return
        }
        if questions.isEmpty {
            sendSnippet(snippet, in: session, context: context, answers: [:])
        } else {
            sheet = .snippetQuestions(SnippetQuestionsRequest(
                session: session, snippet: snippet, questions: questions, context: context))
        }
    }

    /// Fills in the placeholders (paths quoted for the shell, if known), shows the terminal
    /// (opening a shell when there is none) and pastes the text. Enter follows only for
    /// "Run immediately" at a settled prompt; otherwise a hint says why it did not.
    func sendSnippet(_ snippet: Snippet, in session: Session, context: SnippetContext, answers: [String: String]) {
        guard session.state == .connected, manager.session(session.id) != nil else {
            // The connection went while the questions were asked.
            reportNoConnectionForSnippet(in: session)
            return
        }
        let text: String
        do throws(SnippetError) {
            text = try SnippetTemplate.expand(
                snippet.command, folder: context.folder, selection: context.selection, answers: answers,
                shell: session.terminalShellKind)
        } catch {
            reportSnippetError(error)
            return
        }
        let terminal = terminal(for: session)
        session.terminalVisible = true
        if session.shell == nil, !session.isOpeningTerminal { terminal.open() }
        terminal.focus()
        snippetDeliveryGeneration += 1
        let generation = snippetDeliveryGeneration
        Task { [weak self] in
            let result = await session.deliverSnippet(text, run: snippet.runImmediately)
            // A later snippet reports for itself; another tab's hint would be out of place.
            guard let self, generation == self.snippetDeliveryGeneration, self.shownSession === session else { return }
            switch result {
            case .ran, .inserted:
                break
            case .insertedNotRun:
                // Without the prompt hook (sh, tcsh, or folder tracking off) the prompt is never
                // known to be ready.
                let unhooked = session.shell != nil && session.terminalShellKind == nil
                showHint(
                    unhooked
                        ? String(localized: "Inserted, not run: Hostdeck runs snippets only in bash, zsh or fish with “Track the terminal's folder” on (Settings → Terminal)")
                        : String(localized: "Inserted, not run: a program is running or the prompt isn't ready"),
                    systemImage: "info.circle")
            case .refusedMultiline:
                showHint(
                    String(localized: "Not inserted: multi-line snippets need the prompt of zsh, fish or bash 5.1 or newer"),
                    systemImage: "exclamationmark.triangle")
            case .cancelled:
                // Typing into the terminal also ends the wait; that needs no word. Without a
                // shell the terminal did not open (in time).
                guard session.state == .connected else {
                    self.reportNoConnectionForSnippet(in: session)
                    return
                }
                guard session.shell == nil else { return }
                showHint(
                    session.isOpeningTerminal
                        ? String(localized: "Not inserted: the terminal is taking too long to open")
                        : String(localized: "Not inserted: the terminal did not open"),
                    systemImage: "exclamationmark.triangle")
            }
        }
    }

    /// The tab lost its connection after the snippet was offered; another tab's hint would be out
    /// of place.
    func reportNoConnectionForSnippet(in session: Session) {
        guard shownSession === session else { return }
        showHint(String(localized: "Not inserted: no connection to the server"), systemImage: "exclamationmark.triangle")
    }

    func reportSnippetError(_ error: SnippetError) {
        let alert = AppAlert(title: String(localized: "Could not insert the snippet"), message: error.localizedDescription)
        // One main-queue hop: the list or the sheet may still be closing.
        DispatchQueue.main.async { [weak self] in self?.alert = alert }
    }

    /// At launch: bindings to servers no longer in the list are dropped (a snippet left with
    /// none is offered on every server).
    func forgetMissingSnippetServers() {
        guard let catalog else { return }
        let saved = Set(catalog.tree.allServers().map(\.server.id))
        let bound = Set(snippetStore.snippets.flatMap(\.serverIDs))
        snippetStore.forgetServers(bound.subtracting(saved))
    }
}
