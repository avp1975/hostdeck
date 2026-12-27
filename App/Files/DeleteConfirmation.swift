import AppKit
import HostdeckCore
import SwiftUI

/// "Delete …?" as a sheet on the window, while `browser.pendingDelete` is set.
struct DeleteConfirmation: View {
    let browser: FileBrowserController

    var body: some View {
        let request = browser.pendingDelete
        DestructiveConfirmation(
            question: request.map {
                .init(title: FileBrowserView.deleteTitle($0.items),
                      message: String(localized: "The server has no Trash — deleting cannot be undone."),
                      action: String(localized: "Delete"))
            },
            answer: { yes in
                if yes, let request { browser.confirmDelete(request) } else { browser.cancelDelete() }
            })
    }
}

/// A question whose "yes" destroys something, as a sheet on the window this is in, while there is a `question`.
///
/// An `NSAlert` rather than SwiftUI's `confirmationDialog`/`alert`, because only here can both
/// keys be made safe: ↩ and Esc are "Cancel", and "yes" (destructive) has no key at all.
/// SwiftUI's dialogs give ↩ to nothing or take Esc away from "Cancel" (checked on macOS 15).
struct DestructiveConfirmation: NSViewRepresentable {
    struct Question {
        var title: String, message: String
        /// Of the button that says yes.
        var action: String
    }

    let question: Question?
    /// true: yes. It is the one given together with the question on screen.
    let answer: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.pending = question.map { ($0, answer) }
        if question != nil {
            // Not during the view update; the window may also still be on its way.
            DispatchQueue.main.async { [weak coordinator, weak view] in
                guard let view else { return }
                coordinator?.present(on: view.window)
            }
        } else {
            coordinator.dismiss()
        }
    }

    /// The view went away (its tab was closed or switched, say) with the question open: it counts as "Cancel".
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.pending = nil
        coordinator.dismiss()?(false)
    }

    @MainActor final class Coordinator: NSObject {
        var pending: (question: Question, answer: (Bool) -> Void)?
        private var shown: (alert: NSAlert, answer: (Bool) -> Void)?
        private weak var cancelButton: NSButton?

        func present(on window: NSWindow?) {
            guard shown == nil, let window, let (question, answer) = pending else { return }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = question.title
            alert.informativeText = question.message
            let cancel = alert.addButton(withTitle: String(localized: "Cancel"))
            let action = alert.addButton(withTitle: question.action)
            action.hasDestructiveAction = true
            // NSAlert has one key per button and gives Esc to none of these titles: a hidden
            // zero-size button carries Esc for "Cancel".
            let escape = NSButton(title: "", target: self, action: #selector(cancelFromEscape))
            escape.keyEquivalent = "\u{1b}"
            escape.isBordered = false
            escape.isTransparent = true
            escape.frame = .zero
            escape.setAccessibilityElement(false)
            alert.accessoryView = escape
            shown = (alert, answer)
            cancelButton = cancel
            alert.beginSheetModal(for: window) { [weak self] response in
                guard let self, self.shown?.alert === alert else { return }
                self.shown = nil
                // It is answered: a `present` that is still on its way must not ask it again. The answer may bring another one.
                self.pending = nil
                if response == .alertSecondButtonReturn {
                    answer(true)
                } else if response == .alertFirstButtonReturn {
                    answer(false)
                }
            }
            // NSAlert re-assigns key equivalents when the sheet is shown, so set them after.
            cancel.keyEquivalent = "\r"
            action.keyEquivalent = ""
            // With full keyboard access, Space presses the focused button: start on "Cancel".
            alert.window.initialFirstResponder = cancel
            alert.window.makeFirstResponder(cancel)
        }

        @objc private func cancelFromEscape() {
            cancelButton?.performClick(nil)
        }

        /// Takes the sheet down without an answer. Returns who waits for one, if it was up.
        @discardableResult
        func dismiss() -> ((Bool) -> Void)? {
            guard let shown else { return nil }
            self.shown = nil
            shown.alert.window.sheetParent?.endSheet(shown.alert.window, returnCode: .abort)
            return shown.answer
        }
    }
}
