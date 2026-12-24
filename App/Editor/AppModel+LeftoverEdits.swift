import AppKit
import HostdeckCore

/// An upload of an edit from an earlier run, from the click until it is over.
struct LeftoverUpload {
    let task: Task<Void, Never>
    /// The server's tab, once it is open.
    var sessionID: UUID?
    /// The file is being checked and written: quitting waits for it.
    var isWriting = false
}

/// "Edits Not Uploaded": edits of files opened in other apps that an earlier run, which ended
/// abnormally, did not upload.
extension AppModel {
    /// Called once from `init`, before any file can be opened in another app.
    func findLeftoverEdits() {
        Task { [leftoverEdits] in await leftoverEdits.scan() }
    }

    var canShowLeftoverEdits: Bool { !leftoverEdits.edits.isEmpty && !isPresentingSheet }

    func showLeftoverEdits() {
        guard canShowLeftoverEdits else { return }
        // Chosen in the menu while another window is in front: the list goes where it is seen.
        if let mainWindow, mainWindow.isVisible, !mainWindow.isKeyWindow { mainWindow.makeKeyAndOrderFront(nil) }
        sheet = .leftoverEdits(LeftoverEditsRequest())
    }

    func closeLeftoverEdits() {
        if case .leftoverEdits? = sheet { sheet = nil }
    }

    /// Why the edit cannot be uploaded now; nil when it can.
    func uploadUnavailableReason(_ edit: LeftoverEdit) -> String? {
        if leftoverUploads[edit.id] != nil { return String(localized: "Uploading…") }
        guard edit.record != nil else { return String(localized: "Server unknown") }
        guard edit.isUploadable else {
            return String(localized: "There is no edited copy to upload. Check its folder for other files.")
        }
        guard catalog != nil else { return String(localized: "The server list was not loaded") }
        switch leftoverEdits.availability(edit, in: tree) {
        case .available: return nil
        case .unknownServer: return String(localized: "Server unknown")
        case .serverDeleted: return String(localized: "The server is no longer in the list")
        case .addressChanged: return String(localized: "The server in the list now has another address or protocol")
        }
    }

    /// "server — path"; with the address the file came from when it cannot go back there, since
    /// the server list no longer tells it. nil: not known.
    func leftoverOrigin(_ edit: LeftoverEdit) -> String? {
        guard let record = edit.record else { return nil }
        let server: String
        if case .available(let saved) = leftoverEdits.availability(edit, in: tree) {
            server = saved.displayName
        } else if record.serverName == record.address {
            server = record.address
        } else {
            server = "\(record.serverName) (\(record.address))"
        }
        return "\(server) — \(FileBrowserController.displayName(record.path))"
    }

    /// Shows the copy in the Finder, or what is in its folder when the copy itself is not there.
    func showLeftoverInFinder(_ edit: LeftoverEdit) {
        if edit.copy.hasDirectoryPath {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: edit.copy.path(percentEncoded: false))
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([edit.copy])
        }
    }

    /// Returns an error text when the edit could not be moved; it stays in the list then.
    func moveLeftoverToTrash(_ edit: LeftoverEdit) -> String? {
        guard leftoverUploads[edit.id] == nil else { return nil }
        do {
            try leftoverEdits.moveToTrash(edit)
            return nil
        } catch {
            return error.message
        }
    }

    // MARK: Upload

    /// "Upload": closes the list (no question can appear over it), opens or selects the server's
    /// tab and uploads the edit once it is connected. The edit stays in the list unless it was
    /// uploaded. One upload of an edit at a time.
    func uploadLeftover(_ edit: LeftoverEdit) {
        guard !isQuitting, uploadUnavailableReason(edit) == nil,
              case .available(let server) = leftoverEdits.availability(edit, in: tree) else { return }
        closeLeftoverEdits()
        let task = Task {
            await runLeftoverUpload(edit, on: server)
            leftoverUploads[edit.id] = nil
        }
        leftoverUploads[edit.id] = LeftoverUpload(task: task)
    }

    /// Its task is cancelled when the tab closes or the app quits (`cancelLeftoverUploads`):
    /// nothing is asked, started or shown from then on, but a write already running ends first.
    private func runLeftoverUpload(_ edit: LeftoverEdit, on server: Server) async {
        let openBefore = Set(manager.sessions.map(\.id))
        guard let session = await connect(server, forceNew: false).value, manager.session(session.id) != nil,
              // The edit goes only to the server it was offered for.
              session.server.sameConnection(as: server), !Task.isCancelled else { return }
        leftoverUploads[edit.id]?.sessionID = session.id
        guard await isConnected(session, justOpened: !openBefore.contains(session.id)) else { return }

        let name = FileBrowserController.displayName(edit.name)
        var replacing: RemoteItem?
        while true {
            let outcome = await writeLeftover(edit, in: session, replacing: replacing)
            guard !Task.isCancelled else { return }
            switch outcome {
            case .done:
                if let path = edit.record?.path { session.noteRemoteChange(in: RemotePath.parent(path)) }
                showHint(String(localized: "“\(name)” was uploaded to the server"), systemImage: "checkmark.circle")
                return
            case .failed(let message):
                alert = AppAlert(title: String(localized: "Could not upload “\(name)” to the server"), message: message)
                NSApp.requestUserAttention(.informationalRequest)
                return
            case .conflict(let current):
                guard await askOverwrite(edit.id, name: name, current: current, on: session.server),
                      !Task.isCancelled else { return }
                replacing = current
            case .gone, nil:
                return
            }
        }
    }

    /// One attempt over the tab's connection; nil: called off before it began.
    private func writeLeftover(_ edit: LeftoverEdit, in session: Session, replacing: RemoteItem?) async -> LeftoverEdits.Outcome? {
        let fs: RemoteFileSystem
        do {
            fs = try await session.editingFileSystem()
        } catch {
            return .failed(error.userMessage)
        }
        guard !Task.isCancelled else { return nil }
        guard !isQuitting else {
            uploadsStoppedByQuit.append(FileBrowserController.displayName(edit.name))
            return nil
        }
        let write = Task { [leftoverEdits] in await leftoverEdits.upload(edit, on: fs, replacing: replacing) }
        session.finishBeforeClosing(write)
        leftoverUploads[edit.id]?.isWriting = true
        defer { leftoverUploads[edit.id]?.isWriting = false }
        return await write.value
    }

    /// The server-change question, in the main window's queue; withdrawn (false) with the task.
    private func askOverwrite(_ id: LeftoverEdit.ID, name: String, current: RemoteItem, on server: Server) async -> Bool {
        // As it is now: an attempt that was cut off has changed what is known of the server's file.
        guard !Task.isCancelled, let edit = leftoverEdits.edits.first(where: { $0.id == id }) else { return false }
        let question = ServerChangeQuestion(
            name: name,
            details: ServerChangeText.details(
                current: current, opened: edit.serverSnapshot, mayBeOwnInterruptedWrite: edit.previousWriteMayBeCutShort))
        NSApp.requestUserAttention(.informationalRequest)
        return await prompts.askOverwrite(question, server: server)
    }

    /// Waits until the tab is connected; false when it does not connect or was closed. A tab
    /// that was already open and is down reconnects once, as with "Reconnect"; one opened just
    /// now has had its attempt, and shows how it ended. A tab whose server was edited or deleted
    /// meanwhile does not reconnect with the old data (as in `reconnect(_:)`).
    private func isConnected(_ session: Session, justOpened: Bool) async -> Bool {
        var mayReconnect = !justOpened
        while manager.session(session.id) != nil, !Task.isCancelled {
            switch session.state {
            case .connected:
                return true
            case .connecting:
                await changeOfState(of: session)
                // An attempt the person made elsewhere: its error is on screen.
                if case .failed = session.state { return false }
            case .failed, .disconnected:
                guard mayReconnect, case .current = freshness(of: session) else { return false }
                mayReconnect = false
                await session.reconnect()
            }
        }
        return false
    }

    /// Returns when the tab's state, or the list of open tabs, changes: a closed tab's state may
    /// never change again.
    private func changeOfState(of session: Session) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            withObservationTracking {
                _ = session.state
                _ = manager.sessions.count
            } onChange: {
                continuation.resume()
            }
        }
    }

    // MARK: Closing and quitting

    /// The person stays in the app after all: the pauses that a review of this quit has kept end, and
    /// uploads of old edits that did not begin because of it are told about.
    func quitCalledOff() {
        releaseQuitUploadHold()
        isQuitting = false
        guard !uploadsStoppedByQuit.isEmpty else { return }
        let names = uploadsStoppedByQuit.joined(separator: ", ")
        uploadsStoppedByQuit = []
        let title = String(localized: "Could not upload “\(names)” to the server")
        let message = String(localized: "Quitting stopped the upload. The edit is kept: to upload it, choose File → Edits Not Uploaded…")
        if let shown = alert {
            // Why quitting was called off, set just now.
            alert = AppAlert(title: shown.title, message: [shown.message, title + ".", message].joined(separator: "\n\n"))
        } else {
            alert = AppAlert(title: title, message: message)
        }
    }

    /// An edit is being written to its server.
    var isWritingLeftovers: Bool { leftoverUploads.values.contains(where: \.isWriting) }

    /// Tab `id` closes (nil = quitting): uploads through it do not begin any more and their
    /// questions are withdrawn. A write already running goes on (see `Session.finishBeforeClosing`).
    func cancelLeftoverUploads(in id: UUID?) {
        for upload in leftoverUploads.values where id == nil || upload.sessionID == id { upload.task.cancel() }
    }
}
