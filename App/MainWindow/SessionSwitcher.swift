import HostdeckCore
import SwiftUI

/// ⌘J: jump to an open connection by name; works with the sidebar hidden.
struct SessionSwitcher: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @State private var selection: UUID?

    private var matches: [Session] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return model.manager.sessions }
        return model.manager.sessions.filter {
            $0.server.displayName.localizedCaseInsensitiveContains(q)
                || $0.server.address.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            SearchField(
                text: $query, placeholder: String(localized: "Go to Connection"),
                onMove: moveSelection, onSubmit: { _ in pick(selection) }, onCancel: close)
                .padding(12)
            Divider()
            List(matches, selection: $selection) { session in
                HStack {
                    SessionStatusIcon(state: session.state)
                    Text(session.server.displayName)
                    Spacer()
                    Text(session.server.address)
                        .foregroundStyle(.secondary)
                }
                .tag(session.id)
            }
            .contextMenu(forSelectionType: UUID.self, menu: { _ in }, primaryAction: { ids in pick(ids.first) })
            .overlay {
                if matches.isEmpty {
                    Text(model.manager.sessions.isEmpty ? String(localized: "No open connections") : String(localized: "Nothing found"))
                        .foregroundStyle(.secondary)
                }
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel", action: close)
                    .keyboardShortcut(.cancelAction)
                Button("Go") { pick(selection) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selection == nil)
            }
            .padding(12)
        }
        .frame(width: 420, height: 320)
        .onAppear { selection = model.shownSession?.id ?? matches.first?.id }
        .onChange(of: query) { selection = matches.first?.id }
    }

    private func moveSelection(_ delta: Int) {
        let ids = matches.map(\.id)
        guard !ids.isEmpty else { return }
        let current = selection.flatMap { ids.firstIndex(of: $0) }
        let next = current.map { min(max($0 + delta, 0), ids.count - 1) } ?? 0
        selection = ids[next]
    }

    private func pick(_ id: UUID?) {
        guard let id else { return }
        model.select(id)
        close()
    }

    private func close() {
        model.sheet = nil
    }
}
