import AppKit
import HostdeckCore
import SwiftUI

/// The toolbar indicator of an SFTP tab's port forwards: "⇄ N", N being the rules listening
/// now. A click opens the list. Shown only while the tab has rules or the list is open
/// (`FileBrowserController.showsForwards`); the first rule is added from the menu's
/// "Port Forwarding…" or the server's form.
struct ForwardsIndicator: View {
    let browser: FileBrowserController
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var browser = browser
        let session = browser.session
        let active = session.forwards.filter(\.state.isActive).count
        Button { browser.isShowingForwards.toggle() } label: {
            HStack(spacing: 3) {
                Image(systemName: "arrow.left.arrow.right")
                if !session.forwards.isEmpty {
                    Text(verbatim: "\(active)")
                        .monospacedDigit()
                }
            }
        }
        .help("Port Forwarding")
        .accessibilityLabel(Text("Port Forwarding"))
        .accessibilityValue(session.forwards.isEmpty ? Text(verbatim: "") : Text(verbatim: "\(active)"))
        .popover(isPresented: $browser.isShowingForwards, arrowEdge: .bottom) {
            ForwardsList(session: session)
                .environment(model)
                // Closed by switching tabs: it does not come back by itself later.
                .onDisappear { browser.isShowingForwards = false }
        }
        .onAppear { browser.forwardsIndicatorAppeared() }
    }
}

/// The popover: every rule of the tab with its state, its switch for this tab and "Copy
/// Address"; "Add Forward…" below.
struct ForwardsList: View {
    let session: Session
    @Environment(AppModel.self) private var model
    /// The rule being added, while "Add Forward…" is open.
    @State private var adding: ForwardDraft?
    /// Why the added rule could not be saved into the server.
    @State private var saveError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Port Forwarding — \(session.server.displayName)")
                .font(.headline)
                .lineLimit(1)
                .padding([.horizontal, .top], 12)
                .padding(.bottom, 8)
            Divider()
            if session.forwards.isEmpty {
                Text("No forwards")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 44)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(session.forwards) { status in
                            ForwardRow(session: session, status: status)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                        }
                    }
                    .padding(.vertical, 4)
                }
                // As tall as the rules, up to the height where it starts to scroll.
                .frame(maxHeight: 360)
                .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            if adding != nil {
                addForm
                    .padding(12)
            } else {
                Button("Add Forward…") {
                    saveError = nil
                    adding = ForwardDraft()
                }
                .buttonStyle(.borderless)
                .padding(12)
            }
        }
        .frame(width: 400)
    }

    private var savesRule: Bool { model.savesForwards(of: session) }

    @ViewBuilder
    private var addForm: some View {
        if let draft = Binding($adding) {
            let problem = addProblem(draft.wrappedValue)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    TextField("Local port", text: draft.localPort, prompt: Text("Local port"))
                        .frame(width: 84)
                    Image(systemName: "arrow.right")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField("Host", text: draft.host, prompt: Text(verbatim: "localhost"))
                    Text(verbatim: ":")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField("Port", text: draft.port, prompt: Text("Port"))
                        .frame(width: 64)
                }
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                // "Start on connect" is kept with a rule saved into the server; one the tab keeps
                // to itself simply starts now.
                if savesRule {
                    Toggle("Start on connect", isOn: draft.startOnConnect)
                        .toggleStyle(.checkbox)
                }
                // A rule still being typed (a port empty) is not called wrong yet.
                if let message = saveError ?? (draft.wrappedValue.hasBothPorts ? problem : nil) {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                } else if !savesRule {
                    Text("This forward lasts until the tab closes and is not saved into the server.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Spacer()
                    Button("Cancel") { adding = nil }
                        .keyboardShortcut(.cancelAction)
                    Button("Add") { add(draft.wrappedValue) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(problem != nil)
                }
            }
        }
    }

    /// What keeps `draft` from being added: an invalid rule, or a local port another rule of the
    /// tab already has.
    private func addProblem(_ draft: ForwardDraft) -> String? {
        ForwardDraft.problem(session.forwards.map { Optional($0.rule) } + [draft.rule])
    }

    private func add(_ draft: ForwardDraft) {
        guard addProblem(draft) == nil, let rule = draft.rule else { return }
        if let message = model.addForward(rule, in: session) {
            saveError = message
        } else {
            adding = nil
        }
    }
}

/// One rule: state symbol, `local → host:port`, state text, "Copy Address" and the switch.
private struct ForwardRow: View {
    let session: Session
    let status: ForwardStatus

    var body: some View {
        HStack(spacing: 8) {
            symbol
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: status.rule.summary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(status.state.text)
                    .font(.caption)
                    .foregroundStyle(status.state.isFailure ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(status.rule.localAddress, forType: .string)
            } label: {
                Label("Copy Address", systemImage: "doc.on.doc")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .help(String(localized: "Copy \(status.rule.localAddress)"))
            Toggle(isOn: Binding(
                get: { status.isEnabled },
                set: { session.setForward(status.id, enabled: $0) })
            ) {
                Text(verbatim: status.rule.summary)
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .labelsHidden()
        }
    }

    @ViewBuilder
    private var symbol: some View {
        switch status.state {
        case .active:
            Image(systemName: "circle.fill")
                .foregroundStyle(.green)
                .imageScale(.small)
        case .starting:
            ProgressView()
                .controlSize(.mini)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
        case .off, .activeElsewhere:
            Image(systemName: "circle")
                .foregroundStyle(.secondary)
                .imageScale(.small)
        }
    }
}

private extension PortForward {
    /// `13306 → localhost:3306`; an IPv6 host in brackets.
    var summary: String {
        "\(localPort) → \(host.contains(":") ? "[\(host)]" : host):\(port)"
    }

    /// Where the rule listens on this Mac.
    var localAddress: String { "127.0.0.1:\(localPort)" }
}

extension ForwardStatus.State {
    var isActive: Bool {
        if case .active = self { return true }
        return false
    }

    var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }

    /// What the list shows under the rule.
    var text: String {
        switch self {
        case .active(let connections):
            connections == 0 ? String(localized: "Idle") : String(localized: "\(connections) connections")
        case .starting: String(localized: "Starting…")
        case .off: String(localized: "Off")
        case .failed(let message): message
        case .activeElsewhere: String(localized: "Active in another tab")
        }
    }
}
