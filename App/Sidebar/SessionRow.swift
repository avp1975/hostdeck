import HostdeckCore
import SwiftUI

/// A tab in the sidebar: status, name, "FTP"/"FTPS" for those tabs (SFTP has no mark), transfer
/// progress ("⬆ 42%") while jobs run, ✕ on hover.
struct SessionRow: View {
    let session: Session
    @Environment(AppModel.self) private var model
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            SessionStatusIcon(state: session.state)
            Text(session.server.displayName)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            if session.server.proto != .sftp {
                Text(session.server.proto.displayName)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if let progress = transferProgress {
                Text(progress)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .help("Transfers in progress")
            }
            if hovering {
                Button {
                    model.close(session.id)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Close Connection")
                .accessibilityLabel("Close Connection")
            }
        }
        .onHover { hovering = $0 }
        .help(session.server.address)
        .contextMenu {
            if session.state == .disconnected || isFailed {
                Button("Reconnect") { model.reconnect(session) }
                Divider()
            }
            Button("Close Connection") { model.close(session.id) }
        }
    }

    /// "⬆ 42%" / "⬇ 42%" over the active jobs of that direction; with both, the direction with
    /// more bytes still to go. nil when nothing runs (copies and moves on the server do not count).
    private var transferProgress: String? {
        let active = session.transfers.jobs.filter { $0.isActive && ($0.direction == .upload || $0.direction == .download) }
        guard !active.isEmpty else { return nil }
        func totals(_ direction: TransferDirection) -> (done: UInt64, total: UInt64) {
            active.filter { $0.direction == direction }.reduce((UInt64(0), UInt64(0))) { sum, job in
                (sum.0 + job.doneBytes, sum.1 + job.totalBytes)
            }
        }
        let up = totals(.upload), down = totals(.download)
        let upHas = active.contains { $0.direction == .upload }
        let downHas = active.contains { $0.direction == .download }
        func left(_ sums: (done: UInt64, total: UInt64)) -> UInt64 { sums.total > sums.done ? sums.total - sums.done : 0 }
        let upload = upHas && (!downHas || left(up) >= left(down))
        let (done, total) = upload ? up : down
        let percent = total > 0 ? Int((Double(done) / Double(total) * 100).rounded(.down)) : 0
        return "\(upload ? "⬆" : "⬇") \(min(percent, 100))%"
    }

    private var isFailed: Bool {
        if case .failed = session.state { true } else { false }
    }
}
