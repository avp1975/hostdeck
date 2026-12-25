import HostdeckCore
import SwiftUI

/// The toolbar indicator of the tab's transfers: a ring with the overall progress while
/// something runs (a turning one when that is only copying or moving on the server) or waits for
/// the connection, a mark for finished jobs the user has not looked at yet. A click opens the
/// list. Shown only when there is something to show (`FileBrowserController.showsTransfers`).
struct TransfersButton: View {
    let browser: FileBrowserController

    var body: some View {
        @Bindable var browser = browser
        let transfers = browser.session.transfers
        Button { browser.isShowingTransfers.toggle() } label: {
            Label {
                Text("Transfers")
            } icon: {
                if transfers.activeCount > 0 {
                    ProgressView(value: transfers.overallProgress)
                        .progressViewStyle(.circular)
                        .controlSize(.small)
                } else if browser.hasUnseenFailure {
                    Image(systemName: "exclamationmark.circle")
                        .foregroundStyle(.red)
                } else {
                    Image(systemName: "checkmark.circle")
                }
            }
        }
        .help(help(transfers))
        .accessibilityValue(transfers.overallProgress.map { "\(Int(($0 * 100).rounded())) %" } ?? "")
        .popover(isPresented: $browser.isShowingTransfers, arrowEdge: .bottom) {
            TransfersList(transfers: transfers)
                .onAppear { browser.markTransfersSeen() }
                .onDisappear { browser.markTransfersSeen() }
        }
    }

    private func help(_ transfers: TransferManager) -> String {
        let active = transfers.activeCount
        // The ring stands still then: this says why.
        let waiting = transfers.jobs.count { $0.state == .waiting }
        if waiting > 0 { return String(localized: "Transfers waiting for the connection: \(waiting)") }
        return active > 0 ? String(localized: "Transfers: \(active) active") : String(localized: "Transfers")
    }
}

/// The popover: every job of the tab, newest first, and "Clear Finished".
struct TransfersList: View {
    let transfers: TransferManager

    var body: some View {
        let jobs = transfers.jobs.reversed()
        VStack(spacing: 0) {
            if jobs.isEmpty {
                Text("No transfers")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 60)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(jobs)) { job in
                            TransferRow(job: job)
                                .padding(.horizontal, 12)
                            Divider()
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(maxHeight: 420)
                .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Spacer()
                Button("Clear Finished") { transfers.clearFinished() }
                    .disabled(!transfers.jobs.contains { !$0.isActive })
            }
            .padding(10)
        }
        .frame(width: 380)
    }
}
