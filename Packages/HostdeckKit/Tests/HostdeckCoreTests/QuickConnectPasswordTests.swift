import HostdeckCore
import Testing

@Suite(.english) struct QuickConnectPasswordTests {
    private func address(_ text: String) throws -> ServerAddress {
        try #require(ServerAddress.parse(text))
    }

    @Test func sanitizeTakesThePasswordOut() throws {
        var password = QuickConnectPassword()
        let text = password.sanitize("alice:s3cret@example.com")
        #expect(text == "alice@example.com")
        #expect(!text.contains("s3cret"))
        #expect(password.take(for: try address("alice@example.com")) == "s3cret")
    }

    @Test func textWithoutPasswordIsUnchanged() throws {
        var password = QuickConnectPassword()
        #expect(password.sanitize("alice@example.com") == "alice@example.com")
        #expect(password.take(for: try address("alice@example.com")) == nil)
    }

    @Test func emptyPasswordIsNotKept() throws {
        var password = QuickConnectPassword()
        #expect(password.sanitize("alice:@example.com") == "alice@example.com")
        #expect(password.take(for: try address("alice@example.com")) == nil)
    }

    @Test func dropsWhenTheUserChanges() throws {
        var password = QuickConnectPassword()
        _ = password.sanitize("alice:s3cret@example.com")
        password.dropIfTargetChanged(query: "bob@example.com")
        #expect(password.take(for: try address("alice@example.com")) == nil)
    }

    @Test func dropsWhenTheHostChanges() throws {
        var password = QuickConnectPassword()
        _ = password.sanitize("alice:s3cret@example.com")
        password.dropIfTargetChanged(query: "alice@example.org")
        #expect(password.take(for: try address("alice@example.com")) == nil)
    }

    @Test func keptWhileTheTargetStaysTheSame() throws {
        var password = QuickConnectPassword()
        _ = password.sanitize("alice:s3cret@example.com")
        password.dropIfTargetChanged(query: "alice@example.com")
        #expect(password.take(for: try address("alice@example.com")) == "s3cret")
    }

    @Test func takenOnceForTheMatchingTarget() throws {
        var password = QuickConnectPassword()
        _ = password.sanitize("alice:s3cret@example.com")
        #expect(password.take(for: try address("alice@example.org")) == nil)
        #expect(password.take(for: try address("alice@example.com")) == "s3cret")
        #expect(password.take(for: try address("alice@example.com")) == nil)
    }

    @Test func descriptionHidesThePassword() {
        var password = QuickConnectPassword()
        _ = password.sanitize("alice:s3cret@example.com")
        #expect(!String(describing: password).contains("s3cret"))
        #expect(!String(reflecting: password).contains("s3cret"))
        var dumped = ""
        dump(password, to: &dumped)
        #expect(!dumped.contains("s3cret"))
    }
}
