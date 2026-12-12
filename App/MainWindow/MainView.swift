import AppKit
import SwiftUI

/// The window: the "Connections" sidebar and the selected session or the connect screen, and the
/// search palette (⌘K) over them.
struct MainView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Read once: changing `ideal` while the window is open would fight the user's drag.
    @State private var sidebarWidth = SidebarWidth.stored
    /// The prompt whose sheet actually appeared. A stray `nil` from SwiftUI (after a local sheet
    /// closed, or after `answer` already advanced to the next prompt) must not cancel a prompt
    /// the user has not seen.
    @State private var shownPromptID: UUID?

    var body: some View {
        @Bindable var model = model
        NavigationSplitView(columnVisibility: $model.columnVisibility) {
            ConnectionsSidebar()
                .navigationSplitViewColumnWidth(min: SidebarWidth.min, ideal: sidebarWidth, max: SidebarWidth.max)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.width }, action: SidebarWidth.store)
        } detail: {
            if let session = model.shownSession {
                SessionView(session: session)
                    .id(session.id)
            } else {
                ConnectView()
            }
        }
        .frame(minWidth: 640, minHeight: 400)
        .overlay {
            ZStack {
                if model.isPaletteShown, let input = model.paletteInput {
                    PaletteView(input: input)
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: model.isPaletteShown)
        }
        .background(WindowReader { model.mainWindow = $0 })
        .onDisappear { model.hidePalette() }
        // Any sheet or prompt replaces the palette.
        .onChange(of: model.isPresentingSheet) { _, presenting in
            if presenting { model.hidePalette() }
        }
        .sheet(item: activeSheet) { sheet in
            MainSheetContent(sheet: sheet)
                .onAppear {
                    if case .prompt(let prompt) = sheet { shownPromptID = prompt.id }
                }
        }
        .alert(
            model.alert?.title ?? "",
            isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } }),
            presenting: model.alert
        ) { _ in
            Button("OK") {}
        } message: { alert in
            Text(alert.message)
        }
    }

    /// One sheet at a time: a sheet the user opened, else the first queued prompt. A prompt also
    /// waits while the file panel's delete confirmation is up.
    private var activeSheet: Binding<MainSheet?> {
        Binding(
            get: {
                if let sheet = model.sheet { return .local(sheet) }
                if model.isConfirmingDelete { return nil }
                return model.prompts.current.map(MainSheet.prompt)
            },
            set: { newValue in
                guard newValue == nil else { return }
                if model.sheet != nil {
                    model.sheet = nil
                } else if let prompt = model.prompts.current, prompt.id == shownPromptID {
                    // Its sheet was dismissed without an answer (e.g. the window was closed):
                    // that is "Cancel", never a prompt left pending out of sight.
                    model.prompts.answer(prompt.id, .cancel)
                }
            })
    }
}

/// Reports the window the view is in (nil once it leaves it).
private struct WindowReader: NSViewRepresentable {
    let onChange: (NSWindow?) -> Void

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: ReaderView, context: Context) {
        view.onChange = onChange
    }

    final class ReaderView: NSView {
        var onChange: (NSWindow?) -> Void = { _ in }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onChange(window)
        }
    }
}

/// The sidebar width, remembered between launches (160–260 pt, 190 by default).
enum SidebarWidth {
    static let min: CGFloat = 160
    static let max: CGFloat = 260
    private static let key = "sidebarWidth"

    static var stored: CGFloat {
        let value = UserDefaults.standard.double(forKey: key)
        return value == 0 ? 190 : Swift.min(Swift.max(value, min), max)
    }

    static func store(_ width: CGFloat) {
        // A hidden sidebar reports 0; keep the last real width.
        guard (min...max).contains(width) else { return }
        UserDefaults.standard.set(Double(width), forKey: key)
    }
}
