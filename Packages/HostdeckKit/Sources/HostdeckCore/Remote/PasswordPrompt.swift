import Foundation

/// Tells a plain password question from the other things servers ask for.
public enum PasswordPrompt {
    /// True when the prompt asks for the account password and for nothing else, so a stored
    /// password may answer it. A one-time code, a new password or a confirmation must never get
    /// the stored password.
    public static func matches(_ text: String) -> Bool {
        let words = words(of: text)
        guard passwordWords.contains(where: { contains(words, $0) }) else { return false }
        return !otherWords.contains { contains(words, $0) }
    }

    /// "mot de passe" is a phrase, so each entry is a list of words in a row. Folding keeps the
    /// Polish "\u{142}" (it has no decomposition), so both spellings are listed.
    private static let passwordWords: [[String]] = [
        ["password"], ["passwort"], ["kennwort"], ["contrasena"], ["senha"], ["mot", "de", "passe"],
        ["haslo"], ["has\u{142}o"], ["heslo"], ["wachtwoord"], ["\u{43F}\u{430}\u{440}\u{43E}\u{43B}\u{44C}"],
    ].map { $0.map(fold) }

    private static let otherWords: [[String]] = [
        ["code"], ["otp"], ["token"], ["passcode"], ["pin"], ["new"], ["verification"],
        ["one", "time"], ["again"], ["retype"], ["confirm"],
    ].map { $0.map(fold) }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    /// Whole words: anything that is not a letter or a digit separates them.
    private static func words(of text: String) -> [String] {
        fold(text).components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    private static func contains(_ words: [String], _ phrase: [String]) -> Bool {
        guard !phrase.isEmpty, words.count >= phrase.count else { return false }
        for start in 0...(words.count - phrase.count) where Array(words[start..<start + phrase.count]) == phrase {
            return true
        }
        return false
    }
}
