import AppKit
import HostdeckCore
import HostdeckTerminal
import SwiftUI

/// The strip over a terminal's output: what it is (icon and title), why it cannot be typed
/// into (status), and the maximize and hide buttons. Its free area is a handle: dragging it
/// moves the divider above the panel.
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
            if let text = status.text {
                Text(text)
                    .foregroundStyle(.secondary)
            }
            // The free area: the drag handle, with the vertical resize cursor (not while
            // maximized: there is nothing to resize then).
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .pointerStyle(session.terminalMaximized ? nil : .rowResize)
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
}
