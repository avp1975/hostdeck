import AppKit
import HostdeckCore
import Observation

/// Checks GitHub for a newer release: on launch and every 24 hours when the automatic check is
/// on, and on demand from the menu. The app is not notarized, so it only offers a download page.
@MainActor
@Observable
final class UpdateController {
    private enum Key {
        static let automatic = "updates.automatic"
        static let lastCheck = "updates.lastCheck"
        static let skippedVersion = "updates.skippedVersion"
    }

    private let defaults: UserDefaults
    private let checker: UpdateChecker
    private let currentVersion: AppVersion
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var isChecking = false
    /// A manual check was asked for while another one was running: its result is shown as manual.
    @ObservationIgnored private var manualRequested = false
    /// An alert from this controller is open.
    @ObservationIgnored private var isPresenting = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let text = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let version = AppVersion(text) ?? AppVersion("0")!
        currentVersion = version
        // Ephemeral: no cookies, cache or stored credentials go along with the request.
        let session = URLSession(configuration: .ephemeral)
        checker = UpdateChecker(currentVersion: version) { request in
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            return (data, http)
        }
        automatic = defaults.object(forKey: Key.automatic) as? Bool ?? true
    }

    /// "Check for updates automatically".
    var automatic: Bool {
        didSet { defaults.set(automatic, forKey: Key.automatic) }
    }

    /// Checks on launch if due, then looks again every hour whether 24 hours have passed.
    func start() {
        guard timer == nil else { return }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                await self?.checkIfDue()
                try? await Task.sleep(for: .seconds(3600))
            }
        }
    }

    private func checkIfDue() async {
        guard automatic, UpdateChecker.isDue(lastCheck: defaults.object(forKey: Key.lastCheck) as? Date, now: Date()) else { return }
        await check(manual: false)
    }

    /// "Check for Updates…": ignores the skipped version and reports every outcome.
    func checkNow() {
        Task { await check(manual: true) }
    }

    private func check(manual: Bool) async {
        if isChecking {
            // Joins the running check: its outcome is shown as a manual one.
            if manual { manualRequested = true }
            return
        }
        if manual, isPresenting {
            // An alert is already open: bring it forward instead of stacking another.
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        isChecking = true
        manualRequested = manual
        let result = await checker.check()
        isChecking = false
        let manual = manualRequested
        manualRequested = false
        defaults.set(Date(), forKey: Key.lastCheck)
        switch result {
        case .available(let release):
            if manual || defaults.string(forKey: Key.skippedVersion) != release.version.description {
                offer(release)
            }
        case .upToDate:
            if manual { inform(String(localized: "You're up to date"),
                               String(localized: "Hostdeck \(currentVersion.description) is the newest version.")) }
        case .failed:
            if manual { inform(String(localized: "Couldn't check for updates."), nil) }
        }
    }

    private func inform(_ message: String, _ details: String?) {
        isPresenting = true
        defer { isPresenting = false }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = message
        if let details { alert.informativeText = details }
        alert.addButton(withTitle: String(localized: "OK"))
        alert.runModal()
    }

    private func offer(_ release: ReleaseInfo) {
        isPresenting = true
        defer { isPresenting = false }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = String(localized: "Hostdeck \(release.version.description) is available")
        if !release.notes.isEmpty { alert.accessoryView = Self.notesView(release.notes) }
        alert.addButton(withTitle: String(localized: "Download"))
        alert.addButton(withTitle: String(localized: "Skip This Version"))
        alert.addButton(withTitle: String(localized: "Later")).keyEquivalent = "\u{1b}"
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            NSWorkspace.shared.open(release.url)
        case .alertSecondButtonReturn:
            defaults.set(release.version.description, forKey: Key.skippedVersion)
        default:
            break
        }
    }

    /// The release notes as read-only styled text in a scroll view. Nothing is loaded from the network.
    private static func notesView(_ notes: String) -> NSView {
        let text = (try? AttributedString(markdown: notes, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(notes)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 360, height: 160))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let textView = NSTextView(frame: scroll.bounds)
        textView.isEditable = false
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 4, height: 4)
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        let styled = NSMutableAttributedString(attributedString: NSAttributedString(text))
        styled.addAttributes([.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                              .foregroundColor: NSColor.labelColor],
                             range: NSRange(location: 0, length: styled.length))
        textView.textStorage?.setAttributedString(styled)
        scroll.documentView = textView
        return scroll
    }
}
