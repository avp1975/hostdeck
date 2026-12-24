import HostdeckCore
import SwiftUI

/// The toolbar indicator of the tab's transfers: a ring with the overall progress while
/// something runs (a turning one while the progress is not known), a mark for finished jobs the
/// user has not looked at yet. A click opens the list. Shown only when there is something to show
/// (`FileBrowserController.showsTransfers`).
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
                    ProgressView(value: progress(transfers))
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
        .accessibilityValue(progress(transfers).map { "\(Int(($0 * 100).rounded())) %" } ?? "")
        .popover(isPresented: $browser.isShowingTransfers, arrowEdge: .bottom) {
            TransfersList(transfers: transfers)
                .onAppear { browser.markTransfersSeen() }
                .onDisappear { browser.markTransfersSeen() }
        }
    }

    /// nil when nothing runs, or only jobs that cannot say how far they are.
    private func progress(_ transfers: TransferManager) -> Double? {
        transfers.jobs.contains { $0.isActive && !$0.isIndeterminate } ? transfers.overallProgress : nil
    }

    private func help(_ transfers: TransferManager) -> String {
        let active = transfers.activeCount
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
