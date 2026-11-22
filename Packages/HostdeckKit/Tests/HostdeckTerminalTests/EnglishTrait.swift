import HostdeckCore
import Testing

/// Runs a suite's tests with package texts looked up in English, whatever the system language is.
struct EnglishTrait: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?,
                      performing function: @Sendable () async throws -> Void) async throws {
        Localized.forcedLanguage = "en"
        try await function()
    }
}

extension Trait where Self == EnglishTrait {
    static var english: EnglishTrait { EnglishTrait() }
}
