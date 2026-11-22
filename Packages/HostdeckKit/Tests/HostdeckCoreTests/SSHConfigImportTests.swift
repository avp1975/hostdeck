import Foundation
import Testing
@testable import HostdeckCore

@Suite(.english) struct SSHConfigImportTests {
    private func entry(_ alias: String, host: String? = nil, port: Int = 22, user: String = "deploy",
                       key: String? = nil, unsupported: String? = nil, invalidPort: String? = nil) -> SSHConfigEntry {
        SSHConfigEntry(alias: alias, host: host ?? "\(alias).example", port: port, user: user,
                       identityFile: key, unsupported: unsupported, invalidPort: invalidPort)
    }

    private func folder(named name: String, in tree: ServerTree) -> (Folder, [ServerNode])? {
        for case .folder(let f, let children) in tree.roots where f.name == name { return (f, children) }
        return nil
    }

    @Test func addsIntoNewFolder() {
        var tree = ServerTree()
        let result = tree.importSSHConfig([entry("a"), entry("b")], folderName: "SSH Config")
        #expect(result.added == ["a", "b"])
        #expect(tree.roots.count == 1)
        let (_, children) = folder(named: "SSH Config", in: tree)!
        let names = children.compactMap { node -> String? in
            if case .server(let s) = node { s.name } else { nil }
        }
        #expect(names == ["a", "b"])
        if case .server(let s) = children[0] { #expect(s.proto == .sftp && s.auth == .password) }
    }

    @Test func reusesExistingRootFolder() {
        var tree = ServerTree()
        tree.addServer(Server(name: "x", host: "x.example", user: "u"), parent: nil)
        let id = tree.addFolder(name: "SSH Config", parent: nil)
        _ = tree.importSSHConfig([entry("a")], folderName: "SSH Config")
        #expect(tree.roots.count == 2)
        #expect(tree.servers(inFolder: id).map(\.name) == ["a"])
    }

    @Test func skipsExistingAnywhere() {
        var tree = ServerTree()
        let other = tree.addFolder(name: "Work", parent: nil)
        tree.addServer(Server(name: "prod", host: "203.0.113.5", port: 2200, user: "deploy"), parent: other)
        let before = tree
        let result = tree.importSSHConfig([entry("p", host: "203.0.113.5", port: 2200)], folderName: "SSH Config")
        #expect(result.existing == ["p"])
        #expect(result.added.isEmpty)
        #expect(tree == before)
    }

    @Test func existingHostComparesCaseInsensitively() {
        var tree = ServerTree()
        tree.addServer(Server(name: "prod", host: "Example.COM", user: "deploy"), parent: nil)
        let result = tree.importSSHConfig([entry("p", host: "example.com")], folderName: "SSH Config")
        #expect(result.existing == ["p"])
    }

    @Test func reimportAfterUserEditsDoesNotDuplicate() {
        var tree = ServerTree()
        let entries = [entry("a"), entry("b")]
        _ = tree.importSSHConfig(entries, folderName: "SSH Config")
        var renamed = tree.allServers()[0].server
        renamed.name = "Renamed"
        tree.update(renamed)
        try! tree.move(renamed.id, toParent: nil, index: 0)
        let result = tree.importSSHConfig(entries, folderName: "SSH Config")
        #expect(result.added.isEmpty)
        #expect(result.existing == ["a", "b"])
        #expect(tree.allServers().count == 2)
        #expect(tree.server(renamed.id)?.name == "Renamed")
    }

    @Test func duplicateWithinOneImport() {
        var tree = ServerTree()
        let result = tree.importSSHConfig([entry("a", host: "h.example"), entry("b", host: "H.example")],
                                          folderName: "SSH Config")
        #expect(result.added == ["a"])
        #expect(result.existing == ["b"])
        #expect(tree.allServers().count == 1)
    }

    @Test func skipsUnsupportedAndInvalidPort() {
        var tree = ServerTree()
        let result = tree.importSSHConfig([
            entry("j", unsupported: "ProxyJump"),
            entry("p", invalidPort: "99999"),
            entry("ok"),
        ], folderName: "SSH Config")
        #expect(result.skipped == ["j", "p"])
        #expect(result.added == ["ok"])
        #expect(tree.allServers().count == 1)
    }

    @Test func nothingToAddCreatesNoFolder() {
        var tree = ServerTree()
        let result = tree.importSSHConfig([entry("j", unsupported: "ProxyCommand")], folderName: "SSH Config")
        #expect(result.added.isEmpty)
        #expect(tree.roots.isEmpty)
        #expect(tree.importSSHConfig([], folderName: "SSH Config") == SSHConfigImportResult(added: [], existing: [], skipped: []))
        #expect(tree.roots.isEmpty)
    }

    @Test func keyFileAuth() {
        var tree = ServerTree()
        _ = tree.importSSHConfig([entry("a", key: "/home/u/.ssh/k")], folderName: "SSH Config")
        #expect(tree.allServers()[0].server.auth == .keyFile(path: "/home/u/.ssh/k"))
    }

    @Test func expandsReusedFolderWhenAdding() {
        var tree = ServerTree()
        let id = tree.addFolder(name: "SSH Config", parent: nil)
        tree.setExpanded(id, false)
        _ = tree.importSSHConfig([entry("a")], folderName: "SSH Config")
        guard case .folder(let f, _) = tree.roots[0] else { Issue.record("no folder"); return }
        #expect(f.isExpanded)
    }

    @Test func leavesExpansionWhenNothingAdded() {
        var tree = ServerTree()
        let id = tree.addFolder(name: "SSH Config", parent: nil)
        tree.setExpanded(id, false)
        _ = tree.importSSHConfig([entry("a", unsupported: "ProxyJump")], folderName: "SSH Config")
        guard case .folder(let f, _) = tree.roots[0] else { Issue.record("no folder"); return }
        #expect(!f.isExpanded)
    }
}
