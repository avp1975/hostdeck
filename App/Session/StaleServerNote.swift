import HostdeckCore
import SwiftUI

/// Above a tab whose saved server was edited or deleted after the tab was opened. Such a tab
/// keeps working, but never reconnects with the old data.
struct StaleServerNote: View {
    let session: Session
    let freshness: AppModel.ServerFreshness
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
            switch freshness {
            case .edited:
                Text("The server was edited — reconnect")
                Spacer()
                Button("Reconnect") { model.reconnect(session) }
            case .deleted:
                Text("The server was removed from the list — the tab works until it is closed")
                Spacer()
            case .current:
                EmptyView()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }
}
