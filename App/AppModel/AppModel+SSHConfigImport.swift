import Foundation
import HostdeckCore

/// How an import from the OpenSSH config ended.
enum SSHConfigImportOutcome {
    case fileNotFound
    case imported(SSHConfigImportResult)
    case failed(String)

    /// One line for the settings tab and the alert: "2 added, 1 already in the list".
    /// Parts with a zero count are left out.
    var summary: String {
        switch self {
        case .fileNotFound:
            return String(localized: "~/.ssh/config not found.")
        case .failed(let message):
            return message
        case .imported(let result):
            var parts: [String] = []
            if !result.added.isEmpty { parts.append(String(localized: "\(result.added.count) added")) }
            if !result.existing.isEmpty { parts.append(String(localized: "\(result.existing.count) already in the list")) }
            if !result.skipped.isEmpty { parts.append(String(localized: "\(result.skipped.count) skipped")) }
            guard let first = parts.first else { return String(localized: "No servers found in ~/.ssh/config.") }
            let line = first.prefix(1).uppercased() + first.dropFirst() + parts.dropFirst().map { ", " + $0 }.joined()
            let skippedLines = result.skipped.compactMap { alias in
                result.skipReasons[alias].map { "\(alias): \($0.text)" }
            }
            return ([line] + skippedLines + [result.differentAgentNote].compactMap { $0 }).joined(separator: "\n")
        }
    }

    var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }
}

extension AppModel {
    /// Adds the hosts of `~/.ssh/config` to the server list as SFTP servers in the folder
    /// "SSH Config". Any attempt that is not a failure counts as the one-time import done.
    func importSSHConfig() -> SSHConfigImportOutcome {
        guard catalog != nil else { return .failed(Self.catalogLockedMessage) }
        let home = NSHomeDirectory()
        guard let entries = SSHConfigReader.entries(
            configPath: home + "/.ssh/config", home: home, localUser: NSUserName(), files: .live)
        else {
            preferences.sshConfigAutoImportDone = true
            return .fileNotFound
        }
        var result = SSHConfigImportResult(added: [], existing: [], skipped: [])
        let folderName = String(localized: "SSH Config")
        let agentSocket = preferences.sshAgent.socketPath(
            home: home, environment: ProcessInfo.processInfo.environment, launchctlSocket: Self.launchdAgentSocket)
        if let message = tryMutateCatalog({
            result = $0.importSSHConfig(entries, folderName: folderName, agentSocketPath: agentSocket)
        }) {
            return .failed(message)
        }
        preferences.sshConfigAutoImportDone = true
        return .imported(result)
    }

    /// The File menu's "Import from SSH Config…": the result goes into an alert.
    func importSSHConfigFromMenu() {
        let outcome = importSSHConfig()
        alert = AppAlert(
            title: outcome.isFailure ? String(localized: "Could not import servers") : String(localized: "SSH Config"),
            message: outcome.summary)
    }

    /// On the first launch with an empty server list: imports silently, once.
    func autoImportSSHConfigIfNeeded() {
        guard catalog != nil, !preferences.sshConfigAutoImportDone else { return }
        guard tree.allServers().isEmpty else {
            preferences.sshConfigAutoImportDone = true
            return
        }
        _ = importSSHConfig()
    }
}
