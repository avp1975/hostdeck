/// A password typed into a quick-connect address (`ftp://user:secret@host`): taken out of the
/// field's text at once and kept only in memory, for connecting to this user and host. Its
/// descriptions and mirror never show the password.
public struct QuickConnectPassword {
    private struct Kept {
        let value: String
        let user: String?
        let host: String?
    }

    private var kept: Kept?

    public init() {}

    /// Every edit of the field: returns the text without a password in it, and remembers the
    /// password with the user and host it was typed for. Text without one is returned unchanged.
    public mutating func sanitize(_ text: String) -> String {
        guard let withoutPassword = ServerAddress.removingPassword(from: text) else { return text }
        let address = ServerAddress.parse(text)
        // An empty one (`user:@host`, a `:` typed by hand) is no password.
        kept = address?.password.flatMap {
            $0.isEmpty ? nil : Kept(value: $0, user: address?.user, host: address?.host)
        }
        return withoutPassword
    }

    /// Forgets the password as soon as the query names another user or host (or none).
    public mutating func dropIfTargetChanged(query: String) {
        guard let kept else { return }
        let address = ServerAddress.parse(query)
        if address?.user != kept.user || address?.host != kept.host { self.kept = nil }
    }

    /// The password for connecting to `address`, when it was typed for the same user and host;
    /// it is forgotten once taken.
    public mutating func take(for address: ServerAddress) -> String? {
        guard let kept, kept.user == address.user, kept.host == address.host else { return nil }
        self.kept = nil
        return kept.value
    }
}

extension QuickConnectPassword: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { kept == nil ? "QuickConnectPassword(none)" : "QuickConnectPassword(kept)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}
