import AppKit
import HostdeckCore
import HostdeckTerminal
import SwiftUI

/// One tab's files with the terminal panel under them, in a split the user can
/// drag. The panel's height is remembered per saved server (`TerminalHeightStore`; 220 pt
/// until the first change) and kept when the window is resized; ⇧⌘↩ gives the terminal the whole tab.
///
/// The files stay in the view tree in every state (hidden panel, maximized terminal), so the
/// table, its toolbar and its delete dialog are never rebuilt by a terminal command. A hidden
/// panel is a collapsed pane holding nothing; the terminal view itself lives in its
/// `TerminalController` and survives hiding and tab switches.
struct TerminalSplitView: View {
    let session: Session
    @Environment(AppModel.self) private var model
    @State private var divider = DividerHandle()
    /// The pane's height when the current header drag began.
    @State private var dragStartHeight: Double?

    /// The remembered height: read when the split appears, written on every change.
    private var terminalHeight: Binding<Double> {
        // Only saved servers have their own height; a quick-connect id is new every time.
        let id = model.catalog?.tree.server(session.server.id) != nil ? session.server.id : nil
        let store = TerminalHeightStore(minimum: Double(Self.minPaneHeight))
        return Binding(get: { store.height(for: id) }, set: { store.save($0, for: id) })
    }

    static let minFilesHeight: CGFloat = 120 + PathBar.height
    static let minTerminalHeight: CGFloat = 80
    /// The least the terminal pane can be: the header, its divider line and the output.
    /// The remembered `terminalHeight` is a pane height, so it is never below this.
    static let minPaneHeight: CGFloat = TerminalHeader.height + 1 + minTerminalHeight

    var body: some View {
        // An FTP tab never shows the panel (`ServerProtocol.supportsTerminal`).
        let visible = session.terminalVisible && session.server.proto.supportsTerminal
        let maximized = visible && session.terminalMaximized
        VSplitView {
            FileBrowserView(session: session)
                .frame(
                    minHeight: maximized ? 0 : Self.minFilesHeight,
                    maxHeight: maximized ? 0 : .infinity)
                .accessibilityHidden(maximized)
                .background(SplitDividerControl(
                    visible: visible, maximized: maximized, height: terminalHeight, handle: divider))
            Group {
                if visible {
                    let controller = model.terminal(for: session)
                    VStack(spacing: 0) {
                        TerminalHeader(
                            session: session, controller: controller,
                            onDrag: { translation in
                                guard !maximized else { return }
                                // From the height the pane has now, so a remembered height that
                                // did not fit leaves no dead zone.
                                let start = dragStartHeight ?? divider.currentHeight() ?? terminalHeight.wrappedValue
                                dragStartHeight = start
                                divider.setHeight(start - Double(translation))
                            },
                            onDragEnd: { dragStartHeight = nil })
                        Divider()
                        TerminalPanel(session: session, controller: controller)
                            .frame(minHeight: Self.minTerminalHeight, maxHeight: .infinity)
                    }
                } else {
                    Color.clear.frame(height: 0)
                }
            }
        }
    }
}

/// How the terminal header moves the divider: the coordinator of `SplitDividerControl`
/// registers itself here, so a header drag and a divider drag share one remembered height.
@MainActor final class DividerHandle {
    fileprivate var move: ((Double) -> Void)?
    fileprivate var current: (() -> Double?)?

    /// The terminal pane's height as shown now (nil while it is not in the split).
    func currentHeight() -> Double? { current?() }

    /// Puts the divider where the terminal pane gets `height` points (kept within the minimums).
    func setHeight(_ height: Double) { move?(height) }
}

/// Drives the `NSSplitView` behind the enclosing `VSplitView`, which SwiftUI gives no API for:
/// it collapses the empty pane while the panel is hidden, puts the divider at the remembered
/// height, records the height when the user drags the divider, and restores it after a
/// window resize (SwiftUI's split would otherwise share the change between both panes).
private struct SplitDividerControl: NSViewRepresentable {
    let visible: Bool
    let maximized: Bool
    @Binding var height: Double
    let handle: DividerHandle

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        let coordinator = context.coordinator
        view.onWindowChange = { [weak coordinator, weak view] in coordinator?.attach(near: view) }
        return view
    }

    func updateNSView(_ view: ProbeView, context: Context) {
        let coordinator = context.coordinator
        let binding = $height
        coordinator.storeHeight = { binding.wrappedValue = $0 }
        coordinator.storedHeight = max(height, Double(TerminalSplitView.minPaneHeight))
        handle.move = { [weak coordinator] in coordinator?.move(toHeight: $0) }
        handle.current = { [weak coordinator] in coordinator?.paneHeight }
        coordinator.update(visible: visible, maximized: maximized)
        if coordinator.split == nil, view.window != nil {
            DispatchQueue.main.async { [weak coordinator, weak view] in coordinator?.attach(near: view) }
        }
    }

    static func dismantleNSView(_ view: ProbeView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class ProbeView: NSView {
        var onWindowChange: (() -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            // The pane may still be on its way into the split view.
            DispatchQueue.main.async { [weak self] in self?.onWindowChange?() }
        }
    }

    @MainActor final class Coordinator: NSObject {
        private(set) weak var split: NSSplitView?
        var storedHeight = 220.0
        var storeHeight: ((Double) -> Void)?
        private var visible = false
        private var maximized = false
        private var applying = false
        /// True from showing the panel until its first placement has settled: the layout
        /// passes of the pane coming back are not the user's doing and never change the height.
        private var settling = false
        /// The pane currently faded out, so it is restored even if the split's subviews change.
        private weak var fadedPane: NSView?
        private var observer: NSObjectProtocol?

        /// The nearest horizontal-divider split view above `view` (the sidebar's split is vertical).
        func attach(near view: NSView?) {
            var current = view?.superview
            while let candidate = current, (candidate as? NSSplitView)?.isVertical != false {
                current = candidate.superview
            }
            guard let found = current as? NSSplitView, found !== split else { return }
            detach()
            split = found
            observer = NotificationCenter.default.addObserver(
                forName: NSSplitView.didResizeSubviewsNotification, object: found, queue: .main
            ) { [weak self] note in
                // A divider drag: the divider index is given and the mouse button is down. Layout
                // passes (a pane appearing or collapsing) must never overwrite the remembered height.
                let byUser = note.userInfo?["NSSplitViewDividerIndex"] != nil
                    && NSEvent.pressedMouseButtons & 1 != 0
                MainActor.assumeIsolated { self?.subviewsResized(byUser: byUser) }
            }
            apply()
        }

        func detach() {
            restoreFadedPane()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            split = nil
        }

        func update(visible: Bool, maximized: Bool) {
            guard visible != self.visible || maximized != self.maximized else { return }
            self.visible = visible
            self.maximized = maximized
            settling = visible && !maximized
            if settling {
                // The pane must not be seen at the size SwiftUI's layout gives it first: keep it
                // transparent until the divider is where it belongs, and place it right now, in
                // the same pass, as far as the new contents allow.
                fadedPane = terminalPane
                fadedPane?.alphaValue = 0
                apply()
            } else {
                restoreFadedPane()
            }
            // Again after SwiftUI has put the new pane contents and sizes in place; this one
            // always shows the pane.
            DispatchQueue.main.async { [weak self] in
                self?.apply()
                self?.restoreFadedPane()
            }
        }

        /// The terminal pane's height as laid out now.
        var paneHeight: Double? {
            guard visible, !maximized, let pane = terminalPane else { return nil }
            return Double(pane.frame.height)
        }

        private func restoreFadedPane() {
            fadedPane?.alphaValue = 1
            terminalPane?.alphaValue = 1
            fadedPane = nil
        }

        private var terminalPane: NSView? {
            guard let panes = split?.arrangedSubviews, panes.count == 2 else { return nil }
            return panes[1]
        }

        private func apply() {
            guard let split, split.arrangedSubviews.count == 2 else { return }
            applying = true
            defer { applying = false }
            if let item = (split.delegate as? NSSplitViewController)?.splitViewItems.last,
               item.isCollapsed == visible {
                item.isCollapsed = !visible
            }
            // Maximized: SwiftUI sizes the files pane to zero by itself.
            guard visible, !maximized else { return }
            split.layoutSubtreeIfNeeded()
            let position = split.bounds.height - split.dividerThickness - CGFloat(storedHeight)
            split.setPosition(max(position, 0), ofDividerAt: 0)
            if settling {
                // Layout passes caused by this placement are delivered before the next turn.
                DispatchQueue.main.async { [weak self] in self?.settling = false }
            }
        }

        /// The remembered height, as far as the split has room for it.
        private func expectedHeight(in split: NSSplitView) -> Double {
            let room = Double(split.bounds.height - split.dividerThickness - TerminalSplitView.minFilesHeight)
            return min(storedHeight, max(room, Double(TerminalSplitView.minPaneHeight)))
        }

        /// A drag of the terminal header: the same effect as dragging the divider.
        func move(toHeight requested: Double) {
            guard visible, !maximized, let split, split.arrangedSubviews.count == 2 else { return }
            let room = split.bounds.height - split.dividerThickness - TerminalSplitView.minFilesHeight
            let least = Double(TerminalSplitView.minPaneHeight)
            let height = min(max(requested, least), max(Double(room), least)).rounded()
            applying = true
            split.setPosition(max(split.bounds.height - split.dividerThickness - CGFloat(height), 0), ofDividerAt: 0)
            applying = false
            storedHeight = height
            storeHeight?(height)
        }

        private func subviewsResized(byUser: Bool) {
            guard !applying, visible, !maximized, let split, let pane = terminalPane else { return }
            if settling {
                // The pane came back at a size of the layout's choosing: put it at the remembered one.
                if abs(Double(pane.frame.height) - expectedHeight(in: split)) > 1 {
                    DispatchQueue.main.async { [weak self] in self?.apply() }
                }
            } else if byUser {
                let height = Double(pane.frame.height.rounded())
                guard height >= Double(TerminalSplitView.minPaneHeight) else { return }
                storedHeight = height
                storeHeight?(height)
            } else if abs(Double(pane.frame.height) - expectedHeight(in: split)) > 1 {
                // A layout pass (the window was resized, the files changed) moved the divider
                // without the user: the files take the change, the terminal keeps its height.
                DispatchQueue.main.async { [weak self] in self?.apply() }
            }
        }
    }
}
