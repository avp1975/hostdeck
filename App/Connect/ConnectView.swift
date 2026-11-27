import AppKit
import HostdeckCore
import SwiftUI

/// A row of the connect list: a saved server or folder, or the quick-connect line.
enum ConnectRow: Hashable {
    case node(UUID)
    case quick
}

/// A password typed in the search field (`ftp://user:secret@host`): taken out of the field at once
/// and kept only for quick-connecting to this user and host.
private struct QuickPassword {
    let value: String
    let user: String?
    let host: String?
}

/// The servers screen: search over saved servers, the group tree, quick connect by an address
/// (`user@host[:port]`, `ftps://user@host/path`).
struct ConnectView: View {
    @Environment(AppModel.self) private var model
    @State private var selection: ConnectRow?
    @State private var pendingDelete: ServerNode?
    @State private var quickPassword: QuickPassword?

    private var query: String { model.connectQuery.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isSearching: Bool { !query.isEmpty }
    private var hits: [SearchHit] { ServerSearch.search(query, in: model.tree) }

    /// The address of the quick-connect line: offered when the query names a user or a scheme
    /// (a bare `host[:port]` only searches). Without a user the line only says to add one.
    private var quickAddress: ServerAddress? {
        guard let address = ServerAddress.parse(query), address.user != nil || address.proto != nil else { return nil }
        return address
    }

    /// The rows ↑/↓ walk through, top to bottom.
    private var navigableRows: [ConnectRow] {
        guard isSearching else { return model.tree.visibleIDs().map(ConnectRow.node) }
        return hits.map { .node($0.server.id) } + (quickAddress?.user == nil ? [] : [.quick])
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
        VStack(spacing: 0) {
            SearchField(
                text: $model.connectQuery,
                placeholder: String(localized: "Server name, host or user@host[:port]"),
                focusRequest: model.connectFocusRequest,
                onMove: moveSelection,
                onSubmit: { option in activate(selection, forceNew: option) },
                sanitize: removingPassword)
                .padding(12)
            if !model.canEditCatalog {
                Label("The server list was not loaded — editing is disabled.", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding([.horizontal, .bottom], 12)
            }
            Divider()
            ScrollViewReader { proxy in
                list
                    .onChange(of: selection) {
                        if case .node(let id)? = selection { proxy.scrollTo(id) }
                    }
            }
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
                        .labelStyle(.titleAndIcon)
                }
                .help("New Server")
                .disabled(!model.canEditCatalog)
            }
        }
        .onAppear(perform: resetSelection)
        .onChange(of: model.connectQuery) {
            dropPasswordIfTargetChanged()
            resetSelection()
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

    // MARK: List

    private var list: some View {
        let hits = isSearching ? hits : []
        let quick = isSearching ? quickAddress : nil
        return List(selection: $selection) {
            if isSearching {
                ForEach(hits, id: \.server.id) { hit in
                    SearchHitRow(hit: hit)
                        .tag(ConnectRow.node(hit.server.id))
                }
                if let quick {
                    if let user = quick.user {
                        QuickConnectRow(user: user, address: quick)
                            .tag(ConnectRow.quick)
                    } else {
                        QuickConnectNeedsUserRow()
                            .selectionDisabled()
                    }
                }
            } else {
                ForEach(model.tree.roots) { node in
                    ServerNodeRows(node: node, isTopLevel: true)
                }
            }
        }
        .contextMenu(forSelectionType: ConnectRow.self) { rows in
            menu(for: rows.first)
        } primaryAction: { rows in
            // Double-click or Return in the list; ⌥ opens a new tab even if one is open.
            activate(rows.first, forceNew: NSEvent.modifierFlags.contains(.option))
        }
        .dropDestination(for: String.self) { items, _ in
            guard model.canEditCatalog, let id = items.first.flatMap(UUID.init(uuidString:)) else { return false }
            model.moveToRoot(id)
            return true
        }
        .overlay {
            if isSearching, hits.isEmpty, quick == nil {
                ContentUnavailableView(
                    "Nothing found", systemImage: "magnifyingglass",
                    description: Text("For a quick connection enter user@host or user@host:port."))
            } else if !isSearching, model.tree.roots.isEmpty {
                ContentUnavailableView(
                    "No saved servers", systemImage: "server.rack",
                    description: Text("Click New Server or enter user@host for a quick connection."))
            }
        }
    }

    // MARK: Context menu

    @ViewBuilder
    private func menu(for row: ConnectRow?) -> some View {
        switch row {
        case .quick?:
            Button("Connect") { activate(.quick, forceNew: false) }
        case .node(let id)?:
            switch model.tree.node(id) {
            case .server(let server)?:
                serverMenu(server)
            case .folder(let folder, _)?:
                folderMenu(folder)
            case nil:
                EmptyView()
            }
        case nil:
            Button("New Server…") { model.newServer(parent: nil) }
                .disabled(!model.canEditCatalog)
            Button("New Group") { model.newFolder(parent: nil) }
                .disabled(!model.canEditCatalog)
        }
    }

    @ViewBuilder
    private func serverMenu(_ server: Server) -> some View {
        Button("Connect") { model.connect(server, forceNew: false) }
        Button("Connect in New Tab") { model.connect(server, forceNew: true) }
        Divider()
        Group {
            Button("Edit…") { model.editServer(server) }
            Button("Duplicate") { model.duplicate(server) }
            Divider()
            Button("Delete", role: .destructive) { pendingDelete = .server(server) }
        }
        .disabled(!model.canEditCatalog)
    }

    @ViewBuilder
    private func folderMenu(_ folder: Folder) -> some View {
        let servers = model.tree.servers(inFolder: folder.id)
        Button("Connect to All") { model.connectAll(servers) }
            .disabled(servers.isEmpty)
        Divider()
        Group {
            Button("New Server…") { model.newServer(parent: folder.id) }
            Button("New Group") { model.newFolder(parent: folder.id) }
            Button("Rename") { model.renameFolder(folder) }
            Divider()
            Button("Delete", role: .destructive) {
                if let node = model.tree.node(folder.id) { pendingDelete = node }
            }
        }
        .disabled(!model.canEditCatalog)
    }

    // MARK: Actions

    /// Return / double-click: connect to a server (an open tab is reused unless `forceNew`),
    /// toggle a folder, or quick-connect. In search, Return with nothing selected takes the first row.
    private func activate(_ row: ConnectRow?, forceNew: Bool) {
        switch row ?? (isSearching ? navigableRows.first : nil) {
        case .quick?:
            guard var address = quickAddress, address.user != nil else { return }
            address.password = quickPassword?.value
            quickPassword = nil
            model.connectQuick(address)
        case .node(let id)?:
            switch model.tree.node(id) {
            case .server(let server)?:
                model.connect(server, forceNew: forceNew)
            case .folder(let folder, _)?:
                model.setExpanded(folder.id, !folder.isExpanded)
            case nil:
                break
            }
        case nil:
            break
        }
    }

    private func moveSelection(_ delta: Int) {
        let rows = navigableRows
        guard !rows.isEmpty else { return }
        let current = selection.flatMap { rows.firstIndex(of: $0) }
        let next = current.map { min(max($0 + delta, 0), rows.count - 1) } ?? (delta > 0 ? 0 : rows.count - 1)
        selection = rows[next]
    }

    private func resetSelection() {
        if isSearching {
            selection = navigableRows.first
        } else if selection == .quick {
            selection = nil
        }
    }

    /// Where "New Server" / "New Group" put the new item: the selected folder, or the
    /// selected server's folder; the root otherwise.
    private var contextFolder: UUID? {
        guard !isSearching, case .node(let id)? = selection else { return nil }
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
        if selection == .node(node.id) { selection = nil }
    }
}
