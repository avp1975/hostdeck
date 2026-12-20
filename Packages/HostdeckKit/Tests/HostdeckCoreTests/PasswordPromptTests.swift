import Testing
@testable import HostdeckCore

@Suite struct PasswordPromptTests {
    @Test func plainPasswordPromptsMatch() {
        #expect(PasswordPrompt.matches("Password: "))
        #expect(PasswordPrompt.matches("(tester@host) Password:"))
        #expect(PasswordPrompt.matches("Mot de passe :"))
        #expect(PasswordPrompt.matches("\u{41F}\u{430}\u{440}\u{43E}\u{43B}\u{44C}: "))
        #expect(PasswordPrompt.matches("PASSWORD:"))
        #expect(PasswordPrompt.matches("Contrasena: "))
        #expect(PasswordPrompt.matches("Contrase\u{F1}a:"))
        #expect(PasswordPrompt.matches("Passwort:"))
        #expect(PasswordPrompt.matches("Wachtwoord:"))
        #expect(PasswordPrompt.matches("Has\u{142}o:"))
        #expect(PasswordPrompt.matches("Haslo:"))
        #expect(PasswordPrompt.matches("Heslo:"))
        #expect(PasswordPrompt.matches("Senha:"))
        #expect(PasswordPrompt.matches("Kennwort:"))
    }

    @Test func otherQuestionsDoNotMatch() {
        #expect(!PasswordPrompt.matches("Password & verification code: "))
        #expect(!PasswordPrompt.matches("New password: "))
        #expect(!PasswordPrompt.matches("Retype new password: "))
        #expect(!PasswordPrompt.matches("Passcode or option (1-3): "))
        #expect(!PasswordPrompt.matches("Verification code: "))
        #expect(!PasswordPrompt.matches(""))
        #expect(!PasswordPrompt.matches("Password (one-time): "))
        #expect(!PasswordPrompt.matches("Password, OTP:"))
        #expect(!PasswordPrompt.matches("Password token:"))
        #expect(!PasswordPrompt.matches("Confirm password:"))
        #expect(!PasswordPrompt.matches("Enter password again:"))
        #expect(!PasswordPrompt.matches("Password and PIN:"))
        #expect(!PasswordPrompt.matches("Username:"))
    }

    @Test func wordsAreWholeWords() {
        #expect(PasswordPrompt.matches("Spinning password:"))
        #expect(!PasswordPrompt.matches("Passwordless login"))
        #expect(!PasswordPrompt.matches("One time password:"))
    }

    /// Servers put their messages in front of the question, in the same text.
    @Test func onlyTheLastLineAsks() {
        #expect(PasswordPrompt.matches("Welcome.\nPassword: "))
        #expect(PasswordPrompt.matches("Welcome.\r\n\r\nPassword: \r\n \n"))
        #expect(!PasswordPrompt.matches("Your password will expire in 3 days.\nResponse: "))
        #expect(!PasswordPrompt.matches("Enter your password\n\u{200B}"))
        #expect(!PasswordPrompt.matches("\n \n"))
    }

    @Test func otherWordsCountInEveryLine() {
        #expect(!PasswordPrompt.matches("A code was sent to your phone.\nPassword: "))
        #expect(!PasswordPrompt.matches("You must choose a new one.\nPassword: "))
        #expect(!PasswordPrompt.matches("Code and\npassword: "))
    }

    @Test func textAboveTheQuestion() {
        #expect(PasswordPrompt.textAboveQuestion("Password: ") == "")
        #expect(PasswordPrompt.textAboveQuestion("") == "")
        #expect(PasswordPrompt.textAboveQuestion("Welcome.\nExpires soon.\nPassword: \n") == "Welcome.\nExpires soon.")
        #expect(PasswordPrompt.textAboveQuestion("Welcome.\r\nPassword: ").hasPrefix("Welcome."))
    }

    @Test func aPromptIsSplitIntoTheQuestionAndTheLinesAbove() {
        func check(_ text: String, above: String, question: String) {
            let parts = PasswordPrompt.split(text)
            #expect(parts.above == above)
            #expect(parts.question == question)
        }
        check("", above: "", question: "")
        check(" \n\n", above: "", question: "")
        check("Password: ", above: "", question: "Password:")
        check("Notice.\nVerification code: \n \n", above: "Notice.", question: "Verification code:")
        // Blank lines and indents inside the notice are kept, those around it are not.
        check("\n\nDuo login\n\n 1. Push\n 2. Call\n\nPasscode or option (1-2): ",
              above: "Duo login\n\n 1. Push\n 2. Call", question: "Passcode or option (1-2):")
    }

    @Test func russianAndUkrainianPrompts() {
        let password = "\u{41F}\u{430}\u{440}\u{43E}\u{43B}\u{44C}"  // parol
        #expect(PasswordPrompt.matches(password + ":"))
        #expect(PasswordPrompt.matches(password.lowercased() + ": "))
        // Russian: "Novyj parol", "Parol i kod", "Povtorite parol"
        #expect(!PasswordPrompt.matches("\u{41D}\u{43E}\u{432}\u{44B}\u{439} \u{43F}\u{430}\u{440}\u{43E}\u{43B}\u{44C}:"))
        #expect(!PasswordPrompt.matches(password + " \u{438} \u{43A}\u{43E}\u{434}:"))
        #expect(!PasswordPrompt.matches("\u{41F}\u{43E}\u{432}\u{442}\u{43E}\u{440}\u{438}\u{442}\u{435} \u{43F}\u{430}\u{440}\u{43E}\u{43B}\u{44C}:"))
        // Ukrainian: "Novyj parol", "Parol i kod", "Povtorit parol", "Pidtverdit parol"
        #expect(!PasswordPrompt.matches("\u{41D}\u{43E}\u{432}\u{438}\u{439} \u{43F}\u{430}\u{440}\u{43E}\u{43B}\u{44C}:"))
        #expect(!PasswordPrompt.matches(password + " \u{456} \u{43A}\u{43E}\u{434}:"))
        #expect(!PasswordPrompt.matches("\u{41F}\u{43E}\u{432}\u{442}\u{43E}\u{440}\u{456}\u{442}\u{44C} \u{43F}\u{430}\u{440}\u{43E}\u{43B}\u{44C}:"))
        #expect(!PasswordPrompt.matches("\u{41F}\u{456}\u{434}\u{442}\u{432}\u{435}\u{440}\u{434}\u{456}\u{442}\u{44C} \u{43F}\u{430}\u{440}\u{43E}\u{43B}\u{44C}:"))
    }

    @Test func otherLanguagesExcludeNewCodeAndConfirmation() {
        #expect(!PasswordPrompt.matches("Neues Passwort:"))
        #expect(!PasswordPrompt.matches("Passwort wiederholen:"))
        #expect(!PasswordPrompt.matches("Nouveau mot de passe :"))
        #expect(!PasswordPrompt.matches("Confirmez le mot de passe :"))
        #expect(!PasswordPrompt.matches("Nueva contrase\u{F1}a:"))
        #expect(!PasswordPrompt.matches("Nova senha:"))
        #expect(!PasswordPrompt.matches("Senha e c\u{F3}digo:"))
        #expect(!PasswordPrompt.matches("Nuova password:"))
        #expect(!PasswordPrompt.matches("Conferma password:"))
        #expect(!PasswordPrompt.matches("Nowe has\u{142}o:"))
        #expect(!PasswordPrompt.matches("Powt\u{F3}rz has\u{142}o:"))
        #expect(!PasswordPrompt.matches("Nov\u{E9} heslo:"))
        #expect(!PasswordPrompt.matches("Potvr\u{10F}te heslo:"))
        #expect(!PasswordPrompt.matches("Nieuw wachtwoord:"))
        #expect(!PasswordPrompt.matches("Herhaal wachtwoord:"))
        #expect(PasswordPrompt.matches("Passwort:"))
        #expect(PasswordPrompt.matches("Mot de passe :"))
        #expect(PasswordPrompt.matches("Contrase\u{F1}a:"))
        #expect(PasswordPrompt.matches("Senha:"))
        #expect(PasswordPrompt.matches("Password:"))
        #expect(PasswordPrompt.matches("Has\u{142}o:"))
        #expect(PasswordPrompt.matches("Heslo:"))
        #expect(PasswordPrompt.matches("Wachtwoord:"))
    }
}
