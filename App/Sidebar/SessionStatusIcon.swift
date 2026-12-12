import HostdeckCore
import SwiftUI

/// Green dot = connected, pulsing grey dot = connecting, yellow ⚠ = lost or failed.
/// Also used by the search palette's tab rows.
struct SessionStatusIcon: View {
    let state: PaletteTabState

    init(state: PaletteTabState) {
        self.state = state
    }

    init(state: Session.State) {
        self.state = PaletteTabState(state)
    }

    var body: some View {
        Group {
            switch state {
            case .connected:
                Image(systemName: "circle.fill")
                    .font(.system(size: 8))
                    .foregroundStyle(.green)
                    .accessibilityLabel("Connected")
            case .connecting:
                Image(systemName: "circle.fill")
                    .font(.system(size: 8))
                    .foregroundStyle(.gray)
                    .symbolEffect(.pulse)
                    .accessibilityLabel("Connecting")
            case .disconnected:
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow)
                    .accessibilityLabel("Connection lost")
            case .failed:
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow)
                    .accessibilityLabel("Connection failed")
            }
        }
        .frame(width: 14)
    }
}
