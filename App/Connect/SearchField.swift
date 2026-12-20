import AppKit
import SwiftUI

/// A system `NSSearchField` that drives a list from the keyboard: ↑/↓ move the selection,
/// Return submits, ⌥Return submits with `option: true`, Esc on an empty field cancels.
/// SwiftUI's `TextField` turns ⌥Return into a line break and keeps ↑/↓ for itself.
struct SearchField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    /// Changing it puts the keyboard focus into the field again.
    var focusRequest = 0
    /// Asked when the field appears in a window: whether it takes the keyboard focus then.
    var focusesOnAppear: () -> Bool = { true }
    var onMove: (Int) -> Void = { _ in }
    var onSubmit: (_ option: Bool) -> Void = { _ in }
    var onCancel: (() -> Void)?
    /// The field lost the keyboard focus (called with the field).
    var onEndEditing: ((NSSearchField) -> Void)?
    /// Whether the cursor is in the field of the key window, told each time that changes. It ends
    /// in every way a field can lose the keyboard, so whoever acts on it is never left with a
    /// stale "yes": another view takes it, another window becomes key, the field is taken away.
    var onFocusChange: ((Bool) -> Void)?
    /// Tab and Shift-Tab do nothing: the keyboard stays in the field.
    var keepsFocusOnTab = false
    /// Applied to every edit before it reaches `text`; when it changes the text, the field shows
    /// the result at once (e.g. a password taken out of a pasted address), without waiting for a
    /// SwiftUI update that may never come when `text` ends up unchanged.
    var sanitize: (String) -> String = { $0 }
    /// `.regular` in a toolbar, next to the toolbar's buttons; the text size follows the control's.
    /// The field keeps its own height: a frame taller than that draws a second box inside.
    var controlSize: NSControl.ControlSize = .large
    /// A search that is the main thing on screen: larger text, and the extra-large control where
    /// the system has one (instead of `controlSize`).
    var isProminent = false

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSSearchField {
        let field = AutoFocusSearchField()
        field.focusesOnAppear = focusesOnAppear
        field.onFocusChange = onFocusChange
        field.placeholderString = placeholder
        field.controlSize = controlSize
        field.font = .systemFont(ofSize: isProminent ? 17 : NSFont.systemFontSize(for: controlSize))
        if isProminent, #available(macOS 26, *) { field.controlSize = .extraLarge }
        field.delegate = context.coordinator
        field.stringValue = text
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if let field = field as? AutoFocusSearchField {
            field.focusesOnAppear = focusesOnAppear
            field.onFocusChange = onFocusChange
        }
        if field.stringValue != text { field.stringValue = text }
        if context.coordinator.focusRequest != focusRequest {
            context.coordinator.focusRequest = focusRequest
            Task { @MainActor in field.window?.makeFirstResponder(field) }
        }
    }

    static func dismantleNSView(_ field: NSSearchField, coordinator: Coordinator) {
        (field as? AutoFocusSearchField)?.stopReportingFocus()
    }

    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: SearchField
        var focusRequest: Int

        init(parent: SearchField) {
            self.parent = parent
            self.focusRequest = parent.focusRequest
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            let typed = field.stringValue
            let clean = parent.sanitize(typed)
            if clean != typed { field.stringValue = clean }
            parent.text = clean
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            parent.onEndEditing?(field)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveUp(_:)):
                parent.onMove(-1)
            case #selector(NSResponder.moveDown(_:)):
                parent.onMove(1)
            case #selector(NSResponder.insertNewline(_:)):
                parent.onSubmit(NSEvent.modifierFlags.contains(.option))
            case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                parent.onSubmit(true)
            case #selector(NSResponder.cancelOperation(_:)):
                // A non-empty field is cleared by NSSearchField itself.
                guard parent.text.isEmpty, let onCancel = parent.onCancel else { return false }
                onCancel()
            case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)):
                return parent.keepsFocusOnTab
            default:
                return false
            }
            return true
        }
    }
}

/// Takes the keyboard focus when it appears in a window (unless `focusesOnAppear` says no), and
/// tells `onFocusChange` when the cursor comes and goes.
private final class AutoFocusSearchField: NSSearchField {
    var focusesOnAppear: () -> Bool = { true }
    var onFocusChange: ((Bool) -> Void)?
    private var reportedFocus = false
    private var firstResponder: NSKeyValueObservation?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observeFocus()
        guard let window else { return }
        Task { @MainActor [weak self] in
            guard let self, self.window === window, self.focusesOnAppear() else { return }
            window.makeFirstResponder(self)
        }
    }

    /// Follows the window instead of the field's own callbacks: a field taken out of its window,
    /// or whose window stops being key, gets none.
    private func observeFocus() {
        firstResponder = nil
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        guard onFocusChange != nil, let window else {
            report(false)
            return
        }
        firstResponder = window.observe(\.firstResponder) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.reportFocus() }
        }
        center.addObserver(self, selector: #selector(windowBecameKey), name: NSWindow.didBecomeKeyNotification, object: window)
        center.addObserver(self, selector: #selector(windowResignedKey), name: NSWindow.didResignKeyNotification, object: window)
        reportFocus()
    }

    func stopReportingFocus() {
        report(false)
        onFocusChange = nil
        observeFocus()
    }

    @objc private func windowBecameKey(_ notification: Notification) { reportFocus() }
    @objc private func windowResignedKey(_ notification: Notification) { report(false) }

    private func reportFocus() {
        guard let window, window.isKeyWindow, let editor = currentEditor() else { return report(false) }
        report(window.firstResponder === editor)
    }

    private func report(_ focused: Bool) {
        guard focused != reportedFocus else { return }
        reportedFocus = focused
        onFocusChange?(focused)
    }
}
