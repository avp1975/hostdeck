import Foundation

/// One round of questions a server asks while signing in (SSH keyboard-interactive): a
/// password, a one-time code, a push confirmation. Everything in it is the server's own text,
/// so it is shown as plain text only, and only after `clean`.
public struct ServerQuestion: Equatable, Sendable {
    public struct Prompt: Equatable, Sendable {
        public var text: String
        /// False for a secret (the answer is typed into a secure field).
        public var isVisible: Bool

        public init(text: String, isVisible: Bool) {
            self.text = text
            self.isVisible = isVisible
        }
    }

    /// The server's name and instruction for the round, joined; "" when it sent none.
    public var message: String
    /// The questions of this round, at most `maxPrompts`; never empty (a round without
    /// questions needs no answer, so the SSH layer answers it itself).
    public var prompts: [Prompt]
    /// The previous answer was refused and the server asks again.
    public var isRetry: Bool

    public static let maxPrompts = 16
    public static let maxPromptLength = 500
    public static let maxMessageLength = 2000

    /// Does not clean or cut anything itself: the SSH layer passes the server's text through
    /// `clean` first.
    public init(message: String, prompts: [Prompt], isRetry: Bool) {
        self.message = message
        self.prompts = prompts
        self.isRetry = isRetry
    }

    /// Makes a server's text safe to show: drops control characters (terminal escape sequences
    /// lose their ESC), line breaks other than line feeds, bidirectional overrides and isolates
    /// and zero-width characters (they reorder or hide text), turns a tab into a space, trims
    /// blank ends and cuts the result to at most `limit` characters, the last one being "…".
    /// Counts characters, so a letter with its accent or a flag is never split.
    public static func clean(_ text: String, limit: Int) -> String {
        var kept = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\n": kept.append(scalar)
            case "\t": kept.append(" ")
            default:
                switch scalar.properties.generalCategory {
                // Control, format (bidi, zero-width, joiners, BOM), line and paragraph separators.
                case .control, .format, .lineSeparator, .paragraphSeparator: break
                default: kept.append(scalar)
                }
            }
        }
        let trimmed = String(kept).trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        guard limit > 0 else { return "" }
        return String(trimmed.prefix(limit - 1)) + "\u{2026}"
    }
}

/// How a sign-in asks the person: `ask` shows the questions and returns one answer per prompt,
/// or nil when the person cancels. Answers are secrets and appear in no description or log.
public struct ServerQuestions: Sendable {
    public var ask: @Sendable (ServerQuestion) async -> [String]?
    /// True once an answer is sent, false when the server reacted (so the window can show that
    /// it is waiting).
    public var waiting: @Sendable (Bool) -> Void

    public init(ask: @escaping @Sendable (ServerQuestion) async -> [String]?,
                waiting: @escaping @Sendable (Bool) -> Void) {
        self.ask = ask
        self.waiting = waiting
    }
}
