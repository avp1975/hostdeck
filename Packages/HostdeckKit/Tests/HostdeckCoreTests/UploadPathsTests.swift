import Foundation
import Testing
@testable import HostdeckCore

@Suite struct UploadPathsTests {
    private static func server(_ host: String) -> UploadPaths.Server {
        .route(ServerRoute(to: Server(name: host, host: host, user: "u"), via: []))
    }
    private let one = Self.server("one"), two = Self.server("two")

    @Test func aSoleUploadMayRemoveItsFile() async {
        let paths = UploadPaths()
        let claim = await paths.hold("/a", on: one)
        // Also while it holds the path.
        #expect(paths.beginRemoval(claim))
        paths.endRemoval(claim)
        let second = await paths.hold("/b", on: one)
        #expect(paths.release(second, leaving: true))
        #expect(paths.beginRemoval(second))
        #expect(!paths.beginRemoval(second))
        paths.endRemoval(second)
        #expect(!paths.beginRemoval(second))
    }

    @Test func anotherUploadBeforeDuringOrAfterForbidsIt() async {
        let paths = UploadPaths()
        // Began before, still running.
        let before = await paths.hold("/a", on: one), claim = await paths.hold("/A", on: one)
        #expect(!paths.beginRemoval(claim))
        #expect(!paths.release(claim, leaving: true))
        paths.release(before, leaving: false)
        // Came and went meanwhile.
        let second = await paths.hold("/a", on: one)
        paths.release(await paths.hold("/a", on: one), leaving: false)
        #expect(!paths.release(second, leaving: true))
        // Came and went afterwards.
        let third = await paths.hold("/a", on: one)
        #expect(paths.release(third, leaving: true))
        paths.release(await paths.hold("/a", on: one), leaving: false)
        #expect(!paths.beginRemoval(third))
    }

    @Test func serversAreApart() async {
        let paths = UploadPaths()
        let claim = await paths.hold("/a", on: one)
        paths.release(await paths.hold("/a", on: two), leaving: false)
        paths.release(await paths.hold("/a", on: .unknown(UUID())), leaving: false)
        #expect(paths.release(claim, leaving: true))
        #expect(paths.beginRemoval(claim))
    }

    @Test func anUploadWaitsForTheRemoval() async {
        let paths = UploadPaths()
        let claim = await paths.hold("/a", on: one)
        paths.release(claim, leaving: true)
        #expect(paths.beginRemoval(claim))
        let server = one
        let ended = Task { await paths.hold("/a", on: server) }
        for _ in 0..<50 { await Task.yield() }
        #expect(!paths.isHeld("/a", on: one))
        paths.endRemoval(claim)
        let next = await ended.value
        #expect(paths.isHeld("/a", on: one))
        paths.release(next, leaving: false)
        #expect(!paths.isHeld("/a", on: one))
    }
}
