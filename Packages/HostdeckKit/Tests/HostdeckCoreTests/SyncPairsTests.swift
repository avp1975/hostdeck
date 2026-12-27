import Foundation
import Testing
@testable import HostdeckCore

@MainActor @Suite(.english) struct SyncPairsTests {
    private let server = UUID()

    private func withStore(_ body: (SyncPairs, UserDefaults) -> Void) {
        let name = "test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        body(SyncPairs(defaults: defaults), defaults)
    }

    private func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }

    /// "mac|skip"
    private func pair(_ store: SyncPairs, _ server: UUID, _ folder: String) -> String? {
        store.pair(serverID: server, folder: folder).map { "\($0.mac)|\($0.skip)" }
    }

    @Test func keepsWhatWasUsedWithAFolder() {
        withStore { store, defaults in
            store.record(serverID: server, folder: "/www", mac: "/mac/a", skip: ".git", at: at(1))
            // Nothing is skipped: that is a choice, too.
            store.record(serverID: server, folder: "/img", mac: "/mac/b", skip: "", at: at(2))
            for store in [store, SyncPairs(defaults: defaults)] {
                #expect(pair(store, server, "/www") == "/mac/a|.git")
                #expect(pair(store, server, "/img") == "/mac/b|")
                #expect(pair(store, server, "/other") == nil)
                #expect(pair(store, UUID(), "/www") == nil)
            }
        }
    }

    @Test func aFolderHasOnePair() {
        withStore { store, defaults in
            store.record(serverID: server, folder: "/www", mac: "/mac/a", skip: "x", at: at(1))
            store.record(serverID: server, folder: "/www/", mac: "/mac/b", skip: "y", at: at(2))
            #expect(pair(store, server, "/www") == "/mac/b|y")
            #expect(pair(store, server, "/www/") == "/mac/b|y")
            #expect(defaults.array(forKey: SyncPairs.key)?.count == 1)
            store.record(serverID: server, folder: "/", mac: "/mac/c", skip: "", at: at(3))
            #expect(pair(store, server, "/") == "/mac/c|")
        }
    }

    /// Two spellings of a letter are two folders to a server.
    @Test func foldersAreComparedByteByByte() {
        withStore { store, _ in
            store.record(serverID: server, folder: "/caf\u{E9}", mac: "/mac/a", skip: "", at: at(1))
            #expect(pair(store, server, "/cafe\u{301}") == nil)
            #expect(pair(store, server, "/CAF\u{E9}") == nil)
        }
    }

    @Test func theOldestOfMoreThanAHundredGoes() {
        withStore { store, defaults in
            // Not in the order of time.
            for i in (0...100).reversed() {
                store.record(serverID: server, folder: "/\(i)", mac: "/mac/\(i)", skip: "", at: at(Double(i)))
            }
            for store in [store, SyncPairs(defaults: defaults)] {
                #expect(pair(store, server, "/0") == nil)
                #expect(pair(store, server, "/1") == "/mac/1|")
                #expect(pair(store, server, "/100") == "/mac/100|")
            }
            #expect(defaults.array(forKey: SyncPairs.key)?.count == 100)
            // Used again, it is not the oldest any more.
            store.record(serverID: server, folder: "/1", mac: "/mac/1", skip: "", at: at(200))
            store.record(serverID: server, folder: "/new", mac: "/mac/new", skip: "", at: at(201))
            #expect(pair(store, server, "/1") != nil)
            #expect(pair(store, server, "/2") == nil)
        }
    }

    @Test func forgetsAServer() {
        withStore { store, defaults in
            let other = UUID()
            store.record(serverID: server, folder: "/a", mac: "/mac/a", skip: "", at: at(1))
            store.record(serverID: server, folder: "/b", mac: "/mac/b", skip: "", at: at(2))
            store.record(serverID: other, folder: "/a", mac: "/mac/c", skip: "", at: at(3))
            store.forget(serverID: server)
            for store in [store, SyncPairs(defaults: defaults)] {
                #expect(pair(store, server, "/a") == nil)
                #expect(pair(store, server, "/b") == nil)
                #expect(pair(store, other, "/a") == "/mac/c|")
            }
        }
    }

    @Test func storesNothingElse() {
        withStore { store, defaults in
            store.record(serverID: server, folder: "/a", mac: "/mac/a", skip: "x", at: at(1))
            let raw = defaults.array(forKey: SyncPairs.key) as? [[String: Any]]
            #expect(raw?.count == 1)
            #expect(Set(raw?.first?.keys.map { $0 } ?? []) == ["server", "folder", "mac", "skip", "time"])
        }
    }

    @Test func takesOnlyWholePathsOfTheMac() {
        withStore { store, defaults in
            store.record(serverID: server, folder: "/a", mac: "/mac/a", skip: "x", at: at(1))
            for mac in ["", "mac/b", "~/b"] {
                store.record(serverID: server, folder: "/a", mac: mac, skip: "y", at: at(2))
                #expect(pair(store, server, "/a") == "/mac/a|x")
                var raw = defaults.array(forKey: SyncPairs.key) as? [[String: Any]] ?? []
                raw[0]["mac"] = mac
                let name = "test-" + UUID().uuidString, other = UserDefaults(suiteName: name)!
                defer { other.removePersistentDomain(forName: name) }
                other.set(raw, forKey: SyncPairs.key)
                #expect(pair(SyncPairs(defaults: other), server, "/a") == nil)
            }
        }
    }

    @Test func leavesOutWhatItCannotRead() {
        withStore { store, defaults in
            store.record(serverID: server, folder: "/a", mac: "/mac/a", skip: "x", at: at(1))
            let good = defaults.array(forKey: SyncPairs.key) ?? []
            defaults.set(["text", ["server": "no id", "folder": "/b"], ["server": server.uuidString]] + good, forKey: SyncPairs.key)
            #expect(pair(SyncPairs(defaults: defaults), server, "/a") == "/mac/a|x")
            defaults.set("text", forKey: SyncPairs.key)
            #expect(pair(SyncPairs(defaults: defaults), server, "/a") == nil)
        }
    }
}
