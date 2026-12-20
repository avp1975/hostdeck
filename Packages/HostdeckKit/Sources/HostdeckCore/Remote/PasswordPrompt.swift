import Foundation

/// Tells a plain password question from the other things servers ask for.
public enum PasswordPrompt {
    /// True when the prompt asks for the account password and for nothing else, so a stored
    /// password may answer it. A one-time code, a new password or a confirmation must never get
    /// the stored password.
    ///
    /// Servers put their messages above the question in the same text, so only its last line
    /// tells that the password is asked for ("Your password expires soon." above another
    /// question does not), while a word against it counts in every line.
    public static func matches(_ text: String) -> Bool {
        let asked = words(of: split(text).question), all = words(of: text)
        return passwordWords.contains { contains(asked, $0) } && !otherWords.contains { contains(all, $0) }
    }

    /// The question itself, the last line of a prompt that is not blank, and the lines the server put
    /// above it; "" for a part that is missing. Blank lines between those above are kept, since they
    /// separate paragraphs, but not the ones at the ends.
    public static func split(_ text: String) -> (above: String, question: String) {
        func isBlank(_ line: String) -> Bool { line.allSatisfy(\.isWhitespace) }
        let lines = text.components(separatedBy: .newlines)
        guard let last = lines.lastIndex(where: { !isBlank($0) }) else { return ("", "") }
        let above = lines[..<last]
        let question = lines[last].trimmingCharacters(in: .whitespaces)
        guard let first = above.firstIndex(where: { !isBlank($0) }),
              let end = above.lastIndex(where: { !isBlank($0) }) else { return ("", question) }
        return (above[first...end].joined(separator: "\n"), question)
    }

    /// What the server says above the question, without blank lines; "" for nothing.
    public static func textAboveQuestion(_ text: String) -> String {
        split(text).above.split(separator: "\n").filter { !$0.allSatisfy(\.isWhitespace) }.joined(separator: "\n")
    }

    /// "mot de passe" is a phrase, so each entry is a list of words in a row. Folding keeps the
    /// Polish "\u{142}" (it has no decomposition), so both spellings are listed.
    private static let passwordWords: [[String]] = [
        ["password"], ["passwort"], ["kennwort"], ["contrasena"], ["senha"], ["mot", "de", "passe"],
        ["haslo"], ["has\u{142}o"], ["heslo"], ["wachtwoord"], ["\u{43F}\u{430}\u{440}\u{43E}\u{43B}\u{44C}"],
    ].map { $0.map(fold) }

    /// Words that make a prompt something other than the plain password: a new password, a code,
    /// a confirmation, a repeat. They are listed for every language of `passwordWords`, since a
    /// prompt in one language must not be mistaken by another's list. A phrase is a list of
    /// words in a row; everything is compared folded (so "\u{439}" is "\u{438}" and "\u{457}" is
    /// "\u{456}"), whole words only.
    private static let otherWords: [[String]] = [
        // English
        ["code"], ["otp"], ["token"], ["passcode"], ["pin"], ["new"], ["verification"],
        ["one", "time"], ["again"], ["retype"], ["confirm"],
        // German: neu, Code, bestaetigen, wiederholen, erneut, nochmal
        ["neu"], ["neue"], ["neues"], ["neuen"], ["neuem"], ["neuer"], ["bestatigen"], ["bestatigung"],
        ["wiederholen"], ["wiederholung"], ["erneut"], ["nochmal"],
        // French: nouveau, nouvelle, confirmer, repetez, encore
        ["nouveau"], ["nouvelle"], ["confirmer"], ["confirmez"], ["confirmation"],
        ["repeter"], ["repetez"], ["encore"],
        // Spanish and Portuguese: nueva, nova, codigo, confirmar, repita, novamente
        ["nuevo"], ["nueva"], ["novo"], ["nova"], ["codigo"], ["confirmar"], ["confirme"], ["confirmacion"],
        ["confirmacao"], ["repita"], ["repetir"], ["novamente"],
        // Italian: nuova, codice, conferma, ripeti, ancora
        ["nuovo"], ["nuova"], ["codice"], ["conferma"], ["confermare"], ["ripeti"], ["ripetere"], ["ancora"],
        // Polish: nowe, kod, potwierdz, powtorz, ponownie
        ["nowy"], ["nowa"], ["nowe"], ["nowego"], ["nowym"], ["kod"], ["potwierdz"], ["potwierdzenie"],
        ["powtorz"], ["ponownie"],
        // Czech: nove, kod, potvrdte, zopakujte, znovu
        ["novy"], ["nova"], ["nove"], ["noveho"], ["potvrdte"], ["potvrzeni"], ["zopakujte"], ["opakujte"], ["znovu"],
        // Dutch: nieuw, code, bevestig, herhaal, opnieuw
        ["nieuw"], ["nieuwe"], ["bevestig"], ["bevestigen"], ["bevestiging"], ["herhaal"], ["opnieuw"], ["nogmaals"],
        // Russian: novyj, kod, podtverdite, povtorite, snova, eshche
        ["\u{43D}\u{43E}\u{432}\u{44B}\u{439}"], ["\u{43D}\u{43E}\u{432}\u{430}\u{44F}"], ["\u{43D}\u{43E}\u{432}\u{43E}\u{435}"], ["\u{43D}\u{43E}\u{432}\u{44B}\u{435}"], ["\u{43D}\u{43E}\u{432}\u{43E}\u{433}\u{43E}"], ["\u{43D}\u{43E}\u{432}\u{43E}\u{43C}\u{443}"], ["\u{43D}\u{43E}\u{432}\u{44B}\u{43C}"], ["\u{43D}\u{43E}\u{432}\u{43E}\u{43C}"], ["\u{43D}\u{43E}\u{432}\u{443}\u{44E}"], ["\u{43D}\u{43E}\u{432}\u{43E}\u{439}"], ["\u{43A}\u{43E}\u{434}"], ["\u{43F}\u{43E}\u{434}\u{442}\u{432}\u{435}\u{440}\u{434}\u{438}\u{442}\u{435}"], ["\u{43F}\u{43E}\u{434}\u{442}\u{432}\u{435}\u{440}\u{434}\u{438}\u{442}\u{44C}"], ["\u{43F}\u{43E}\u{434}\u{442}\u{432}\u{435}\u{440}\u{436}\u{434}\u{435}\u{43D}\u{438}\u{435}"], ["\u{43F}\u{43E}\u{432}\u{442}\u{43E}\u{440}\u{438}\u{442}\u{435}"], ["\u{43F}\u{43E}\u{432}\u{442}\u{43E}\u{440}\u{438}\u{442}\u{44C}"], ["\u{43F}\u{43E}\u{432}\u{442}\u{43E}\u{440}"], ["\u{441}\u{43D}\u{43E}\u{432}\u{430}"], ["\u{435}\u{449}\u{451}"],
        // Ukrainian: novyj, kod, pidtverdit, povtorit, znovu, shche
        ["\u{43D}\u{43E}\u{432}\u{438}\u{439}"], ["\u{43D}\u{43E}\u{432}\u{430}"], ["\u{43D}\u{43E}\u{432}\u{435}"], ["\u{43D}\u{43E}\u{432}\u{456}"], ["\u{43D}\u{43E}\u{432}\u{43E}\u{433}\u{43E}"], ["\u{43D}\u{43E}\u{432}\u{43E}\u{43C}\u{443}"], ["\u{43D}\u{43E}\u{432}\u{438}\u{43C}"], ["\u{43D}\u{43E}\u{432}\u{456}\u{43C}"], ["\u{43D}\u{43E}\u{432}\u{456}\u{439}"], ["\u{43D}\u{43E}\u{432}\u{43E}\u{44E}"], ["\u{43D}\u{43E}\u{432}\u{443}"], ["\u{43A}\u{43E}\u{434}"], ["\u{43F}\u{456}\u{434}\u{442}\u{432}\u{435}\u{440}\u{434}\u{456}\u{442}\u{44C}"], ["\u{43F}\u{456}\u{434}\u{442}\u{432}\u{435}\u{440}\u{434}\u{438}\u{442}\u{438}"], ["\u{43F}\u{456}\u{434}\u{442}\u{432}\u{435}\u{440}\u{434}\u{436}\u{435}\u{43D}\u{43D}\u{44F}"], ["\u{43F}\u{43E}\u{432}\u{442}\u{43E}\u{440}\u{456}\u{442}\u{44C}"], ["\u{43F}\u{43E}\u{432}\u{442}\u{43E}\u{440}\u{438}\u{442}\u{438}"], ["\u{43F}\u{43E}\u{432}\u{442}\u{43E}\u{440}"], ["\u{437}\u{43D}\u{43E}\u{432}\u{443}"], ["\u{449}\u{435}"],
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
