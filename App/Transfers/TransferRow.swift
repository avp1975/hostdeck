import HostdeckCore
import SwiftUI

/// Sizes, speeds and dates as the transfer UI writes them ("12.4 MB", "3.1 MB/s",
/// "Nov 3, 2026, 10:14 AM").
@MainActor enum TransferFormat {
    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = FileTableView.Style.locale
        formatter.setLocalizedDateFormatFromTemplate("d MMM y jj:mm")
        return formatter
    }()

    static func bytes(_ count: UInt64) -> String {
        FileTableView.Style.sizeText(Int64(clamping: count))
    }

    static func speed(_ bytesPerSecond: Double) -> String {
        String(localized: "\(bytes(UInt64(min(max(0, bytesPerSecond), Double(Int64.max)))))/s")
    }

    /// "3:42 PM", "Yesterday, 3:42 PM", "Nov 21, 3:42 PM".
    static func time(_ date: Date) -> String {
        TransferTimeText.text(for: date, now: Date(), locale: FileTableView.Style.locale)
    }

    static func date(_ date: Date) -> String {
        dateFormatter.string(from: date)
    }

    /// "12.4 MB of 50 MB · 3.1 MB/s · footer.php"; without the sizes while they are not known.
    static func progress(_ job: TransferJob) -> String {
        var parts: [String] = []
        if !job.isIndeterminate {
            parts.append(String(localized: "\(bytes(job.doneBytes)) of \(bytes(job.totalBytes))"))
        }
        if !job.isIndeterminate, job.bytesPerSecond > 0 { parts.append(speed(job.bytesPerSecond)) }
        if let name = job.currentName { parts.append(FileBrowserController.displayName(name)) }
        // All files are over there: now some are deleted.
        if job.isSync, job.isIndeterminate { parts.append(deleted(job)) }
        return parts.joined(separator: " · ")
    }

    /// "Deleted: 2", what a synchronization has deleted so far. The Mac keeps such files in the Trash.
    static func deleted(_ job: TransferJob) -> String {
        job.direction == .upload ? String(localized: "Deleted: \(job.deletedFiles)")
            : String(localized: "Moved to the Trash: \(job.deletedFiles)")
    }

    /// "Waiting for the connection · 1.9 GB of 3.1 GB"; without the sizes while they are not known.
    static func waiting(_ job: TransferJob) -> String {
        guard job.totalBytes > 0 else { return String(localized: "Waiting for the connection") }
        return String(localized: "Waiting for the connection · \(bytes(job.doneBytes)) of \(bytes(job.totalBytes))")
    }
}

extension Color {
    /// Orange for small text: 4.5:1 or more on any grey from white to #E0E0E0 in the light appearance, where the
    /// system's orange does not reach that, and from black to #505050 in the dark one.
    static let warningText = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 1, green: 0.702, blue: 0.251, alpha: 1)
            : NSColor(srgbRed: 0.561, green: 0.29, blue: 0, alpha: 1)
    })
}

private extension TransferDirection {
    var symbol: String {
        switch self {
        case .upload: "arrow.up.circle"
        case .download: "arrow.down.circle"
        case .copy: "doc.on.doc"
        case .move: "folder"
        }
    }

    var label: String {
        switch self {
        case .upload: String(localized: "Upload transfer")
        case .download: String(localized: "Download transfer")
        case .copy: String(localized: "Copy transfer")
        case .move: String(localized: "Move transfer")
        }
    }
}

private extension TransferJob {
    var symbol: String { isSync ? "arrow.triangle.2.circlepath" : direction.symbol }
    var label: String { isSync ? String(localized: "Synchronization") : direction.label }
}

/// One job in the transfer list: direction, title, progress with ✕ while it runs or waits for the
/// connection, and why a file started over; its outcome ("Done", "Cancelled", the error in red),
/// how many files a synchronization has deleted, then what did not go through ("Not transferred", red)
/// and what was left out by rule ("Skipped", grey: links to folders, special files). Downloads that did not replace
/// a file edited meanwhile are listed at any time.
struct TransferRow: View {
    let job: TransferJob

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: job.symbol)
                .font(.title2)
                .foregroundStyle(.secondary)
                .accessibilityLabel(job.label)
            VStack(alignment: .leading, spacing: 3) {
                Text(job.title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(job.title)
                if job.goesThroughMac {
                    Text("through this Mac")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if job.isActive {
                    progress
                } else {
                    outcome
                }
                if !job.savedAside.isEmpty {
                    EntryList(title: String(localized: "Saved under another name, as the file on this Mac has changed: \(job.savedAside.count)"),
                              entries: job.savedAside, isError: false)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if job.isActive {
                Button { job.cancel() } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Stop Transfer")
                .accessibilityLabel("Stop Transfer")
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var progress: some View {
        if job.state == .preparing {
            ProgressView()
                .progressViewStyle(.linear)
                .controlSize(.small)
            Text("Preparing… · started at \(TransferFormat.time(job.startedAt))")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if job.state == .waiting {
            // Never the bar that runs by itself: nothing moves now.
            ProgressView(value: fraction)
                .progressViewStyle(.linear)
                .controlSize(.small)
                .tint(.gray)
            Text(TransferFormat.waiting(job))
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(Color.warningText)
                .fixedSize(horizontal: false, vertical: true)
            startedAt
        } else {
            ProgressView(value: job.isIndeterminate ? nil : fraction)
                .progressViewStyle(.linear)
                .controlSize(.small)
            Text(TransferFormat.progress(job))
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            startedAt
        }
        if let notice = job.notice {
            Text(verbatim: notice)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var startedAt: some View {
        Text("Started at \(TransferFormat.time(job.startedAt))")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private enum Outcome { case cancelled, done, partial, failed }

    /// The outcome line, with " · 15:42" once the job is over. One catalog phrase per case.
    private func finishedText(_ outcome: Outcome) -> String {
        guard let finishedAt = job.finishedAt else {
            switch outcome {
            case .cancelled: return String(localized: "Cancelled")
            case .done: return String(localized: "Done")
            case .partial: return String(localized: "Partly done")
            case .failed: return String(localized: "Failed")
            }
        }
        let time = TransferFormat.time(finishedAt)
        switch outcome {
        case .cancelled: return String(localized: "Cancelled · \(time)")
        case .done: return String(localized: "Done · \(time)")
        case .partial: return String(localized: "Partly done · \(time)")
        case .failed: return String(localized: "Failed · \(time)")
        }
    }

    @ViewBuilder
    private var outcome: some View {
        switch job.state {
        case .failed(let message):
            Text(verbatim: job.finishedAt.map { "\(message) · \(TransferFormat.time($0))" } ?? message)
                .font(.caption)
                .foregroundStyle(.red)
        case .cancelled:
            Text(finishedText(.cancelled))
                .font(.caption)
                .foregroundStyle(.secondary)
        default:
            switch job.verdict {
            case .done:
                Text(finishedText(.done))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .partial:
                Text(finishedText(.partial))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .failed:
                Text(finishedText(.failed))
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        if job.deletedFiles > 0 {
            Text(TransferFormat.deleted(job))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        let errors = job.errors, skipped = job.skipped
        if !errors.isEmpty {
            EntryList(title: String(localized: "Not transferred: \(errors.count)"), entries: errors, isError: true)
        }
        if !skipped.isEmpty {
            EntryList(title: String(localized: "Skipped: \(skipped.count)"), entries: skipped, isError: false)
        }
    }

    private var fraction: Double {
        guard job.totalBytes > 0 else { return 0 }
        return min(1, Double(job.doneBytes) / Double(job.totalBytes))
    }
}

/// A collapsed list of job entries ("path — message"), at most `limit` lines, then "and N more".
private struct EntryList: View {
    let title: String
    let entries: [(name: String, message: String)]
    let isError: Bool
    @State private var isExpanded = false

    static let limit = 200

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(entries.prefix(Self.limit).enumerated()), id: \.offset) { _, entry in
                    Text("\(FileBrowserController.displayName(entry.name)) — \(entry.message)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if entries.count > Self.limit {
                    Text("and \(entries.count - Self.limit) more")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text(title)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(isError ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
        }
    }
}
