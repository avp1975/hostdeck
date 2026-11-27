import AppKit
import HostdeckCore
import SwiftUI

/// A password typed in the search field (`ftp://user:secret@host`): taken out of the field at once
/// and kept only for quick-connecting to this user and host.
private struct QuickPassword {
    let value: String
    let user: String?
    let host: String?
}

/// The servers screen: a big search field over a table of saved servers (Recent, then the group
/// tree), quick connect by an address (`user@host[:port]`, `ftps://user@host/path`), and a status
/// line with the counts and the keys.
struct ConnectView: View {
    @Environment(AppModel.self) private var model
    @State private var selection: ServersRow?
    @State private var pendingDelete: ServerNode?
    @State private var quickPassword: QuickPassword?
    /// Bumped when the day or the clock changes, so "Today" / "Yesterday" in Last used move on.
    @State private var clockChanges = 0

    private var query: String { model.connectQuery.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isSearching: Bool { !query.isEmpty }
    private var hits: [SearchHit] { ServerSearch.search(query, in: model.tree) }

    /// The address of the quick-connect line: offered when the query names a user or a scheme
    /// (a bare `host[:port]` only searches). Without a user the line only says to add one.
    private var quickAddress: ServerAddress? {
        guard let address = ServerAddress.parse(query), address.user != nil || address.proto != nil else { return nil }
        return address
    }

    /// Saved servers with a connected tab (a green dot); a tab still connecting or showing an
    /// error does not count.
    private var connectedIDs: Set<UUID> {
        Set(model.manager.sessions.filter { $0.state == .connected }.map(\.server.id))
    }

    private var content: ServersTableContent {
        _ = clockChanges
        let now = Date(), recent = model.recentServers, locale = FileTableView.Style.locale
        let lastUsed = { (id: UUID) in
            LastUsedText.text(recent.lastUsed(id), now: now, calendar: .current, locale: locale)
        }
        if isSearching {
            return .searching(hits: hits, quick: quickAddress, connected: connectedIDs, lastUsed: lastUsed)
        }
        return .browsing(
            tree: model.tree, recent: recent.recent(in: model.tree), connected: connectedIDs,
            canMove: model.canEditCatalog, lastUsed: lastUsed)
    }

    /// Every edit of the search field: a password in it is taken out at once (the field shows the
    /// address without it) and kept for quick connect.
    private func removingPassword(_ text: String) -> String {
        guard let withoutPassword = ServerAddress.removingPassword(from: text) else { return text }
        let address = ServerAddress.parse(text)
        // An empty one (`user:@host`, a `:` typed by hand) is no password.
        quickPassword = address?.password.flatMap {
            $0.isEmpty ? nil : QuickPassword(value: $0, user: address?.user, host: address?.host)
        }
        return withoutPassword
    }

    /// The kept password goes as soon as the query names another user or host (or none).
    private func dropPasswordIfTargetChanged() {
        guard let kept = quickPassword else { return }
        let address = ServerAddress.parse(query)
        if address?.user != kept.user || address?.host != kept.host { quickPassword = nil }
    }

    var body: some View {
        @Bindable var model = model
        let content = content
        VStack(spacing: 0) {
            SearchField(
                text: $model.connectQuery,
                placeholder: String(localized: "Server name, host or user@host"),
                focusRequest: model.connectFocusRequest,
                onMove: { moveSelection($0, in: content) },
                onSubmit: { option in activate(selection ?? (isSearching ? content.selectableRows.first : nil), forceNew: option) },
                sanitize: removingPassword,
                isProminent: true)
                .frame(maxWidth: 640)
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, model.canEditCatalog ? 16 : 8)
            if !model.canEditCatalog {
                Label("The server list was not loaded — editing is disabled.", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 12)
            }
            ServersTable(
                content: content, selection: $selection, model: model,
                activate: { row, forceNew in activate(row, forceNew: forceNew) },
                requestDelete: { pendingDelete = $0 })
                .overlay { emptyState }
            Divider()
            statusLine
        }
        .navigationTitle("Servers")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    model.newFolder(parent: contextFolder)
                } label: {
                    Label("New Group", systemImage: "folder.badge.plus")
                }
                .help("New Group")
                .disabled(!model.canEditCatalog)

                Button {
                    model.newServer(parent: contextFolder)
                } label: {
                    Label("New Server", systemImage: "plus")
                }
                .help("New Server")
                .disabled(!model.canEditCatalog)
            }
        }
        .onAppear { resetSelection(in: content) }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: RunLoop.main)) { _ in
            clockChanges += 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange).receive(on: RunLoop.main)) { _ in
            clockChanges += 1
        }
        .onChange(of: model.connectQuery) {
            dropPasswordIfTargetChanged()
            resetSelection(in: self.content)
        }
        .confirmationDialog(
            deleteTitle,
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { node in
            Button("Delete", role: .destructive) { delete(node) }
            Button("Cancel", role: .cancel) {}
        } message: { node in
            if case .folder = node {
                Text("Servers in the group will move up one level.")
            } else {
                Text("The saved password or passphrase will also be removed from Keychain.")
            }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if isSearching, hits.isEmpty, quickAddress == nil {
            ContentUnavailableView(
                "Nothing found", systemImage: "magnifyingglass",
                description: Text("For a quick connection enter user@host or user@host:port."))
        } else if !isSearching, model.tree.roots.isEmpty {
            ContentUnavailableView(
                "No saved servers", systemImage: "server.rack",
                description: Text("Click New Server or enter user@host for a quick connection."))
        }
    }

    /// "6 servers · 2 connected · ↩ connect · ⌥↩ new tab"
    private var statusLine: some View {
        let servers = model.tree.allServers()
        let connected = connectedIDs
        let connectedCount = servers.filter { connected.contains($0.server.id) }.count
        let parts = [
            String(localized: "\(servers.count) servers"),
            String(localized: "\(connectedCount) connected"),
            String(localized: "↩ connect"),
            String(localized: "⌥↩ new tab"),
        ]
        return Text(parts.joined(separator: " · "))
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
    }

    // MARK: Actions

    /// Return / double-click: connect to a server (an open tab is reused unless `forceNew`),
    /// open or close a group, or quick-connect. In search, Return with nothing selected takes the
    /// first row.
    private func activate(_ row: ServersRow?, forceNew: Bool) {
        switch row {
        case .quick?:
            guard var address = quickAddress, address.user != nil else { return }
            address.password = quickPassword?.value
            quickPassword = nil
            model.connectQuick(address)
        case .node(let id)?, .recent(let id)?:
            switch model.tree.node(id) {
            case .server(let server)?:
                model.connect(server, forceNew: forceNew)
            case .folder(let folder, _)?:
                model.setExpanded(folder.id, !folder.isExpanded)
            case nil:
                break
            }
        case .header?, .quickNeedsUser?, nil:
            break
        }
    }

    /// ↑/↓ in the search field move the table's selection (the focus stays in the field).
    private func moveSelection(_ delta: Int, in content: ServersTableContent) {
        let rows = content.selectableRows
        guard !rows.isEmpty else { return }
        let current = selection.flatMap { rows.firstIndex(of: $0) }
        let next = current.map { min(max($0 + delta, 0), rows.count - 1) } ?? (delta > 0 ? 0 : rows.count - 1)
        selection = rows[next]
    }

    private func resetSelection(in content: ServersTableContent) {
        if isSearching {
            selection = content.selectableRows.first
        } else if selection == .quick {
            selection = nil
        }
    }

    /// Where "New Server" / "New Group" put the new item: the selected group, or the selected
    /// server's group; the root otherwise.
    private var contextFolder: UUID? {
        guard !isSearching, let id = selection?.nodeID else { return nil }
        if model.tree.folder(id) != nil { return id }
        return model.tree.parentID(of: id)
    }

    private var deleteTitle: String {
        switch pendingDelete {
        case .folder(let folder, _)?: String(localized: "Delete the group “\(folder.name)”?")
        case .server(let server)?: String(localized: "Delete the server “\(server.displayName)”?")
        case nil: ""
        }
    }

    private func delete(_ node: ServerNode) {
        switch node {
        case .server(let server): model.deleteServer(server.id)
        case .folder(let folder, _): model.deleteFolder(folder.id)
        }
        if selection?.nodeID == node.id { selection = nil }
    }
}
