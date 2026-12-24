import AppKit
import HostdeckCore

/// "Open With…": files opened in other apps, their notices, and the questions about
/// edits not uploaded yet when a tab closes or the app quits.
extension AppModel {
    /// `~/Library/Application Support/Hostdeck/Edit`. Copies left by an earlier run that ended
    /// abnormally are never removed here: they may hold the user's only copy of an edit.
    static var externalEditRoot: URL {
        URL.applicationSupportDirectory
            .appending(path: StorageNames.folderName, directoryHint: .isDirectory)
            .appending(path: "Edit", directoryHint: .isDirectory)
    }

    /// `~/Library/Caches/io.github.avp1975.hostdeck/Edit`, where earlier versions kept the
    /// copies; some may still be there.
    static var legacyExternalEditRoot: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("io.github.avp1975.hostdeck", isDirectory: true)
            .appendingPathComponent("Edit", isDirectory: true)
    }

    /// Called once from `init`.
    func setUpExternalEditing() {
        Self.prepareExternalEditRoot()
        manager.externalEditing = ExternalEditing(
            cacheRoot: Self.externalEditRoot, watcher: DispatchSourceFileWatcher(),
            open: { [weak self] file, app in
                await OpenWithMenu.open(file, in: app, preferred: self?.preferences.openWithAppURL)
            },
            report: { [weak self] session, event in self?.handle(event, from: session) })
    }

    /// Creates the folder of the copies (mode 0700) and keeps it out of backups: they are
    /// server files, possibly with secrets. A failure is left to the first «Open With…», which
    /// creates the folder itself or reports why it cannot.
    private static func prepareExternalEditRoot() {
        var root = externalEditRoot
        try? FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)
    }

    func openInEditor(_ item: RemoteItem, in session: Session, app: URL?) {
        Task { await session.openInEditor(item, app: app) }
    }

    private func handle(_ event: ExternalEditorEvent, from session: Session) {
        switch event {
        case .downloading(let item):
            showHint(String(localized: "Downloading “\(FileBrowserController.displayName(item.name))”…"), systemImage: "arrow.down.circle")
        case .openFailed(let item, let message):
            alert = AppAlert(title: String(localized: "Could not open “\(FileBrowserController.displayName(item.name))”"), message: message)
        case .stateChanged(let edit):
            let name = FileBrowserController.displayName(edit.item.name)
            switch edit.state {
            case .uploaded:
                showHint(String(localized: "“\(name)” was uploaded to the server"), systemImage: "checkmark.circle")
            case .waitingForConnection:
                showHint(String(localized: "No connection — “\(name)” will be uploaded after reconnecting"), systemImage: "wifi.slash")
            case .failed(let message):
                alert = AppAlert(title: String(localized: "Could not upload “\(name)” to the server"), message: message)
                NSApp.requestUserAttention(.informationalRequest)
            case .conflict(let current):
                askOverwrite(edit, current: current, in: session)
            case .idle, .uploading:
                break
            }
        }
    }

    /// The server-change question in the main window's queue; the answer goes to the copy. It is
    /// withdrawn when the tab closes.
    private func askOverwrite(_ edit: EditSession, current: RemoteItem, in session: Session) {
        guard editorQuestions[edit.id] == nil else { return }  // already asked, not answered yet
        let question = ServerChangeQuestion(
            name: FileBrowserController.displayName(edit.item.name),
            details: ServerChangeText.details(
                current: current, opened: edit.snapshot, mayBeOwnInterruptedWrite: edit.serverCopyMayBeIncomplete))
        let prompts = prompts, server = session.server, key = edit.id
        NSApp.requestUserAttention(.informationalRequest)
        let task = Task { [weak self] in
            let overwrite = await prompts.askOverwrite(question, server: server)
            guard !Task.isCancelled else { return }  // withdrawn
            // Before the answer is carried out: it can lead to another question about this file.
            self?.editorQuestions[key] = nil
            await edit.resolveConflict(overwrite: overwrite)
        }
        editorQuestions[key] = (session.id, task)
    }

    /// Withdraws the open server-change questions of tab `id` (nil = every tab), also those about
    /// edits left by an earlier run.
    func withdrawEditorQuestions(in id: UUID?) {
        cancelLeftoverUploads(in: id)
        for (key, question) in editorQuestions where id == nil || question.session == id {
            question.task.cancel()
            editorQuestions[key] = nil
        }
    }

    /// Some tab (`id`, or any when nil) has files open in other apps.
    func hasExternalEditors(in id: UUID?) -> Bool {
        manager.sessions.contains { (id == nil || $0.id == id) && !$0.editSessions.isEmpty }
    }

    /// Before tab `id` closes (nil = before quitting): for each file open in another app whose
    /// saved edits are not on the server yet, "Changes to “name” have not been uploaded yet" —
    /// "Upload and Close" / "Close Without Uploading" / "Cancel". Running uploads end first
    /// (never cut off); automatic uploads are paused while the questions are open.
    ///
    /// Returns whether to go on closing: false after "Cancel", while another such review is
    /// running (one at a time, so a file is never asked about twice), or when an upload did not
    /// complete. The outcome of a failed upload is shown here (an alert, or a hint pointing at
    /// the server-change question): a copy that was already waiting or failed the same way
    /// again changes no state, so no other notice would come.
    ///
    /// The pauses: always ended on false. On true for a tab they stay until the tab's copies
    /// are closed. On true for quitting they become the quit hold, ended by
    /// `releaseQuitUploadHold()` when quitting is called off at a later step.
    func confirmCloseExternalEdits(in id: UUID?) async -> Bool {
        guard !isReviewingExternalEdits else { return false }
        isReviewingExternalEdits = true
        defer { isReviewingExternalEdits = false }
        let tabs = manager.sessions.filter { id == nil || $0.id == id }
        let edits = tabs.flatMap { tab in
            tab.editSessions.values
                .sorted { $0.item.name.localizedStandardCompare($1.item.name) == .orderedAscending }
                .map { (tab, $0) }
        }
        guard !edits.isEmpty else { return true }
        for (_, edit) in edits { edit.pauseUploads() }
        var proceed = false
        defer {
            if !proceed { for (_, edit) in edits { edit.resumeUploads() } }
        }

        var answered: Set<UUID> = []
        var toUpload: [(Session, EditSession)] = []
        // Again after each answer: another file may have been saved while a question was open.
        while true {
            var next: (Session, EditSession)?
            for (tab, edit) in edits where !answered.contains(edit.id) {
                if await edit.hasUnuploadedChanges() {
                    next = (tab, edit)
                    break
                }
            }
            guard let (tab, edit) = next else { break }
            answered.insert(edit.id)
            let name = FileBrowserController.displayName(edit.item.name)
            switch await prompts.askUnuploadedEdits(name: name, server: tab.server, connected: tab.state == .connected) {
            case .upload: toUpload.append((tab, edit))
            case .discard: break
            case .cancel: return false
            }
        }
        for (tab, edit) in toUpload {
            let outcome = await edit.uploadNow()
            guard outcome == .done else {
                showNotUploaded(edit, outcome, in: tab)
                return false
            }
        }
        proceed = true
        if id == nil {
            releaseQuitUploadHold()  // an earlier quit attempt's hold, if any
            quitUploadHold = edits.map(\.1)
        }
        return true
    }

    /// "Upload and Close" did not upload the file: the tab stays open and the user is told why.
    private func showNotUploaded(_ edit: EditSession, _ outcome: EditSession.UploadOutcome, in tab: Session) {
        let name = FileBrowserController.displayName(edit.item.name)
        switch outcome {
        case .done:
            break
        case .waitingForConnection:
            alert = AppAlert(
                title: String(localized: "Could not upload “\(name)”"),
                message: String(localized: "There is no connection to the server. The tab was not closed: the edits will be uploaded after reconnecting."))
        case .conflict(let current):
            askOverwrite(edit, current: current, in: tab)
            showHint(String(localized: "“\(name)” changed on the server — answer the question; the tab was not closed"),
                     systemImage: "exclamationmark.triangle")
        case .failed(let message):
            alert = AppAlert(title: String(localized: "Could not upload “\(name)” to the server"), message: message + "\n\n" + String(localized: "The tab was not closed."))
        }
    }

    /// Quitting was called off after `confirmCloseExternalEdits(in: nil)` said to go on: the
    /// pauses it kept end, and saves are uploaded on their own again.
    func releaseQuitUploadHold() {
        let held = quitUploadHold
        quitUploadHold = []
        for edit in held { edit.resumeUploads() }
    }

    /// Quitting: every tab's copies are closed (a running upload ends first) and removed. A
    /// running upload of an edit left by an earlier run ends too, also when its tab was closed;
    /// no other one starts by now (`isQuitting`).
    func closeAllExternalEditors() async {
        withdrawEditorQuestions(in: nil)
        for session in manager.sessions { await session.closeEditors() }
        while let upload = leftoverUploads.values.first(where: \.isWriting) { await upload.task.value }
    }
}
