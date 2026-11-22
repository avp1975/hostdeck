import Foundation

/// One-time copy of the app's data from its former name (Harbor) to Hostdeck:
/// the three data files and the Keychain secrets. Never deletes or overwrites,
/// never logs secrets or file contents. `servers.json` is copied only when it decodes as
/// the server tree (another app named Harbor may own that folder); the certificate and
/// known-hosts files are copied as they are, their formats are not validated here.
public enum LegacyHarborMigration {
    public static let doneKey = "migration.harborDone"
    static let fileNames = ["servers.json", "trusted_certificates.json", "known_hosts"]

    public struct Report: Equatable {
        public var copiedFiles: [String] = []
        public var copiedSecrets = 0
        public var skippedSecrets = 0
    }

    private static func decodesAsServerTree(_ url: URL) -> Bool {
        (try? ServerStore(fileURL: url).load()) != nil
    }

    @discardableResult
    public static func run(
        oldDirectory: URL, newDirectory: URL,
        oldSecrets: any RawSecretStore, newSecrets: any RawSecretStore,
        defaults: UserDefaults
    ) -> Report {
        var report = Report()
        guard !defaults.bool(forKey: doneKey) else { return report }
        var secretsEnumerated = false
        defer { if secretsEnumerated { defaults.set(true, forKey: doneKey) } }

        let fm = FileManager.default
        for name in fileNames {
            let source = oldDirectory.appendingPathComponent(name)
            let target = newDirectory.appendingPathComponent(name)
            guard fm.fileExists(atPath: source.path), !fm.fileExists(atPath: target.path) else { continue }
            if name == "servers.json", !decodesAsServerTree(source) { continue }
            do {
                try fm.createDirectory(at: newDirectory, withIntermediateDirectories: true)
                try fm.copyItem(at: source, to: target)
                if let mode = try fm.attributesOfItem(atPath: source.path)[.posixPermissions] {
                    try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: target.path)
                }
                report.copiedFiles.append(name)
            } catch {
                try? fm.removeItem(at: target)
            }
        }

        // If either store cannot be listed (e.g. locked Keychain), write nothing and
        // leave the flag unset so the next launch retries.
        guard let oldAccounts = try? oldSecrets.accounts(),
            let existingAccounts = try? newSecrets.accounts()
        else { return report }
        secretsEnumerated = true
        let existing = Set(existingAccounts)
        for account in oldAccounts where !existing.contains(account) {
            do {
                guard let value = try oldSecrets.secret(account: account) else {
                    report.skippedSecrets += 1
                    continue
                }
                try newSecrets.setSecret(value, account: account)
                report.copiedSecrets += 1
            } catch {
                report.skippedSecrets += 1
            }
        }
        return report
    }
}
