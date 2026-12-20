import HostdeckCore
import SwiftUI

/// What a connecting tab says: `usual`, or that the server has yet to confirm the sign-in, which
/// may mean a request on the person's phone. Most servers answer at once, so the change waits half
/// a second and does not flash by; the way back is immediate.
struct SignInProgressText: View {
    let session: Session
    let usual: Text
    @State private var isLong = false

    var body: some View {
        let waiting = session.isAwaitingConfirmation
        Group {
            if waiting && isLong {
                Text("Waiting for the server to confirm the sign-in…")
            } else {
                usual
            }
        }
        .task(id: waiting) {
            isLong = false
            guard waiting, (try? await Task.sleep(for: .milliseconds(500))) != nil else { return }
            isLong = true
        }
    }
}
