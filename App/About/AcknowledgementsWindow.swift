import AppKit
import SwiftUI

/// The "Acknowledgements" window: `THIRD_PARTY_NOTICES.md` from the app bundle as read-only text.
struct AcknowledgementsWindow: View {
    static let windowID = "acknowledgements"

    var body: some View {
        NoticesTextView(text: Self.notices)
            .frame(minWidth: 480, minHeight: 320)
    }

    private static let notices: String = {
        guard let url = Bundle.main.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "md"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return String(localized: "The list of acknowledgements is missing from the app.")
        }
        return text
    }()
}

private struct NoticesTextView: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        guard let textView = scrollView.documentView as? NSTextView else { return scrollView }
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        textView.textContainerInset = NSSize(width: 12, height: 12)
        textView.string = text
        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {}
}
