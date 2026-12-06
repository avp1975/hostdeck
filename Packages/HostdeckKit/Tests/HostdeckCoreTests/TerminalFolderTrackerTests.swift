import Foundation
import Testing
@testable import HostdeckCore

/// A clock that moves only when told to.
final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = ContinuousClock.now

    var now: ContinuousClock.Instant { lock.withLock { current } }
    func advance(_ duration: Duration) { lock.withLock { current += duration } }
}

@Suite(.english) struct TerminalFolderTrackerTests {
    private let token = "0123456789abcdef"

    private func osc(_ tracker: inout TerminalFolderTracker, _ code: Int, _ payload: String) {
        tracker.handleOSC(code: code, payload: ArraySlice(Array(payload.utf8)))
    }

    /// Hostdeck's prompt mark (`A`) and command mark (`C`) with this session's token.
    private func prompt(_ tracker: inout TerminalFolderTracker) { osc(&tracker, 133, "A;hostdeck=\(token)") }
    private func command(_ tracker: inout TerminalFolderTracker) { osc(&tracker, 133, "C;hostdeck=\(token)") }
    private func typed(_ tracker: inout TerminalFolderTracker, _ text: String) { tracker.userTyped(Array(text.utf8)) }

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
        prompt(&tracker)
        typed(&tracker, "ls\r")
        #expect(!tracker.isAtPrompt)
        command(&tracker)
        prompt(&tracker)
        #expect(tracker.isAtPrompt)
    }

    // MARK: Type-ahead

    @Test func typeAheadBlocksPrompt() {
        var tracker = TerminalFolderTracker(token: token)
        prompt(&tracker)
        typed(&tracker, "ls\r")
        command(&tracker)
        typed(&tracker, "rm -rf ") // typed while `ls` runs
        prompt(&tracker)
        #expect(!tracker.isAtPrompt)
        // Once that line is run (or cleared), the next prompt is clean.
        typed(&tracker, "x\r")
        command(&tracker)
        prompt(&tracker)
        #expect(tracker.isAtPrompt)
    }

    /// The line typed at the prompt is the command the shell runs: the next prompt is clean.
    @Test func completedLineAllowsPrompt() {
        var tracker = TerminalFolderTracker(token: token)
        prompt(&tracker)
        typed(&tracker, "l")
        typed(&tracker, "s")
        typed(&tracker, "\r")
        command(&tracker)
        prompt(&tracker)
        #expect(tracker.isAtPrompt)
    }

    /// A whole line typed while a command runs is read by the shell at the next prompt, which
    /// then runs it (`vim`): that prompt must not count.
    @Test func typeAheadLineBlocksPrompt() {
        var tracker = TerminalFolderTracker(token: token)
        prompt(&tracker)
        typed(&tracker, "sleep 5\r")
        command(&tracker)
        typed(&tracker, "vim\r") // typed while `sleep` runs
        prompt(&tracker) // the shell reads `vim` and starts it
        #expect(!tracker.isAtPrompt)
        command(&tracker)
        #expect(!tracker.isAtPrompt)
    }

    /// A line read by the program, not the shell, blocks the prompt after it; the next prompt waits
    /// `typeAheadSettleDelay`, and a command sent at an idle prompt brings back `settleDelay`.
    @Test func sudoPasswordBlocksOnlyOnePrompt() {
        let clock = ManualClock()
        var tracker = TerminalFolderTracker(token: token, clock: { clock.now })
        prompt(&tracker)
        typed(&tracker, "sudo ls\r")
        command(&tracker)
        typed(&tracker, "password\r") // read by `sudo`
        prompt(&tracker)
        #expect(!tracker.isAtPrompt)
        typed(&tracker, "ls\r") // sent while the shell was not known to be idle
        command(&tracker)
        prompt(&tracker)
        #expect(tracker.isAtPrompt)
        clock.advance(TerminalFolderTracker.settleDelay)
        #expect(!tracker.canTypeCommand)
        clock.advance(TerminalFolderTracker.typeAheadSettleDelay)
        #expect(tracker.canTypeCommand)
        // A command sent at this idle prompt brings back the usual delay.
        typed(&tracker, "pwd\r")
        command(&tracker)
        prompt(&tracker)
        clock.advance(TerminalFolderTracker.settleDelay)
        #expect(tracker.canTypeCommand)
    }

    /// A line typed ahead is read as soon as the prompt is drawn: its command mark follows the
    /// prompt mark within the settle delay, so no command is typed in between.
    @Test func queuedLineReadAfterPromptClearsIt() {
        let clock = ManualClock()
        var tracker = TerminalFolderTracker(token: token, clock: { clock.now })
        prompt(&tracker)
        typed(&tracker, "sleep 30\r")
        command(&tracker)
        typed(&tracker, "a\rb\r") // both typed while `sleep` runs
        prompt(&tracker) // reads `a`
        #expect(!tracker.isAtPrompt)
        command(&tracker)
        prompt(&tracker) // the count starts afresh: `b` is read right after this prompt
        command(&tracker)
        clock.advance(.seconds(1))
        #expect(!tracker.isAtPrompt)
        #expect(!tracker.canTypeCommand)
        prompt(&tracker)
        // Lines were typed ahead and the user has sent none since: the longer quiet applies.
        clock.advance(TerminalFolderTracker.settleDelay)
        #expect(!tracker.canTypeCommand)
        clock.advance(TerminalFolderTracker.typeAheadSettleDelay - TerminalFolderTracker.settleDelay)
        #expect(tracker.canTypeCommand)
    }

    /// A child shell (`bash` run at the prompt) inherits the exported `PROMPT_COMMAND`, so it
    /// prints keyed prompt marks, but not `PS0`: it prints no command marks. Lines typed ahead
    /// in it must not let a later prompt count, though the parent did report its commands.
    @Test func childShellWithoutCommandMarksCopies() {
        let clock = ManualClock()
        var tracker = TerminalFolderTracker(token: token, clock: { clock.now })
        prompt(&tracker)
        typed(&tracker, "bash\r")
        command(&tracker) // the parent reports the child shell starting
        prompt(&tracker) // the child's first prompt
        #expect(tracker.isAtPrompt)
        typed(&tracker, "sleep 5\r")
        typed(&tracker, "true\rvim notes\r") // typed ahead while `sleep` runs
        prompt(&tracker) // after `sleep`: reads `true`
        #expect(!tracker.isAtPrompt)
        prompt(&tracker) // after `true`: reads `vim notes`, and no command mark follows
        clock.advance(.seconds(5))
        #expect(!tracker.isAtPrompt)
        #expect(!tracker.canTypeCommand)
        // Back in the parent, its command marks make its prompts count again.
        typed(&tracker, "exit\r")
        command(&tracker)
        prompt(&tracker)
        clock.advance(TerminalFolderTracker.typeAheadSettleDelay)
        #expect(tracker.canTypeCommand)
    }

    /// Two lines typed ahead: the second is read only once the prompt after the first is drawn,
    /// which may take longer than `settleDelay` (a slow git prompt). Until the user sends another
    /// line, a prompt must stay quiet for `typeAheadSettleDelay`.
    @Test func slowPromptAfterDiscardNeedsLongerQuiet() {
        let clock = ManualClock()
        var tracker = TerminalFolderTracker(token: token, clock: { clock.now })
        prompt(&tracker)
        typed(&tracker, "sleep 5\r")
        command(&tracker)
        typed(&tracker, "true\rvim notes\r") // typed ahead while `sleep` runs
        prompt(&tracker) // after `sleep`: reads `true`
        command(&tracker)
        prompt(&tracker) // after `true`: `vim notes` is read once this prompt is drawn
        #expect(tracker.isAtPrompt)
        clock.advance(.seconds(1))
        #expect(!tracker.canTypeCommand)
        clock.advance(.seconds(1))
        #expect(tracker.canTypeCommand)
        // The next line the user sends brings back the usual delay.
        typed(&tracker, "ls\r")
        command(&tracker)
        prompt(&tracker)
        clock.advance(TerminalFolderTracker.settleDelay)
        #expect(tracker.canTypeCommand)
    }

    /// A line sent while lines typed ahead still wait is itself typed ahead: it keeps the longer
    /// quiet, which only a line begun at a settled prompt ends.
    @Test func lineTypedWhileLinesWaitKeepsLongerQuiet() {
        let clock = ManualClock()
        var tracker = TerminalFolderTracker(token: token, clock: { clock.now })
        prompt(&tracker)
        typed(&tracker, "sleep 5\r")
        command(&tracker)
        typed(&tracker, "true\rvim notes\r") // typed ahead while `sleep` runs
        prompt(&tracker) // after `sleep`: reads `true`
        typed(&tracker, "ls\r") // still typed ahead: `vim notes` and `ls` wait
        command(&tracker)
        prompt(&tracker) // after `true`: `vim notes` is read once this prompt is drawn
        clock.advance(.milliseconds(400))
        #expect(!tracker.canTypeCommand)
        clock.advance(.seconds(2))
        #expect(tracker.canTypeCommand)
        // A line typed key by key at the settled prompt brings back the usual delay.
        for key in ["p", "w", "d", "\r"] { typed(&tracker, key) }
        command(&tracker)
        prompt(&tracker)
        clock.advance(TerminalFolderTracker.settleDelay)
        #expect(tracker.canTypeCommand)
    }

    /// Bracketed paste:the shell puts the pasted newlines into its edit buffer, yet each counts.
    @Test func bracketedPasteNewlinesSelfHeal() {
        var tracker = TerminalFolderTracker(token: token)
        prompt(&tracker)
        typed(&tracker, "\u{1B}[200~echo a\necho b\n\u{1B}[201~\r")
        command(&tracker)
        prompt(&tracker)
        #expect(!tracker.isAtPrompt)
        typed(&tracker, "ls\r")
        command(&tracker)
        prompt(&tracker)
        #expect(tracker.isAtPrompt)
    }

    /// Continuation lines (PS2) make one command of several lines.
    @Test func ps2LinesSelfHeal() {
        var tracker = TerminalFolderTracker(token: token)
        prompt(&tracker)
        typed(&tracker, "for i in 1 2\r")
        typed(&tracker, "do echo $i\r")
        typed(&tracker, "done\r")
        command(&tracker)
        prompt(&tracker)
        #expect(!tracker.isAtPrompt)
        typed(&tracker, "ls\r")
        command(&tracker)
        prompt(&tracker)
        #expect(tracker.isAtPrompt)
    }

    @Test func emptyReturnKeepsPrompt() {
        var tracker = TerminalFolderTracker(token: token)
        prompt(&tracker)
        typed(&tracker, "\r")
        prompt(&tracker)
        #expect(tracker.isAtPrompt)
        typed(&tracker, "ls\r")
        command(&tracker)
        prompt(&tracker)
        typed(&tracker, "\r")
        prompt(&tracker)
        #expect(tracker.isAtPrompt)
    }

    @Test func multiLinePasteQueuesLines() {
        var tracker = TerminalFolderTracker(token: token)
        prompt(&tracker)
        typed(&tracker, "a\nb\n") // `a` runs, `b` waits
        command(&tracker)
        prompt(&tracker) // reads `b`
        #expect(!tracker.isAtPrompt)
        command(&tracker)
        prompt(&tracker)
        #expect(tracker.isAtPrompt)
    }

    @Test func ctrlCClearsTypeAhead() {
        var tracker = TerminalFolderTracker(token: token)
        prompt(&tracker)
        typed(&tracker, "rm -rf \u{3}")
        prompt(&tracker)
        #expect(tracker.isAtPrompt)
        typed(&tracker, "rm -rf \u{15}") // Ctrl-U
        prompt(&tracker)
        #expect(tracker.isAtPrompt)
        // Ctrl-C also drops the lines typed ahead (the terminal flushes its input on SIGINT).
        typed(&tracker, "sleep 30\r")
        command(&tracker)
        typed(&tracker, "a\rb\r\u{3}")
        prompt(&tracker)
        #expect(tracker.isAtPrompt)
    }

    @Test func ctrlUClearsOnlyThePartialLine() {
        var tracker = TerminalFolderTracker(token: token)
        prompt(&tracker)
        typed(&tracker, "sleep 30\r")
        command(&tracker)
        typed(&tracker, "vim\rrm -rf \u{15}") // `vim` still waits
        prompt(&tracker)
        #expect(!tracker.isAtPrompt)
        command(&tracker)
        prompt(&tracker)
        #expect(tracker.isAtPrompt)
    }

    /// bash before 4.4 prints no command marks: after the user's first line an idle prompt
    /// cannot be told from one that reads a line typed ahead.
    @Test func noCommandMarksMeansCopyAfterFirstLine() {
        var tracker = TerminalFolderTracker(token: token)
        prompt(&tracker)
        #expect(tracker.isAtPrompt) // nothing sent yet
        typed(&tracker, "\r")
        prompt(&tracker)
        #expect(tracker.isAtPrompt) // an empty line is not a command
        typed(&tracker, "ls\r")
        prompt(&tracker)
        #expect(!tracker.isAtPrompt)
        typed(&tracker, "\r")
        prompt(&tracker)
        #expect(!tracker.isAtPrompt)
        typed(&tracker, "\u{3}")
        prompt(&tracker)
        #expect(!tracker.isAtPrompt)
        // Once the shell has reported a command, its prompts count again.
        typed(&tracker, "ls\r")
        command(&tracker)
        prompt(&tracker)
        #expect(tracker.isAtPrompt)
    }

    @Test func settleDelayBeforeTyping() {
        let clock = ManualClock()
        var tracker = TerminalFolderTracker(token: token, clock: { clock.now })
        #expect(!tracker.canTypeCommand)
        prompt(&tracker)
        #expect(tracker.isAtPrompt)
        #expect(!tracker.canTypeCommand)
        clock.advance(TerminalFolderTracker.settleDelay - .milliseconds(1))
        #expect(!tracker.canTypeCommand)
        clock.advance(.milliseconds(1))
        #expect(tracker.canTypeCommand)
        // A folder report keeps it; a keystroke ends it.
        osc(&tracker, 7, "file://h/tmp")
        #expect(tracker.canTypeCommand)
        typed(&tracker, "\r")
        #expect(!tracker.canTypeCommand)
        // A new prompt waits again.
        prompt(&tracker)
        #expect(!tracker.canTypeCommand)
        clock.advance(.seconds(5))
        #expect(tracker.canTypeCommand)
        command(&tracker)
        #expect(!tracker.canTypeCommand)
    }

    /// A command mark without this session's token (the shell's own, or `cat` of a file) ends
    /// the prompt but counts no line, and does not stand for the shell's command reports.
    @Test func unkeyedCommandMarkClearsPrompt() {
        var tracker = TerminalFolderTracker(token: token)
        prompt(&tracker)
        osc(&tracker, 133, "C")
        #expect(!tracker.isAtPrompt)
        prompt(&tracker)
        osc(&tracker, 133, "C;hostdeck=fedcba9876543210")
        #expect(!tracker.isAtPrompt)
        prompt(&tracker)
        typed(&tracker, "ls\r")
        osc(&tracker, 133, "C")
        prompt(&tracker)
        #expect(!tracker.isAtPrompt)
        typed(&tracker, "\r")
        osc(&tracker, 133, "C;aid=1")
        prompt(&tracker)
        #expect(!tracker.isAtPrompt)
    }

    /// The opening write holds the prompt setup and then the `cd` line: the first prompt (after
    /// the setup) comes while the `cd` line still waits, with or without command marks.
    @Test func openingCdLineIsPending() {
        var withMarks = TerminalFolderTracker(token: token, pendingLines: 1)
        prompt(&withMarks)
        #expect(!withMarks.isAtPrompt)
        command(&withMarks)
        prompt(&withMarks)
        #expect(withMarks.isAtPrompt)
        var withoutMarks = TerminalFolderTracker(token: token, pendingLines: 1)
        prompt(&withoutMarks)
        #expect(!withoutMarks.isAtPrompt)
        prompt(&withoutMarks)
        #expect(withoutMarks.isAtPrompt) // Hostdeck's own line is not the user's first
    }

    /// Hostdeck's own opening line keeps the usual delay; a line the user typed behind it does not.
    @Test func openingLinesAndTypeAheadDelays() {
        let clock = ManualClock()
        var opening = TerminalFolderTracker(token: token, pendingLines: 1, clock: { clock.now })
        prompt(&opening)
        command(&opening)
        prompt(&opening)
        clock.advance(TerminalFolderTracker.settleDelay)
        #expect(opening.canTypeCommand)
        var typedAhead = TerminalFolderTracker(token: token, pendingLines: 1, clock: { clock.now })
        typed(&typedAhead, "ls\r") // typed while the shell was starting
        prompt(&typedAhead)
        command(&typedAhead)
        prompt(&typedAhead)
        clock.advance(TerminalFolderTracker.settleDelay)
        #expect(!typedAhead.canTypeCommand)
        clock.advance(TerminalFolderTracker.typeAheadSettleDelay)
        #expect(typedAhead.canTypeCommand)
    }

    @Test func lineTypedBeforeTheFirstPromptBlocksIt() {
        var tracker = TerminalFolderTracker(token: token)
        typed(&tracker, "ls\r") // typed while the shell was starting
        prompt(&tracker)
        #expect(!tracker.isAtPrompt)
        command(&tracker)
        prompt(&tracker)
        #expect(tracker.isAtPrompt)
    }

    @Test func textBeforeTheFirstPromptBlocksIt() {
        var tracker = TerminalFolderTracker(token: token)
        typed(&tracker, "cd /etc") // typed while the shell was starting
        prompt(&tracker)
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
