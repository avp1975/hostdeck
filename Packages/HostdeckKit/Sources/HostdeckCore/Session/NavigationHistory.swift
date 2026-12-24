import Foundation

/// Browser-style back/forward history of visited folders.
public struct NavigationHistory: Equatable, Sendable {
    private var backStack: [String] = []
    private var forwardStack: [String] = []
    public private(set) var current: String

    public init(_ start: String) {
        current = start
    }

    public var canGoBack: Bool { !backStack.isEmpty }
    public var canGoForward: Bool { !forwardStack.isEmpty }

    /// Visiting a new folder clears the forward list; the current folder is a no-op.
    public mutating func go(_ path: String) {
        guard ExactText(path) != ExactText(current) else { return }
        backStack.append(current)
        forwardStack.removeAll()
        current = path
    }

    public mutating func back() -> String? {
        guard let target = backStack.popLast() else { return nil }
        forwardStack.append(current)
        current = target
        return target
    }

    public mutating func forward() -> String? {
        guard let target = forwardStack.popLast() else { return nil }
        backStack.append(current)
        current = target
        return target
    }
}
