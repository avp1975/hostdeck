import Foundation
import Testing
@testable import HostdeckCore

@Suite(.english) struct JumpChainTests {
    private func server(_ name: String, proto: ServerProtocol = .sftp, via jump: Server? = nil) -> Server {
        Server(name: name, proto: proto, host: "\(name).example", port: proto.defaultPort, user: "u",
               jumpServerID: jump?.id)
    }

    private func lookup(_ servers: [Server]) -> (UUID) -> Server? {
        let byID = Dictionary(uniqueKeysWithValues: servers.map { ($0.id, $0) })
        return { byID[$0] }
    }

    @Test func noJump() throws {
        let target = server("target")
        #expect(try JumpChain.resolve(target, lookup: lookup([target])) == [])
    }

    @Test func oneJump() throws {
        let bastion = server("bastion")
        let target = server("target", via: bastion)
        #expect(try JumpChain.resolve(target, lookup: lookup([bastion, target])) == [bastion])
    }

    @Test func chainOfTwoOutermostFirst() throws {
        let outer = server("outer")
        let inner = server("inner", via: outer)
        let target = server("target", via: inner)
        #expect(try JumpChain.resolve(target, lookup: lookup([target, inner, outer])) == [outer, inner])
    }

    @Test func loopIsReported() throws {
        var a = server("a")
        let b = server("b", via: a)
        a.jumpServerID = b.id
        let target = server("target", via: a)
        #expect(throws: RemoteError.jumpLoop(name: "a")) {
            try JumpChain.resolve(target, lookup: lookup([a, b, target]))
        }
        // A server that is its own jump server.
        var selfJump = server("self")
        selfJump.jumpServerID = selfJump.id
        #expect(throws: RemoteError.jumpLoop(name: "self")) {
            try JumpChain.resolve(selfJump, lookup: lookup([selfJump]))
        }
        // The target itself reached again through its jump servers.
        var looped = server("looped")
        let back = server("back", via: looped)
        looped.jumpServerID = back.id
        #expect(throws: RemoteError.jumpLoop(name: "looped")) {
            try JumpChain.resolve(looped, lookup: lookup([looped, back]))
        }
    }

    @Test func sixLinksTooLong() throws {
        var chain: [Server] = [server("j0")]
        for i in 1..<6 { chain.append(server("j\(i)", via: chain.last)) }
        let five = server("five", via: chain[4])
        #expect(try JumpChain.resolve(five, lookup: lookup(chain + [five])).count == JumpChain.maxLinks)
        let six = server("six", via: chain[5])
        #expect(throws: RemoteError.jumpChainTooLong) {
            try JumpChain.resolve(six, lookup: lookup(chain + [six]))
        }
    }

    @Test func missingJumpServer() throws {
        let gone = server("gone")
        let target = server("target", via: gone)
        #expect(throws: RemoteError.jumpServerMissing(server: "target")) {
            try JumpChain.resolve(target, lookup: lookup([target]))
        }
        // Deeper in the chain: the server whose jump server is gone is named.
        let middle = server("middle", via: gone)
        let outerTarget = server("target", via: middle)
        #expect(throws: RemoteError.jumpServerMissing(server: "middle")) {
            try JumpChain.resolve(outerTarget, lookup: lookup([middle, outerTarget]))
        }
        // An unnamed server is named by user@host.
        let unnamed = Server(host: "h.example", user: "deploy", jumpServerID: gone.id)
        #expect(throws: RemoteError.jumpServerMissing(server: "deploy@h.example")) {
            try JumpChain.resolve(unnamed, lookup: lookup([unnamed]))
        }
    }

    @Test func ftpJumpRejected() throws {
        let ftp = server("files", proto: .ftp)
        let target = server("target", via: ftp)
        #expect(throws: RemoteError.jumpServerNotSFTP(name: "files")) {
            try JumpChain.resolve(target, lookup: lookup([ftp, target]))
        }
    }

    @Test func candidatesExcludeSelfAndDescendants() {
        let bastion = server("bastion")
        let web = server("web", via: bastion)
        let db = server("db", via: web)
        let other = server("other")
        let ftp = server("ftp", proto: .ftps)
        let all = [bastion, web, db, other, ftp]
        // Everything behind `bastion` would make a loop; FTP can't be a jump server.
        #expect(JumpChain.candidates(for: bastion, among: all) == [other])
        #expect(JumpChain.candidates(for: web, among: all) == [bastion, other])
        #expect(JumpChain.candidates(for: db, among: all) == [bastion, web, other])
        // A loop already saved among the others does not hang the search.
        var a = server("a")
        let b = server("b", via: a)
        a.jumpServerID = b.id
        #expect(JumpChain.candidates(for: other, among: [a, b, other]) == [a, b])
    }

    @Test func messages() {
        #expect(RemoteError.jumpFailed(name: "bastion", serverID: UUID(), reason: .authFailed).userMessage
            == "Couldn't connect to the jump server “bastion”: Incorrect user name or password.")
        #expect(RemoteError.jumpServerMissing(server: "web").userMessage
            == "The jump server of “web” no longer exists. Choose another one in the server settings.")
        for error in [RemoteError.jumpLoop(name: "a"), .jumpChainTooLong, .jumpServerNotSFTP(name: "f")] {
            #expect(!error.userMessage.isEmpty)
        }
        #expect(RemoteError.jumpChainTooLong.userMessage.contains("\(JumpChain.maxLinks)"))
    }
}
