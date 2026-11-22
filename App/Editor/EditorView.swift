import HostdeckCore
import HostdeckEditor
import SwiftUI

/// The built-in editor: the text with highlighting and line numbers, editable up to
/// 5 MB; a larger text is shown read-only under a banner. The status line names the language,
/// the encoding and the line breaks that saving keeps.
struct EditorView: View {
    @Bindable var file: RemoteTextFile
    let language: Language?
    /// "Open With…" on the read-only banner; nil hides the button.
    let openWith: (@MainActor () -> Void)?
    let onTextView: @MainActor (CodeTextView) -> Void
    let onDirtyChange: @MainActor (Bool) -> Void

    private var isEditable: Bool { file.access == .editable }

    var body: some View {
        VStack(spacing: 0) {
            if !isEditable {
                readOnlyBanner
                Divider()
            }
            CodeEditor(text: $file.text, language: language, isEditable: isEditable, onTextView: onTextView)
            Divider()
            statusLine
        }
        .onChange(of: file.isDirty, initial: true) { _, dirty in onDirtyChange(dirty) }
    }

    private var readOnlyBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock")
                .foregroundStyle(.secondary)
            Text("The file is larger than 5 MB — view only. Open it in an external editor to edit.")
                .lineLimit(2)
            Spacer(minLength: 8)
            if let openWith {
                Button("Open With…", action: openWith)
            }
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private var statusLine: some View {
        HStack(spacing: 12) {
            Text(language?.name ?? String(localized: "Plain Text"))
            Spacer()
            if file.isSaving {
                ProgressView().controlSize(.mini)
                Text("Saving…")
            }
            if let document = file.document {
                Text(document.hasBOM ? String(localized: "\(document.encoding.displayName) with BOM") : document.encoding.displayName)
                Text(Self.lineBreaks(document.lineEnding))
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }

    private static func lineBreaks(_ ending: LineEnding) -> String {
        switch ending {
        case .lf: "LF"
        case .crlf: "CRLF"
        case .cr: "CR"
        case .mixed: String(localized: "Mixed line endings")
        }
    }
}
