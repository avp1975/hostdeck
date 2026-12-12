import Foundation
import Testing
@testable import HostdeckCore

@Suite(.english) struct PaletteTests {
    private func tree(_ servers: [Server], inFolder folder: String? = nil) -> ServerTree {
        var t = ServerTree()
        let parent = folder.map { t.addFolder(name: $0, parent: nil) }
        for server in servers { t.addServer(server, parent: parent) }
        return t
    }

    private func tab(_ server: Server, title: String? = nil, folder: String = "/home",
                     state: PaletteTabState = .connected) -> PaletteTab {
        PaletteTab(id: UUID(), server: server, title: title ?? server.displayName, folder: folder, state: state)
    }

    private func input(tree: ServerTree = ServerTree(), tabs: [PaletteTab] = [],
                       recentServers: [(server: Server, lastUsed: String)] = [],
                       recentFolders: [RecentFolder] = [], snippets: [Snippet]? = nil,
                       snippetTabTitle: String = "", commands: [MenuCommand] = []) -> PaletteInput {
        PaletteInput(tree: tree, tabs: tabs, recentServers: recentServers, recentFolders: recentFolders,
                     snippets: snippets, snippetTabTitle: snippetTabTitle, commands: commands)
    }

    private func section(_ kind: PaletteSectionKind, _ sections: [PaletteSection]) -> PaletteSection? {
        sections.first { $0.kind == kind }
    }

    @Test func emptyQuerySections() throws {
        let api = Server(name: "api-prod", host: "10.0.0.1", user: "deploy")
        let db = Server(name: "db", host: "10.0.0.2", user: "root")
        let web = Server(name: "web", host: "10.0.0.3", user: "www")
        let nas = Server(name: "nas", host: "10.0.0.4", user: "me")
        let t = tree([api, db, web, nas])
        let tabs = [tab(api, folder: "/srv/app"), tab(db, folder: "/var/lib")]
        let folders = [RecentFolder(serverID: web.id, path: "/var/www", time: Date()),
                       RecentFolder(serverID: nas.id, path: "/volume1", time: Date())]
        let sections = Palette.results(for: "", in: input(
            tree: t, tabs: tabs,
            recentServers: [(api, "Today, 2:02 PM"), (web, "Yesterday"), (nas, "Nov 12")],
            recentFolders: folders))
        #expect(sections.map(\.kind) == [.openTabs, .recentServers, .recentFolders])
        #expect(sections.map(\.title) == ["Open Tabs", "Recent Servers", "Recent Folders"])

        let open = try #require(section(.openTabs, sections))
        #expect(open.items.map(\.title) == ["api-prod", "db"])
        #expect(open.items.map(\.detail) == ["/srv/app", "/var/lib"])
        #expect(open.items.map(\.trailing) == ["⌘1", "⌘2"])
        #expect(open.items.map(\.tabState) == [.connected, .connected])
        #expect(open.items.map(\.action) == tabs.map { .switchToTab($0.id) })

        let recent = try #require(section(.recentServers, sections))
        #expect(recent.items.map(\.title) == ["web", "nas"])
        #expect(recent.items.map(\.trailing) == ["Yesterday", "Nov 12"])
        #expect(recent.items.map(\.action) == [.connect(web), .connect(nas)])

        let recentFolders = try #require(section(.recentFolders, sections))
        #expect(recentFolders.items.map(\.title) == ["/var/www", "/volume1"])
        #expect(recentFolders.items.map(\.detail) == ["", ""])
        #expect(recentFolders.items.map(\.trailing) == ["web", "nas"])
        #expect(recentFolders.items.map(\.action) == folders.map { .openFolder($0) })
    }

    @Test func tabShortcutsStopAfterNine() throws {
        let server = Server(name: "s", host: "h", user: "u")
        let tabs = (0..<11).map { _ in tab(server) }
        let open = try #require(section(.openTabs, Palette.results(for: " ", in: input(tabs: tabs))))
        #expect(open.items.count == 11)
        #expect(open.items.map(\.trailing) == (1...9).map { "⌘\($0)" } + ["", ""])
    }

    @Test func emptyEverythingGivesNoSections() {
        #expect(Palette.results(for: "", in: input()).isEmpty)
        #expect(Palette.results(for: "anything", in: input()).isEmpty)
    }

    @Test func quickConnectStripsPassword() throws {
        let t = tree([Server(name: "deploy-box", host: "203.0.113.10", user: "deploy")])
        let sections = Palette.results(for: "deploy:s3cret@203.0.113.10", in: input(tree: t))
        #expect(sections.first?.kind == .quickConnect)
        let item = try #require(sections.first).items[0]
        guard case .quickConnect(let address)? = item.action else {
            Issue.record("not a quick connect action")
            return
        }
        #expect(address.password == nil)
        #expect(address.user == "deploy")
        #expect(address.host == "203.0.113.10")
        #expect(item.title == "Connect to deploy@203.0.113.10:22")
        for item in sections.flatMap(\.items) {
            #expect(![item.title, item.detail, item.trailing].contains { $0.contains("s3cret") })
        }
        #expect(!String(describing: sections).contains("s3cret"))
    }

    @Test func quickConnectBracketsIPv6AndDefaultsPortByProtocol() {
        let ipv6 = Palette.results(for: "root@[2001:db8::1]", in: input())
        #expect(ipv6.first?.items.first?.title == "Connect to root@[2001:db8::1]:22")
        let ftp = Palette.results(for: "ftp://anon@files.example.com", in: input())
        #expect(ftp.first?.items.first?.title == "Connect to anon@files.example.com:21")
        let port = Palette.results(for: "admin@nas:2222", in: input())
        #expect(port.first?.items.first?.title == "Connect to admin@nas:2222")
    }

    @Test func schemeWithoutUserNeedsUser() {
        let sections = Palette.results(for: "ftp://example.com", in: input())
        #expect(sections.first?.kind == .quickConnect)
        #expect(sections.first?.items.count == 1)
        #expect(sections.first?.items.first?.action == nil)
        #expect(sections.first?.items.first?.title == "Specify a user: user@host")
    }

    @Test func bareHostOnlySearches() {
        let t = tree([Server(name: "files", host: "files.example.com", user: "alice")])
        let sections = Palette.results(for: "example", in: input(tree: t))
        #expect(!sections.map(\.kind).contains(.quickConnect))
        #expect(sections.map(\.kind) == [.servers])
    }

    @Test func serverRowShowsGroupPathAndProtocol() throws {
        let server = Server(name: "shop", proto: .ftps, host: "shop.example.com", port: 21, user: "deploy")
        var t = ServerTree()
        let clients = t.addFolder(name: "Clients", parent: nil)
        let eu = t.addFolder(name: "EU", parent: clients)
        t.addServer(server, parent: eu)
        t.addServer(Server(name: "shop-root", host: "root.example.com", user: "root"), parent: nil)
        let servers = try #require(section(.servers, Palette.results(for: "shop", in: input(tree: t))))
        #expect(servers.items.map(\.title) == ["shop", "shop-root"])
        #expect(servers.items.map(\.detail) == ["deploy@shop.example.com", "root@root.example.com"])
        #expect(servers.items.map(\.trailing) == ["Clients ▸ EU · FTPS", "SFTP"])
        #expect(servers.items[0].titleRanges == [0..<4])
        #expect(servers.items[0].detailRanges == [7..<11])
        #expect(servers.items[0].action == .connect(server))
        #expect(servers.items[0].tabState == nil)
    }

    @Test func serverWithTabSwitches() throws {
        let api = Server(name: "api-prod", host: "10.0.0.1", user: "deploy")
        let sections = Palette.results(for: "api", in: input(tree: tree([api]), tabs: [tab(api)]))
        let row = try #require(section(.servers, sections)).items[0]
        #expect(row.trailing == "Switch to Tab")
        #expect(row.tabState == .connected)
        #expect(row.action == .connect(api))
        #expect(section(.tabs, sections) == nil)
    }

    @Test func secondTabAndStaleTabListedInTabs() throws {
        let api = Server(name: "api-prod", host: "10.0.0.1", user: "deploy")
        var before = api
        before.host = "10.0.0.9"
        let first = tab(api, state: .connecting)
        let second = tab(api)
        let stale = tab(before, title: "api-prod")
        let sections = Palette.results(for: "api", in: input(tree: tree([api]), tabs: [first, second, stale]))
        let row = try #require(section(.servers, sections)).items[0]
        #expect(row.trailing == "Switch to Tab")
        #expect(row.tabState == .connecting)
        let tabs = try #require(section(.tabs, sections))
        #expect(tabs.items.map(\.action) == [.switchToTab(second.id), .switchToTab(stale.id)])

        let tabIDs = sections.flatMap(\.items).compactMap { item -> UUID? in
            if case .switchToTab(let id)? = item.action { return id }
            return nil
        }
        #expect(tabIDs.count == Set(tabIDs).count)
        #expect(!tabIDs.contains(first.id))
    }

    @Test func quickConnectTabInTabs() {
        let nas = Server(host: "nas", port: 22, user: "me")
        let other = Server(name: "api-prod", host: "10.0.0.1", user: "deploy")
        let quick = tab(nas, title: "me@nas", folder: "/volume1/media", state: .failed)
        let sections = Palette.results(for: "nas", in: input(tree: tree([other]), tabs: [quick]))
        #expect(sections.map(\.kind) == [.tabs])
        let item = sections[0].items[0]
        #expect(item.title == "me@nas")
        #expect(item.titleRanges == [3..<6])
        #expect(item.trailing == "/volume1/media")
        #expect(item.tabState == .failed)
        #expect(item.action == .switchToTab(quick.id))
    }

    @Test func folderLastComponentRanksHigher() throws {
        let server = Server(name: "files", host: "10.0.0.5", user: "u")
        let folders = [RecentFolder(serverID: server.id, path: "/srv/uploads/app", time: Date()),
                       RecentFolder(serverID: server.id, path: "/var/www/prod-uploads", time: Date())]
        let sections = Palette.results(for: "uploads", in: input(tree: tree([server]), recentFolders: folders))
        let items = try #require(section(.recentFolders, sections)).items
        #expect(items.map(\.title) == ["/var/www/prod-uploads", "/srv/uploads/app"])
        #expect(items.map(\.titleRanges) == [[14..<21], [5..<12]])
        #expect(items.map(\.trailing) == ["files", "files"])
    }

    @Test func foldersOfUnknownServersAreLeftOut() {
        let folders = [RecentFolder(serverID: UUID(), path: "/srv/uploads", time: Date())]
        #expect(Palette.results(for: "uploads", in: input(recentFolders: folders)).isEmpty)
        #expect(Palette.results(for: "", in: input(recentFolders: folders)).isEmpty)
    }

    @Test func snippetsOnlyWithConnectedSSHTab() throws {
        let restart = Snippet(name: "Restart nginx", command: "sudo systemctl restart nginx\nsudo systemctl status nginx")
        let logs = Snippet(name: "Logs", command: "journalctl -u nginx -f")
        #expect(section(.snippets, Palette.results(for: "nginx", in: input())) == nil)

        let sections = Palette.results(for: "nginx", in: input(snippets: [restart, logs], snippetTabTitle: "api-prod"))
        let items = try #require(section(.snippets, sections)).items
        #expect(items.map(\.action) == [.runSnippet(restart.id), .runSnippet(logs.id)])
        #expect(items.map(\.trailing) == ["Run in api-prod", "Run in api-prod"])
        #expect(items.map(\.detail) == ["sudo systemctl restart nginx", "journalctl -u nginx -f"])
        #expect(items.map(\.isMonospacedDetail) == [true, true])
        #expect(items[0].titleRanges == [8..<13])
        #expect(items[1].titleRanges.isEmpty)
    }

    @Test func commandsMatchPath() {
        let newServer = MenuCommand(path: ["File", "New Server…"], shortcut: "⇧⌘N", indexPath: [1, 0])
        let close = MenuCommand(path: ["File", "Close Tab"], shortcut: nil, indexPath: [1, 4])
        let sections = Palette.results(for: "new serv", in: input(commands: [close, newServer]))
        #expect(sections.map(\.kind) == [.commands])
        let item = sections[0].items[0]
        #expect(sections[0].items.count == 1)
        #expect(item.title == "File › New Server…")
        #expect(item.titleRanges == [7..<15])
        #expect(item.trailing == "⇧⌘N")
        #expect(item.action == .command(newServer))
    }

    @Test func groupsSortByScoreAndKeepInputOrderOnTies() throws {
        let commands = [
            MenuCommand(path: ["File", "Search Now"], shortcut: nil, indexPath: [1, 0]),
            MenuCommand(path: ["View", "Show Hidden Files"], shortcut: nil, indexPath: [3, 0]),
            MenuCommand(path: ["Help", "Slideshow"], shortcut: nil, indexPath: [5, 0]),
            MenuCommand(path: ["Edit", "Show Clipboard"], shortcut: nil, indexPath: [2, 0]),
        ]
        let items = try #require(section(.commands, Palette.results(for: "show", in: input(commands: commands)))).items
        #expect(items.map(\.title) == ["View › Show Hidden Files", "Edit › Show Clipboard",
                                       "Help › Slideshow", "File › Search Now"])
    }

    @Test func limitsApply() {
        let servers = (1...12).map { Server(name: String(format: "web-%02d", $0), host: "10.0.1.\($0)", user: "u") }
        let sections = Palette.results(for: "web", in: input(tree: tree(servers)))
        #expect(section(.servers, sections)?.items.count == 8)
        #expect(Palette.limits[.servers] == 8)
    }

    @Test func itemIDsAreUniqueAcrossSections() {
        let api = Server(name: "api-prod", host: "10.0.0.1", user: "deploy")
        let sections = Palette.results(for: "api", in: input(
            tree: tree([api]), tabs: [tab(api), tab(api)],
            recentFolders: [RecentFolder(serverID: api.id, path: "/srv/api", time: Date())],
            snippets: [Snippet(name: "api logs", command: "tail -f api.log")], snippetTabTitle: "api-prod",
            commands: [MenuCommand(path: ["Help", "API Docs"], shortcut: nil, indexPath: [5, 0])]))
        #expect(sections.map(\.kind) == [.servers, .tabs, .recentFolders, .snippets, .commands])
        let ids = sections.flatMap(\.items).map(\.id)
        #expect(ids.count == Set(ids).count)
    }
}
