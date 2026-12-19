import SwiftUI

/// "Servers" (the saved servers' screen) first, then "Connections": the open sessions, which are
/// the tabs (no section while there are none).
struct ConnectionsSidebar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        List(selection: $model.sidebarSelection) {
            Label("Servers", systemImage: "server.rack")
                .badge(model.tree.allServers().count)
                .tag(AppModel.SidebarItem.connect)
            if !model.manager.sessions.isEmpty {
                Section("Connections") {
                    ForEach(model.manager.sessions) { session in
                        SessionRow(session: session)
                            .tag(AppModel.SidebarItem.session(session.id))
                    }
                    .onMove { model.manager.move(from: $0, to: $1) }
                }
            }
        }
        .listStyle(.sidebar)
    }
}
