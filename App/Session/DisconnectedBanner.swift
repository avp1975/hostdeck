import HostdeckCore
import SwiftUI

/// Above the files while the connection is down: "Connection lost" + "Reconnect",
/// or a spinner while a reconnect (automatic or manual) is running.
struct DisconnectedBanner: View {
    let session: Session
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 8) {
            if session.state == .connecting {
                ProgressView()
                    .controlSize(.small)
                Text("Reconnecting…")
                Spacer()
            } else {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow)
                Text("Connection lost")
                Spacer()
                Button("Reconnect") { model.reconnect(session) }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }
}
