import Foundation
import Testing
@testable import HostdeckCore

/// A tab's port forwards on fake connections: the fakes' port table stands for the Mac's ports.
@MainActor @Suite(.english) struct SessionForwardsTests {
    private let db = PortForward(localPort: 13306, host: "localhost", port: 3306)
    private let cache = PortForward(localPort: 16379, host: "cache.internal", port: 6379, startOnConnect: false)

    private func server(_ name: String = "k", forwards: [PortForward]) -> Server {
        var server = keyServer(name)
        server.portForwards = forwards
        return server
    }

    private func status(_ session: Session, _ rule: PortForward) -> ForwardStatus? {
        session.forwards.first { $0.id == rule.id }
    }

    private func state(_ session: Session, _ rule: PortForward) -> ForwardStatus.State? {
        status(session, rule)?.state
    }

    @Test func startsRulesOnConnect() async throws {
        let factory = FakeConnectionFactory()
        let manager = makeManager(factory)
        await manager.connect(server(forwards: [db, cache]), forceNew: false)
        let session = try #require(manager.sessions.first)
        let connection = try #require(factory.lastConnection)

        #expect(session.forwards.map(\.rule) == [db, cache])
        #expect(await waitUntil { state(session, db) == .active(connections: 0) })
        // Only the rule that starts on connect, with its own values.
        #expect(connection.forwardCalls.map(\.localPort) == [13306])
        #expect(connection.forwardCalls.first?.host == "localhost")
        #expect(connection.forwardCalls.first?.port == 3306)
        #expect(state(session, cache) == .off)
        #expect(status(session, db)?.isEnabled == true)
        #expect(status(session, cache)?.isEnabled == false)
        #expect(factory.ports.bound == [13306])

        // The listener's open connections show in the state.
        let listener = try #require(connection.listeners.first)
        listener.setConnections(2)
        #expect(await waitUntil { state(session, db) == .active(connections: 2) })
        listener.setConnections(0)
        #expect(await waitUntil { state(session, db) == .active(connections: 0) })

        // The server refuses forwarding: the rule shows why; the listener stays open.
        listener.fail(.forwardingRefused)
        #expect(await waitUntil {
            state(session, db) == .failed("The server does not allow port forwarding (AllowTcpForwarding).")
        })
        #expect(!listener.isClosed)

        // Closing the tab closes every listener and frees the port.
        await manager.close(session.id)
        #expect(listener.isClosed)
        #expect(factory.ports.bound.isEmpty)
    }

    @Test func portInUseFailsOnlyThatRule() async throws {
        let factory = FakeConnectionFactory()
        _ = factory.ports.bind(13306)  // another app holds it
        let other = PortForward(localPort: 18080, host: "localhost", port: 80)
        let manager = makeManager(factory)
        await manager.connect(server(forwards: [db, other]), forceNew: false)
        let session = try #require(manager.sessions.first)
        #expect(await waitUntil { state(session, db) == .failed("Port 13306 is in use.") })
        #expect(await waitUntil { state(session, other) == .active(connections: 0) })
        #expect(session.state == .connected)
    }

    @Test func closesOnDisconnectAndRestartsAfterReconnect() async throws {
        let factory = FakeConnectionFactory()
        // A listener frees its port only some time after `close()` starts: a session that binds
        // again without waiting for it would find its own old listener there.
        factory.ports.closeDelay = .milliseconds(150)
        let manager = makeManager(factory, autoReconnectDelay: .zero)
        await manager.connect(server(forwards: [db]), forceNew: false)
        let session = try #require(manager.sessions.first)
        #expect(await waitUntil { state(session, db) == .active(connections: 0) })

        // Two drops in a row, the second right after the first reconnect.
        for round in 1...2 {
            let dropped = try #require(factory.lastConnection)
            let listener = try #require(dropped.listeners.last)
            dropped.simulateDisconnect()
            #expect(await waitUntil { session.state == .disconnected || factory.connectCount == round + 1 })
            #expect(await waitUntil { factory.connectCount == round + 1 && session.state == .connected })
            #expect(await waitUntil { state(session, db) == .active(connections: 0) }, "round \(round)")
            #expect(listener.isClosed)
            #expect(status(session, db)?.isEnabled == true)
        }
        // Each connection bound the port once; never "in use".
        #expect(factory.connections.map { $0.forwardCalls.count } == [1, 1, 1])
        #expect(factory.connections.map { $0.listeners.count } == [1, 1, 1])
        #expect(factory.ports.bound == [13306])

        await manager.close(session.id)
        #expect(factory.ports.bound.isEmpty)
    }

    @Test func dropClosesListenersWithoutAutoReconnect() async throws {
        let factory = FakeConnectionFactory()
        let manager = makeManager(factory)  // the automatic attempt is a minute away
        await manager.connect(server(forwards: [db]), forceNew: false)
        let session = try #require(manager.sessions.first)
        #expect(await waitUntil { state(session, db) == .active(connections: 0) })
        let listener = try #require(factory.lastConnection?.listeners.first)

        factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { listener.isClosed && factory.ports.bound.isEmpty })
        #expect(state(session, db) == .off)
        #expect(status(session, db)?.isEnabled == true)

        await session.reconnect()
        #expect(await waitUntil { state(session, db) == .active(connections: 0) })
        await manager.close(session.id)
    }

    @Test func liveRuleChanges() async throws {
        let factory = FakeConnectionFactory()
        let web = PortForward(localPort: 18080, host: "localhost", port: 80)
        let manager = makeManager(factory)
        await manager.connect(server(forwards: [db, web]), forceNew: false)
        let session = try #require(manager.sessions.first)
        let connection = try #require(factory.lastConnection)
        #expect(await waitUntil { state(session, db) == .active(connections: 0) && state(session, web) == .active(connections: 0) })
        let dbListener = try #require(connection.listeners.first { $0.localPort == 13306 })
        let webListener = try #require(connection.listeners.first { $0.localPort == 18080 })

        // db changed (other target port), web removed, mail added; cache added but not started.
        var changed = db
        changed.port = 3307
        let mail = PortForward(localPort: 10025, host: "mail.internal", port: 25)
        session.setForwardRules([changed, mail, cache])

        #expect(session.forwards.map(\.rule) == [changed, mail, cache])
        #expect(await waitUntil { state(session, changed) == .active(connections: 0) && state(session, mail) == .active(connections: 0) })
        #expect(dbListener.isClosed)
        #expect(webListener.isClosed)
        let restarted = try #require(connection.listeners.last { $0.localPort == 13306 })
        #expect(restarted !== dbListener)
        #expect(restarted.port == 3307)
        #expect(state(session, cache) == .off)
        #expect(factory.ports.bound == [13306, 10025])

        // The same rules again: nothing restarts.
        let calls = connection.forwardCalls.count
        session.setForwardRules([changed, mail, cache])
        try await Task.sleep(for: .milliseconds(50))
        #expect(connection.forwardCalls.count == calls)

        // A rule that now starts on connect starts; one that no longer does stops.
        var cacheOn = cache
        cacheOn.startOnConnect = true
        var mailOff = mail
        mailOff.startOnConnect = false
        session.setForwardRules([changed, mailOff, cacheOn])
        #expect(await waitUntil { state(session, cacheOn) == .active(connections: 0) && state(session, mailOff) == .off })
        #expect(factory.ports.bound == [13306, 16379])

        // The rules a reconnect starts are the latest ones.
        await manager.close(session.id)
        #expect(factory.ports.bound.isEmpty)
    }

    @Test func temporaryForwardIsThisTabsOnly() async throws {
        let factory = FakeConnectionFactory()
        let manager = makeManager(factory)
        let quick = keyServer("quick")
        await manager.connect(quick, forceNew: false)
        let session = try #require(manager.sessions.first)
        #expect(session.forwards.isEmpty)

        var temporary = cache  // starts at once even though it would not start on connect
        temporary.localPort = 15432
        session.addTemporaryForward(temporary)
        #expect(await waitUntil { state(session, temporary) == .active(connections: 0) })
        #expect(session.server.portForwards.isEmpty)
        #expect(factory.ports.bound == [15432])

        // It lives as long as the tab: back after a reconnect, gone when the tab closes.
        factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { session.state == .disconnected && factory.ports.bound.isEmpty })
        await session.reconnect()
        #expect(await waitUntil { state(session, temporary) == .active(connections: 0) })
        await manager.close(session.id)
        #expect(factory.ports.bound.isEmpty)
    }

    @Test func secondTabShowsActiveElsewhere() async throws {
        let factory = FakeConnectionFactory()
        let manager = makeManager(factory)
        let saved = server(forwards: [db])
        await manager.connect(saved, forceNew: false)
        let first = try #require(manager.sessions.first)
        #expect(await waitUntil { state(first, db) == .active(connections: 0) })

        await manager.connect(saved, forceNew: true)
        let second = try #require(manager.sessions.last)
        #expect(second !== first)
        #expect(await waitUntil { state(second, db) == .activeElsewhere })
        // No bind was even tried.
        #expect(factory.connections[1].forwardCalls.isEmpty)
        #expect(status(second, db)?.isEnabled == false)

        // Turning it on there while the first tab holds it changes nothing.
        second.setForward(db.id, enabled: true)
        try await Task.sleep(for: .milliseconds(50))
        #expect(state(second, db) == .activeElsewhere)
        #expect(factory.connections[1].forwardCalls.isEmpty)

        // A drop of the first tab keeps its claim (its restart must not be taken).
        factory.connections[0].simulateDisconnect()
        #expect(await waitUntil { first.state == .disconnected && factory.ports.bound.isEmpty })
        second.setForward(db.id, enabled: true)
        try await Task.sleep(for: .milliseconds(50))
        #expect(state(second, db) == .activeElsewhere)
        await first.reconnect()
        #expect(await waitUntil { state(first, db) == .active(connections: 0) })

        // The first tab closes: the second may now turn the rule on.
        await manager.close(first.id)
        #expect(await waitUntil { state(second, db) == .off })
        second.setForward(db.id, enabled: true)
        #expect(await waitUntil { state(second, db) == .active(connections: 0) })
        #expect(factory.ports.bound == [13306])

        // Another server's tab wanting the same port just tries to bind it.
        var other = keyServer("other")
        other.portForwards = [PortForward(localPort: 13306, port: 5432)]
        await manager.connect(other, forceNew: false)
        let third = try #require(manager.sessions.last)
        #expect(await waitUntil { third.forwards.first?.state == .failed("Port 13306 is in use.") })
        #expect(factory.connections[2].forwardCalls.count == 1)
    }

    /// A tab that stays down with no automatic attempt left (the schedule ran out, automatic
    /// reconnects are off, or a manual attempt failed) gives its ports up: another tab of the
    /// server may run them. Its own reconnect later claims them again, unless taken meanwhile.
    @Test func tabLeftDownReleasesItsPorts() async throws {
        let shortBackoff: [Duration] = [.milliseconds(10), .milliseconds(20), .milliseconds(30)]
        // The schedule runs out.
        do {
            let factory = FakeConnectionFactory()
            factory.script(.succeed, .succeed)
            let manager = makeManager(factory, autoReconnectDelay: .milliseconds(10), autoReconnectBackoff: shortBackoff)
            let saved = server(forwards: [db])
            await manager.connect(saved, forceNew: false)
            let first = try #require(manager.sessions.first)
            #expect(await waitUntil { state(first, db) == .active(connections: 0) })
            await manager.connect(saved, forceNew: true)
            let second = try #require(manager.sessions.last)
            #expect(await waitUntil { state(second, db) == .activeElsewhere })

            factory.fallback = .fail(.hostUnreachable("k.example"))
            factory.connections[0].simulateDisconnect()
            #expect(await waitUntil { factory.connectCount == 5 })
            #expect(await waitUntil { state(second, db) == .off })
            #expect(manager.forwardPortOwner(13306, serverID: saved.id) == nil)
            #expect(first.state == .disconnected)
            second.setForward(db.id, enabled: true)
            #expect(await waitUntil { state(second, db) == .active(connections: 0) })

            // The first tab comes back: the port is the second tab's now.
            factory.script(.succeed)
            await first.reconnect()
            #expect(first.state == .connected)
            #expect(await waitUntil { state(first, db) == .activeElsewhere })
        }
        // Automatic reconnects are off: the drop alone leaves the tab down.
        do {
            let factory = FakeConnectionFactory()
            let manager = makeManager(factory, autoReconnectDelay: .zero)
            let saved = server(forwards: [db])
            await manager.connect(saved, forceNew: false)
            let first = try #require(manager.sessions.first)
            #expect(await waitUntil { state(first, db) == .active(connections: 0) })
            first.allowsAutoReconnect = false
            factory.lastConnection?.simulateDisconnect()
            #expect(await waitUntil { manager.forwardPortOwner(13306, serverID: saved.id) == nil })
            #expect(factory.ports.bound.isEmpty)

            // Back with nobody else on the port: it starts again.
            await first.reconnect()
            #expect(await waitUntil { state(first, db) == .active(connections: 0) })
            #expect(manager.forwardPortOwner(13306, serverID: saved.id) == first.id)
        }
        // A manual attempt fails during the automatic schedule's wait: the tab is down (failed).
        do {
            let factory = FakeConnectionFactory()
            factory.script(.succeed, .fail(.hostUnreachable("k.example")))
            let manager = makeManager(factory)  // the automatic attempt is a minute away
            let saved = server(forwards: [db])
            await manager.connect(saved, forceNew: false)
            let first = try #require(manager.sessions.first)
            #expect(await waitUntil { state(first, db) == .active(connections: 0) })
            factory.lastConnection?.simulateDisconnect()
            #expect(await waitUntil { first.state == .disconnected })
            // Waiting for the automatic attempt: the claim is kept for it.
            try await Task.sleep(for: .milliseconds(50))
            #expect(manager.forwardPortOwner(13306, serverID: saved.id) == first.id)
            await first.reconnect()
            guard case .failed = first.state else {
                Issue.record("expected .failed, got \(first.state)")
                return
            }
            #expect(await waitUntil { manager.forwardPortOwner(13306, serverID: saved.id) == nil })
        }
    }

    @Test func ruleChangeKeepsTheClaim() async throws {
        let factory = FakeConnectionFactory()
        factory.ports.closeDelay = .milliseconds(100)
        let manager = makeManager(factory)
        let saved = server(forwards: [db])
        await manager.connect(saved, forceNew: false)
        let first = try #require(manager.sessions.first)
        #expect(await waitUntil { state(first, db) == .active(connections: 0) })
        await manager.connect(saved, forceNew: true)
        let second = try #require(manager.sessions.last)
        #expect(await waitUntil { state(second, db) == .activeElsewhere })

        // The saved rule's target changes: the first tab restarts it on the same port and keeps
        // it; the second tab never sees the port as free.
        var changed = db
        changed.port = 3307
        first.setForwardRules([changed])
        second.setForwardRules([changed])
        #expect(state(second, changed) == .activeElsewhere)
        #expect(await waitUntil { state(first, changed) == .active(connections: 0) })
        try await Task.sleep(for: .milliseconds(150))
        #expect(state(second, changed) == .activeElsewhere)
        #expect(manager.forwardPortOwner(13306, serverID: saved.id) == first.id)
        second.setForward(changed.id, enabled: true)
        try await Task.sleep(for: .milliseconds(50))
        #expect(state(second, changed) == .activeElsewhere)
        #expect(factory.connections[1].forwardCalls.isEmpty)
    }

    @Test func switchOffFreesThePortBeforeOtherTabsHearOfIt() async throws {
        let factory = FakeConnectionFactory()
        factory.ports.closeDelay = .milliseconds(200)
        let manager = makeManager(factory)
        let saved = server(forwards: [db])
        await manager.connect(saved, forceNew: false)
        let first = try #require(manager.sessions.first)
        #expect(await waitUntil { state(first, db) == .active(connections: 0) })
        await manager.connect(saved, forceNew: true)
        let second = try #require(manager.sessions.last)
        #expect(await waitUntil { state(second, db) == .activeElsewhere })

        first.setForward(db.id, enabled: false)
        // While the listener is still closing the port stays the first tab's.
        #expect(state(second, db) == .activeElsewhere)
        second.setForward(db.id, enabled: true)
        try await Task.sleep(for: .milliseconds(50))
        #expect(state(second, db) == .activeElsewhere)
        #expect(factory.connections[1].forwardCalls.isEmpty)

        // Closed: now the second tab hears of it and can take the port.
        #expect(await waitUntil { state(second, db) == .off })
        #expect(factory.ports.bound.isEmpty)
        second.setForward(db.id, enabled: true)
        #expect(await waitUntil { state(second, db) == .active(connections: 0) })
        #expect(manager.forwardPortOwner(13306, serverID: saved.id) == second.id)
    }

    @Test func toggleIsPerTab() async throws {
        let factory = FakeConnectionFactory()
        let manager = makeManager(factory, autoReconnectDelay: .zero)
        let saved = server(forwards: [db])
        await manager.connect(saved, forceNew: false)
        let session = try #require(manager.sessions.first)
        #expect(await waitUntil { state(session, db) == .active(connections: 0) })
        let listener = try #require(factory.lastConnection?.listeners.first)

        session.setForward(db.id, enabled: false)
        #expect(await waitUntil { listener.isClosed && factory.ports.bound.isEmpty })
        #expect(await waitUntil { manager.forwardPortOwner(13306, serverID: saved.id) == nil })
        #expect(state(session, db) == .off)
        #expect(status(session, db)?.isEnabled == false)
        // The rule itself is unchanged.
        #expect(status(session, db)?.rule == db)
        #expect(session.server.portForwards == [db])

        // Off stays off for the tab's life, also after a reconnect.
        factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { factory.connectCount == 2 && session.state == .connected })
        try await Task.sleep(for: .milliseconds(50))
        #expect(state(session, db) == .off)
        #expect(factory.connections[1].forwardCalls.isEmpty)

        // Another tab of the same server, opened now, starts the rule on its own.
        await manager.connect(saved, forceNew: true)
        let second = try #require(manager.sessions.last)
        #expect(await waitUntil { state(second, db) == .active(connections: 0) })

        // Back on in the first tab: the second tab holds it now.
        session.setForward(db.id, enabled: true)
        #expect(await waitUntil { state(session, db) == .activeElsewhere })
        await manager.close(second.id)
        session.setForward(db.id, enabled: true)
        #expect(await waitUntil { state(session, db) == .active(connections: 0) })
        await manager.close(session.id)
        #expect(factory.ports.bound.isEmpty)
    }

    @Test func messages() {
        #expect(RemoteError.portInUse(16379).userMessage == "Port 16379 is in use.")
        #expect(RemoteError.forwardingRefused.userMessage
            == "The server does not allow port forwarding (AllowTcpForwarding).")
    }
}
