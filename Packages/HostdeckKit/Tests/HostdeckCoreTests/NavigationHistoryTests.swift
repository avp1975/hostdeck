import Testing
@testable import HostdeckCore

@Suite(.english) struct NavigationHistoryTests {
    @Test func historyBackForward() {
        var h = NavigationHistory("/a")
        h.go("/b")
        h.go("/c")
        #expect(h.canGoBack)
        #expect(!h.canGoForward)

        #expect(h.back() == "/b")
        #expect(h.current == "/b")
        #expect(h.back() == "/a")
        #expect(h.current == "/a")
        #expect(!h.canGoBack)
        #expect(h.back() == nil)
        #expect(h.current == "/a")

        #expect(h.forward() == "/b")
        #expect(h.current == "/b")
        #expect(h.canGoForward)

        h.go("/d")
        #expect(h.current == "/d")
        #expect(!h.canGoForward)
        #expect(h.forward() == nil)
        #expect(h.back() == "/b")
        #expect(h.back() == "/a")
    }

    @Test func goToCurrentPathAddsNoEntry() {
        var h = NavigationHistory("/a")
        h.go("/a")
        #expect(!h.canGoBack)
        h.go("/b")
        h.go("/b")
        #expect(h.back() == "/a")
        #expect(!h.canGoBack)
    }
}
