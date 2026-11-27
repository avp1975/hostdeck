import HostdeckCore

/// What the terminal header says next to its title, besides the shell itself: why there is
/// nothing to type into. «Opening terminal…» is shown by the panel, so it is not repeated.
public enum TerminalStatus: Equatable, Sendable {
    /// A shell is running or opening, none has been asked for yet, or opening it failed (the
    /// panel gives the reason).
    case none
    /// The tab is not connected.
    case noConnection
    /// Connected; a shell ran before and has ended (`exit`).
    case ended

    /// `hasOpened`: `TerminalController.hasOpened`, whether the terminal view has been asked
    /// to start a shell in this tab.
    @MainActor
    public init(session: Session, hasOpened: Bool) {
        if session.state != .connected {
            self = .noConnection
        } else if session.shell != nil || session.isOpeningTerminal || !hasOpened
            || session.terminalOpenFailed {
            self = .none
        } else {
            self = .ended
        }
    }

    public var text: String? {
        switch self {
        case .none: nil
        case .noConnection: loc("no connection")
        case .ended: loc("session ended")
        }
    }
}
