import Testing
@testable import HostdeckCore

@Suite(.english) struct TerminalFolderTrackerTests {
    private let token = "0123456789abcdef"

    private func osc(_ tracker: inout TerminalFolderTracker, _ code: Int, _ payload: String) {
        tracker.handleOSC(code: code, payload: ArraySlice(Array(payload.utf8)))
    }

    @Test func osc7SetsFolderDecoded() {
        var tracker = TerminalFolderTracker(token: token)
        osc(&tracker, 7, "file://h/var/www/my%20site")
        #expect(tracker.folder == "/var/www/my site")
        osc(&tracker, 7, "file:///srv/%D0%B0")  // empty host; percent-encoded UTF-8
        #expect(tracker.folder == "/srv/\u{0430}")
        // A folder report alone is not a prompt.
        #expect(!tracker.isAtPrompt)
    }

    @Test func hostDirectoryIsOSC7Text() {
        var tracker = TerminalFolderTracker(token: token)
        tracker.hostDirectory("file://web1/var/www/my%20site")
        #expect(tracker.folder == "/var/www/my site")
        tracker.hostDirectory("https://example.com/x")
        #expect(tracker.folder == "/var/www/my site")
    }

    @Test func currentDirSetsFolderRaw() {
        var tracker = TerminalFolderTracker(token: token)
        osc(&tracker, 1337, "CurrentDir=/srv/100%done")
        #expect(tracker.folder == "/srv/100%done")
        osc(&tracker, 1337, "CurrentDir=/srv/my%20site")
        #expect(tracker.folder == "/srv/my%20site")
        // Other iTerm2 keys are not folders.
        osc(&tracker, 1337, "RemoteHost=user@host")
        #expect(tracker.folder == "/srv/my%20site")
    }

    @Test func keyedPromptMark() {
        var tracker = TerminalFolderTracker(token: token)
        #expect(!tracker.isAtPrompt)
        osc(&tracker, 1337, "CurrentDir=/var/www")
        osc(&tracker, 133, "A;hostdeck=\(token)")
        #expect(tracker.isAtPrompt)
        #expect(tracker.folder == "/var/www")
        // A folder report after the mark keeps the prompt.
        osc(&tracker, 7, "file://h/tmp")
        #expect(tracker.isAtPrompt)
        // The command starts: no longer at the prompt.
        osc(&tracker, 133, "C")
        #expect(!tracker.isAtPrompt)
    }

    @Test func unkeyedPromptMarkIsIgnored() {
        var tracker = TerminalFolderTracker(token: token)
        osc(&tracker, 133, "A")
        #expect(!tracker.isAtPrompt)
        osc(&tracker, 133, "C")
        // A mark anyone could print (`cat` of a file) never starts Hostdeck's prompt.
        osc(&tracker, 133, "A")
        #expect(!tracker.isAtPrompt)
    }

    /// The shell's own prompt mark (fish 4, terminal integrations) drawn after Hostdeck's.
    @Test func unkeyedMarkAfterKeyedMarkKeepsPrompt() {
        var tracker = TerminalFolderTracker(token: token)
        osc(&tracker, 133, "A;hostdeck=\(token)")
        osc(&tracker, 133, "A;click_events=1")
        #expect(tracker.isAtPrompt)
        osc(&tracker, 133, "B")
        #expect(tracker.isAtPrompt)
    }

    @Test func unkeyedMarkAfterTypingStaysOff() {
        var tracker = TerminalFolderTracker(token: token)
        osc(&tracker, 133, "A;hostdeck=\(token)")
        tracker.userTyped(Array("ls\r".utf8))
        osc(&tracker, 133, "A")
        #expect(!tracker.isAtPrompt)
    }

    @Test func wrongTokenAfterCommandStaysOff() {
        var tracker = TerminalFolderTracker(token: token)
        osc(&tracker, 133, "A;hostdeck=\(token)")
        osc(&tracker, 133, "C")
        osc(&tracker, 133, "A;hostdeck=fedcba9876543210")
        #expect(!tracker.isAtPrompt)
    }

    @Test func wrongTokenIsIgnored() {
        var tracker = TerminalFolderTracker(token: token)
        osc(&tracker, 133, "A;hostdeck=fedcba9876543210")
        #expect(!tracker.isAtPrompt)
        osc(&tracker, 133, "A;hostdeck=\(token)")
        osc(&tracker, 133, "A;hostdeck=\(token)0")
        #expect(!tracker.isAtPrompt)
        // Without a token of its own the tracker never sees a prompt.
        var passive = TerminalFolderTracker(token: nil)
        osc(&passive, 133, "A;hostdeck=")
        osc(&passive, 133, "A;hostdeck=\(token)")
        #expect(!passive.isAtPrompt)
    }

    @Test func otherParametersAroundTheKey() {
        var tracker = TerminalFolderTracker(token: token)
        osc(&tracker, 133, "A;aid=7;hostdeck=\(token);click_events=1")
        #expect(tracker.isAtPrompt)
    }

    @Test func typingClearsPrompt() {
        var tracker = TerminalFolderTracker(token: token)
        osc(&tracker, 133, "A;hostdeck=\(token)")
        tracker.userTyped(Array("ls\r".utf8))
        #expect(!tracker.isAtPrompt)
        osc(&tracker, 133, "A;hostdeck=\(token)")
        #expect(tracker.isAtPrompt)
    }

    // MARK: Type-ahead

    @Test func typeAheadBlocksPrompt() {
        var tracker = TerminalFolderTracker(token: token)
        osc(&tracker, 133, "A;hostdeck=\(token)")
        tracker.userTyped(Array("ls\r".utf8))
        tracker.userTyped(Array("rm -rf ".utf8)) // typed while `ls` runs
        osc(&tracker, 133, "A;hostdeck=\(token)")
        #expect(!tracker.isAtPrompt)
        // Once that line is run (or cleared), the next prompt is clean.
        tracker.userTyped(Array("x\r".utf8))
        osc(&tracker, 133, "A;hostdeck=\(token)")
        #expect(tracker.isAtPrompt)
    }

    @Test func completedLineAllowsPrompt() {
        var tracker = TerminalFolderTracker(token: token)
        osc(&tracker, 133, "A;hostdeck=\(token)")
        tracker.userTyped(Array("l".utf8))
        tracker.userTyped(Array("s".utf8))
        tracker.userTyped(Array("\r".utf8))
        osc(&tracker, 133, "A;hostdeck=\(token)")
        #expect(tracker.isAtPrompt)
        // A pasted line ending in a newline is a completed line too.
        tracker.userTyped(Array("make\n".utf8))
        osc(&tracker, 133, "A;hostdeck=\(token)")
        #expect(tracker.isAtPrompt)
    }

    @Test func ctrlCClearsTypeAhead() {
        var tracker = TerminalFolderTracker(token: token)
        osc(&tracker, 133, "A;hostdeck=\(token)")
        tracker.userTyped(Array("rm -rf \u{3}".utf8))
        osc(&tracker, 133, "A;hostdeck=\(token)")
        #expect(tracker.isAtPrompt)
        tracker.userTyped(Array("rm -rf \u{15}".utf8)) // Ctrl-U
        osc(&tracker, 133, "A;hostdeck=\(token)")
        #expect(tracker.isAtPrompt)
    }

    @Test func textBeforeTheFirstPromptBlocksIt() {
        var tracker = TerminalFolderTracker(token: token)
        tracker.userTyped(Array("cd /etc".utf8)) // typed while the shell was starting
        osc(&tracker, 133, "A;hostdeck=\(token)")
        #expect(!tracker.isAtPrompt)
    }

    @Test func controlCharacterFolderIgnored() {
        var tracker = TerminalFolderTracker(token: token)
        osc(&tracker, 1337, "CurrentDir=/var/www")
        osc(&tracker, 1337, "CurrentDir=/tmp/line\nbreak")
        osc(&tracker, 7, "file://h/tmp/esc%1B")
        osc(&tracker, 1337, "CurrentDir=/tmp/del\u{7F}")
        #expect(tracker.folder == "/var/www")
    }

    @Test func relativeFolderIgnored() {
        var tracker = TerminalFolderTracker(token: token)
        osc(&tracker, 1337, "CurrentDir=/var/www")
        osc(&tracker, 1337, "CurrentDir=www")
        osc(&tracker, 1337, "CurrentDir=")
        osc(&tracker, 1337, "CurrentDir=~/www")
        osc(&tracker, 7, "file://host-only")
        #expect(tracker.folder == "/var/www")
    }

    @Test func invalidUTF8Ignored() {
        var tracker = TerminalFolderTracker(token: token)
        osc(&tracker, 1337, "CurrentDir=/var/www")
        tracker.handleOSC(code: 1337, payload: ArraySlice(Array("CurrentDir=/x".utf8) + [0xFF]))
        osc(&tracker, 7, "file://h/x%FF")
        #expect(tracker.folder == "/var/www")
    }

    @Test func otherCodesIgnored() {
        var tracker = TerminalFolderTracker(token: token)
        osc(&tracker, 133, "A;hostdeck=\(token)")
        osc(&tracker, 0, "title")
        osc(&tracker, 2, "/tmp")
        #expect(tracker.folder == nil)
        #expect(tracker.isAtPrompt)
    }
}
