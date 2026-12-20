import HostdeckCore
import SwiftUI

/// A connection attempt failed: the reason and "Retry" / "Edit Server…".
struct SessionErrorView: View {
    let session: Session
    let error: RemoteError
    @Environment(AppModel.self) private var model

    var body: some View {
        ContentUnavailableView {
            Label("Could not connect", systemImage: "exclamationmark.triangle")
        } description: {
            Text(error.userMessage)
                .textSelection(.enabled)
        } actions: {
            HStack {
                Button("Edit Server…") { model.editServer(from: session) }
                    .disabled(!model.canEditCatalog)
                Button("Retry") { model.reconnect(session) }
                    .keyboardShortcut(.defaultAction)
            }
            // Otherwise the buttons get equal widths and the longer title is cut.
            .fixedSize()
        }
    }
}
