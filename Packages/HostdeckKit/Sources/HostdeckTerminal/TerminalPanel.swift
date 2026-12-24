import AppKit
import HostdeckCore
import SwiftTerm
import SwiftUI

// MARK: - Controller

/// One tab's terminal: the SwiftTerm view (with its scrollback) and the wiring to the tab's
/// `Session`. The app keeps one per session while the tab is open, so switching tabs or
/// hiding the panel never recreates the view; `TerminalPanel` only hosts it.
///
/// Output: `Session` is the only reader of `shell.output` and hands every chunk to
/// `onTerminalOutput` on the main actor, even while the panel is hidden or another tab is
/// shown. Input and resizes go back through `Session`, which sends them in order.
///
/// Folder tracking: the shell's reports in its output (OSC 133 prompt marks, OSC 1337
/// `CurrentDir=`, OSC 7) go to the session as the view parses them; what the user types or
/// pastes counts as typing (`Session.noteTerminalInput`), the terminal's own answers to the
/// program's queries do not (`HostdeckTerminalView.onTerminalSend`, `onPaste`). Text the app
/// pastes (a snippet, `Session.terminalPaste`) goes the same way as the user's paste, but text
/// with a line end is refused while bracketed paste is off.
@MainActor
public final class TerminalController: NSObject {
    public let session: Session
    public let view: HostdeckTerminalView
    /// «Show in Files» from the terminal's context menu; set by the app.
    public var onShowFolderInFiles: (() -> Void)?
    /// Opens a clicked link; tests replace it.
    var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
    /// Keeps the OSC 1337 observation alive.
    private var oscObservation: TerminalOscObservation?

    /// The size the shell was last told about (opened with, or resized to).
    private var shellSize: TerminalDimensions?
    /// Whether a shell ever ran in this view (the next one gets a cleaned-up screen).
    private var hadShell = false
    /// `open` has started at least once (the panel's first showing opens a shell by itself).
    public private(set) var hasOpened = false

    /// Used before the view has been laid out in a window.
    static let defaultSize = TerminalDimensions(cols: 80, rows: 24)
    /// Written into this view (never into the shell) before the shell that replaces the one
    /// the dropped connection ended: a grey line, then a new line.
    static var restoredLine: String { "\u{1B}[90m" + loc("— connection restored —") + "\u{1B}[0m\r\n" }

    public init(session: Session, font: NSFont = TerminalController.preferredFont(name: nil, size: 12)) {
        self.session = session
        view = HostdeckTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 320), font: font)
        super.init()
        view.terminalDelegate = self
        view.changeScrollback(10_000)
        view.onLayoutSizeChange = { [weak self] in self?.syncSize() }
        view.onFocusChange = { [weak session] focused in
            if session?.terminalFocused != focused { session?.terminalFocused = focused }
        }
        session.onTerminalOutput = { [weak self] bytes in
            self?.view.feed(byteArray: bytes[...])
        }
        session.onTerminalReopenNeeded = { [weak self] in
            self?.reopenAfterReconnect()
        }
        view.onTerminalSend = { [weak session] bytes in
            session?.sendToTerminal(bytes)
        }
        view.onPaste = { [weak session] bytes in
            session?.noteTerminalInput(bytes)
        }
        session.terminalPaste = { [weak self] text in
            self?.pasteFromApp(text) ?? false
        }
        view.contextMenu = { [weak self] in self?.contextMenu() }
        trackShellReports()
    }

    /// Hands the shell's folder and prompt reports to the session.
    ///
    /// OSC 133 (prompt marks) replaces SwiftTerm's own handling and runs while the output is
    /// parsed, so a mark is known before any keystroke handled after it: the only safe order for
    /// typing a `cd` at the prompt. (SwiftTerm's own handling would start a new line before each
    /// prompt and let clicks move the cursor in it; neither is kept.) The view parses on the main
    /// thread: `onTerminalOutput` feeds it there.
    ///
    /// OSC 1337 is only observed (after the fact, in order), so SwiftTerm still draws inline
    /// images and answers capability queries; OSC 7 comes as `hostCurrentDirectoryUpdate`.
    private func trackShellReports() {
        // Without the terminal (never with the pinned SwiftTerm, tested) prompt marks are not
        // handled at all: a mark seen later than the keystrokes after it could put the shell at
        // its prompt with text on the line, so it never becomes typeable; folders still work.
        view.parsingTerminal?.registerOscHandler(code: 133) { [weak session] payload in
            let bytes = Array(payload)
            MainActor.assumeIsolated { session?.noteTerminalOSC(code: 133, payload: bytes[...]) }
        }
        oscObservation = view.observeOscEvents { [weak session] event in
            guard event.code == 1337 else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { session?.noteTerminalOSC(code: event.code, payload: event.payload[...]) }
            }
        }
    }

    /// The terminal's context menu: Copy, Paste and «Show in Files».
    private func contextMenu() -> NSMenu {
        let menu = NSMenu()
        let copy = menu.addItem(withTitle: loc("Copy"), action: #selector(TerminalView.copy(_:)), keyEquivalent: "")
        copy.target = view
        let paste = menu.addItem(withTitle: loc("Paste"), action: #selector(TerminalView.paste(_:)), keyEquivalent: "")
        paste.target = view
        menu.addItem(.separator())
        let show = menu.addItem(withTitle: loc("Show in Files"), action: #selector(showFolderInFiles(_:)), keyEquivalent: "")
        show.target = self
        show.toolTip = session.terminalFolderUnavailableReason
        return menu
    }

    /// Text from the app (a snippet), pasted the way the user's paste goes (`asPaste`): through
    /// SwiftTerm's paste, bracketed when the program turned bracketed paste on, counted as typing.
    /// The view then scrolls to the bottom, where the text appears, should the user have scrolled
    /// up. false, with nothing sent, when the view cannot paste it safely (`pasteSafely`).
    private func pasteFromApp(_ text: String) -> Bool {
        var pasted = false
        view.asPaste { pasted = view.pasteSafely(text) }
        if pasted { view.scroll(toPosition: 1) }
        return pasted
    }

    /// The tab closed and this view is being dropped: the session no longer pastes into it.
    public func detachFromSession() {
        session.terminalPaste = nil
    }

    @objc private func showFolderInFiles(_ sender: Any?) {
        guard session.terminalFolder != nil else { return }
        onShowFolderInFiles?()
    }

    /// The terminal font for a saved PostScript name and size. A missing, unknown or
    /// proportional font gives the system monospaced font (columns need equal-width cells).
    public static func preferredFont(name: String?, size: Double) -> NSFont {
        if let name, let font = NSFont(name: name, size: size), font.isFixedPitch { return font }
        return NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    /// Switches the view to `font` and tells the shell the new grid size (once, if it changed).
    public func setFont(_ font: NSFont) {
        view.font = font
        view.updateCellSize()
        syncSize()
    }

    /// The view's grid while it is on screen and at least one cell big; nil otherwise
    /// (not laid out yet, or squeezed by a transient layout).
    private var layoutSize: TerminalDimensions? {
        guard view.window != nil, view.bounds.width >= view.cellSize.width,
              view.bounds.height >= view.cellSize.height else { return nil }
        let size = view.terminalDimensions
        return size.cols > 0 && size.rows > 0 ? size : nil
    }

    /// The size to open a shell with: the laid-out grid, or 80×24 before layout.
    var currentSize: TerminalDimensions { layoutSize ?? Self.defaultSize }

    /// Opens a shell in `path` (nil: the shown folder) unless one is open or opening.
    public func open(at path: String? = nil) {
        open(at: path, banner: nil)
    }

    /// The connection was restored after a drop that ended this terminal's shell: says so in
    /// the view and opens a new shell in the shown folder (same rules as `open`).
    func reopenAfterReconnect() {
        open(at: nil, banner: Self.restoredLine)
    }

    /// `banner` is fed to the view (after the clean-up of a previous shell), not to the shell.
    private func open(at path: String?, banner: String?) {
        guard session.shell == nil, !session.isOpeningTerminal, session.state == .connected else { return }
        hasOpened = true
        if hadShell { cleanUpAfterPreviousShell() }
        if let banner { view.feed(text: banner) }
        let size = currentSize
        Task {
            await session.openTerminal(at: path, cols: size.cols, rows: size.rows)
            guard session.shell != nil else { return }
            hadShell = true
            shellSize = size
            // The panel may have been laid out (or resized) while the shell was opening.
            syncSize()
        }
    }

    /// Makes the terminal the first responder, now or as soon as it is in a window.
    public func focus() {
        if let window = view.window {
            window.makeFirstResponder(view)
        } else {
            view.focusWhenShown = true
        }
    }

    /// Tells the shell the grid size when it changed. Only a real laid-out grid is sent: the
    /// 80×24 fallback is for opening, never a resize (that would make `top`/`vi` redraw).
    private func syncSize() {
        guard session.shell != nil, let size = layoutSize, size != shellSize else { return }
        shellSize = size
        session.resizeTerminal(cols: size.cols, rows: size.rows)
    }

    /// A program that died with the connection (e.g. `vi`) may have left the alternate
    /// screen, mouse reporting or a hidden cursor on: leave them, so the new shell starts
    /// on the normal screen with the old output still in the history.
    private func cleanUpAfterPreviousShell() {
        let reset = "\u{1b}[?1049l"           // back to the normal screen
            + "\u{1b}[?1000l\u{1b}[?1002l\u{1b}[?1003l\u{1b}[?1006l" // mouse reporting off
            + "\u{1b}[?2004l"                 // bracketed paste off (the shell turns it on again)
            + "\u{1b}[!p"                     // DECSTR: modes, colours, origin, insert
            + "\u{1b}[?25h"                   // cursor visible
            + "\r\n"
        view.feed(text: reset)
    }
}

extension TerminalController: NSMenuItemValidation {
    public func validateMenuItem(_ item: NSMenuItem) -> Bool {
        item.action == #selector(showFolderInFiles(_:)) ? session.terminalFolder != nil : true
    }
}

extension TerminalController: TerminalViewDelegate {
    /// What the user types (pastes and the view's answers to queries come as `onTerminalSend`).
    public func send(source: TerminalView, data: ArraySlice<UInt8>) {
        if session.shell != nil {
            session.noteTerminalInput(Array(data))
            session.sendToTerminal(Array(data))
        } else if data.elementsEqual([13]) || data.elementsEqual([10]) {
            // ↩ in the focused panel while it offers «New Terminal».
            open()
        }
    }

    public func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        syncSize()
    }

    public func setTerminalTitle(source: TerminalView, title: String) {}

    public func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        if let directory { session.noteTerminalDirectory(directory) }
    }

    public func scrolled(source: TerminalView, position: Double) {}

    public func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}

    /// Only web and mail links open, on this Mac (`TerminalLink`); anything else does nothing.
    /// SwiftTerm's own handling would look a path up among this Mac's files and show alerts.
    public func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
        guard let url = TerminalLink.url(for: request.link) else { return }
        openURL(url)
    }
}

// MARK: - View

/// SwiftTerm's view in system colours (light/dark, the user's selection colour and accent)
/// with SF Mono 12.
public final class HostdeckTerminalView: TerminalView {
    /// Called after the frame changes (the grid may have changed with it).
    var onLayoutSizeChange: (() -> Void)?
    /// `focus()` was asked for before the view was in a window.
    var focusWhenShown = false
    /// Whether the view (or something inside it, like its find bar) is the window's first
    /// responder. `becomeFirstResponder` is not `open` in SwiftTerm, so the window is observed.
    var onFocusChange: ((Bool) -> Void)?
    private var firstResponderObservation: NSKeyValueObservation?

    /// What SwiftTerm sends to the program by itself, to be sent to the shell like typing: its
    /// answers to the program's queries (device attributes, cursor position, colours), focus and
    /// mouse reports, and pastes. Keystrokes still go to the delegate's `send`.
    var onTerminalSend: (([UInt8]) -> Void)?
    /// A paste's bytes, as SwiftTerm sends them, at once: they count as typing (unlike the
    /// answers, which come the same way).
    var onPaste: (([UInt8]) -> Void)?
    /// A paste is going on (`asPaste`): what SwiftTerm sends meanwhile is the pasted text.
    private var pasteDepth = 0
    /// Called after the terminal's Copy.
    public var onCopy: (() -> Void)?
    /// Builds the context menu for a right click (unless the program takes mouse clicks).
    var contextMenu: (() -> NSMenu?)?

    /// The least contrast of text with its background (WCAG AA for text of this size).
    static let minimumTextContrast: CGFloat = 4.5

    /// One character cell of the font (an estimate of SwiftTerm's own, which is internal).
    private(set) var cellSize: NSSize

    override init(frame: CGRect, font: NSFont?) {
        cellSize = Self.cellSize(of: font ?? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular))
        super.init(frame: frame, font: font)
        // The standard 16 colours do not suit both themes (dark blue on the dark background, yellow
        // on the light one): text too close to its background is lightened or darkened just
        // enough to be read. Backgrounds and shapes keep the program's colours.
        minimumContrastRatio = Self.minimumTextContrast
        applySystemColors()
    }

    private static func cellSize(of font: NSFont) -> NSSize {
        NSSize(
            width: ("W" as NSString).size(withAttributes: [.font: font]).width,
            height: (font.ascender - font.descender + font.leading).rounded(.up))
    }

    /// Recomputes `cellSize` after the view's font changed.
    func updateCellSize() {
        cellSize = Self.cellSize(of: font)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// SwiftTerm sends keystrokes and what it sends by itself through the delegate's `send`;
    /// the latter alone come through here first (from the parser, or from a paste), so they are
    /// handed to `onTerminalSend` instead, in order, on the main thread as SwiftTerm does. Bytes
    /// sent during a paste (`asPaste`) are also reported to `onPaste` right away.
    public nonisolated override func send(source: Terminal, data: ArraySlice<UInt8>) {
        let bytes = Array(data)
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                if pasteDepth > 0 { onPaste?(bytes) }
            }
        }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.onTerminalSend?(bytes) }
        }
    }

    public override func copy(_ sender: Any) {
        super.copy(sender)
        onCopy?()
    }

    /// ⌘V, Edit → Paste and the context menu's Paste. SwiftTerm sends the pasted text (or a
    /// paste event of the kitty clipboard protocol) the way it sends its own answers, so the
    /// paste is marked as one: it counts as typing.
    public override func paste(_ sender: Any) {
        asPaste { super.paste(sender) }
    }

    /// Runs `paste`, which pastes through SwiftTerm, with what it sends counted as typing.
    func asPaste(_ paste: () -> Void) {
        pasteDepth += 1
        defer { pasteDepth -= 1 }
        paste()
    }

    /// The line ends a shell or a line editor may act on.
    private static let lineEnds: Set<Unicode.Scalar> = ["\n", "\r", "\u{2028}", "\u{2029}"]

    /// Pastes `text` like SwiftTerm's paste, but never relaxes its safety check: without bracketed
    /// paste every line end would run what is before it (the user's own ⌘V is let through
    /// anyway), so text with a line end is refused unless the program turned bracketed paste on,
    /// and so is anything SwiftTerm rejects. true when the text was sent.
    func pasteSafely(_ text: String) -> Bool {
        guard let terminal = parsingTerminal else { return false }
        let hasLineEnd = text.unicodeScalars.contains { Self.lineEnds.contains($0) }
        let result = terminal.terminalLock.withLock { () -> TerminalPasteResult in
            if hasLineEnd && !terminal.bracketedPasteMode { return .rejected }
            return terminal.paste(TerminalPasteRequest(text: text))
        }
        return result == .textSent
    }

    /// The `Terminal` this view parses with. SwiftTerm keeps it internal; its OSC handler
    /// registration (`registerOscHandler`) is public. nil if a SwiftTerm update renamed it.
    var parsingTerminal: Terminal? {
        var mirror: Mirror? = Mirror(reflecting: self)
        while let current = mirror {
            if let child = current.children.first(where: { $0.label == "terminal" }),
               let terminal = child.value as? Terminal {
                return terminal
            }
            mirror = current.superclassMirror
        }
        return nil
    }

    /// The pointing hand and the link preview promise only what a click does.
    public override func pointerShowsHand(overLink link: String, isExplicit: Bool) -> Bool {
        TerminalLink.url(for: link) != nil
    }

    /// A path in the output is the server's: never looked up among this Mac's files.
    public override func resolveLocalLink(_ link: String, shellDirectory: URL?) -> TerminalLocalLinkResolution {
        .blocked
    }

    public override func menu(for event: NSEvent) -> NSMenu? {
        contextMenu?() ?? super.menu(for: event)
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applySystemColors()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        firstResponderObservation = nil
        guard let window else {
            // Removed (panel hidden, tab switched): AppKit does not always resign it.
            onFocusChange?(false)
            return
        }
        firstResponderObservation = window.observe(\.firstResponder, options: [.initial, .new]) { [weak self] window, _ in
            MainActor.assumeIsolated {
                guard let self, self.window === window else { return }
                let responder = window.firstResponder as? NSView
                self.onFocusChange?(responder.map { $0 === self || $0.isDescendant(of: self) } ?? false)
            }
        }
        applySystemColors()
        if focusWhenShown {
            focusWhenShown = false
            window.makeFirstResponder(self)
        }
        onLayoutSizeChange?()
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        onLayoutSizeChange?()
    }

    /// SwiftTerm keeps plain RGB values, so the dynamic system colours are resolved for the
    /// view's current appearance (and again whenever it changes).
    private func applySystemColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            nativeForegroundColor = Self.resolved(.textColor)
            nativeBackgroundColor = Self.resolved(Self.backgroundColor)
            selectedTextBackgroundColor = Self.resolved(.selectedTextBackgroundColor)
            selectedTextForegroundColor = Self.resolved(.selectedTextColor)
            caretColor = Self.resolved(.controlAccentColor)
        }
    }

    /// The text background with a little of the text colour mixed in, so the output is told
    /// apart from the file list in both themes (dynamic: follows the appearance).
    public static let backgroundColor = NSColor(name: nil) { appearance in
        var result = NSColor.textBackgroundColor
        // Resolved in the asking appearance, so SwiftUI's padding and SwiftTerm agree.
        appearance.performAsCurrentDrawingAppearance {
            result = NSColor.textBackgroundColor.blended(withFraction: 0.05, of: .textColor)
                ?? .textBackgroundColor
        }
        return result
    }

    private static func resolved(_ color: NSColor) -> NSColor {
        color.usingColorSpace(.sRGB) ?? color
    }
}

// MARK: - Panel

/// The terminal panel of one tab. It hosts the controller's existing view (never a new
/// one) and, while there is no shell, offers «New Terminal» with the reason, if any.
public struct TerminalPanel: View {
    let session: Session
    let controller: TerminalController

    public init(session: Session, controller: TerminalController) {
        self.session = session
        self.controller = controller
    }

    public var body: some View {
        TerminalHost(controller: controller)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Color(nsColor: HostdeckTerminalView.backgroundColor))
            .overlay {
                if session.shell == nil {
                    NoShellOverlay(session: session, controller: controller)
                }
            }
            .overlay(alignment: .top) {
                // E.g. the folder could not be entered (control characters in its name): the
                // shell runs in its default folder, and this says why.
                if session.shell != nil, let notice = session.terminalNotice {
                    RunningShellNotice(text: notice) { session.dismissTerminalNotice() }
                }
            }
    }
}

/// A note over the top of a running terminal; it does not take the keyboard focus.
private struct RunningShellNotice: View {
    let text: String
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(action: dismiss) {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .focusable(false)
            .help(loc("Dismiss"))
            .accessibilityLabel(loc("Dismiss message"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .padding(8)
    }
}

/// Shown over the panel while there is no shell.
private struct NoShellOverlay: View {
    let session: Session
    let controller: TerminalController

    var body: some View {
        VStack(spacing: 10) {
            if session.isOpeningTerminal {
                ProgressView()
                    .controlSize(.small)
                Text(loc("Opening terminal…"))
                    .foregroundStyle(.secondary)
            } else {
                if let notice = session.terminalNotice {
                    Text(notice)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button(loc("New Terminal")) {
                    controller.open()
                    controller.focus()
                }
                .disabled(session.state != .connected)
                .help(session.state == .connected
                    ? loc("Open a shell in the current folder (↩ when the terminal panel is focused)")
                    : loc("No connection to the server"))
                if session.state == .connected {
                    Text(loc("or ↩ in the terminal panel"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: 420)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .padding(12)
    }
}

/// Puts the controller's view into a fresh container. SwiftUI may build a new container
/// (e.g. for `.id(...)`) before tearing down the old one, so the view is only removed by the
/// container that still holds it.
private struct TerminalHost: NSViewRepresentable {
    let controller: TerminalController

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        attach(to: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        if controller.view.superview !== container { attach(to: container) }
    }

    static func dismantleNSView(_ container: NSView, coordinator: ()) {
        for view in container.subviews where view is HostdeckTerminalView {
            view.removeFromSuperview()
        }
    }

    private func attach(to container: NSView) {
        let view = controller.view
        view.removeFromSuperview()
        view.frame = container.bounds
        view.autoresizingMask = [.width, .height]
        container.addSubview(view)
    }
}
