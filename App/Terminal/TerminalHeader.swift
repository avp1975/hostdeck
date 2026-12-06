import AppKit
import HostdeckCore
import HostdeckTerminal
import SwiftUI

/// The strip over a terminal's output: what it is (icon and title), the shell's folder or why it
/// cannot be typed into (status), and the Snippets, "Show in Files", maximize and hide buttons. Its free area is a
/// handle: dragging it moves the divider above the panel.
struct TerminalHeader: View {
    let session: Session
    let controller: TerminalController
    /// Height of the strip, in points.
    static let height: CGFloat = 26
    /// Called with the vertical drag translation (negative: up) since the drag began.
    let onDrag: (CGFloat) -> Void
    let onDragEnd: () -> Void
    @Environment(AppModel.self) private var model

    var body: some View {
        let focused = session.terminalFocused
        let status = TerminalStatus(session: session, hasOpened: controller.hasOpened)
        HStack(spacing: 6) {
            Image(systemName: "apple.terminal")
                .accessibilityHidden(true)
            Text("Terminal")
                .fontWeight(.medium)
                .fixedSize()
            if let folder = session.terminalFolder {
                // Shortened only as far as the strip needs (before the drag area shrinks).
                Text(verbatim: folder)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
                    .help(folder)
            }
            if let text = status.text {
                Text(text)
                    .foregroundStyle(.secondary)
            }
            // The free area: the drag handle, with the vertical resize cursor (not while
            // maximized: there is nothing to resize then).
            Color.clear
                .frame(minWidth: 24, maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .pointerStyle(session.terminalMaximized ? nil : .rowResize)
            snippetsButton(focused: focused)
            Button {
                model.showTerminalFolderInFiles(session)
            } label: {
                // The strip's colour is set for all its parts, so the disabled look is explicit.
                Image(systemName: "folder")
                    .foregroundStyle(session.terminalFolder == nil ? AnyShapeStyle(.tertiary)
                        : focused ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            }
            .disabled(session.terminalFolder == nil)
            .help(session.terminalFolderUnavailableReason ?? String(localized: "Show in Files"))
            .accessibilityLabel(Text("Show in Files"))
            Button {
                model.toggleTerminalMaximized()
            } label: {
                Image(systemName: session.terminalMaximized
                    ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
            }
            .help(session.terminalMaximized
                ? String(localized: "Restore Terminal (⇧⌘↩)") : String(localized: "Maximize Terminal (⇧⌘↩)"))
            .accessibilityLabel(session.terminalMaximized
                ? Text("Restore Terminal") : Text("Maximize Terminal"))
            Button {
                model.toggleTerminal()
            } label: {
                Image(systemName: "chevron.down")
            }
            .help(String(localized: "Hide Terminal (⌃`)"))
            .accessibilityLabel(Text("Hide Terminal"))
        }
        .buttonStyle(.borderless)
        .foregroundStyle(focused ? .primary : .secondary)
        .padding(.horizontal, 8)
        .frame(height: Self.height)
        .background(focused ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.quinary))
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .onChanged { onDrag($0.translation.height) }
                .onEnded { _ in onDragEnd() })
        .accessibilityElement(children: .contain)
    }

    /// Opens the snippet list (`SnippetPicker`) under the header.
    private func snippetsButton(focused: Bool) -> some View {
        let connected = session.state == .connected
        let shown = Binding(
            get: { model.snippetPickerSessionID == session.id },
            set: { if !$0, model.snippetPickerSessionID == session.id { model.snippetPickerSessionID = nil } })
        return Button {
            model.toggleSnippetPicker(session)
        } label: {
            // The strip's colour is set for all its parts, so the disabled look is explicit.
            Image(systemName: "text.insert")
                .foregroundStyle(!connected ? AnyShapeStyle(.tertiary)
                    : focused ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
        }
        .disabled(!connected)
        .help(String(localized: "Snippets (⌥⌘S)"))
        .accessibilityLabel(Text("Snippets"))
        .popover(isPresented: shown, arrowEdge: .bottom) {
            SnippetPicker(session: session)
                .environment(model)
        }
        // Hidden panel or another tab shown: the list does not come back by itself later.
        .onDisappear { if model.snippetPickerSessionID == session.id { model.snippetPickerSessionID = nil } }
    }
}
