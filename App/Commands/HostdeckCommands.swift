import AppKit
import HostdeckCore
import SwiftUI

/// The File menu's own items, which replace the standard "New Window" and "Close"/"Save".
/// Declared before `FileCommands` (see `HostdeckApp`): a `replacing:` group declared after it would
/// drop `FileCommands`' groups placed after these.
struct HostdeckFileItemCommands: Commands {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Connect…") { model.showConnect() }
                .keyboardShortcut("t")
            Button("Search Everywhere…") { showPalette(model, openWindow) }
                .keyboardShortcut("k")
                .disabled(model.isPresentingSheet)
            Button("New Server…") { model.newServer(parent: model.newItemParent) }
                .disabled(!model.canEditCatalog || model.isPresentingSheet)
            Button("New Group…") { model.newFolder(parent: model.newItemParent) }
                .disabled(!model.canEditCatalog || model.isPresentingSheet)
        }

        // Replaces the standard "Close" (⌘W): in the main window it closes the connection, not
        // the window; in a quick-look window it closes that window. ⌘S saves the key editor.
        CommandGroup(replacing: .saveItem) {
            if let editor = model.quickLooks.keyController {
                Button("Close") { editor.window?.performClose(nil) }
                    .keyboardShortcut("w")
                Button("Save") { editor.saveDocument() }
                    .keyboardShortcut("s")
                    .disabled(!editor.canSave)
            } else {
                Button("Close Connection") { model.closeShownSessionOrWindow() }
                    .keyboardShortcut("w")
                    .disabled(!model.canCloseShown)
                // No shortcut here: a disabled item would still swallow ⌘S in the terminal.
                Button("Save") {}
                    .disabled(true)
            }
        }
    }
}

/// Menu commands and shortcuts. There is one window, so they act on the app
/// model directly: the shown session is `model.shownSession`.
struct HostdeckCommands: Commands {
    let model: AppModel
    @Bindable var updates: UpdateController
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About Hostdeck") { AboutPanel.show() }
            Button("Acknowledgements") { openWindow(id: AcknowledgementsWindow.windowID) }
            Divider()
            Button("Check for Updates…") { updates.checkNow() }
        }

        // "Filter Files" loses its shortcut whenever it is off: a disabled item would still
        // swallow ⌘F, which is the terminal's, or Find's in an editor window.
        //
        // Find for the editor windows (the text view's find bar). Only while one has the
        // keyboard: elsewhere ⌘G and ⌘E stay with the terminal and the table.
        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Filter Files") {
                model.filterFiles()
                openMainWindow(model, openWindow)
            }
                .keyboardShortcut(model.canFilterFiles ? KeyboardShortcut("f") : nil)
                .disabled(!model.canFilterFiles)
            if let editor = model.quickLooks.keyController {
                Menu("Find") {
                    Button("Find…") { find(.showFindInterface) }
                        .keyboardShortcut("f")
                    Button("Find and Replace…") { find(.showReplaceInterface) }
                        .keyboardShortcut("f", modifiers: [.command, .option])
                        .disabled(!editor.isEditableText)
                    Button("Find Next") { find(.nextMatch) }
                        .keyboardShortcut("g")
                    Button("Find Previous") { find(.previousMatch) }
                        .keyboardShortcut("g", modifiers: [.command, .shift])
                    Button("Use Selection for Find") { find(.setSearchString) }
                        .keyboardShortcut("e")
                }
            }
        }

        CommandGroup(replacing: .sidebar) {
            Button(model.columnVisibility == .detailOnly ? String(localized: "Show Sidebar") : String(localized: "Hide Sidebar")) {
                model.toggleSidebar()
            }
            .keyboardShortcut("s", modifiers: [.control, .command])
        }

        CommandMenu("Connections") {
            Button("Go to Connection…") { showPalette(model, openWindow) }
                .keyboardShortcut("j")
                .disabled(model.isPresentingSheet)
            Divider()
            Button("Next Connection") { model.selectNext() }
                .keyboardShortcut(.tab, modifiers: .control)
                .disabled(model.manager.sessions.isEmpty)
            Button("Previous Connection") { model.selectPrevious() }
                .keyboardShortcut(.tab, modifiers: [.control, .shift])
                .disabled(model.manager.sessions.isEmpty)
            Divider()
            Button("Transfers") { model.shownBrowser?.isShowingTransfers = true }
                .disabled(!model.canShowTransfers)
            Button("Port Forwarding…") { model.shownBrowser?.showForwards() }
                .disabled(!model.canShowForwards)
            Divider()
            ForEach(1...9, id: \.self) { number in
                Button(title(number)) { model.select(index: number - 1) }
                    .keyboardShortcut(KeyEquivalent(Character(String(number))), modifiers: .command)
                    .disabled(number > model.manager.sessions.count)
            }
        }

        // Copy and paste inside the terminal are the Edit menu's own ⌘C / ⌘V:
        // they go to the first responder, which is the terminal view while it has focus.
        // An FTP tab has no terminal: every item is off and its tooltip says why.
        CommandMenu("Terminal") {
            let session = model.terminalSession
            let unavailable = model.terminalUnavailableReason
            Button(session?.terminalVisible == true ? String(localized: "Hide Terminal") : String(localized: "Show Terminal")) {
                model.toggleTerminal()
            }
            .keyboardShortcut("`", modifiers: .control)
            .disabled(session == nil)
            .optionalHelp(unavailable)
            Button(session?.terminalVisible == true && session?.terminalMaximized == true
                   ? String(localized: "Restore Terminal") : String(localized: "Maximize Terminal")) {
                model.toggleTerminalMaximized()
            }
            .keyboardShortcut(.return, modifiers: [.command, .shift])
            .disabled(session == nil)
            .optionalHelp(unavailable)
            Divider()
            Button("New Terminal") { model.newTerminal() }
                .disabled(!model.canOpenNewTerminal)
                .optionalHelp(unavailable)
            Button("Show in Files") { model.showTerminalFolderInFiles() }
                .disabled(session?.terminalFolder == nil)
                .optionalHelp(unavailable ?? session?.terminalFolderUnavailableReason)
            Divider()
            Button("Choose Snippet…") { model.showSnippetPicker() }
                .keyboardShortcut("s", modifiers: [.command, .option])
                .disabled(!model.canShowSnippetPicker)
                .optionalHelp(unavailable)
            snippetsMenu(session)
        }
    }

    /// The shown tab's snippets (bound to its server first; off while it is not connected), then
    /// "Edit Snippets…", which is always there.
    private func snippetsMenu(_ session: Session?) -> some View {
        let snippets = session.map(model.offeredSnippets(in:)) ?? []
        return Menu("Snippets") {
            ForEach(snippets) { snippet in
                Button(snippet.name.isEmpty ? String(localized: "Untitled Snippet") : snippet.name) {
                    if let session = model.terminalSession { model.runSnippet(snippet, in: session) }
                }
                .disabled(!model.canShowSnippetPicker)
            }
            if !snippets.isEmpty { Divider() }
            Button("Edit Snippets…") {
                model.settingsTab = .snippets
                openSettings()
            }
        }
    }

    /// Sends a find-bar action to the first responder (the editor's text view).
    private func find(_ action: NSTextFinder.Action) {
        let sender = NSMenuItem()
        sender.tag = action.rawValue
        NSApp.sendAction(#selector(NSResponder.performTextFinderAction(_:)), to: nil, from: sender)
    }

    private func title(_ number: Int) -> String {
        let sessions = model.manager.sessions
        guard number <= sessions.count else { return String(localized: "Connection \(number)") }
        return "\(number). \(sessions[number - 1].server.displayName)"
    }
}

/// Shows the search palette in the main window, opening the window again if it was closed or
/// minimized. Asked for first: the palette appears when the window becomes key.
@MainActor
private func showPalette(_ model: AppModel, _ openWindow: OpenWindowAction) {
    model.showPalette()
    openMainWindow(model, openWindow)
}

/// Opens the main window if it is closed or minimized.
@MainActor
private func openMainWindow(_ model: AppModel, _ openWindow: OpenWindowAction) {
    if model.mainWindow?.isVisible != true { openWindow(id: "main") }
}

private extension View {
    /// `.help(text)`, or no tooltip at all when `text` is nil.
    @ViewBuilder
    func optionalHelp(_ text: String?) -> some View {
        if let text { help(text) } else { self }
    }
}
