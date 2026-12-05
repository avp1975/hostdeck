import HostdeckSSH
import SwiftUI

/// The "Key" row of the server form for agent sign-in: the agent's first key, a key saved earlier
/// that the agent no longer holds, and the keys the agent lists now.
struct AgentKeyPicker: View {
    @Binding var selection: Data?
    let keys: [SSHAgentKey]

    var body: some View {
        Picker("Key", selection: $selection) {
            Text("First key in the agent").tag(Data?.none)
            if let saved = selection, !keys.contains(where: { $0.blob == saved }) {
                let fingerprint = SSHAgentKey(blob: saved, comment: "").fingerprint
                Text("\(Self.shortened(fingerprint)) (not in the agent)")
                    .help(fingerprint)
                    .tag(Optional(saved))
            }
            ForEach(keys, id: \.blob) { key in
                Text(key.displayName).help(key.fingerprint).tag(Optional(key.blob))
            }
        }
    }

    /// `SHA256:` and the first 12 characters of the digest: the whole 50 characters do not fit the row.
    static func shortened(_ fingerprint: String) -> String {
        guard fingerprint.count > 24 else { return fingerprint }
        return String(fingerprint.prefix(19)) + "…"
    }
}
