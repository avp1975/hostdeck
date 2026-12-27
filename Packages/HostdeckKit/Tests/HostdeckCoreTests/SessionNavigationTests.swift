import Foundation
import Testing
@testable import HostdeckCore

@MainActor @Suite(.english) struct SessionNavigationTests {
    /// A connected session showing `/a` (contents: `x`, `y/`).
    private func connected(_ factory: FakeConnectionFactory = FakeConnectionFactory()) async throws -> Session {
        factory.fileSystem.setListing("/a", names: ["x", "y/"])
        let manager = makeManager(factory)
        await manager.connect(keyServer(initialPath: "/a"), forceNew: false)
        let session = try #require(manager.sessions.first)
        try #require(session.state == .connected)
        try #require(session.path == "/a")
        return session
    }

    @Test func initialPathIsOpened() async throws {
        let session = try await connected()
        #expect(session.items.map(\.name) == ["x", "y"])
        #expect(session.history.current == "/a")
        #expect(!session.history.canGoBack)
        #expect(session.loadingPath == nil)
    }

    @Test func initialPathFailureFallsBackToHome() async throws {
        let factory = FakeConnectionFactory()
        factory.fileSystem.setListing("/home/tester", names: ["h"])
        let manager = makeManager(factory)
        await manager.connect(keyServer(initialPath: "/gone"), forceNew: false)
        let session = try #require(manager.sessions.first)
        #expect(session.state == .connected)
        #expect(session.path == "/home/tester")
        #expect(session.items.map(\.name) == ["h"])
        #expect(session.startFolderNotice == "The start folder /gone is not available — showing the home folder.")
    }

    @Test func relativeInitialPathIsResolvedAgainstHome() async throws {
        let factory = FakeConnectionFactory()
        factory.fileSystem.setListing("/home/tester/public_html", names: ["index.html", "css/"])
        let manager = makeManager(factory)
        await manager.connect(keyServer(initialPath: "public_html"), forceNew: false)
        let session = try #require(manager.sessions.first)
        #expect(session.state == .connected)
        #expect(session.path == "/home/tester/public_html")
        #expect(session.items.map(\.path).sorted() == ["/home/tester/public_html/css", "/home/tester/public_html/index.html"])
        #expect(factory.fileSystem.calls(.list) == ["list /home/tester/public_html"])
    }

    @Test func tildeInitialPathIsHome() async throws {
        let factory = FakeConnectionFactory()
        let manager = makeManager(factory)
        await manager.connect(keyServer(initialPath: "~"), forceNew: false)
        let session = try #require(manager.sessions.first)
        #expect(session.path == "/home/tester")
        #expect(factory.fileSystem.calls(.list) == ["list /home/tester"])
    }

    @Test func tildeSlashInitialPathIsUnderHome() async throws {
        let factory = FakeConnectionFactory()
        factory.fileSystem.setListing("/home/tester/www", names: ["a"])
        let manager = makeManager(factory)
        await manager.connect(keyServer(initialPath: "~/www"), forceNew: false)
        let session = try #require(manager.sessions.first)
        #expect(session.path == "/home/tester/www")
        #expect(session.items.map(\.path) == ["/home/tester/www/a"])
    }

    @Test func absoluteInitialPathIsOpenedAsIs() async throws {
        let factory = FakeConnectionFactory()
        factory.fileSystem.setListing("/abs", names: ["f"])
        let manager = makeManager(factory)
        await manager.connect(keyServer(initialPath: "/abs"), forceNew: false)
        let session = try #require(manager.sessions.first)
        #expect(session.path == "/abs")
        #expect(session.startFolderNotice == nil)
        #expect(session.homePath == "/home/tester")
    }

    @Test func initialPathIsCanonicalised() async throws {
        let factory = FakeConnectionFactory()
        factory.fileSystem.setRealpath("/home/tester/site", "/srv/site")
        factory.fileSystem.setListing("/srv/site", names: ["index.html"])
        let manager = makeManager(factory)
        await manager.connect(keyServer(initialPath: "site/"), forceNew: false)
        let session = try #require(manager.sessions.first)
        #expect(session.path == "/srv/site")
        #expect(session.items.map(\.path) == ["/srv/site/index.html"])
        #expect(RemotePath.components(session.path).map(\.name) == ["/", "srv", "site"])
    }

    @Test(arguments: ["/gone", "gone", "~/gone"])
    func missingInitialPathFallsBackToHomeWithNotice(_ initial: String) async throws {
        let factory = FakeConnectionFactory()
        factory.fileSystem.setListing("/home/tester", names: ["h"])
        let manager = makeManager(factory)
        await manager.connect(keyServer(initialPath: initial), forceNew: false)
        let session = try #require(manager.sessions.first)
        #expect(session.state == .connected)
        #expect(session.path == "/home/tester")
        #expect(session.startFolderNotice == "The start folder \(initial) is not available — showing the home folder.")
        session.dismissStartFolderNotice()
        #expect(session.startFolderNotice == nil)
    }

    @Test func listedInitialFolderThatFailsFallsBackWithNotice() async throws {
        let factory = FakeConnectionFactory()
        factory.fileSystem.setListing("/home/tester/www", names: ["a"])
        factory.fileSystem.setError(.list, "/home/tester/www",
                                    .permissionDenied(action: .list, path: "/home/tester/www", user: "tester"))
        let manager = makeManager(factory)
        await manager.connect(keyServer(initialPath: "~/www"), forceNew: false)
        let session = try #require(manager.sessions.first)
        #expect(session.path == "/home/tester")
        #expect(session.startFolderNotice == "The start folder ~/www is not available — showing the home folder.")
    }

    /// The way to the server may have changed, and with it the server behind the address.
    @Test func theHomeFolderIsAskedForAtEachConnect() async throws {
        let factory = FakeConnectionFactory()
        let fs = factory.fileSystem
        let manager = makeManager(factory)
        await manager.connect(keyServer(), forceNew: false)
        let session = try #require(manager.sessions.first)
        #expect(session.homePath == "/home/tester")

        factory.connections[0].simulateDisconnect()
        #expect(await waitUntil { session.state == .disconnected })
        fs.homePath = "/home/other"
        await session.reconnect()
        // The shown folder is there again, not the home folder.
        #expect(session.state == .connected && session.path == "/home/tester")
        #expect(session.homePath == "/home/other")

        factory.connections[1].simulateDisconnect()
        #expect(await waitUntil { session.state == .disconnected })
        fs.setError(.home, "", .other("no answer"))
        await session.reconnect()
        #expect(session.state == .connected && session.path == "/home/tester")
        // The same server: what it told before still holds.
        #expect(session.homePath == "/home/other")

        factory.connections[2].simulateDisconnect()
        #expect(await waitUntil { session.state == .disconnected })
        manager.jumpServers = { _ in [keyServer("gate")] }
        await session.reconnect()
        #expect(session.state == .connected && session.path == "/home/tester")
        #expect(session.homePath == nil)
    }

    /// An attempt can get as far as the home folder of another server and fail then.
    @Test func theHomeFolderOfAnotherServerIsNotKept() async throws {
        let factory = FakeConnectionFactory()
        let fs = factory.fileSystem
        let manager = makeManager(factory)
        await manager.connect(keyServer(), forceNew: false)
        let session = try #require(manager.sessions.first)

        factory.connections[0].simulateDisconnect()
        #expect(await waitUntil { session.state == .disconnected })
        manager.jumpServers = { _ in [keyServer("gate")] }
        fs.homePath = "/home/other"
        fs.setError(.list, "/home/tester", .other("no list"))
        fs.setError(.list, "/home/other", .other("no list"))
        await session.reconnect()
        #expect(session.state != .connected)

        manager.jumpServers = { _ in [] }
        fs.setError(.list, "/home/tester", nil)
        fs.setError(.home, "", .other("no answer"))
        await session.reconnect()
        #expect(session.state == .connected)
        #expect(session.homePath == nil)
    }

    @Test func noInitialPathOpensHome() async throws {
        let factory = FakeConnectionFactory()
        let manager = makeManager(factory)
        await manager.connect(keyServer(), forceNew: false)
        let session = try #require(manager.sessions.first)
        #expect(session.state == .connected)
        #expect(session.path == "/home/tester")
    }

    /// A tab whose first attempt failed (state `.failed`), for a server with `initialPath`.
    /// The manager is returned too: the session holds it weakly and needs it to reconnect.
    private func failed(_ factory: FakeConnectionFactory,
                        initialPath: String? = nil) async throws -> (SessionManager, Session) {
        factory.script(.fail(.hostUnreachable("k.example")))
        let manager = makeManager(factory)
        await manager.connect(keyServer(initialPath: initialPath), forceNew: false)
        let session = try #require(manager.sessions.first)
        try #require(session.state == .failed(.hostUnreachable("k.example")))
        return (manager, session)
    }

    @Test func pendingFolderOpensAfterConnect() async throws {
        let factory = FakeConnectionFactory()
        factory.fileSystem.setListing("/var/www", names: ["index.html"])
        let (manager, session) = try await failed(factory)

        try await session.showFolder("/var/www")
        #expect(session.path == "")
        await session.reconnect()

        #expect(session.state == .connected)
        #expect(session.path == "/var/www")
        #expect(session.items.map(\.name) == ["index.html"])
        #expect(session.startFolderNotice == nil)
        #expect(session.homePath == "/home/tester")
        withExtendedLifetime(manager) {}
    }

    @Test func pendingFolderUsedOnce() async throws {
        let factory = FakeConnectionFactory()
        factory.fileSystem.setListing("/var/www", names: ["index.html"])
        factory.fileSystem.setListing("/tmp", names: ["t"])
        let (manager, session) = try await failed(factory)
        try await session.showFolder("/var/www")
        await session.reconnect()
        try #require(session.path == "/var/www")

        try await session.open("/tmp")
        factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { session.state == .disconnected })
        await session.reconnect()

        #expect(session.state == .connected)
        #expect(session.path == "/tmp")
        withExtendedLifetime(manager) {}
    }

    @Test func missingPendingFolderFallsBackWithNotice() async throws {
        let factory = FakeConnectionFactory()
        factory.fileSystem.setListing("/srv", names: ["s"])
        let (manager, session) = try await failed(factory, initialPath: "/srv")

        try await session.showFolder("/gone")
        await session.reconnect()

        #expect(session.state == .connected)
        #expect(session.path == "/srv")
        #expect(session.startFolderNotice == "The folder /gone is not available — showing /srv.")
        withExtendedLifetime(manager) {}
    }

    @Test func missingPendingFolderAndInitialPathShowHome() async throws {
        let factory = FakeConnectionFactory()
        let (manager, session) = try await failed(factory, initialPath: "/also-gone")

        try await session.showFolder("/gone")
        await session.reconnect()

        #expect(session.path == "/home/tester")
        #expect(session.startFolderNotice == "The folder /gone is not available — showing /home/tester.")
        withExtendedLifetime(manager) {}
    }

    @Test func folderAskedWhileStartFolderLoadsOpensOnConnect() async throws {
        let factory = FakeConnectionFactory()
        let fs = factory.fileSystem
        fs.setListing("/srv", names: ["s"])
        fs.setListing("/var/www", names: ["index.html"])
        fs.setListing("/tmp", names: ["t"])
        fs.setDelay(.list, "/srv", .milliseconds(300))
        let manager = makeManager(factory)
        let connecting = Task { await manager.connect(keyServer(initialPath: "/srv"), forceNew: false) }
        #expect(await waitUntil { manager.sessions.first?.loadingPath == "/srv" })
        let session = try #require(manager.sessions.first)

        try await session.showFolder("/var/www")
        _ = await connecting.value

        #expect(session.state == .connected)
        #expect(session.path == "/var/www")
        #expect(session.history.canGoBack)
        #expect(session.startFolderNotice == nil)

        // Nothing is left pending: a drop and reconnect return to the folder shown then.
        try await session.open("/tmp")
        factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { session.state == .disconnected })
        await session.reconnect()
        #expect(session.path == "/tmp")
    }

    @Test func folderAskedWhilePendingFolderLoadsWins() async throws {
        let factory = FakeConnectionFactory()
        let fs = factory.fileSystem
        fs.setListing("/a", names: ["x"])
        fs.setListing("/b", names: ["y"])
        fs.setDelay(.list, "/a", .milliseconds(300))
        let (manager, session) = try await failed(factory)
        try await session.showFolder("/a")

        let reconnecting = Task { await session.reconnect() }
        #expect(await waitUntil { session.loadingPath == "/a" })
        try await session.showFolder("/b")
        await reconnecting.value

        #expect(session.state == .connected)
        #expect(session.path == "/b")
        #expect(session.pendingFolder == nil)
        withExtendedLifetime(manager) {}
    }

    @Test func missingFolderAskedWhileConnectingKeepsStartFolderWithNotice() async throws {
        let factory = FakeConnectionFactory()
        let fs = factory.fileSystem
        fs.setListing("/srv", names: ["s"])
        fs.setDelay(.list, "/srv", .milliseconds(300))
        let manager = makeManager(factory)
        let connecting = Task { await manager.connect(keyServer(initialPath: "/srv"), forceNew: false) }
        #expect(await waitUntil { manager.sessions.first?.loadingPath == "/srv" })
        let session = try #require(manager.sessions.first)

        try await session.showFolder("/gone")
        _ = await connecting.value

        #expect(session.state == .connected)
        #expect(session.path == "/srv")
        #expect(session.startFolderNotice == "The folder /gone is not available — showing /srv.")
    }

    @Test func folderAskedWhileConnectingClearsStartFolderNotice() async throws {
        let factory = FakeConnectionFactory()
        let fs = factory.fileSystem
        fs.setListing("/var/www", names: ["index.html"])
        fs.setDelay(.list, "/home/tester", .milliseconds(300))
        let manager = makeManager(factory)
        // The start folder is missing: the connect falls back to home, with a notice.
        let connecting = Task { await manager.connect(keyServer(initialPath: "/gone"), forceNew: false) }
        #expect(await waitUntil { manager.sessions.first?.loadingPath == "/home/tester" })
        let session = try #require(manager.sessions.first)

        try await session.showFolder("/var/www")
        _ = await connecting.value

        #expect(session.path == "/var/www")
        #expect(session.startFolderNotice == nil)
    }

    @Test func folderAskedWhileConnectingSurvivesDropWhileItLoads() async throws {
        let factory = FakeConnectionFactory()
        let fs = factory.fileSystem
        fs.setListing("/srv", names: ["s"])
        fs.setListing("/var/www", names: ["index.html"])
        fs.setDelay(.list, "/srv", .milliseconds(300))
        let manager = makeManager(factory)
        let connecting = Task { await manager.connect(keyServer(initialPath: "/srv"), forceNew: false) }
        #expect(await waitUntil { manager.sessions.first?.loadingPath == "/srv" })
        let session = try #require(manager.sessions.first)
        try await session.showFolder("/var/www")
        fs.setDelay(.list, "/var/www", .milliseconds(300))
        #expect(await waitUntil { session.loadingPath == "/var/www" })

        factory.lastConnection?.simulateDisconnect()
        _ = await connecting.value
        try #require(session.state == .disconnected)
        fs.setDelay(.list, "/var/www", nil)
        await session.reconnect()

        #expect(session.state == .connected)
        #expect(session.path == "/var/www")
    }

    @Test func showFolderInConnectedTabOpensIt() async throws {
        let factory = FakeConnectionFactory()
        factory.fileSystem.setListing("/a/y", names: ["z"])
        let session = try await connected(factory)
        try await session.showFolder("/a/y")
        #expect(session.path == "/a/y")
        #expect(session.history.canGoBack)
    }

    @Test func showFolderInConnectedTabThrowsForMissing() async throws {
        let session = try await connected()
        await #expect(throws: RemoteError.notFound(path: "/gone")) { try await session.showFolder("/gone") }
        #expect(session.path == "/a")
    }

    @Test func staleListingIgnored() async throws {
        let factory = FakeConnectionFactory()
        let fs = factory.fileSystem
        fs.setListing("/slow", names: ["s1", "s2"])
        fs.setListing("/fast", names: ["f1"])
        fs.setDelay(.list, "/slow", .milliseconds(300))
        let session = try await connected(factory)

        let slow = spawn { try await session.open("/slow") }
        #expect(await waitUntil { session.loadingPath == "/slow" })
        // While loading, the shown folder is unchanged.
        #expect(session.path == "/a")
        #expect(session.items.map(\.name) == ["x", "y"])

        try await session.open("/fast")
        #expect(session.path == "/fast")
        #expect(session.items.map(\.name) == ["f1"])

        #expect(await slow.value == .cancelled)
        try await Task.sleep(for: .milliseconds(400)) // past the slow listing's delay
        #expect(session.path == "/fast")
        #expect(session.items.map(\.name) == ["f1"])
        #expect(session.history.current == "/fast")
        #expect(session.loadingPath == nil)
    }

    @Test func staleListingIgnoredWhenListCannotBeCancelled() async throws {
        let factory = FakeConnectionFactory()
        let fs = factory.fileSystem
        fs.ignoresCancellation = true
        fs.setListing("/slow", names: ["s1"])
        fs.setListing("/fast", names: ["f1"])
        fs.setDelay(.list, "/slow", .milliseconds(300))
        let session = try await connected(factory)

        let slow = spawn { try await session.open("/slow") }
        #expect(await waitUntil { session.loadingPath == "/slow" })
        try await session.open("/fast")
        #expect(session.path == "/fast")

        // The slow listing completes after the fast one and is discarded.
        #expect(await slow.value == .cancelled)
        #expect(session.path == "/fast")
        #expect(session.items.map(\.name) == ["f1"])
        #expect(session.history.current == "/fast")
        #expect(session.loadingPath == nil)
    }

    @Test func loadingPathTracksNewestLoad() async throws {
        let factory = FakeConnectionFactory()
        let fs = factory.fileSystem
        fs.setListing("/one", names: [])
        fs.setListing("/two", names: [])
        fs.setDelay(.list, "/one", .seconds(5))
        fs.setDelay(.list, "/two", .milliseconds(200))
        let session = try await connected(factory)

        let one = spawn { try await session.open("/one") }
        #expect(await waitUntil { session.loadingPath == "/one" })
        let two = spawn { try await session.open("/two") }
        #expect(await waitUntil { session.loadingPath == "/two" })
        #expect(await one.value == .cancelled)
        #expect(session.loadingPath == "/two") // the older load ending does not clear it
        #expect(await two.value == nil)
        #expect(session.loadingPath == nil)
        #expect(session.path == "/two")
    }

    @Test func failedOpenKeepsPathAndItems() async throws {
        let factory = FakeConnectionFactory()
        let denied = RemoteError.permissionDenied(action: .list, path: "/noaccess", user: "tester")
        factory.fileSystem.setError(.list, "/noaccess", denied)
        let session = try await connected(factory)
        let before = session.items

        await #expect(throws: denied) { try await session.open("/noaccess") }
        #expect(session.path == "/a")
        #expect(session.items == before)
        #expect(session.history.current == "/a")
        #expect(!session.history.canGoBack)
        #expect(session.loadingPath == nil)
    }

    @Test func visibleItemsHidesDotfilesAndSortsFoldersFirst() async throws {
        let factory = FakeConnectionFactory()
        let fs = factory.fileSystem
        fs.setListing("/v", [
            FakeFileSystem.file("/v/b.txt"),
            FakeFileSystem.dir("/v/Zeta"),
            FakeFileSystem.file("/v/.hidden"),
            FakeFileSystem.dir("/v/.git"),
            FakeFileSystem.file("/v/a10.txt"),
            RemoteItem(path: "/v/link", name: "link", kind: .symlink(target: .directory)),
            FakeFileSystem.file("/v/a2.txt"),
            FakeFileSystem.dir("/v/alpha"),
            RemoteItem(path: "/v/broken", name: "broken", kind: .symlink(target: nil)),
        ])
        let session = try await connected(factory)
        try await session.open("/v")

        #expect(session.visibleItems.map(\.name) == ["alpha", "link", "Zeta", "a2.txt", "a10.txt", "b.txt", "broken"])
        session.showHidden = true
        #expect(session.visibleItems.map(\.name)
            == [".git", "alpha", "link", "Zeta", ".hidden", "a2.txt", "a10.txt", "b.txt", "broken"])
        #expect(session.items.count == 9)
    }

    @Test func partialDeleteRefreshesAndReportsItem() async throws {
        let factory = FakeConnectionFactory()
        let fs = factory.fileSystem
        fs.setListing("/d", names: ["x", "y", "z"])
        let failure = RemoteError.permissionDenied(action: .delete, path: "/d/y", user: "tester")
        fs.setError(.delete, "/d/y", failure)
        let session = try await connected(factory)
        try await session.open("/d")
        let items = session.items
        fs.clearCalls()

        await #expect(throws: RemoteError.stoppedAt(path: "/d/y", reason: failure)) {
            try await session.delete(items)
        }
        #expect(fs.calls == ["delete /d/x", "delete /d/y", "list /d"])
        #expect(session.items.map(\.name) == ["y", "z"])
        #expect(session.path == "/d")
    }

    @Test func deleteStoppedAtFirstItem() async throws {
        let factory = FakeConnectionFactory()
        let fs = factory.fileSystem
        fs.setListing("/d", names: ["x", "y"])
        fs.setError(.delete, "/d/x", .notFound(path: "/d/x"))
        let session = try await connected(factory)
        try await session.open("/d")
        let items = session.items
        fs.clearCalls()

        await #expect(throws: RemoteError.stoppedAt(path: "/d/x", reason: .notFound(path: "/d/x"))) {
            try await session.delete(items)
        }
        #expect(fs.calls == ["delete /d/x", "list /d"])
    }

    @Test func deleteAllRefreshes() async throws {
        let factory = FakeConnectionFactory()
        let fs = factory.fileSystem
        fs.setListing("/d", names: ["x", "y"])
        let session = try await connected(factory)
        try await session.open("/d")
        let items = session.items
        fs.clearCalls()

        try await session.delete(items)
        #expect(fs.calls == ["delete /d/x", "delete /d/y", "list /d"])
        #expect(session.items.isEmpty)
    }

    @Test func operationsUseShownFolderAndRefresh() async throws {
        let factory = FakeConnectionFactory()
        let fs = factory.fileSystem
        fs.setListing("/d", names: ["x"])
        let session = try await connected(factory)
        try await session.open("/d")
        fs.clearCalls()

        try await session.mkdir("it's new")
        #expect(fs.calls == ["mkdir /d/it's new", "list /d"])
        #expect(session.items.map(\.name).contains("it's new"))

        fs.clearCalls()
        let x = try #require(session.items.first { $0.name == "x" })
        try await session.rename(x, to: "x2")
        #expect(fs.calls == ["rename /d/x -> /d/x2", "list /d"])
        #expect(session.items.map(\.name).sorted() == ["it's new", "x2"])

        fs.clearCalls()
        let x2 = try #require(session.items.first { $0.name == "x2" })
        try await session.chmod(x2, Permissions(mode: 0o700))
        #expect(fs.calls == ["chmod /d/x2", "list /d"])
        #expect(session.items.first { $0.name == "x2" }?.permissions == Permissions(mode: 0o700))
    }

    @Test func failedOperationStillRefreshes() async throws {
        let factory = FakeConnectionFactory()
        let fs = factory.fileSystem
        fs.setListing("/d", names: ["x"])
        let denied = RemoteError.permissionDenied(action: .mkdir, path: "/d", user: "tester")
        fs.setError(.mkdir, "/d/n", denied)
        let session = try await connected(factory)
        try await session.open("/d")
        fs.clearCalls()

        await #expect(throws: denied) { try await session.mkdir("n") }
        #expect(fs.calls == ["mkdir /d/n", "list /d"])
    }

    @Test func operationDuringPendingLoadTargetsShownFolder() async throws {
        let factory = FakeConnectionFactory()
        let fs = factory.fileSystem
        fs.setListing("/slow", names: [])
        fs.setDelay(.list, "/slow", .seconds(5))
        let session = try await connected(factory)
        let pending = spawn { try await session.open("/slow") }
        #expect(await waitUntil { session.loadingPath == "/slow" })

        try await session.mkdir("n")
        #expect(fs.calls(.mkdir) == ["mkdir /a/n"])
        #expect(session.path == "/a")
        _ = await pending.value
    }

    @Test func backForwardUpMoveHistoryOnlyAfterSuccess() async throws {
        let factory = FakeConnectionFactory()
        let fs = factory.fileSystem
        fs.setListing("/a/y", names: ["deep"])
        fs.setListing("/", names: ["a/"])
        let session = try await connected(factory)

        try await session.open("/a/y")
        try await session.up()
        #expect(session.path == "/a")
        #expect(session.history.current == "/a")

        // back() to /a/y fails: nothing moves.
        fs.setError(.list, "/a/y", .connectionLost)
        await #expect(throws: RemoteError.connectionLost) { try await session.back() }
        #expect(session.path == "/a")
        #expect(session.history.current == "/a")
        #expect(session.history.canGoBack)
        #expect(!session.history.canGoForward)

        fs.setError(.list, "/a/y", nil)
        try await session.back()
        #expect(session.path == "/a/y")
        #expect(session.history.canGoForward)
        try await session.back()
        #expect(session.path == "/a")
        #expect(!session.history.canGoBack)

        try await session.forward()
        #expect(session.path == "/a/y")
        #expect(session.items.map(\.name) == ["deep"])

        try await session.refresh()
        #expect(session.path == "/a/y")
        #expect(session.history.canGoForward) // refresh does not touch history

        try await session.open("/")
        #expect(!session.history.canGoForward)
        try await session.up() // root stays root
        #expect(session.path == "/")
    }

    @Test func listingGenerationChangesOnlyWithNewListing() async throws {
        let factory = FakeConnectionFactory()
        factory.fileSystem.setError(.list, "/noaccess", .permissionDenied(action: .list, path: "/noaccess", user: "tester"))
        let session = try await connected(factory)
        let first = session.listingGeneration

        try await session.refresh()   // same folder, same names: still a new listing
        #expect(session.listingGeneration == first + 1)

        await #expect(throws: RemoteError.self) { try await session.open("/noaccess") }
        #expect(session.listingGeneration == first + 1)
    }

    // MARK: Name filter

    private func filtered(_ factory: FakeConnectionFactory = FakeConnectionFactory()) async throws -> Session {
        try await filteredWithManager(factory).1
    }

    /// The manager is returned too: the session holds it weakly and needs it to reconnect.
    private func filteredWithManager(_ factory: FakeConnectionFactory) async throws -> (SessionManager, Session) {
        let fs = factory.fileSystem
        fs.setListing("/a", [
            FakeFileSystem.file("/a/Report.txt"), FakeFileSystem.file("/a/notes.txt"),
            FakeFileSystem.dir("/a/reports"), FakeFileSystem.file("/a/.report-hidden"),
        ])
        fs.setListing("/a/reports", names: ["x", "report-2"])
        let manager = makeManager(factory)
        await manager.connect(keyServer(initialPath: "/a"), forceNew: false)
        let session = try #require(manager.sessions.first)
        try #require(session.path == "/a")
        return (manager, session)
    }

    @Test func nameFilterNarrowsVisibleItemsAndKeepsTheirOrder() async throws {
        let session = try await filtered()
        #expect(session.nameFilter.isEmpty)
        #expect(session.visibleItems.count == 3)
        session.nameFilter = "REPORT"
        #expect(session.visibleItems.map(\.name) == ["reports", "Report.txt"])
        #expect(session.unfilteredCount == 3)
        session.nameFilter = " "
        #expect(session.visibleItems.count == 3)
        session.nameFilter = "*.txt"
        #expect(session.visibleItems.map(\.name) == ["notes.txt", "Report.txt"])
    }

    @Test func isFilteringIgnoresSpacesAndIsObserved() async throws {
        let session = try await filtered()
        for (text, isFiltering) in [("", false), ("  ", false), ("report", true), ("*", true), ("nothing", true)] {
            session.nameFilter = text
            #expect(session.isFiltering == isFiltering)
        }
        session.nameFilter = ""
        let changes = Counter()
        withObservationTracking { _ = session.isFiltering } onChange: { changes.value += 1 }
        session.nameFilter = "report"
        #expect(changes.value == 1)
    }

    @Test func hiddenFilesAreFoundOnlyWhileShown() async throws {
        let session = try await filtered()
        session.nameFilter = "report"
        #expect(session.visibleItems.map(\.name) == ["reports", "Report.txt"])
        #expect(session.unfilteredCount == 3)
        session.showHidden = true
        #expect(session.visibleItems.map(\.name) == ["reports", ".report-hidden", "Report.txt"])
        #expect(session.unfilteredCount == 4)
    }

    @Test func refreshAndAnOpenOfTheSameFolderKeepTheFilter() async throws {
        let session = try await filtered()
        session.nameFilter = "report"
        try await session.refresh()
        #expect(session.nameFilter == "report")
        try await session.open("/a")
        #expect(session.nameFilter == "report")
    }

    @Test func anotherFolderResetsTheFilter() async throws {
        let session = try await filtered()
        session.nameFilter = "report"
        try await session.open("/a/reports")
        #expect(session.nameFilter.isEmpty)

        session.nameFilter = "x"
        try await session.up()
        #expect(session.path == "/a")
        #expect(session.nameFilter.isEmpty)

        try await session.open("/a/reports")
        session.nameFilter = "x"
        try await session.back()
        #expect(session.path == "/a")
        #expect(session.nameFilter.isEmpty)

        session.nameFilter = "x"
        try await session.forward()
        #expect(session.nameFilter.isEmpty)
    }

    @Test func aFolderThatFailsToLoadKeepsTheFilterAndTheList() async throws {
        let factory = FakeConnectionFactory()
        let denied = RemoteError.permissionDenied(action: .list, path: "/noaccess", user: "tester")
        factory.fileSystem.setError(.list, "/noaccess", denied)
        let session = try await filtered(factory)
        session.nameFilter = "report"
        await #expect(throws: denied) { try await session.open("/noaccess") }
        #expect(session.nameFilter == "report")
        #expect(session.visibleItems.map(\.name) == ["reports", "Report.txt"])
    }

    @Test func theFilterStaysWhileAnotherFolderLoads() async throws {
        let factory = FakeConnectionFactory()
        let session = try await filtered(factory)
        factory.fileSystem.setDelay(.list, "/a/reports", .milliseconds(300))
        session.nameFilter = "report"
        let opening = Task { try? await session.open("/a/reports") }
        try await Task.sleep(for: .milliseconds(100))
        #expect(session.loadingPath == "/a/reports")
        #expect(session.nameFilter == "report")
        await opening.value
        #expect(session.nameFilter.isEmpty)
    }

    @Test func clearFilterOnlyWhenTheNameIsHidden() async throws {
        let session = try await filtered()
        session.clearFilter(ifItHides: "anything")
        #expect(session.nameFilter.isEmpty)

        session.nameFilter = "report"
        session.clearFilter(ifItHides: "Report-final.txt")
        #expect(session.nameFilter == "report")

        session.clearFilter(ifItHides: "new folder")
        #expect(session.nameFilter.isEmpty)
    }

    @Test func filterIsKeptByAReconnectAnUploadAndADelete() async throws {
        let factory = FakeConnectionFactory()
        let (manager, session) = try await filteredWithManager(factory)
        defer { withExtendedLifetime(manager) {} }
        session.nameFilter = "report"

        factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { session.state == .disconnected })
        await session.reconnect()
        #expect(session.state == .connected)
        #expect(session.path == "/a")
        #expect(session.nameFilter == "report")

        factory.fileSystem.setListing("/a", [
            FakeFileSystem.file("/a/Report.txt"), FakeFileSystem.file("/a/report-new.txt"), FakeFileSystem.file("/a/notes.txt"),
        ])
        session.noteRemoteChange(in: "/a") // what an upload of an edited file does
        #expect(await waitUntil { session.items.count == 3 })
        #expect(session.nameFilter == "report")
        #expect(session.visibleItems.map(\.name) == ["report-new.txt", "Report.txt"])

        let doomed = try #require(session.items.first { $0.name == "Report.txt" })
        factory.fileSystem.setListing("/a", [FakeFileSystem.file("/a/report-new.txt"), FakeFileSystem.file("/a/notes.txt")])
        try await session.delete([doomed])
        #expect(session.nameFilter == "report")
        #expect(session.visibleItems.map(\.name) == ["report-new.txt"])
    }

    @Test func aReconnectThatLandsInAnotherFolderResetsTheFilter() async throws {
        let factory = FakeConnectionFactory()
        let (manager, session) = try await filteredWithManager(factory)
        defer { withExtendedLifetime(manager) {} }
        try await session.open("/a/reports")
        session.nameFilter = "report"
        #expect(session.visibleItems.map(\.name) == ["report-2"])

        factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { session.state == .disconnected })
        #expect(session.nameFilter == "report")
        factory.fileSystem.setError(.list, "/a/reports", .notFound(path: "/a/reports"))
        await session.reconnect()
        #expect(session.state == .connected)
        #expect(session.path == "/a")
        #expect(session.nameFilter.isEmpty)
        #expect(session.visibleItems.count == 3)
    }

    @Test func onlyItemsInSightAreLeftOfASelection() async throws {
        let factory = FakeConnectionFactory()
        let session = try await filtered(factory)
        func names(_ items: [RemoteItem]) -> [String] { items.map(\.name) }
        #expect(session.inSight([]).isEmpty)
        #expect(Set(names(session.inSight(session.items))) == ["Report.txt", "notes.txt", "reports"])

        session.showHidden = true
        // The order of the selection, not of the listing.
        let all = session.visibleItems.reversed() as [RemoteItem]
        #expect(names(session.inSight(all)) == ["Report.txt", "notes.txt", ".report-hidden", "reports"])

        // Typed letter by letter, then cleared.
        for (text, left) in [("r", ["Report.txt", ".report-hidden", "reports"]), ("report.", ["Report.txt"]),
                             ("report.z", []), ("*.TXT", ["Report.txt", "notes.txt"]),
                             ("", ["Report.txt", "notes.txt", ".report-hidden", "reports"])] {
            session.nameFilter = text
            #expect(names(session.inSight(all)) == left, "\(text)")
        }

        session.nameFilter = "report"
        session.showHidden = false
        #expect(names(session.inSight(all)) == ["Report.txt", "reports"])
        session.showHidden = true
        #expect(names(session.inSight(all)) == ["Report.txt", ".report-hidden", "reports"])

        // Gone from the server since it was selected, also with no filter on.
        factory.fileSystem.setListing("/a", [FakeFileSystem.file("/a/notes.txt"), FakeFileSystem.dir("/a/reports")])
        try await session.refresh()
        #expect(names(session.inSight(all)) == ["reports"])
        session.nameFilter = ""
        #expect(names(session.inSight(all)) == ["notes.txt", "reports"])

        // Another folder has none of them.
        try await session.open("/a/reports")
        #expect(session.inSight(all).isEmpty)
    }

    @Test func itemsInSightWithNamesInAnyScript() async throws {
        let factory = FakeConnectionFactory()
        let session = try await filtered(factory)
        let cyrillic = "\u{417}\u{432}\u{456}\u{442}.txt", accented = "re\u{301}sume\u{301}.txt"
        let hangul = "\u{D55C}\u{AE00}.txt", emoji = "\u{1F468}\u{200D}\u{1F469}.png"
        factory.fileSystem.setListing("/w", names: [cyrillic, accented, hangul, emoji])
        try await session.open("/w")
        let all = session.items
        for (text, left) in [("\u{437}\u{412}\u{406}", [cyrillic]), ("R\u{C9}SUM\u{C9}", [accented]), ("resume", [accented]),
                             ("\u{1112}\u{1161}\u{11AB}", [hangul]), ("?.png", [emoji]), ("*.txt", [cyrillic, accented, hangul])] {
            session.nameFilter = text
            #expect(session.inSight(all).map(\.name) == left, "\(text)")
        }
    }

    @Test func textTypedBeforeTheFirstListingIsKept() async throws {
        let factory = FakeConnectionFactory()
        factory.fileSystem.setListing("/a", names: ["report", "other"])
        let (manager, session) = try await failed(factory, initialPath: "/a")
        session.nameFilter = "rep"
        await session.reconnect()
        #expect(session.path == "/a")
        #expect(session.nameFilter == "rep")
        #expect(session.visibleItems.map(\.name) == ["report"])
        withExtendedLifetime(manager) {}
    }

    @Test func aViewReadingOnlyVisibleItemsSeesTheFilterChange() async throws {
        let session = try await filtered()
        let changes = Counter()
        func watch() {
            withObservationTracking { _ = session.visibleItems } onChange: { changes.value += 1 }
        }
        watch()
        _ = session.visibleItems
        #expect(changes.value == 0) // making the folded names is not a change
        session.nameFilter = "report"
        #expect(changes.value == 1)
        watch()
        _ = session.visibleItems
        #expect(changes.value == 1)
        session.nameFilter = "report2"
        #expect(changes.value == 2)
    }

    private final class Counter: @unchecked Sendable { var value = 0 }

    /// The best of three: a single run can be a slow one on a busy machine.
    private func best(of runs: Int = 3, _ work: () -> Void) -> Duration {
        let clock = ContinuousClock()
        return (0..<runs).map { _ in clock.measure(work) }.min()!
    }

    @Test func tenThousandAsciiNamesAreFilteredAndSortedQuickly() async throws {
        let factory = FakeConnectionFactory()
        // Built without NSString, as a listing decoded from the wire is.
        let items = (0..<10_000).map { i -> RemoteItem in
            let name = i % 7 == 0 ? "dir \(i)" : "file \(i) \(i % 2 == 0 ? "report" : "data").txt"
            return RemoteItem(path: "/big/\(name)", name: name, kind: i % 7 == 0 ? .directory : .file, size: 1)
        }
        factory.fileSystem.setListing("/big", items)
        let session = try await filtered(factory)
        try await session.open("/big")

        // The first filter of a listing sorts and folds all of it; a refresh starts that over.
        let clock = ContinuousClock()
        session.nameFilter = "report"
        var count = 0
        var first = Duration.seconds(100)
        for _ in 0..<3 {
            try await session.refresh()
            first = min(first, clock.measure { count = session.visibleItems.count })
        }
        print("ascii, first filter: \(count) of \(session.unfilteredCount) in \(first)")
        #expect(count > 0)
        #expect(first < .milliseconds(250))
        for text in ["*port*.txt", "*d?ta*", "report 1"] {
            session.nameFilter = text
            let time = best { count = session.visibleItems.count }
            print("ascii, \(text): \(count) in \(time)")
            #expect(time < .milliseconds(250))
        }
    }

    @Test func tenThousandCyrillicNamesAreFilteredQuicklyFromTheSecondChange() async throws {
        let factory = FakeConnectionFactory()
        let words = ["\u{414}\u{43E}\u{433}\u{43E}\u{432}\u{456}\u{440}", "\u{417}\u{432}\u{456}\u{442}", "\u{41F}\u{440}\u{438}\u{43A}\u{43B}\u{430}\u{434}",
                     "\u{43D}\u{43E}\u{442}\u{430}\u{442}\u{43A}\u{438}", "\u{43F}\u{43B}\u{430}\u{43D}"]
        let items = (0..<10_000).map { i -> RemoteItem in
            let name = "\(words[i % 5]) \(words[(i / 5) % 5]) \(words[(i / 25) % 5]) \(i).txt"
            return RemoteItem(path: "/big/\(name)", name: name, kind: .file, size: 1)
        }
        factory.fileSystem.setListing("/big", items)
        let session = try await filtered(factory)
        try await session.open("/big")

        let clock = ContinuousClock()
        session.nameFilter = words[1].lowercased()
        var count = 0
        let first = clock.measure { count = session.visibleItems.count }
        print("cyrillic, first filter: \(count) in \(first)")
        #expect(count > 0)
        // The first filter sorts the whole listing once (Foundation takes about 0.8 s for 10,000
        // Cyrillic names even in a Release build); every later change only matches.
        #expect(first < .seconds(3))
        for text in [words[2].uppercased(), "*\(words[3])*.txt", "?\(words[4].dropFirst())*", "txt"] {
            session.nameFilter = text
            let time = best { count = session.visibleItems.count }
            print("cyrillic, \(text): \(count) in \(time)")
            #expect(time < .milliseconds(250))
        }
    }
}
