import Foundation

/// One port forward rule of a tab and what it is doing there.
public struct ForwardStatus: Sendable, Equatable, Identifiable {
    public enum State: Sendable, Equatable {
        /// Not listening: switched off in this tab, or the tab is not connected.
        case off
        /// The local port is being opened.
        case starting
        /// Listening on `127.0.0.1:<localPort>`; `connections`: the open forwarded connections.
        case active(connections: Int)
        /// The local port could not be opened, or the server refuses forwarding (the message).
        case failed(String)
        /// Another tab of the same server runs this port (not an error): not started here.
        case activeElsewhere
    }

    public var rule: PortForward
    public var state: State
    /// This tab's switch for the rule (until the tab closes; the saved rule is not changed). A
    /// switched-on rule starts whenever the tab connects.
    public var isEnabled: Bool

    public var id: UUID { rule.id }

    public init(rule: PortForward, state: State = .off, isEnabled: Bool) {
        self.rule = rule
        self.state = state
        self.isEnabled = isEnabled
    }
}

/// A rule's listener on the installed connection: being bound, or bound and watched.
@MainActor
final class RunningForward {
    let rule: PortForward
    /// Binds the port (after the closes that were pending when it started); its result is the
    /// listener, which whoever retires the rule closes.
    let bind: Task<Result<any ForwardListener, RemoteError>, Never>
    var watchers: [Task<Void, Never>] = []
    /// The server refused forwarding: the rule stays failed while this listener lives.
    var refused = false

    init(rule: PortForward, bind: Task<Result<any ForwardListener, RemoteError>, Never>) {
        self.rule = rule
        self.bind = bind
    }
}

/// Local port forwards (`ssh -L`) of the tab, on its SSH connection.
///
/// The rules come from the saved server when the tab opens (`setForwardRules` replaces them while
/// it is open). Switched-on rules start once the tab is connected, every listener is closed when
/// the connection goes (drop, close, failed attempt) and the rules start again after a reconnect,
/// each binding only once every close begun before it has finished, so a rule never finds its
/// own old listener on the port. Closing the tab closes them all.
///
/// A port is claimed for the tab in `SessionManager` before it is bound: another tab of the same
/// server shows the rule as `.activeElsewhere` instead. The claim is kept while the connection is
/// lost and an automatic attempt is to come (the restart after the reconnect gets the port back)
/// and released, once the port is free, when no rule of the tab wants it any more (switched off,
/// changed to another port, removed, failed to start), when the tab stays down with no automatic
/// attempt left, or when the tab closes.
extension Session {
    /// Replaces the tab's rules (the saved server's were edited): new rules that start on connect
    /// start, removed ones close, changed ones restart with their new values. A changed rule keeps
    /// this tab's switch unless its «Start on connect» changed. Rules added with
    /// `addTemporaryForward` and missing from `rules` are removed.
    public func setForwardRules(_ rules: [PortForward]) {
        let old = Dictionary(forwards.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let kept = Set(rules.map(\.id))
        for status in forwards where !kept.contains(status.id) {
            retireForward(status.rule, releasingClaim: true)
        }
        var updated: [ForwardStatus] = []
        var changed: [UUID] = []
        for rule in rules where !updated.contains(where: { $0.id == rule.id }) {
            guard var status = old[rule.id] else {
                updated.append(ForwardStatus(rule: rule, isEnabled: rule.startOnConnect))
                changed.append(rule.id)
                continue
            }
            guard status.rule != rule else {
                updated.append(status)
                continue
            }
            retireForward(status.rule, releasingClaim: true)
            if status.rule.startOnConnect != rule.startOnConnect || status.state == .activeElsewhere {
                status.isEnabled = rule.startOnConnect
            }
            status.rule = rule
            status.state = .off
            updated.append(status)
            changed.append(rule.id)
        }
        forwards = updated
        for id in changed { launchForward(id) }
    }

    /// Switches a rule on or off in this tab only (the saved rule is unchanged). On: it starts
    /// now if the tab is connected, else when it connects. Off: its listener closes.
    public func setForward(_ id: UUID, enabled: Bool) {
        guard let index = forwards.firstIndex(where: { $0.id == id }) else { return }
        forwards[index].isEnabled = enabled
        if enabled {
            launchForward(id)
        } else {
            retireForward(forwards[index].rule, releasingClaim: true)
            forwards[index].state = .off
        }
    }

    /// Adds a rule to this tab only (quick connect: no saved server to keep it); it starts at once
    /// and lives as long as the tab.
    public func addTemporaryForward(_ rule: PortForward) {
        guard !forwards.contains(where: { $0.id == rule.id }) else { return }
        forwards.append(ForwardStatus(rule: rule, isEnabled: true))
        launchForward(rule.id)
    }

    // MARK: Lifecycle (called by Session)

    /// The tab is connected: switched-on rules start. A rule another tab held at the last start
    /// is tried again if it starts on connect.
    func startForwards() {
        for index in forwards.indices {
            if forwards[index].state == .activeElsewhere, forwards[index].rule.startOnConnect {
                forwards[index].isEnabled = true
            }
            launchForward(forwards[index].id)
        }
    }

    /// The connection goes: every listener closes (claims are kept for the restart).
    func stopForwards() {
        for status in forwards { retireForward(status.rule, releasingClaim: false) }
        for index in forwards.indices where forwards[index].state != .activeElsewhere {
            forwards[index].state = .off
        }
    }

    /// The tab stays down with no automatic attempt to come (the schedule ran out, automatic
    /// reconnects are off, signing in needs an answer, a manual attempt failed): once its
    /// listeners have closed, every port it claimed is released, so other tabs of the server may
    /// run them. Nothing is released if the tab is connecting or connected again by then; a later
    /// connect claims the ports anew.
    func releaseForwardClaims() {
        let closes = forwardCloses
        Task { [weak self] in
            await closes?.value
            guard let self, !self.isClosed, self.state != .connected, self.state != .connecting else { return }
            self.manager?.releaseForwardPorts(session: self.id)
        }
    }

    /// Another tab of this server released `port`: a rule shown as running there is now off here
    /// (the user may switch it on).
    func forwardPortReleased(_ port: Int) {
        for index in forwards.indices
        where forwards[index].state == .activeElsewhere && forwards[index].rule.localPort == port {
            forwards[index].state = .off
        }
    }

    // MARK: Listeners

    /// Starts rule `id` if it is switched on, not running and the tab is connected (SFTP only).
    private func launchForward(_ id: UUID) {
        guard let index = forwards.firstIndex(where: { $0.id == id }), forwards[index].isEnabled,
              runningForwards[id] == nil, !isClosed, state == .connected, let connection,
              server.proto.supportsTerminal, forwards[index].rule.isValid else { return }
        let rule = forwards[index].rule
        if let manager, !manager.claimForwardPort(rule.localPort, serverID: server.id, session: self.id) {
            forwards[index].state = .activeElsewhere
            forwards[index].isEnabled = false
            return
        }
        forwards[index].state = .starting
        let pendingCloses = forwardCloses
        let bind = Task { () -> Result<any ForwardListener, RemoteError> in
            await pendingCloses?.value
            do throws(RemoteError) {
                return .success(try await connection.startForwarding(
                    localPort: rule.localPort, host: rule.host, port: rule.port))
            } catch {
                return .failure(error)
            }
        }
        let running = RunningForward(rule: rule, bind: bind)
        runningForwards[id] = running
        Task { [weak self] in
            let result = await bind.value
            // Retired meanwhile: whoever retired it closes the listener.
            guard let self, self.runningForwards[id] === running else { return }
            switch result {
            case .success(let listener):
                self.setForwardState(id, .active(connections: 0))
                self.watch(listener, running, id: id)
            case .failure(let error):
                self.runningForwards[id] = nil
                self.settleForwardPort(rule.localPort)
                self.setForwardState(id, .failed(error.userMessage))
            }
        }
    }

    /// Follows the listener's connection count and refusals into the rule's state.
    private func watch(_ listener: any ForwardListener, _ running: RunningForward, id: UUID) {
        let connections = listener.connections, failures = listener.failures
        running.watchers.append(Task { [weak self] in
            for await count in connections {
                guard let self, self.runningForwards[id] === running else { return }
                if !running.refused { self.setForwardState(id, .active(connections: count)) }
            }
        })
        running.watchers.append(Task { [weak self] in
            for await failure in failures {
                guard let self, self.runningForwards[id] === running else { return }
                running.refused = true
                self.setForwardState(id, .failed(failure.userMessage))
            }
        })
    }

    /// Stops `rule`'s listener, if any: its close joins `forwardCloses`, which every later bind
    /// waits for. `releasingClaim`: the rule no longer wants the port (see `settleForwardPort`).
    private func retireForward(_ rule: PortForward, releasingClaim: Bool) {
        if let running = runningForwards.removeValue(forKey: rule.id) {
            for watcher in running.watchers { watcher.cancel() }
            let previous = forwardCloses, bind = running.bind
            forwardCloses = Task {
                await previous?.value
                if case .success(let listener) = await bind.value { await listener.close() }
            }
        }
        if releasingClaim { settleForwardPort(rule.localPort) }
    }

    /// Once the closes begun so far have finished (the port is free), releases the tab's claim on
    /// `port` unless a rule of the tab still wants it: one running or binding on it (a changed
    /// rule restarted on the same port), or, while the tab is not connected, one switched on
    /// that restarts with the connection. So other tabs hear of a port only once it is free, and
    /// never of one this tab takes straight back.
    private func settleForwardPort(_ port: Int) {
        let closes = forwardCloses
        Task { [weak self] in
            await closes?.value
            guard let self, !self.isClosed else { return }  // closing the tab releases everything
            let running = self.runningForwards.values.contains { $0.rule.localPort == port }
            let restarting = self.state != .connected && self.forwards.contains {
                $0.rule.localPort == port && $0.isEnabled && $0.state != .activeElsewhere
            }
            guard !running, !restarting else { return }
            self.manager?.releaseForwardPort(port, serverID: self.server.id, session: self.id)
        }
    }

    private func setForwardState(_ id: UUID, _ state: ForwardStatus.State) {
        guard let index = forwards.firstIndex(where: { $0.id == id }), forwards[index].state != state else { return }
        forwards[index].state = state
    }
}
