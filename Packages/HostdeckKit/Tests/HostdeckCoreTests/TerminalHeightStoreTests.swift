import Foundation
import Testing
@testable import HostdeckCore

@MainActor @Suite(.english) struct TerminalHeightStoreTests {
    private func withStore(minimum: Double = 100, _ body: (TerminalHeightStore, UserDefaults) -> Void) {
        let name = "test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        body(TerminalHeightStore(defaults: defaults, minimum: minimum), defaults)
    }

    @Test func startsAtTheDefault() {
        withStore { store, _ in
            #expect(store.height(for: UUID()) == TerminalHeightStore.defaultHeight)
            #expect(store.height(for: nil) == TerminalHeightStore.defaultHeight)
        }
    }

    @Test func serverKeepsItsOwnHeight() {
        withStore { store, _ in
            let a = UUID(), b = UUID()
            store.save(300, for: a)
            store.save(180, for: b)
            #expect(store.height(for: a) == 300)
            #expect(store.height(for: b) == 180)
        }
    }

    @Test func serverWithoutAValueStartsFromTheLastUsedHeight() {
        withStore { store, _ in
            store.save(320, for: UUID())
            #expect(store.height(for: UUID()) == 320)
            #expect(store.height(for: nil) == 320)
        }
    }

    @Test func everyChangeAlsoWritesTheGlobalHeight() {
        withStore { store, defaults in
            let id = UUID()
            store.save(260, for: id)
            #expect(defaults.double(forKey: "terminalHeight") == 260)
            #expect(defaults.double(forKey: "terminalHeight.\(id.uuidString)") == 260)
        }
    }

    @Test func quickConnectUsesOnlyTheGlobalHeight() {
        withStore { store, defaults in
            store.save(240, for: nil)
            #expect(store.height(for: nil) == 240)
            #expect(defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("terminalHeight.") }.isEmpty)
        }
    }

    @Test func savedValueSurvivesAnotherServerChangingTheGlobalOne() {
        withStore { store, _ in
            let a = UUID()
            store.save(300, for: a)
            store.save(150, for: UUID())
            #expect(store.height(for: a) == 300)
        }
    }

    @Test func heightsBelowTheMinimumAreRaised() {
        withStore(minimum: 107) { store, defaults in
            let id = UUID()
            store.save(40, for: id)
            #expect(store.height(for: id) == 107)
            defaults.set(10, forKey: "terminalHeight")
            #expect(store.height(for: UUID()) == 107)
        }
    }

    @Test func forgetRemovesOnlyTheServersValue() {
        withStore { store, defaults in
            let id = UUID()
            store.save(300, for: id)
            store.forget(id)
            #expect(defaults.object(forKey: "terminalHeight.\(id.uuidString)") == nil)
            #expect(store.height(for: id) == 300)  // falls back to the global height
        }
    }

    @Test func heightSurvivesHideAndShow() {
        withStore { store, defaults in
            let id = UUID()
            store.save(310, for: id)
            // Hiding and showing the panel only reads the height; nothing may rewrite it.
            for _ in 0..<2 { #expect(store.height(for: id) == 310) }
            // A new store (a reopened tab or a relaunch) reads the same values.
            #expect(TerminalHeightStore(defaults: defaults, minimum: 100).height(for: id) == 310)
        }
    }
}
