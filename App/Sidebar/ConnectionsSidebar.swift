import SwiftUI

/// "Connections": only open sessions (they are the tabs), then "＋ Connect… ⌘T".
struct ConnectionsSidebar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        List(selection: $model.sidebarSelection) {
            Section("Connections") {
                ForEach(model.manager.sessions) { session in
                    SessionRow(session: session)
                        .tag(AppModel.SidebarItem.session(session.id))
                }
                .onMove { model.manager.move(from: $0, to: $1) }

                HStack {
                    Label("Connect…", systemImage: "plus")
                    Spacer(minLength: 4)
                    Text("⌘T")
                        .foregroundStyle(.secondary)
                }
                .tag(AppModel.SidebarItem.connect)
            }
        }
        .listStyle(.sidebar)
    }
}
