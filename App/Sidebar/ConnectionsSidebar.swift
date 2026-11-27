import SwiftUI

/// "Connections": only open sessions (they are the tabs); "＋ Connect… ⌘T" is pinned below them.
struct ConnectionsSidebar: View {
    @Environment(AppModel.self) private var model
    /// Height of the Connect row's content; follows the sidebar icon size (System Settings ▸
    /// Appearance), which sets the size of the row's text and symbol.
    @State private var contentHeight: CGFloat = 17
    /// The sidebar list's own margins and the row's padding around its content.
    private static let listPadding: CGFloat = 26

    var body: some View {
        VStack(spacing: 0) {
            sessionList
            connectRow
        }
    }

    private var sessionList: some View {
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
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { contentHeight = $0 }
            .tag(AppModel.SidebarItem.connect)
        }
        .listStyle(.sidebar)
        .scrollDisabled(true)
        .scrollContentBackground(.hidden)
        .frame(height: contentHeight + Self.listPadding)
        .accessibilityLabel(Text("Connect"))
    }

    private var connectSelection: Binding<AppModel.SidebarItem?> {
        Binding(
            get: { model.shownSession == nil ? .connect : nil },
            set: { if $0 == .connect { model.showConnect() } })
    }
}
