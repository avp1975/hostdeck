import Foundation
import Testing
@testable import HostdeckCore

@MainActor @Suite(.english) struct RecentFoldersTests {
    private func withStore(_ body: (RecentFolders, UserDefaults) -> Void) {
        let name = "test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        body(RecentFolders(defaults: defaults), defaults)
    }

    private func tree(_ servers: Server...) -> ServerTree {
        var tree = ServerTree()
        for s in servers { tree.addServer(s, parent: nil) }
        return tree
    }

    private func at(_ s: Double) -> Date { Date(timeIntervalSince1970: s) }

    @Test func recordsNewestFirst() {
        withStore { store, _ in
            let s = Server(host: "h", user: "u")
            store.record(serverID: s.id, path: "/a", at: at(1))
            store.record(serverID: s.id, path: "/b", at: at(2))
            #expect(store.recent(in: tree(s), limit: 10).map(\.path) == ["/b", "/a"])
        }
    }

    @Test func repeatMovesToTop() {
        withStore { store, _ in
            let s = Server(host: "h", user: "u")
            store.record(serverID: s.id, path: "/a", at: at(1))
            store.record(serverID: s.id, path: "/b", at: at(2))
            store.record(serverID: s.id, path: "/a", at: at(3))
            let recent = store.recent(in: tree(s), limit: 10)
            #expect(recent.map(\.path) == ["/a", "/b"])
            #expect(recent[0].time == at(3))
        }
    }

    @Test func perServerLimitKeepsTen() {
        withStore { store, _ in
            let s = Server(host: "h", user: "u")
            for i in 0..<12 { store.record(serverID: s.id, path: "/p\(i)", at: at(Double(i))) }
            let recent = store.recent(in: tree(s), limit: 100)
            #expect(recent.count == 10)
            #expect(recent.first?.path == "/p11")
            #expect(recent.last?.path == "/p2")
        }
    }

    @Test func totalLimitKeepsHundred() {
        withStore { store, _ in
            let servers = (0..<12).map { Server(host: "h\($0)", user: "u") }
            var t = ServerTree()
            for s in servers { t.addServer(s, parent: nil) }
            var clock = 0.0
            for s in servers {
                for i in 0..<10 { clock += 1; store.record(serverID: s.id, path: "/p\(i)", at: at(clock)) }
            }
            let recent = store.recent(in: t, limit: 1000)
            #expect(recent.count == 100)
            #expect(recent.first?.time == at(120))
            #expect(!recent.contains { $0.serverID == servers[0].id })
        }
    }

    @Test func forgetRemovesServer() {
        withStore { store, defaults in
            let a = Server(host: "a", user: "u"), b = Server(host: "b", user: "u")
            store.record(serverID: a.id, path: "/x", at: at(1))
            store.record(serverID: b.id, path: "/y", at: at(2))
            store.forget(serverID: a.id)
            #expect(store.recent(in: tree(a, b), limit: 10).map(\.path) == ["/y"])
            #expect(RecentFolders(defaults: defaults).recent(in: tree(a, b), limit: 10).map(\.path) == ["/y"])
        }
    }

    @Test func survivesRestart() {
        withStore { store, defaults in
            let s = Server(host: "h", user: "u")
            store.record(serverID: s.id, path: "/a", at: at(5))
            let again = RecentFolders(defaults: defaults).recent(in: tree(s), limit: 10)
            #expect(again == [RecentFolder(serverID: s.id, path: "/a", time: at(5))])
        }
    }

    @Test func skipsServersNotInTree() {
        withStore { store, _ in
            let kept = Server(host: "k", user: "u"), gone = Server(host: "g", user: "u")
            store.record(serverID: kept.id, path: "/k", at: at(1))
            store.record(serverID: gone.id, path: "/g", at: at(2))
            #expect(store.recent(in: tree(kept), limit: 10).map(\.path) == ["/k"])
        }
    }

    @Test func limitCapsResult() {
        withStore { store, _ in
            let s = Server(host: "h", user: "u")
            for i in 0..<5 { store.record(serverID: s.id, path: "/p\(i)", at: at(Double(i))) }
            #expect(store.recent(in: tree(s), limit: 2).count == 2)
        }
    }

    @Test func storesOnlyIDPathTime() {
        withStore { store, defaults in
            let s = Server(host: "h", user: "u")
            store.record(serverID: s.id, path: "/a", at: at(1))
            let raw = defaults.array(forKey: "folders.recent") as? [[String: Any]]
            #expect(raw?.count == 1)
            #expect(Set(raw?.first?.keys.map { $0 } ?? []) == ["server", "path", "time"])
        }
    }
}
