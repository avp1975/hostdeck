import Foundation
import HostdeckCore

/// An alert shown over the main window.
struct AppAlert: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

/// Text for errors from catalog and Keychain operations. None of these errors
/// carry secret material.
enum UserFacing {
    static func message(_ error: any Error) -> String {
        switch error {
        case let error as RemoteError:
            error.userMessage
        case let error as ServerTreeError:
            switch error {
            case .moveIntoOwnDescendant: String(localized: "A folder cannot be moved into itself or into one of its subfolders.")
            case .notFound: String(localized: "The server or folder was not found — it may already be deleted.")
            }
        case let error as CredentialStoreError:
            String(localized: "Keychain error (code \(error.status)).")
        default:
            error.localizedDescription
        }
    }
}

extension Server {
    /// The name, or `user@host` for an unnamed server.
    var displayName: String { name.isEmpty ? "\(user)@\(host)" : name }

    /// `user@host`, with `:port` only when it is not the protocol's default.
    var address: String { port == proto.defaultPort ? "\(user)@\(host)" : "\(user)@\(host):\(port)" }
}
