import HostdeckCore
import SwiftUI

/// "The file on the server changed after it was opened." for a file open in another app (queued in the
/// main window). The safe answer is the default: ↩ and Esc are "Cancel"; "Overwrite" has
/// no key.
struct ServerChangedPrompt: View {
    let question: ServerChangeQuestion
    let server: Server
    let queued: Int
    let onAnswer: (Bool) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 36))
                .foregroundStyle(.yellow)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 10) {
                Text(ServerChangeText.title)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                FileAndServerCaption(name: question.name, server: server)
                Text(question.details)
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
                QueuedNote(count: queued)
                HStack {
                    Button("Overwrite") { onAnswer(true) }
                    Spacer()
                    Button("Cancel") { onAnswer(false) }
                        .keyboardShortcut(.defaultAction)
                }
                .padding(.top, 6)
            }
        }
        .padding(20)
        .frame(width: 520)
        .background { EscapeButton { onAnswer(false) } }
    }
}

/// "Changes to “name” have not been uploaded yet" before a tab with that file open in another
/// app closes (or the app quits). ↩ is "Upload and Close", Esc "Cancel". Without a
/// connection "Upload and Close" is off, the text says why, and ↩ and Esc are "Cancel".
struct UnuploadedEditsPrompt: View {
    let name: String
    let server: Server
    let connected: Bool
    let queued: Int
    let onAnswer: (PromptCenter.UnuploadedEditsChoice) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: "arrow.up.doc")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 10) {
                Text("Changes to “\(name)” have not been uploaded yet")
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                FileAndServerCaption(name: nil, server: server)
                Text("The file is open in an external editor. If you close without uploading, the edits saved there will not reach the server.")
                    .fixedSize(horizontal: false, vertical: true)
                if !connected {
                    Text("There is no connection to the server, so it cannot be uploaded now. Cancel and wait for the reconnection: the edits will be uploaded automatically.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                QueuedNote(count: queued)
                HStack {
                    Button("Close Without Uploading") { onAnswer(.discard) }
                    Spacer()
                    if connected {
                        Button("Cancel") { onAnswer(.cancel) }
                            .keyboardShortcut(.cancelAction)
                        Button("Upload and Close") { onAnswer(.upload) }
                            .keyboardShortcut(.defaultAction)
                    } else {
                        Button("Upload and Close") { onAnswer(.upload) }
                            .disabled(true)
                        Button("Cancel") { onAnswer(.cancel) }
                            .keyboardShortcut(.defaultAction)
                    }
                }
                .padding(.top, 6)
            }
        }
        .padding(20)
        .frame(width: 520)
        .background {
            if !connected { EscapeButton { onAnswer(.cancel) } }
        }
    }
}

/// "name" on "server" — address: the question may come from a tab that is not shown.
private struct FileAndServerCaption: View {
    let name: String?
    let server: Server

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let name {
                Text("“\(name)”")
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
            Text("“\(server.displayName)” — \(server.address)")
                .font(.caption)
        }
        .foregroundStyle(.secondary)
    }
}

private struct QueuedNote: View {
    let count: Int

    var body: some View {
        if count > 0 {
            Text("More requests in the queue: \(count)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// A button can carry one key: this invisible one gives Esc to an action whose button already
/// has ↩.
private struct EscapeButton: View {
    let action: () -> Void

    var body: some View {
        Button("", action: action)
            .keyboardShortcut(.cancelAction)
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
    }
}
