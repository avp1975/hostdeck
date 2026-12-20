import HostdeckCore
import SwiftUI

/// The content area for one tab: connecting, the error screen, or the files with a banner
/// while the connection is lost or being restored, and a note if the saved server changed.
/// The files share the area with the terminal panel (`TerminalSplitView`).
struct SessionView: View {
    let session: Session
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            let freshness = model.freshness(of: session)
            if !isCurrent(freshness) {
                StaleServerNote(session: session, freshness: freshness)
                Divider()
            }
            if let notice = session.startFolderNotice {
                StartFolderNote(session: session, text: notice)
                Divider()
            }
            switch session.state {
            case .failed(let error):
                SessionErrorView(session: session, error: error)
            case .connecting where session.path.isEmpty:
                ProgressView {
                    SignInProgressText(session: session, usual: Text("Connecting to \(session.server.address)…"))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .connecting, .connected, .disconnected:
                if session.state != .connected {
                    DisconnectedBanner(session: session)
                    Divider()
                }
                TerminalSplitView(session: session)
            }
        }
        .overlay(alignment: .bottom) {
            if let hint = model.hint {
                TransientHint(text: hint, systemImage: model.hintSystemImage)
                    .padding(.bottom, 16)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.hint)
        // Only while this tab is shown (the view is per tab): a quiet automatic reconnect.
        .onChange(of: session.connectionRestoredCount) { model.showConnectionRestored() }
        .navigationTitle(session.server.displayName)
        .navigationSubtitle(session.server.address)
    }

    private func isCurrent(_ freshness: AppModel.ServerFreshness) -> Bool {
        if case .current = freshness { true } else { false }
    }
}

/// A short message over the bottom of the tab ("The cd command was copied…"); it does not
/// take focus or clicks and goes away by itself.
struct TransientHint: View {
    let text: String
    var systemImage = "doc.on.clipboard"

    var body: some View {
        Label(text, systemImage: systemImage)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.separator))
            .shadow(radius: 4, y: 1)
            .allowsHitTesting(false)
    }
}
