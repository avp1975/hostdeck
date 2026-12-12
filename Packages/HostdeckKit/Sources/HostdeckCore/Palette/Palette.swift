import Foundation

/// The connection state of an open tab, as the sidebar shows it.
public enum PaletteTabState: Sendable { case connected, connecting, failed, disconnected }

/// An open tab as the search palette sees it.
public struct PaletteTab: Sendable {
    public var id: UUID
    public var server: Server
    public var title: String
    /// The folder the tab shows.
    public var folder: String
    public var state: PaletteTabState

    public init(id: UUID, server: Server, title: String, folder: String, state: PaletteTabState) {
        self.id = id
        self.server = server
        self.title = title
        self.folder = folder
        self.state = state
    }
}

/// What the search palette searches: a snapshot of the app taken once, when the palette is shown.
public struct PaletteInput: Sendable {
    public var tree: ServerTree
    /// In sidebar order.
    public var tabs: [PaletteTab]
    /// Newest first; `lastUsed` is the text shown for it.
    public var recentServers: [(server: Server, lastUsed: String)]
    /// Newest first.
    public var recentFolders: [RecentFolder]
    /// Nil when the shown tab cannot run snippets (not a connected SSH tab): no snippet group at all.
    public var snippets: [Snippet]?
    /// The title of the tab snippets run in.
    public var snippetTabTitle: String
    /// The tab snippets run in: a snippet runs only if it is still the shown tab when chosen.
    public var snippetTabID: UUID?
    public var commands: [MenuCommand]

    public init(tree: ServerTree, tabs: [PaletteTab], recentServers: [(server: Server, lastUsed: String)],
                recentFolders: [RecentFolder], snippets: [Snippet]?, snippetTabTitle: String,
                snippetTabID: UUID? = nil, commands: [MenuCommand]) {
        self.tree = tree
        self.tabs = tabs
        self.recentServers = recentServers
        self.recentFolders = recentFolders
        self.snippets = snippets
        self.snippetTabTitle = snippetTabTitle
        self.snippetTabID = snippetTabID
        self.commands = commands
    }
}

public enum PaletteAction: Equatable, Sendable {
    /// Switch to the server's tab or connect to it (with Option: always a new tab).
    case connect(Server)
    case switchToTab(UUID)
    /// Never carries a password: the app keeps the typed one for this connection only.
    case quickConnect(ServerAddress)
    case openFolder(RecentFolder)
    case runSnippet(UUID)
    case command(MenuCommand)
}

public enum PaletteSectionKind: Sendable {
    case quickConnect, openTabs, recentServers, recentFolders, servers, tabs, snippets, commands
}

public struct PaletteItem: Identifiable, Sendable {
    /// Stable across queries: the kind of row and what it stands for.
    public var id: String
    /// Nil for a row that cannot be chosen.
    public var action: PaletteAction?
    public var title: String
    /// Matched character offsets in `title`.
    public var titleRanges: [Range<Int>]
    public var detail: String
    /// Matched character offsets in `detail`.
    public var detailRanges: [Range<Int>]
    public var trailing: String
    /// The state of the tab the row stands for or switches to; nil when there is none.
    public var tabState: PaletteTabState?
    public var isMonospacedDetail: Bool

    init(id: String, action: PaletteAction?, title: String, titleRanges: [Range<Int>] = [],
         detail: String = "", detailRanges: [Range<Int>] = [], trailing: String = "",
         tabState: PaletteTabState? = nil, isMonospacedDetail: Bool = false) {
        self.id = id
        self.action = action
        self.title = title
        self.titleRanges = titleRanges
        self.detail = detail
        self.detailRanges = detailRanges
        self.trailing = trailing
        self.tabState = tabState
        self.isMonospacedDetail = isMonospacedDetail
    }
}

public struct PaletteSection: Identifiable, Sendable {
    public var kind: PaletteSectionKind
    public var title: String
    public var items: [PaletteItem]
    public var id: PaletteSectionKind { kind }
}

/// The results of the search palette: which rows to show for a query and what choosing each does.
public enum Palette {
    /// The most rows a group shows.
    public static let limits: [PaletteSectionKind: Int] = [
        .recentServers: 5, .recentFolders: 5, .servers: 8, .tabs: 5, .snippets: 5, .commands: 8,
    ]

    /// Groups in display order; a group without rows is left out.
    public static func results(for query: String, in input: PaletteInput) -> [PaletteSection] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let sections = query.isEmpty ? overview(input) : search(query, in: input)
        return sections.filter { !$0.items.isEmpty }
    }

    // MARK: Empty query

    private static func overview(_ input: PaletteInput) -> [PaletteSection] {
        let openTabs = input.tabs.enumerated().map { index, tab in
            PaletteItem(id: "tab:\(tab.id)", action: .switchToTab(tab.id), title: tab.title, detail: tab.folder,
                        trailing: index < 9 ? "⌘\(index + 1)" : "", tabState: tab.state)
        }
        let recentServers = input.recentServers
            .filter { entry in !input.tabs.contains { $0.server.sameConnection(as: entry.server) } }
            .map { entry in
                PaletteItem(id: "recent:\(entry.server.id)", action: .connect(entry.server),
                            title: entry.server.displayName, detail: address(entry.server), trailing: entry.lastUsed)
            }
        let recentFolders = input.recentFolders.compactMap { folder in
            input.tree.server(folder.serverID).map { folderItem(folder, server: $0) }
        }
        return [
            section(.openTabs, openTabs),
            section(.recentServers, recentServers),
            section(.recentFolders, recentFolders),
        ]
    }

    // MARK: Query

    private static func search(_ query: String, in input: PaletteInput) -> [PaletteSection] {
        var sections = [section(.quickConnect, quickConnectItem(query).map { [$0] } ?? [])]
        sections.append(section(.servers, servers(query, in: input)))
        sections.append(section(.tabs, ranked(tabs(query, in: input))))
        sections.append(section(.recentFolders, ranked(folders(query, in: input))))
        if let snippets = input.snippets {
            sections.append(section(.snippets, ranked(snippetItems(query, snippets, tabTitle: input.snippetTabTitle))))
        }
        sections.append(section(.commands, ranked(commands(query, input.commands))))
        return sections
    }

    /// A row for an address with a user or a scheme; one without a user cannot be chosen.
    private static func quickConnectItem(_ query: String) -> PaletteItem? {
        guard var address = ServerAddress.parse(query), address.user != nil || address.proto != nil else { return nil }
        address.password = nil
        guard let target = address.quickConnectTarget else {
            return PaletteItem(id: "quickConnect", action: nil, title: loc("Specify a user: user@host"))
        }
        return PaletteItem(id: "quickConnect", action: .quickConnect(address),
                           title: loc("Connect to \(target)"), trailing: (address.proto ?? .sftp).displayName)
    }

    private static func servers(_ query: String, in input: PaletteInput) -> [PaletteItem] {
        ServerSearch.search(query, in: input.tree).map { hit in
            let server = hit.server
            let tab = input.tabs.first { $0.server.sameConnection(as: server) }
            let trailing = if tab != nil {
                loc("Switch to Tab")
            } else if hit.path.isEmpty {
                server.proto.displayName
            } else {
                "\(hit.path.joined(separator: " ▸ ")) · \(server.proto.displayName)"
            }
            return PaletteItem(id: "server:\(server.id)", action: .connect(server), title: server.displayName,
                               titleRanges: server.name.isEmpty ? hit.addressRanges : hit.nameRanges,
                               detail: address(server), detailRanges: hit.addressRanges,
                               trailing: trailing, tabState: tab?.state)
        }
    }

    /// Tabs a server row would not switch to: quick connections, further tabs of a saved server and tabs
    /// opened before their server was edited. A server row switches to the first tab, in sidebar order,
    /// with the same connection as the saved server.
    private static func tabs(_ query: String, in input: PaletteInput) -> [Ranked] {
        var reached = Set<UUID>()
        for (server, _) in input.tree.allServers() {
            if let tab = input.tabs.first(where: { $0.server.sameConnection(as: server) }) { reached.insert(tab.id) }
        }
        return input.tabs.filter { !reached.contains($0.id) }.compactMap { tab in
            let detail = address(tab.server)
            let titleMatch = FuzzyMatch.match(query, in: tab.title)
            let addressMatch = FuzzyMatch.match(query, in: detail)
            guard let score = [titleMatch, addressMatch].compactMap({ $0?.score }).max() else { return nil }
            return Ranked(score: score, item: PaletteItem(
                id: "tab:\(tab.id)", action: .switchToTab(tab.id), title: tab.title,
                titleRanges: titleMatch?.ranges ?? [], detail: detail, detailRanges: addressMatch?.ranges ?? [],
                trailing: tab.folder, tabState: tab.state))
        }
    }

    /// A match in the folder's own name ranks above one elsewhere in the path.
    private static func folders(_ query: String, in input: PaletteInput) -> [Ranked] {
        input.recentFolders.compactMap { folder in
            guard let server = input.tree.server(folder.serverID) else { return nil }
            let whole = FuzzyMatch.match(query, in: folder.path)
            let (offset, name) = lastComponent(of: folder.path)
            let last = FuzzyMatch.match(query, in: name).map { match in
                FuzzyMatch(kind: match.kind, ranges: match.ranges.map { $0.lowerBound + offset..<$0.upperBound + offset })
            }
            let best: (score: Int, ranges: [Range<Int>])
            if let last, last.score + 50 >= whole?.score ?? 0 {
                best = (last.score + 50, last.ranges)
            } else if let whole {
                best = (whole.score, whole.ranges)
            } else {
                return nil
            }
            var item = folderItem(folder, server: server)
            item.titleRanges = best.ranges
            return Ranked(score: best.score, item: item)
        }
    }

    private static func snippetItems(_ query: String, _ snippets: [Snippet], tabTitle: String) -> [Ranked] {
        snippets.compactMap { snippet in
            let nameMatch = FuzzyMatch.match(query, in: snippet.name)
            let commandMatch = FuzzyMatch.match(query, in: snippet.command)
            guard let score = [nameMatch, commandMatch].compactMap({ $0?.score }).max() else { return nil }
            let firstLine = String(snippet.command.prefix { !$0.isNewline })
            let lineLength = firstLine.count
            let detailRanges = (commandMatch?.ranges ?? []).compactMap { range -> Range<Int>? in
                range.lowerBound < lineLength ? range.lowerBound..<min(range.upperBound, lineLength) : nil
            }
            return Ranked(score: score, item: PaletteItem(
                id: "snippet:\(snippet.id)", action: .runSnippet(snippet.id), title: snippet.name,
                titleRanges: nameMatch?.ranges ?? [], detail: firstLine, detailRanges: detailRanges,
                trailing: loc("Run in \(tabTitle)"), isMonospacedDetail: true))
        }
    }

    private static func commands(_ query: String, _ commands: [MenuCommand]) -> [Ranked] {
        commands.compactMap { command in
            guard let match = FuzzyMatch.match(query, in: command.title) else { return nil }
            let id = command.indexPath.map(String.init).joined(separator: ".")
            return Ranked(score: match.score, item: PaletteItem(
                id: "command:\(id)", action: .command(command), title: command.title,
                titleRanges: match.ranges, trailing: command.shortcut ?? ""))
        }
    }

    // MARK: Helpers

    private struct Ranked {
        var score: Int
        var item: PaletteItem
    }

    /// Best score first; equal scores keep their input order.
    private static func ranked(_ rows: [Ranked]) -> [PaletteItem] {
        rows.enumerated()
            .sorted { $0.element.score != $1.element.score ? $0.element.score > $1.element.score : $0.offset < $1.offset }
            .map(\.element.item)
    }

    private static func section(_ kind: PaletteSectionKind, _ items: [PaletteItem]) -> PaletteSection {
        PaletteSection(kind: kind, title: title(of: kind), items: Array(items.prefix(limits[kind] ?? items.count)))
    }

    private static func title(of kind: PaletteSectionKind) -> String {
        switch kind {
        case .quickConnect: loc("Quick Connect")
        case .openTabs: loc("Open Tabs")
        case .recentServers: loc("Recent Servers")
        case .recentFolders: loc("Recent Folders")
        case .servers: loc("Servers")
        case .tabs: loc("Tabs")
        case .snippets: loc("Snippets")
        case .commands: loc("Commands")
        }
    }

    private static func folderItem(_ folder: RecentFolder, server: Server) -> PaletteItem {
        PaletteItem(id: "folder:\(folder.serverID):\(folder.path)", action: .openFolder(folder),
                    title: folder.path, trailing: server.displayName)
    }

    /// `user@host`, as server search matches it.
    private static func address(_ server: Server) -> String { "\(server.user)@\(server.host)" }

    /// The last path component and its character offset; trailing slashes are not part of it.
    private static func lastComponent(of path: String) -> (offset: Int, name: String) {
        let chars = Array(path)
        var end = chars.count
        while end > 0, chars[end - 1] == "/" { end -= 1 }
        var start = end
        while start > 0, chars[start - 1] != "/" { start -= 1 }
        return (start, String(chars[start..<end]))
    }
}
