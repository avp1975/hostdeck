import HostdeckCore
import SwiftUI

/// Above the files while the connection is down: "Connection lost" + "Reconnect",
/// or a spinner while a reconnect (automatic or manual) is running. When signing in needs the
/// person's answer, nothing reconnects by itself, and the banner says why.
struct DisconnectedBanner: View {
    let session: Session
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(alignment: session.state == .connecting ? .top : .center, spacing: 8) {
            if session.state == .connecting {
                ProgressView()
                    .controlSize(.small)
                SignInProgressText(session: session, usual: Text("Reconnecting…"), isCompact: true)
                Spacer()
            } else {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow)
                Group {
                    if session.reconnectNeedsAnswer {
                        Text("Connection lost. Signing in needs your answer.")
                    } else {
                        Text("Connection lost")
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Reconnect") { model.reconnect(session) }
                    .fixedSize()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }
}
