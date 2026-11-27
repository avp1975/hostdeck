import SwiftUI

/// "Connections": only open sessions (they are the tabs); "＋ Connect… ⌘T" is pinned below them.
struct ConnectionsSidebar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        List(selection: sessionSelection) {
            Section("Connections") {
                ForEach(model.manager.sessions) { session in
                    SessionRow(session: session)
                        .tag(AppModel.SidebarItem.session(session.id))
                }
                .onMove { model.manager.move(from: $0, to: $1) }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) { connectRow }
    }

    /// Only a session can be selected in the list; the Connect row has its own one-row list.
    private var sessionSelection: Binding<AppModel.SidebarItem?> {
        Binding(
            get: {
                if case .session? = model.sidebarSelection { return model.sidebarSelection }
                return nil
            },
            set: { model.sidebarSelection = $0 })
    }

    /// A one-row sidebar list gives the system selection look while the servers screen is shown.
    private var connectRow: some View {
        List(selection: connectSelection) {
            HStack {
                Label("Connect…", systemImage: "plus")
                Spacer(minLength: 4)
                Text("⌘T")
                    .foregroundStyle(.secondary)
            }
            .tag(AppModel.SidebarItem.connect)
        }
        .listStyle(.sidebar)
        .scrollDisabled(true)
        .frame(height: 52)
    }

    private var connectSelection: Binding<AppModel.SidebarItem?> {
        Binding(
            get: { model.showingConnect ? .connect : nil },
            set: { if $0 == .connect { model.showConnect() } })
    }
}
