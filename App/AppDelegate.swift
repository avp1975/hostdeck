import AppKit
import HostdeckCore

/// Owns the app model and asks before quitting while transfers run.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    let updates = UpdateController()

    /// The observation of the preference is armed once; it re-arms itself after each change.
    private var observesAppearance = false

    override init() {
        super.init()
        applyAppearance()
    }

    /// Sets the app-wide look from the preference and re-arms itself for the next change, so every
    /// window, sheet, editor and terminal follows at once, with or without a window open.
    private func applyAppearance() {
        observesAppearance = true
        let choice = withObservationTracking {
            model.preferences.appearance
        } onChange: { [weak self] in
            Task { @MainActor in self?.applyAppearance() }
        }
        NSApplication.shared.appearance = switch choice {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }

    /// Set once quitting is decided; a second ⌘Q meanwhile neither asks nor replies again.
    private var isTerminating = false
    /// Quick-look windows (and files open in other apps) are being asked about their unsaved
    /// edits before quitting.
    private var isReviewingEdits = false
    /// The files open in other apps were just asked about and quitting starts again: no second
    /// round of questions for this attempt.
    private var externalEditsReviewed = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !observesAppearance { applyAppearance() }
        updates.start()
    }

    /// Another app may have copied something meanwhile: files cut here are not cut any more then.
    func applicationDidBecomeActive(_ notification: Notification) {
        model.clipboard.refresh()
    }

    /// "Transfers in progress (N). Abort and quit?" — ↩ and Esc are "Cancel". On "Abort and Quit"
    /// every tab cancels its jobs and the app waits (bounded) for partial files to be removed
    /// before it quits. Tabs closed just before (still cleaning up) are waited for without a
    /// question, and so is a rename of several items, which stops and puts back what it has begun.
    /// Items of the person's own that may have a temporary name on a server are named in the same
    /// question, and asked about also when nothing is being transferred.
    ///
    /// First, every quick-look window with unsaved edits asks "Save changes to "name"?" (a
    /// sheet on it, one window after another), then every file open in another app whose saves
    /// are not uploaded yet asks "Changes to "name" have not been uploaded yet" (in the main
    /// window): quitting waits with `.terminateCancel` and starts again once they are all
    /// answered; "Cancel" in any of them stays in the app. Quitting then waits for running
    /// uploads of those files and removes their copies; also for a running upload of an edit left
    /// by an earlier run.
    ///
    /// Once quitting is decided, the quick-look windows (all clean by then) are closed and no
    /// new one opens: a ⌘S during the wait would be cut off when the app exits.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isTerminating { return .terminateLater }
        if isReviewingEdits { return .terminateCancel }
        model.isQuitting = true  // until quitting is called off
        let editsReviewed = externalEditsReviewed
        externalEditsReviewed = false
        let hasEditors = model.hasExternalEditors(in: nil)
        if model.quickLooks.hasUnsavedChanges(in: nil) || (hasEditors && !editsReviewed) {
            isReviewingEdits = true
            let model = model
            Task {
                var proceed = await model.quickLooks.closeAll(in: nil)
                if proceed { proceed = await model.confirmCloseExternalEdits(in: nil) }
                isReviewingEdits = false
                if proceed {
                    externalEditsReviewed = true
                    sender.terminate(nil)
                } else {
                    model.quitCalledOff()
                }
            }
            return .terminateCancel
        }
        let count = model.activeTransferCount, hidden = model.manager.hiddenItems
        if count > 0 || !hidden.isEmpty {
            guard TransferAbortConfirmation.quit(activeTransfers: count, hiddenItems: hidden) else {
                model.quitCalledOff()
                return .terminateCancel
            }
        } else if !model.hasClosingTabs && !hasEditors && !model.isWritingLeftovers
                    && !model.manager.isRenaming {
            return .terminateNow
        }
        isTerminating = true
        model.quickLooks.shutDownForQuit()
        let model = model
        Task {
            await model.prepareToQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

/// "Transfers in progress (N). Abort and …?" before quitting or closing a tab, as an app-modal
/// `NSAlert` made safe like the delete confirmation: ↩ and Esc cancel, and the button that
/// aborts the transfers has no key. true = abort.
///
/// `hiddenItems` are named in it; without transfers they are what it asks about: "Items with a
/// temporary name (N). Quit anyway?".
@MainActor
enum TransferAbortConfirmation {
    /// Quitting: "Abort and Quit" / "Cancel".
    static func quit(activeTransfers count: Int, hiddenItems: [HiddenItem]) -> Bool {
        let warning = HiddenItem.warning(hiddenItems)
        guard count > 0 else {
            return run(message: String(localized: "Items with a temporary name (\(hiddenItems.count)). Quit anyway?"),
                       details: warning, abort: String(localized: "Quit Anyway"))
        }
        return run(message: String(localized: "Transfers in progress (\(count)). Abort and quit?"), details: warning,
                   abort: String(localized: "Abort and Quit"))
    }

    /// Closing a tab (✕, ⌘W, replacing it after a server edit): "Abort and Close" / "Cancel".
    static func closeTab(activeTransfers count: Int, hiddenItems: [HiddenItem], server: String) -> Bool {
        let warning = HiddenItem.warning(hiddenItems)
        guard count > 0 else {
            return run(message: String(localized: "Items with a temporary name (\(hiddenItems.count)). Close the tab anyway?"),
                       details: warning, abort: String(localized: "Close Anyway"))
        }
        let aborted = String(localized: "Transfers of the tab “\(server)” will be aborted.")
        return run(message: String(localized: "Transfers in progress (\(count)). Abort and close the tab?"),
                   details: [aborted, warning].compactMap(\.self).joined(separator: "\n\n"),
                   abort: String(localized: "Abort and Close"))
    }

    /// Connecting a tab again whose jump servers now lead to another server.
    static func connectElsewhere(hiddenItems: [HiddenItem]) -> Bool {
        run(message: String(localized: "Items with a temporary name (\(hiddenItems.count)). Connect to another server anyway?"),
            details: HiddenItem.warning(hiddenItems), abort: String(localized: "Connect Anyway"))
    }

    private static func run(message: String, details: String?, abort: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        if let details { alert.informativeText = details }
        let cancelButton = alert.addButton(withTitle: String(localized: "Cancel"))
        let abortButton = alert.addButton(withTitle: abort)
        abortButton.hasDestructiveAction = true
        cancelButton.keyEquivalent = "\r"
        abortButton.keyEquivalent = ""
        alert.accessoryView = AlertEscapeButton(pressing: cancelButton)
        alert.window.initialFirstResponder = cancelButton
        return alert.runModal() == .alertSecondButtonReturn
    }
}

/// NSAlert gives Esc to none of our button titles, and a button can carry only one key: for a
/// safe default button that takes both ↩ and Esc, this hidden zero-size button (the alert's
/// accessory view) carries Esc and presses `button`.
final class AlertEscapeButton: NSButton {
    private weak var target_: NSButton?

    convenience init(pressing button: NSButton) {
        self.init(frame: .zero)
        target_ = button
        title = ""
        keyEquivalent = "\u{1b}"
        isBordered = false
        isTransparent = true
        setAccessibilityElement(false)
        target = self
        action = #selector(pressed)
    }

    @objc private func pressed() {
        target_?.performClick(nil)
    }
}
