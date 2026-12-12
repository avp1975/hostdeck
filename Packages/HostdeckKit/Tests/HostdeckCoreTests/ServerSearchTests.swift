import Foundation
import Testing
@testable import HostdeckCore

@Suite(.english) struct ServerSearchTests {
    @Test func searchFindsAcrossFoldersWithPath() {
        var t = ServerTree()
        let clients = t.addFolder(name: "Clients", parent: nil)
        let shop = t.addFolder(name: "Shop", parent: clients)
        t.addServer(Server(name: "prod-shop", host: "10.0.0.1", user: "deploy"), parent: shop)
        t.addServer(Server(name: "other", host: "10.0.0.2", user: "root"), parent: nil)
        let hits = ServerSearch.search("shop", in: t)
        #expect(hits.count == 1)
        #expect(hits[0].server.name == "prod-shop")
        #expect(hits[0].path == ["Clients", "Shop"])
    }

    @Test func searchRanksWordStartsFirst() {
        var t = ServerTree()
        t.addServer(Server(name: "my-prod", host: "a", user: "u"), parent: nil)
        t.addServer(Server(name: "prod-b", host: "b", user: "u"), parent: nil)
        t.addServer(Server(name: "prod-a", host: "c", user: "u"), parent: nil)
        t.addServer(Server(name: "p-r-o-d", host: "d", user: "u"), parent: nil)
        let names = ServerSearch.search("PROD", in: t).map(\.server.name)
        #expect(names == ["my-prod", "prod-a", "prod-b", "p-r-o-d"])
        let scores = ServerSearch.search("prod", in: t).map(\.score)
        #expect(scores == scores.sorted(by: >))
    }

    @Test func searchFuzzySubsequence() {
        var t = ServerTree()
        t.addServer(Server(name: "prod-web", host: "w", user: "u"), parent: nil)
        t.addServer(Server(name: "staging", host: "s", user: "u"), parent: nil)
        #expect(ServerSearch.search("prw", in: t).map(\.server.name) == ["prod-web"])
    }

    @Test func searchMatchesHostAndUserAtHost() {
        var t = ServerTree()
        t.addServer(Server(name: "x", host: "files.example.com", user: "alice"), parent: nil)
        #expect(ServerSearch.search("example", in: t).count == 1)
        #expect(ServerSearch.search("alice@files", in: t).count == 1)
    }

    @Test func searchEmptyQueryReturnsEmpty() {
        var t = ServerTree()
        t.addServer(Server(name: "a", host: "a", user: "u"), parent: nil)
        #expect(ServerSearch.search("", in: t).isEmpty)
        #expect(ServerSearch.search("  ", in: t).isEmpty)
    }

    @Test func wordStartInNameRanksWithPrefix() {
        var t = ServerTree()
        t.addServer(Server(name: "production", host: "a", user: "u"), parent: nil)
        t.addServer(Server(name: "api-prod", host: "b", user: "u"), parent: nil)
        let hits = ServerSearch.search("prod", in: t)
        #expect(hits.map(\.score) == [300, 300])
        #expect(hits.map(\.server.name) == ["api-prod", "production"])
    }

    @Test func hitCarriesNameRanges() {
        var t = ServerTree()
        t.addServer(Server(name: "api-prod", host: "h", user: "u"), parent: nil)
        #expect(ServerSearch.search("prod", in: t)[0].nameRanges == [4..<8])
    }

    @Test func hitCarriesAddressRanges() {
        var t = ServerTree()
        t.addServer(Server(name: "x", host: "files", user: "alice"), parent: nil)
        let hit = ServerSearch.search("alice@", in: t)[0]
        #expect(hit.nameRanges.isEmpty)
        #expect(hit.addressRanges == [0..<6])
    }
}
