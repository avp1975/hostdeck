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
    var onMove: (Int) -> Void = { _ in }
    var onSubmit: (_ option: Bool) -> Void = { _ in }
    var onCancel: (() -> Void)?
    /// Applied to every edit before it reaches `text`; when it changes the text, the field shows
    /// the result at once (e.g. a password taken out of a pasted address), without waiting for a
    /// SwiftUI update that may never come when `text` ends up unchanged.
    var sanitize: (String) -> String = { $0 }
    /// A taller field with larger text (the servers screen's search); nil = the standard large field.
    var height: CGFloat?

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSSearchField {
        let field = AutoFocusSearchField()
        field.placeholderString = placeholder
        field.controlSize = .large
        field.font = .systemFont(ofSize: height == nil ? NSFont.systemFontSize(for: .large) : 17)
        field.height = height
        field.delegate = context.coordinator
        field.stringValue = text
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        if context.coordinator.focusRequest != focusRequest {
            context.coordinator.focusRequest = focusRequest
            Task { @MainActor in field.window?.makeFirstResponder(field) }
        }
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
            default:
                return false
            }
            return true
        }
    }
}

/// Takes the keyboard focus when it appears in a window.
private final class AutoFocusSearchField: NSSearchField {
    /// Overrides the control's own height; the bezel stretches and the text stays centred.
    var height: CGFloat? {
        didSet { invalidateIntrinsicContentSize() }
    }

    override var intrinsicContentSize: NSSize {
        var size = super.intrinsicContentSize
        if let height { size.height = height }
        return size
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        Task { @MainActor [weak self] in
            guard let self, self.window === window else { return }
            window.makeFirstResponder(self)
        }
    }
}
