import Foundation
import Testing
@testable import HostdeckCore

@Suite(.english) struct SSHConfigImportTests {
    private func entry(_ alias: String, host: String? = nil, port: Int = 22, user: String = "deploy",
                       key: String? = nil, unsupported: String? = nil, invalidPort: String? = nil,
                       agent: String? = nil, jump: [String] = [],
                       forwards: [PortForward] = []) -> SSHConfigEntry {
        SSHConfigEntry(alias: alias, host: host ?? "\(alias).example", port: port, user: user,
                       identityFile: key, unsupported: unsupported, invalidPort: invalidPort,
                       identityAgent: agent, proxyJump: jump, localForwards: forwards)
    }

    /// A `.pub` file's text and the key blob inside it.
    private static let blob = Data([0, 0, 0, 11, 115, 115, 104, 45, 101, 100, 50, 53, 53, 49, 57, 1, 2, 3])
    private static var pubLine: String { "ssh-ed25519 \(blob.base64EncodedString()) me@laptop\n" }

    private func files(_ contents: [String: String]) -> SSHConfigFiles {
        SSHConfigFiles(read: { contents[$0] }, glob: { contents[$0] == nil ? [] : [$0] })
    }

    private func server(_ alias: String, in tree: ServerTree) -> Server? {
        tree.allServers().map(\.server).first { $0.name == alias }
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

    @Test func importCarriesForwards() {
        var tree = ServerTree()
        let rules = [PortForward(localPort: 13306, port: 3306), PortForward(localPort: 8080, host: "web", port: 80)]
        _ = tree.importSSHConfig([entry("db", forwards: rules)], folderName: "SSH Config")
        #expect(server("db", in: tree)?.portForwards == rules)
    }

    @Test func importLeavesSavedServersAlone() {
        var tree = ServerTree()
        let saved = Server(name: "db", host: "db.example", user: "deploy",
                           portForwards: [PortForward(localPort: 1, port: 2)])
        tree.addServer(saved, parent: nil)
        let before = tree
        let result = tree.importSSHConfig([entry("db", forwards: [PortForward(localPort: 13306, port: 3306)])],
                                          folderName: "SSH Config")
        #expect(result.existing == ["db"])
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
            entry("j", unsupported: "ProxyCommand"),
            entry("p", invalidPort: "99999"),
            entry("ok"),
        ], folderName: "SSH Config")
        #expect(result.skipped == ["j", "p"])
        #expect(result.skipReasons == ["j": .proxyCommand, "p": .invalidPort])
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
        _ = tree.importSSHConfig([entry("a", unsupported: "ProxyCommand")], folderName: "SSH Config")
        guard case .folder(let f, _) = tree.roots[0] else { Issue.record("no folder"); return }
        #expect(!f.isExpanded)
    }

    // MARK: - Agent

    @Test func agentWithPubIdentityFile() {
        var tree = ServerTree()
        let fs = files(["/k/id.pub": Self.pubLine])
        _ = tree.importSSHConfig([entry("a", key: "/k/id.pub", agent: "/s.sock")], folderName: "SSH Config", files: fs)
        #expect(server("a", in: tree)?.auth == .agent(publicKey: Self.blob))
    }

    @Test func agentWithoutIdentityFile() {
        var tree = ServerTree()
        _ = tree.importSSHConfig([entry("a", agent: "/s.sock"), entry("b", agent: "SSH_AUTH_SOCK")],
                                 folderName: "SSH Config", files: files([:]))
        #expect(server("a", in: tree)?.auth == .agent(publicKey: nil))
        #expect(server("b", in: tree)?.auth == .agent(publicKey: nil))
    }

    @Test func privateKeyMissingButPubPresent() {
        var tree = ServerTree()
        let fs = files(["/k/id.pub": Self.pubLine])
        _ = tree.importSSHConfig([entry("a", key: "/k/id")], folderName: "SSH Config", files: fs)
        #expect(server("a", in: tree)?.auth == .agent(publicKey: Self.blob))
    }

    @Test func privateKeyPresentStaysKeyFile() {
        var tree = ServerTree()
        let fs = files(["/k/id": "PRIVATE", "/k/id.pub": Self.pubLine])
        _ = tree.importSSHConfig([entry("a", key: "/k/id"), entry("b", key: "/k/id", agent: "none")],
                                 folderName: "SSH Config", files: fs)
        #expect(server("a", in: tree)?.auth == .keyFile(path: "/k/id"))
        #expect(server("b", in: tree)?.auth == .keyFile(path: "/k/id"))
    }

    @Test func identityAgentNoneKeepsPassword() {
        var tree = ServerTree()
        _ = tree.importSSHConfig([entry("a", agent: "none")], folderName: "SSH Config", files: files([:]))
        #expect(server("a", in: tree)?.auth == .password)
    }

    @Test func differentAgentNoted() {
        var tree = ServerTree()
        let result = tree.importSSHConfig(
            [entry("a", agent: "/other.sock"), entry("b", agent: "/mine.sock"), entry("c", agent: "none")],
            folderName: "SSH Config", agentSocketPath: "/mine.sock", files: files([:]))
        #expect(result.differentAgentPath == "/other.sock")
        #expect(result.differentAgentNote == "Some hosts use a different SSH agent (/other.sock). Choose it in Settings → SSH.")
        var same = ServerTree()
        let none = same.importSSHConfig([entry("b", agent: "/mine.sock"), entry("s", agent: "SSH_AUTH_SOCK")],
                                        folderName: "SSH Config", agentSocketPath: "/mine.sock", files: files([:]))
        #expect(none.differentAgentPath == nil && none.differentAgentNote == nil)
        // No agent chosen or found: any IdentityAgent differs.
        var unset = ServerTree()
        let r = unset.importSSHConfig([entry("a", agent: "/other.sock")], folderName: "SSH Config",
                                      agentSocketPath: nil, files: files([:]))
        #expect(r.differentAgentPath == "/other.sock")
    }

    // MARK: - Jump servers

    @Test func jumpToImportedAlias() {
        var tree = ServerTree()
        let result = tree.importSSHConfig([entry("target", jump: ["bastion"]), entry("bastion")],
                                          folderName: "SSH Config", files: files([:]))
        #expect(result.added == ["target", "bastion"])
        #expect(server("target", in: tree)?.jumpServerID == server("bastion", in: tree)?.id)
        #expect(server("bastion", in: tree)?.jumpServerID == nil)
    }

    @Test func jumpToSavedServer() {
        var tree = ServerTree()
        let saved = Server(name: "saved", host: "bastion.example", user: "deploy")
        tree.addServer(saved, parent: nil)
        let result = tree.importSSHConfig([entry("target", jump: ["bastion"]), entry("bastion")],
                                          folderName: "SSH Config", files: files([:]))
        #expect(result.added == ["target"] && result.existing == ["bastion"])
        #expect(server("target", in: tree)?.jumpServerID == saved.id)
        #expect(tree.server(saved.id) == saved)
    }

    @Test func jumpUserHostPortCreatesServer() {
        var tree = ServerTree()
        let result = tree.importSSHConfig([entry("target", jump: ["ssh://ops@gate.example:2222"])],
                                          folderName: "SSH Config", files: files([:]))
        #expect(result.added == ["target"])
        let gate = tree.allServers().map(\.server).filter { $0.host == "gate.example" }
        #expect(gate.count == 1 && gate[0].port == 2222 && gate[0].user == "ops" && gate[0].proto == .sftp)
        #expect(tree.path(of: gate[0].id) == ["SSH Config"])
        #expect(server("target", in: tree)?.jumpServerID == gate[0].id)
    }

    @Test func chainSetsJumpOfMiddle() {
        var tree = ServerTree()
        _ = tree.importSSHConfig([entry("t", jump: ["a", "b"]), entry("a"), entry("b")],
                                 folderName: "SSH Config", files: files([:]))
        let a = server("a", in: tree)!, b = server("b", in: tree)!, t = server("t", in: tree)!
        #expect(t.jumpServerID == b.id && b.jumpServerID == a.id && a.jumpServerID == nil)
    }

    @Test func chainConflictSkipped() {
        var tree = ServerTree()
        let result = tree.importSSHConfig(
            [entry("b", jump: ["c"]), entry("c"), entry("a"), entry("t", jump: ["a", "b"]), entry("u", jump: ["t"])],
            folderName: "SSH Config", files: files([:]))
        #expect(result.skipped == ["t", "u"])
        #expect(result.skipReasons == ["t": .jumpConflict, "u": .jumpSkipped])
        #expect(SSHConfigSkipReason.jumpConflict.text == "a jump server in the chain already has another jump server")
        #expect(result.added == ["b", "c", "a"])
        #expect(server("b", in: tree)?.jumpServerID == server("c", in: tree)?.id)
    }

    @Test func chainThroughSavedServerWithOtherJumpIsSkipped() {
        var tree = ServerTree()
        tree.addServer(Server(name: "b", host: "b.example", user: "deploy", jumpServerID: UUID()), parent: nil)
        let result = tree.importSSHConfig([entry("t", jump: ["a", "b"]), entry("a"), entry("b")],
                                          folderName: "SSH Config", files: files([:]))
        #expect(result.skipped == ["t"] && result.added == ["a"])
        #expect(result.skipReasons["t"] == .jumpConflict)
    }

    @Test func savedMiddleWithoutJumpIsSkipped() {
        var tree = ServerTree()
        tree.addServer(Server(name: "b", host: "b.example", user: "deploy"), parent: nil)
        let result = tree.importSSHConfig([entry("t", jump: ["a", "b"]), entry("a"), entry("b")],
                                          folderName: "SSH Config", files: files([:]))
        #expect(result.skipped == ["t"] && result.existing == ["b"])
        #expect(result.skipReasons["t"] == .jumpConflict)
        #expect(server("t", in: tree) == nil)
    }

    @Test func jumpWithoutUserUsesLocalUser() {
        var tree = ServerTree()
        let result = tree.importSSHConfig(
            [entry("t", jump: ["bastion.example"]), entry("u", jump: ["bastion.example"]),
             entry("v", jump: ["gate.example:2222"])],
            folderName: "SSH Config", localUser: "me", files: files([:]))
        #expect(result.added == ["t", "u", "v"])
        let bastions = tree.allServers().map(\.server).filter { $0.host == "bastion.example" }
        #expect(bastions.count == 1 && bastions[0].user == "me" && bastions[0].port == 22)
        #expect(server("t", in: tree)?.jumpServerID == bastions[0].id)
        #expect(server("u", in: tree)?.jumpServerID == bastions[0].id)
        let gate = tree.allServers().map(\.server).first { $0.host == "gate.example" }
        #expect(gate?.user == "me" && gate?.port == 2222)
        #expect(server("v", in: tree)?.jumpServerID == gate?.id)
    }

    @Test func unresolvableJumpSkipped() {
        var tree = ServerTree()
        let result = tree.importSSHConfig(
            [entry("t", jump: ["ops@"]), entry("bad", invalidPort: "0"), entry("u", jump: ["bad"]), entry("loop", jump: ["loop"])],
            folderName: "SSH Config", files: files([:]))
        #expect(result.skipped == ["t", "bad", "u", "loop"])
        #expect(result.skipReasons == ["t": .jumpNotFound, "bad": .invalidPort, "u": .jumpSkipped, "loop": .jumpChain])
        #expect(tree.roots.isEmpty)
    }

    @Test func repeatedJumpServerInChainIsSkipped() {
        var tree = ServerTree()
        let result = tree.importSSHConfig([entry("t", jump: ["ops@g.example", "ops@g.example"])],
                                          folderName: "SSH Config", files: files([:]))
        #expect(result.skipped == ["t"] && tree.roots.isEmpty)
        #expect(result.skipReasons["t"] == .jumpChain)
    }

    @Test func savedServersUntouched() {
        var tree = ServerTree()
        let saved = Server(name: "web", host: "web.example", user: "deploy", auth: .keyFile(path: "/k"))
        tree.addServer(saved, parent: nil)
        let before = tree
        let result = tree.importSSHConfig(
            [entry("web", agent: "/other.sock", jump: ["bastion"]), entry("bastion", host: "bastion.example")],
            folderName: "SSH Config", agentSocketPath: "/mine.sock", files: files([:]))
        #expect(result.existing == ["web"])
        #expect(tree.server(saved.id) == saved)
        #expect(tree.server(saved.id)?.jumpServerID == nil)
        #expect(tree.allServers().count == before.allServers().count + 1)
        #expect(result.differentAgentPath == nil)
    }
}
