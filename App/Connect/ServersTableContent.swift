import Foundation
import HostdeckCore

/// A row of the servers table. The same server can be shown twice (in Recent and in its group),
/// so the section is part of the identity.
enum ServersRow: Hashable {
    enum Section: Hashable {
        case recent, all
    }

    case header(Section)
    /// A server in the Recent section.
    case recent(UUID)
    /// A server or group of the tree, or a search result.
    case node(UUID)
    /// "Quick Connect" to the address typed in the search field.
    case quick
    /// The typed address has a scheme but no user.
    case quickNeedsUser

    /// The saved server or group the row stands for.
    var nodeID: UUID? {
        switch self {
        case .recent(let id), .node(let id): id
        case .header, .quick, .quickNeedsUser: nil
        }
    }

    var isSelectable: Bool {
        switch self {
        case .recent, .node, .quick: true
        case .header, .quickNeedsUser: false
        }
    }
}

/// What the servers table shows: the Recent section and the group tree, or the search results.
/// Built from the model by the connect screen; the table reloads only when `items` change.
struct ServersTableContent: Equatable {
    struct Item: Equatable {
        enum Kind: Equatable {
            case header(String)
            /// `path`: the group path of a search result ("Clients ▸ Shop"), nil in the tree.
            case server(Server, path: String?, isConnected: Bool, lastUsed: String)
            /// `servers`: how many servers the group holds, its subgroups included.
            case folder(Folder, servers: Int)
            case quick(address: String, proto: String, help: String)
            case quickNeedsUser
        }

        var row: ServersRow
        var kind: Kind
        var children: [Item] = []

        static func == (a: Item, b: Item) -> Bool {
            a.row == b.row && a.kind.ignoringExpansion == b.kind.ignoringExpansion && a.children == b.children
        }
    }

    var items: [Item] = []
    /// Groups shown expanded. Kept apart from `items` so expanding a group never reloads the table.
    var expanded: Set<UUID> = []
    /// Servers and groups can be dragged into groups and to the root (the tree, not search results).
    var allowsMoving = false

    /// Rows ↑/↓ in the search field walk through, top to bottom (children of collapsed groups skipped).
    var selectableRows: [ServersRow] {
        var result: [ServersRow] = []
        func walk(_ items: [Item]) {
            for item in items {
                if item.row.isSelectable { result.append(item.row) }
                if case .folder(let folder, _) = item.kind, expanded.contains(folder.id) { walk(item.children) }
            }
        }
        walk(items)
        return result
    }

    /// Without a query: up to five recently used servers, then the tree. The two section headers
    /// are shown only together with the Recent section.
    static func browsing(
        tree: ServerTree, recent: [Server], connected: Set<UUID>, canMove: Bool,
        lastUsed: (UUID) -> String
    ) -> ServersTableContent {
        func server(_ server: Server, row: ServersRow) -> Item {
            Item(row: row, kind: .server(
                server, path: nil, isConnected: connected.contains(server.id), lastUsed: lastUsed(server.id)))
        }
        var expanded: Set<UUID> = []
        func item(_ node: ServerNode) -> Item {
            switch node {
            case .server(let s):
                return server(s, row: .node(s.id))
            case .folder(let folder, let children):
                if folder.isExpanded { expanded.insert(folder.id) }
                return Item(
                    row: .node(folder.id), kind: .folder(folder, servers: serverCount(children)),
                    children: children.map(item))
            }
        }
        var items: [Item] = []
        if !recent.isEmpty {
            items.append(Item(row: .header(.recent), kind: .header(String(localized: "Recent"))))
            items += recent.map { server($0, row: .recent($0.id)) }
            items.append(Item(row: .header(.all), kind: .header(String(localized: "All Servers"))))
        }
        items += tree.roots.map(item)
        return ServersTableContent(items: items, expanded: expanded, allowsMoving: canMove)
    }

    /// With a query: the matching servers (with their group path) and the quick-connect row.
    static func searching(
        hits: [SearchHit], quick: ServerAddress?, connected: Set<UUID>, lastUsed: (UUID) -> String
    ) -> ServersTableContent {
        var items = hits.map { hit in
            Item(row: .node(hit.server.id), kind: .server(
                hit.server, path: hit.path.isEmpty ? nil : hit.path.joined(separator: " ▸ "),
                isConnected: connected.contains(hit.server.id), lastUsed: lastUsed(hit.server.id)))
        }
        if let quick {
            if let user = quick.user {
                let proto = quick.proto ?? .sftp
                let host = quick.host.contains(":") ? "[\(quick.host)]" : quick.host
                let port = String(quick.port ?? proto.defaultPort)
                items.append(Item(row: .quick, kind: .quick(
                    address: "\(user)@\(host):\(port)", proto: proto.displayName,
                    help: String(localized: "Connect to \(user)@\(host):\(port) (\(proto.displayName))"))))
            } else {
                items.append(Item(row: .quickNeedsUser, kind: .quickNeedsUser))
            }
        }
        return ServersTableContent(items: items)
    }

    private static func serverCount(_ nodes: [ServerNode]) -> Int {
        nodes.reduce(0) { count, node in
            switch node {
            case .server: count + 1
            case .folder(_, let children): count + serverCount(children)
            }
        }
    }
}

private extension ServersTableContent.Item.Kind {
    /// The same kind with a group's expansion left out (see `ServersTableContent.expanded`).
    var ignoringExpansion: Self {
        guard case .folder(var folder, let servers) = self else { return self }
        folder.isExpanded = false
        return .folder(folder, servers: servers)
    }
}
