import HostdeckCore
import SwiftUI

/// Above the files when the server's "Start folder" could not be opened and home is shown
/// instead. Non-blocking; the user closes it with ✕.
struct StartFolderNote: View {
    let session: Session
    let text: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
            Text(text)
                .lineLimit(2)
                .truncationMode(.middle)
            Spacer()
            Button {
                session.dismissStartFolderNotice()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .help("Dismiss")
            .accessibilityLabel("Dismiss message")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }
}
