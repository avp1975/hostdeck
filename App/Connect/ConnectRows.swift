import HostdeckCore
import SwiftUI

/// Row views of the connect list.

struct ServerRow: View {
    let server: Server

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "server.rack")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(server.displayName)
                Text("\(server.proto.displayName) · \(server.address)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct FolderRow: View {
    let folder: Folder

    var body: some View {
        Label(folder.name, systemImage: "folder")
    }
}

/// A search result with its folder path in grey ("Clients ▸ Shop").
struct SearchHitRow: View {
    let hit: SearchHit

    var body: some View {
        HStack {
            ServerRow(server: hit.server)
            Spacer(minLength: 8)
            if !hit.path.isEmpty {
                Text(hit.path.joined(separator: " ▸ "))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

/// "Connect to user@host:port (FTPS)": a server that is not saved. The password is never shown.
struct QuickConnectRow: View {
    let user: String
    let address: ServerAddress

    var body: some View {
        let proto = address.proto ?? .sftp
        let host = address.host.contains(":") ? "[\(address.host)]" : address.host
        Label(
            "Connect to \(user)@\(host):\(String(address.port ?? proto.defaultPort)) (\(proto.displayName))",
            systemImage: "arrow.right.circle")
    }
}

/// An address with a scheme but no user (`ftp://host`): quick connect needs one.
struct QuickConnectNeedsUserRow: View {
    var body: some View {
        Label("Specify a user: user@host", systemImage: "person.crop.circle.badge.questionmark")
            .foregroundStyle(.secondary)
    }
}
