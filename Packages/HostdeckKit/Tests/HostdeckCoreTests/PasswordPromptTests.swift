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
}
