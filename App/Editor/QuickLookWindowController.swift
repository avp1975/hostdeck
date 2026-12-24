import AppKit
import HostdeckCore
import HostdeckEditor
import Observation
import SwiftUI

/// The quick-look windows, one per remote file of a tab. Space and ↩ / a double
/// click in the file table open them; closing a tab or quitting asks about their unsaved edits.
@MainActor @Observable
final class QuickLookWindows {
    struct Key: Hashable {
        let session: UUID
        let file: RemoteItem.ID
    }

    @ObservationIgnored private var controllers: [Key: QuickLookWindowController] = [:]
    /// The editor chosen in the settings (the default of "Open With…"), read when the menu opens.
    @ObservationIgnored var preferredEditor: () -> URL? = { nil }
    /// The editor font chosen in the settings, read when a window creates its text view.
    @ObservationIgnored var editorFont: () -> NSFont = { CodeTextView.font }
    /// The quick-look window that has the keyboard (also while one of its alerts has it): the
    /// menu's "Save" and "Close" act on it, and the file commands are off. nil = none.
    private(set) var keyController: QuickLookWindowController?
    /// Scopes (a tab, or nil = every tab) whose unsaved windows are being asked about.
    @ObservationIgnored private var reviewing: Set<UUID?> = []
    /// The app is quitting: every window was closed and no new one opens (a save started now
    /// would be cut off when the app exits).
    @ObservationIgnored private var isShutDown = false

    /// Opens the file's window, or brings it forward. `makeKey: false` (Space) leaves the
    /// keyboard where it is, like Quick Look; ↩ and a double click make it key. A window that
    /// could not load the file (e.g. opened while disconnected) loads it again.
    func show(_ item: RemoteItem, in session: Session, makeKey: Bool) {
        guard !isShutDown else { return }
        let key = Key(session: session.id, file: item.id)
        if let existing = controllers[key] {
            existing.reloadIfFailed()
            existing.present(makeKey: makeKey)
            return
        }
        let controller = QuickLookWindowController(item: item, session: session, registry: self)
        controllers[key] = controller
        controller.present(makeKey: makeKey)
    }

    /// Puts every open window's text in `font`.
    func applyEditorFont(_ font: NSFont) {
        for controller in controllers.values { controller.setEditorFont(font) }
    }

    /// Space: closes the file's window when it is in front of `mainWindow` and has no unsaved
    /// edits (like Quick Look), otherwise opens it or brings it forward.
    func toggle(_ item: RemoteItem, in session: Session, over mainWindow: NSWindow?) {
        if let existing = controllers[Key(session: session.id, file: item.id)],
           existing.isInFront(of: mainWindow), !existing.needsAttention {
            existing.closeNow()
            return
        }
        show(item, in: session, makeKey: false)
    }

    /// Some window of tab `session` (nil = any tab) has unsaved edits or a save still running.
    func hasUnsavedChanges(in session: UUID?) -> Bool {
        windows(in: session).contains { $0.needsAttention }
    }

    /// Asks "Save changes to “name”?" in each unsaved window of tab `session` (nil =
    /// every tab), one after another, then closes all of the tab's windows. A save that is
    /// running is waited for first (a closing tab or quit never cuts off an editor's write).
    /// false: "Cancel" (or a failed save) in one of them; nothing more is asked and the rest
    /// stay open.
    func closeAll(in session: UUID?) async -> Bool {
        guard reviewing.insert(session).inserted else { return false }
        defer { reviewing.remove(session) }
        // Again after each answer: a window may have been edited while another one asked.
        while let unsaved = windows(in: session).first(where: \.needsAttention) {
            guard await unsaved.confirmClose() else { return false }
        }
        for controller in windows(in: session) { controller.closeNow() }
        return true
    }

    /// The tab's windows have nothing unsaved (or it no longer matters): closes them.
    func closeWithoutAsking(in session: UUID) {
        for controller in windows(in: session) { controller.closeNow() }
    }

    /// Quitting, after every unsaved window was asked about (so none has edits or a running
    /// save): closes all windows and opens no new one, so no ⌘S can start while the app waits
    /// for its transfers to clean up and be cut off when it exits.
    func shutDownForQuit() {
        isShutDown = true
        for controller in windows(in: nil) { controller.closeNow() }
    }

    private func windows(in session: UUID?) -> [QuickLookWindowController] {
        controllers.values
            .filter { session == nil || $0.key.session == session }
            .sorted { ($0.window?.orderedIndex ?? .max) < ($1.window?.orderedIndex ?? .max) }
    }

    fileprivate func controllerDidClose(_ controller: QuickLookWindowController) {
        if controllers[controller.key] === controller { controllers[controller.key] = nil }
        if keyController === controller { keyController = nil }
    }

    /// Follows `NSApp.keyWindow`: a quick-look window, or a sheet over one.
    fileprivate func updateKeyController() {
        let key = NSApp.keyWindow
        let owner = key?.sheetParent ?? key
        let found = controllers.values.first { $0.window != nil && $0.window === owner }
        if found !== keyController { keyController = found }
    }
}

/// What a quick-look window shows.
@MainActor @Observable
final class QuickLookState {
    enum Phase {
        case loading
        case text(RemoteTextFile, Language?)
        case image(RemoteTextFile, NSImage, pixels: CGSize)
        /// Anything else: the file's info; `note` says why there is no preview, if useful.
        case info(RemoteTextFile, note: String?)
        case failed(String)
    }

    var phase: Phase = .loading

    var file: RemoteTextFile? {
        switch phase {
        case .text(let file, _), .image(let file, _, _), .info(let file, _): file
        case .loading, .failed: nil
        }
    }
}

/// One file's window: the built-in editor for a text, an image, or the file's info. ⌘S saves
/// with the server-change check; its questions are sheets on this window.
@MainActor
final class QuickLookWindowController: NSWindowController, NSWindowDelegate {
    let key: QuickLookWindows.Key
    let item: RemoteItem
    let session: Session
    let state = QuickLookState()
    private weak var registry: QuickLookWindows?
    private var loadTask: Task<Void, Never>?
    /// "Save changes…" is on screen (or its save is running, or it waits for one).
    private var isAskingToClose = false
    /// The running save (its write and the questions it asks); nil when none.
    private var saveFlow: Task<Bool, Never>?
    private static var nextTopLeft: NSPoint?

    init(item: RemoteItem, session: Session, registry: QuickLookWindows) {
        self.key = QuickLookWindows.Key(session: session.id, file: item.id)
        self.item = item
        self.session = session
        self.registry = registry
        let window = QuickLookWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 620),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.minSize = NSSize(width: 360, height: 240)
        window.title = Self.title(item, session.server)
        super.init(window: window)
        window.delegate = self

        let content = QuickLookContent(
            state: state, openWith: { [weak self] in self?.showOpenWith() },
            onTextView: { [weak self] textView in self?.textViewCreated(textView) },
            onDirtyChange: { [weak window] dirty in window?.isDocumentEdited = dirty })
        let hosting = NSHostingController(rootView: content)
        hosting.sizingOptions = []
        window.contentViewController = hosting
        window.setContentSize(NSSize(width: 820, height: 620))
        if let point = Self.nextTopLeft {
            Self.nextTopLeft = window.cascadeTopLeft(from: point)
        } else {
            window.center()
            Self.nextTopLeft = window.cascadeTopLeft(from: .zero)
        }
        load()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// "name — server:folder".
    static func title(_ item: RemoteItem, _ server: Server) -> String {
        "\(FileBrowserController.displayName(item.name)) — \(server.displayName):\(RemotePath.parent(item.path))"
    }

    /// Loads the file again after a failed load; nothing otherwise.
    func reloadIfFailed() {
        guard case .failed = state.phase else { return }
        loadTask?.cancel()
        state.phase = .loading
        load()
    }

    private func load() {
        let item = item, session = session
        loadTask = Task { [weak self] in
            let result: Result<RemoteTextFile, RemoteError>
            do throws(RemoteError) {
                result = .success(try await RemoteTextFile.open(item, in: session))
            } catch {
                result = .failure(error)
            }
            guard let self, !Task.isCancelled else { return }
            switch result {
            case .success(let file): state.phase = Self.phase(for: file)
            case .failure(let error): state.phase = .failed(error.userMessage)
            }
        }
    }

    private static func phase(for file: RemoteTextFile) -> QuickLookState.Phase {
        switch file.kind {
        case .text where file.document != nil:
            return .text(file, Language.forFileName(file.item.name, firstLine: file.text))
        case .image:
            if let data = file.data, let (image, pixels) = ImagePreview.decode(data) {
                return .image(file, image, pixels: pixels)
            }
            if file.access == .notOpenable { return .info(file, note: FileInfoView.tooLargeNote) }
            return .info(file, note: String(localized: "The image could not be displayed."))
        default:
            return .info(file, note: file.access == .notOpenable && file.kind != .other ? FileInfoView.tooLargeNote : nil)
        }
    }

    /// "Open With…": the apps for the file, at the pointer; the choice opens the file there
    /// (downloaded into a private copy, uploaded back on every save).
    private func showOpenWith() {
        let item = item, session = session
        OpenWithMenu.popUp(for: item, preferred: registry?.preferredEditor()) { app in
            Task { await session.openInEditor(item, app: app) }
        }
    }

    /// The window's text view; weak, the view hierarchy owns it.
    private weak var textView: CodeTextView?

    func setEditorFont(_ font: NSFont) {
        if textView?.font != font { textView?.setFont(font) }
    }

    private func textViewCreated(_ textView: CodeTextView) {
        self.textView = textView
        if let font = registry?.editorFont() { setEditorFont(font) }
        // Not in the window yet: on the next turn, so typing goes to the text right away.
        Task { @MainActor [weak self, weak textView] in
            guard let window = self?.window, let textView, textView.window === window else { return }
            window.makeFirstResponder(textView)
        }
    }

    // MARK: Window

    func present(makeKey: Bool) {
        guard let window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        if makeKey {
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderFront(nil)
        }
    }

    /// On screen and above `other` (any window counts when `other` is nil).
    func isInFront(of other: NSWindow?) -> Bool {
        guard let window, window.isVisible, !window.isMiniaturized else { return false }
        guard let other, other.isVisible else { return true }
        return window.orderedIndex < other.orderedIndex
    }

    var isDirty: Bool { state.file?.isDirty ?? false }

    /// Unsaved edits, or a save still running: closing has to wait for it or ask.
    var needsAttention: Bool { isDirty || saveFlow != nil }

    /// Closes without asking (the edits are saved, discarded, or were asked about already).
    func closeNow() {
        window?.close()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard needsAttention else { return true }
        if !isAskingToClose { Task { _ = await confirmClose() } }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        loadTask?.cancel()
        registry?.controllerDidClose(self)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        registry?.updateKeyController()
    }

    func windowDidResignKey(_ notification: Notification) {
        // The new key window is known once this returns (it may be a sheet of this window).
        let registry = registry
        Task { @MainActor in registry?.updateKeyController() }
    }

    // MARK: Saving

    /// A text that can be edited (up to 5 MB).
    var isEditableText: Bool {
        guard case .text(let file, _) = state.phase else { return false }
        return file.access == .editable
    }

    /// ⌘S is possible: an editable text that is not being saved. Deliberately not about edits:
    /// the menu evaluates this on every change, and `isDirty` compares the whole text (5 MB).
    var canSave: Bool {
        isEditableText && !(state.file?.isSaving ?? true)
    }

    /// ⌘S. Without edits (and no interrupted write to repair) it does nothing: rewriting the
    /// same bytes would still truncate the live file and change its date on the server.
    func saveDocument() {
        guard canSave, saveFlow == nil, window?.attachedSheet == nil,
              state.file?.needsSave == true else { return }
        Task { _ = await runSave() }
    }

    /// Runs a save as `saveFlow` (or joins the one already running) and returns its outcome.
    private func runSave() async -> Bool {
        if let running = saveFlow { return await running.value }
        let flow = Task { await self.save() }
        saveFlow = flow
        let saved = await flow.value
        if saveFlow == flow { saveFlow = nil }
        return saved
    }

    /// Saves, asking about a server change or an encoding that cannot hold the text; true once
    /// written. A failure is shown here and the edits stay in the window.
    private func save() async -> Bool {
        guard let file = state.file, canSave else { return false }
        var force = false
        while true {
            do throws(RemoteTextFile.SaveError) {
                try await file.save(text: file.text, force: force)
                return true
            } catch {
                switch error {
                case .changedOnServer(let current):
                    guard await askOverwrite(file, current: current) else { return false }
                    force = true
                case .unrepresentable(let characters):
                    guard await askUTF8(file, characters: characters) else { return false }
                    file.convertToUTF8()
                case .remote(let remote):
                    await showSaveError(remote, file: file)
                    return false
                }
            }
        }
    }

    /// "Save changes to “name”?" — "Save" / "Don't Save" / "Cancel". Returns
    /// whether the window was closed. A save that is running ends first (its write is never cut
    /// off, its questions are answered): saved and unchanged since, the window just closes;
    /// otherwise the question comes as usual.
    func confirmClose() async -> Bool {
        guard !isAskingToClose else { return false }
        isAskingToClose = true
        defer { isAskingToClose = false }
        if let running = saveFlow {
            // Its questions (sheets) may be waiting on this window: show it, so a tab close or
            // ⌘Q doesn't look stuck while it waits behind the main window.
            present(makeKey: true)
            _ = await running.value
        }
        guard isDirty else {
            closeNow()
            return true
        }
        window?.makeKeyAndOrderFront(nil)

        let alert = NSAlert()
        alert.messageText = String(localized: "Save changes to “\(FileBrowserController.displayName(item.name))”?")
        alert.informativeText = String(localized: "If you don’t save, your changes will be lost.")
        let save = alert.addButton(withTitle: String(localized: "Save"))
        let cancel = alert.addButton(withTitle: String(localized: "Cancel"))
        let discard = alert.addButton(withTitle: String(localized: "Don’t Save"))
        save.keyEquivalent = "\r"
        cancel.keyEquivalent = "\u{1b}"
        discard.keyEquivalent = "d"
        discard.keyEquivalentModifierMask = .command
        switch await runSheet(alert) {
        case .alertFirstButtonReturn:
            guard await runSave() else { return false }
            closeNow()
            return true
        case .alertThirdButtonReturn:
            closeNow()
            return true
        default:
            return false
        }
    }

    // MARK: Questions (sheets on this window)

    private func runSheet(_ alert: NSAlert) async -> NSApplication.ModalResponse {
        guard let window else { return .cancel }
        if !window.isVisible || window.isMiniaturized { present(makeKey: true) }
        return await alert.beginSheetModal(for: window)
    }

    /// "The file on the server changed after it was opened." — "Overwrite" / "Cancel" (↩ and Esc).
    private func askOverwrite(_ file: RemoteTextFile, current: RemoteItem) async -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = ServerChangeText.title
        alert.informativeText = ServerChangeText.details(
            current: current, opened: file.snapshot, mayBeOwnInterruptedWrite: file.serverCopyMayBeIncomplete)
        let cancel = alert.addButton(withTitle: String(localized: "Cancel"))
        let overwrite = alert.addButton(withTitle: String(localized: "Overwrite"))
        overwrite.hasDestructiveAction = true
        cancel.keyEquivalent = "\r"
        overwrite.keyEquivalent = ""
        alert.accessoryView = AlertEscapeButton(pressing: cancel)
        alert.window.initialFirstResponder = cancel
        return await runSheet(alert) == .alertSecondButtonReturn
    }

    /// "The characters “…” cannot be saved in Windows-1251. Save the file as UTF-8?"
    private func askUTF8(_ file: RemoteTextFile, characters: String) async -> Bool {
        let encoding = file.document?.encoding ?? .utf8
        let alert = NSAlert()
        alert.messageText = TextDocumentError.unrepresentable(characters: characters).userMessage(encoding: encoding)
        alert.informativeText = String(localized: "Save the file as UTF-8? It will be written in UTF-8 instead of \(encoding.displayName).")
        let convert = alert.addButton(withTitle: String(localized: "Save as UTF-8"))
        let cancel = alert.addButton(withTitle: String(localized: "Cancel"))
        convert.keyEquivalent = "\r"
        cancel.keyEquivalent = "\u{1b}"
        return await runSheet(alert) == .alertFirstButtonReturn
    }

    private func showSaveError(_ error: RemoteError, file: RemoteTextFile) async {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Could not save “\(FileBrowserController.displayName(item.name))”")
        var message = error.userMessage
        if file.serverCopyMayBeIncomplete {
            message += "\n\n" + String(localized: "The file on the server may be partly written — save again.")
        }
        alert.informativeText = message + "\n\n" + String(localized: "Your changes are still in the window.")
        alert.addButton(withTitle: String(localized: "OK"))
        _ = await runSheet(alert)
    }
}

/// Space closes a window that shows an image or info (the editor takes Space as text).
private final class QuickLookWindow: NSWindow {
    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if event.keyCode == 49, flags.isEmpty, !(firstResponder is NSText) {
            performClose(nil)
            return
        }
        super.keyDown(with: event)
    }
}

/// The window's content for the current phase.
private struct QuickLookContent: View {
    let state: QuickLookState
    /// "Open With…"; nil hides the button.
    let openWith: (@MainActor () -> Void)?
    let onTextView: @MainActor (CodeTextView) -> Void
    let onDirtyChange: @MainActor (Bool) -> Void

    var body: some View {
        switch state.phase {
        case .loading:
            ProgressView("Loading…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            ContentUnavailableView {
                Label("Could not open the file", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            }
        case .text(let file, let language):
            EditorView(file: file, language: language, openWith: openWith,
                       onTextView: onTextView, onDirtyChange: onDirtyChange)
        case .image(let file, let image, let pixels):
            ImagePreview(image: image, pixels: pixels, byteCount: file.data?.count ?? 0)
        case .info(let file, let note):
            FileInfoView(item: file.item, note: note, openWith: openWith)
        }
    }
}
