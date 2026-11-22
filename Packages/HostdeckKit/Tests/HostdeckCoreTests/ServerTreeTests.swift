import Foundation
import Testing
@testable import HostdeckCore

@Suite(.english) struct ServerTreeTests {
    private func srv(_ name: String) -> Server {
        Server(name: name, host: "\(name).example", port: 22, user: "root")
    }

    @Test func deleteFolderLiftsChildrenInPlace() {
        var t = ServerTree(roots: [])
        let a = srv("A"), b = srv("B"), x = srv("x"), y = srv("y")
        t.addServer(a, parent: nil)
        let f = t.addFolder(name: "F", parent: nil)
        t.addServer(b, parent: nil)
        t.addServer(x, parent: f)
        t.addServer(y, parent: f)
        t.deleteFolder(f)
        #expect(t.roots.map(\.id) == [a.id, x.id, y.id, b.id])
    }

    @Test func moveIntoOwnDescendantThrows() {
        var t = ServerTree(roots: [])
        let f1 = t.addFolder(name: "F1", parent: nil)
        let f2 = t.addFolder(name: "F2", parent: f1)
        #expect(throws: ServerTreeError.moveIntoOwnDescendant) {
            try t.move(f1, toParent: f2, index: 0)
        }
        #expect(throws: ServerTreeError.moveIntoOwnDescendant) {
            try t.move(f1, toParent: f1, index: 0)
        }
    }

    @Test func moveReordersWithinFolder() throws {
        var t = ServerTree(roots: [])
        let f = t.addFolder(name: "F", parent: nil)
        let x = srv("x"), y = srv("y")
        t.addServer(x, parent: f)
        t.addServer(y, parent: f)
        try t.move(y.id, toParent: f, index: 0)
        #expect(t.servers(inFolder: f).map(\.id) == [y.id, x.id])
    }

    @Test func moveClampsIndexAndReportsNotFound() throws {
        var t = ServerTree(roots: [])
        let f = t.addFolder(name: "F", parent: nil)
        let x = srv("x")
        t.addServer(x, parent: nil)
        try t.move(x.id, toParent: f, index: 99)
        #expect(t.servers(inFolder: f).map(\.id) == [x.id])
        #expect(throws: ServerTreeError.notFound) { try t.move(UUID(), toParent: nil, index: 0) }
        #expect(throws: ServerTreeError.notFound) { try t.move(x.id, toParent: UUID(), index: 0) }
        #expect(throws: ServerTreeError.notFound) { try t.move(x.id, toParent: x.id, index: 0) }
    }

    @Test func pathOfNestedServer() {
        var t = ServerTree(roots: [])
        let c = t.addFolder(name: "Clients", parent: nil)
        let s = t.addFolder(name: "Shop", parent: c)
        let server = srv("shop")
        t.addServer(server, parent: s)
        #expect(t.path(of: server.id) == ["Clients", "Shop"])
        #expect(t.allServers().first?.path == ["Clients", "Shop"])
    }

    @Test func serversInFolderAreDirectChildrenOnly() {
        var t = ServerTree(roots: [])
        let f = t.addFolder(name: "F", parent: nil)
        let g = t.addFolder(name: "G", parent: f)
        let direct = srv("d"), nested = srv("n")
        t.addServer(direct, parent: f)
        t.addServer(nested, parent: g)
        #expect(t.servers(inFolder: f).map(\.id) == [direct.id])
    }

    @Test func identityFormat() {
        #expect(Server(host: "h", port: 2222, user: "u").identity == "u@h:2222")
    }

    @Test func updateRenameExpandDelete() {
        var t = ServerTree(roots: [])
        let f = t.addFolder(name: "F", parent: nil)
        var s = srv("s")
        t.addServer(s, parent: f)
        s.host = "new"
        t.update(s)
        #expect(t.server(s.id)?.host == "new")
        t.rename(folder: f, to: "G")
        t.setExpanded(f, false)
        guard case .folder(let folder, _) = t.roots[0] else { Issue.record("not folder"); return }
        #expect(folder.name == "G")
        #expect(folder.isExpanded == false)
        t.deleteServer(s.id)
        #expect(t.server(s.id) == nil)
    }
}
