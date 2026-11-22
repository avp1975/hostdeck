import Foundation
import Testing
@testable import HostdeckCore

@Suite(.english)
struct UpdateCheckerTests {
    private let current = AppVersion("0.3.0")!
    private let releaseURL = "https://github.com/avp1975/hostdeck/releases/tag/v0.4.0"

    private func checker(status: Int = 200, body: String = "") -> UpdateChecker {
        UpdateChecker(currentVersion: current) { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (Data(body.utf8), response)
        }
    }

    private func release(tag: String, notes: String = "- Fix") -> String {
        #"{"tag_name":"\#(tag)","body":"\#(notes)","html_url":"\#(releaseURL)"}"#
    }

    @Test func versionParsing() {
        #expect(AppVersion("v0.3.0") == current)
        #expect(AppVersion("0.3.0") == current)
        #expect(AppVersion("0.3") == current)
        #expect(AppVersion("1.0.0-beta") == nil)
        #expect(AppVersion("") == nil)
        #expect(AppVersion("v") == nil)
        #expect(AppVersion("1.2.3.4") == nil)
        #expect(AppVersion("1..2") == nil)
        #expect(AppVersion("0.10.0")! > AppVersion("0.9.0")!)
        #expect(current.description == "0.3.0")
    }

    @Test func requestHeaders() {
        let request = checker().request()
        #expect(request.url == UpdateChecker.endpoint)
        #expect(request.httpMethod == "GET")
        #expect(request.allHTTPHeaderFields == ["Accept": "application/vnd.github+json", "User-Agent": "Hostdeck/0.3.0", "Accept-Language": "en"])
    }

    @Test func newerReleaseIsAvailable() async {
        let result = await checker(body: release(tag: "v0.4.0")).check()
        #expect(result == .available(ReleaseInfo(version: AppVersion("0.4.0")!, notes: "- Fix", url: URL(string: releaseURL)!)))
    }

    @Test func sameOrOlderIsUpToDate() async {
        #expect(await checker(body: release(tag: "v0.3.0")).check() == .upToDate)
        #expect(await checker(body: release(tag: "v0.2.9")).check() == .upToDate)
    }

    @Test func noReleasesIsUpToDate() async {
        #expect(await checker(status: 404).check() == .upToDate)
    }

    @Test func rateLimitedFails() async {
        #expect(await checker(status: 403).check() == .failed)
        let throwing = UpdateChecker(currentVersion: current) { _ in throw URLError(.notConnectedToInternet) }
        #expect(await throwing.check() == .failed)
    }

    @Test func badTagFails() async {
        #expect(await checker(body: release(tag: "v1.0.0-beta")).check() == .failed)
        let noBody = #"{"tag_name":"v0.4.0","html_url":"\#(releaseURL)"}"#
        #expect(await checker(body: noBody).check()
                == .available(ReleaseInfo(version: AppVersion("0.4.0")!, notes: "", url: URL(string: releaseURL)!)))
        #expect(await checker(body: #"{"body":"x","html_url":"\#(releaseURL)"}"#).check() == .failed)
        #expect(await checker(body: #"{"tag_name":"v0.4.0","body":"x"}"#).check() == .failed)
        #expect(await checker(body: "not json").check() == .failed)
    }

    @Test func nullBodyAndWrongTypesAndForeignLinks() async {
        let nullBody = #"{"tag_name":"v0.4.0","body":null,"html_url":"\#(releaseURL)"}"#
        #expect(await checker(body: nullBody).check()
                == .available(ReleaseInfo(version: AppVersion("0.4.0")!, notes: "", url: URL(string: releaseURL)!)))
        #expect(await checker(body: #"{"tag_name":4,"body":"x","html_url":"\#(releaseURL)"}"#).check() == .failed)
        for link in ["http://github.com/avp1975/hostdeck", "https://evil.example/x", "file:///etc/passwd", "github.com/x"] {
            #expect(await checker(body: #"{"tag_name":"v0.4.0","html_url":"\#(link)"}"#).check() == .failed)
        }
    }

    @Test func dueRule() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(UpdateChecker.isDue(lastCheck: nil, now: now))
        #expect(!UpdateChecker.isDue(lastCheck: now.addingTimeInterval(-23 * 3600), now: now))
        #expect(UpdateChecker.isDue(lastCheck: now.addingTimeInterval(-24 * 3600), now: now))
        #expect(UpdateChecker.isDue(lastCheck: now.addingTimeInterval(3600), now: now))
    }
}
