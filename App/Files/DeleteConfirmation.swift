import AppKit
import HostdeckCore
import SwiftUI

/// "Delete …?" as a sheet on the window, while `browser.pendingDelete` is set.
///
/// An `NSAlert` rather than SwiftUI's `confirmationDialog`/`alert`, because only here can both
/// keys be made safe: ↩ and Esc are "Cancel", and "Delete" (destructive) has no key at all.
/// SwiftUI's dialogs give ↩ to nothing or take Esc away from "Cancel" (checked on macOS 15).
struct DeleteConfirmation: NSViewRepresentable {
    let browser: FileBrowserController
    let isPending: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.browser = browser
        if isPending {
            // Not during the view update; the window may also still be on its way.
            DispatchQueue.main.async { [weak coordinator, weak view] in
                guard let view else { return }
                coordinator?.present(on: view.window)
            }
        } else {
            coordinator.dismiss()
        }
    }

    /// The tab went away (closed or switched) with the question open: it counts as "Cancel".
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        if coordinator.dismiss() { coordinator.browser?.cancelDelete() }
    }

    @MainActor final class Coordinator: NSObject {
        weak var browser: FileBrowserController?
        private var alert: NSAlert?
        private weak var cancelButton: NSButton?

        func present(on window: NSWindow?) {
            guard alert == nil, let window, let browser, let request = browser.pendingDelete else { return }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = FileBrowserView.deleteTitle(request.items)
            alert.informativeText = String(localized: "The server has no Trash — deleting cannot be undone.")
            let cancel = alert.addButton(withTitle: String(localized: "Cancel"))
            let delete = alert.addButton(withTitle: String(localized: "Delete"))
            delete.hasDestructiveAction = true
            // NSAlert has one key per button and gives Esc to none of these titles: a hidden
            // zero-size button carries Esc for "Cancel".
            let escape = NSButton(title: "", target: self, action: #selector(cancelFromEscape))
            escape.keyEquivalent = "\u{1b}"
            escape.isBordered = false
            escape.isTransparent = true
            escape.frame = .zero
            escape.setAccessibilityElement(false)
            alert.accessoryView = escape
            self.alert = alert
            cancelButton = cancel
            alert.beginSheetModal(for: window) { [weak self, weak browser] response in
                guard let self, self.alert === alert else { return }
                self.alert = nil
                if response == .alertSecondButtonReturn {
                    browser?.confirmDelete(request)
                } else if response == .alertFirstButtonReturn {
                    browser?.cancelDelete()
                }
            }
            // NSAlert re-assigns key equivalents when the sheet is shown, so set them after.
            cancel.keyEquivalent = "\r"
            delete.keyEquivalent = ""
            // With full keyboard access, Space presses the focused button: start on "Cancel".
            alert.window.initialFirstResponder = cancel
            alert.window.makeFirstResponder(cancel)
        }

        @objc private func cancelFromEscape() {
            cancelButton?.performClick(nil)
        }

        /// Takes the sheet down without an answer. Returns whether one was up.
        @discardableResult
        func dismiss() -> Bool {
            guard let alert else { return false }
            self.alert = nil
            alert.window.sheetParent?.endSheet(alert.window, returnCode: .abort)
            return true
        }
    }
}
