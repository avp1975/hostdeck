import AppKit
import HostdeckCore
import UniformTypeIdentifiers

/// "Open With": the apps offered for a remote file and opening its local copy in one.
///
/// The list: the default app ("TextEdit (default)"), then up to 10 other apps that open the
/// file's type, by name, a separator and "Other…" (an app chosen in /Applications). The default
/// is the editor chosen in the settings (`preferred`) when there is one; otherwise it is the
/// system's app for the type (TextEdit when the type has none), and then the system's app is
/// listed among the others.
@MainActor
enum OpenWithMenu {
    struct App: Identifiable {
        let url: URL
        let name: String
        var id: URL { url }
    }

    struct Choices {
        let defaultApp: App?
        let others: [App]

        /// "TextEdit (default)".
        var defaultTitle: String {
            String(localized: "\(defaultApp?.name ?? String(localized: "Application")) (default)")
        }
    }

    static let maxOthers = 10
    private static let textEditID = "com.apple.TextEdit"

    static func contentType(for item: RemoteItem) -> UTType {
        let ext = (item.name as NSString).pathExtension
        return ext.isEmpty ? .data : (UTType(filenameExtension: ext) ?? .data)
    }

    static func choices(for item: RemoteItem, preferred: URL? = nil) -> Choices {
        let workspace = NSWorkspace.shared
        let type = contentType(for: item)
        let systemURL = workspace.urlForApplication(toOpen: type) ?? workspace.urlForApplication(withBundleIdentifier: textEditID)
        let defaultURL = preferred ?? systemURL
        let defaultApp = defaultURL.map(app)
        var seen: Set<String> = [defaultApp?.name ?? ""]
        var others: [App] = []
        var candidates = workspace.urlsForApplications(toOpen: type)
        // The system's app stays reachable when a preferred one replaced it as the default.
        if preferred != nil, let systemURL { candidates.insert(systemURL, at: 0) }
        for url in candidates where url.standardizedFileURL != defaultURL?.standardizedFileURL {
            let candidate = app(url)
            if seen.insert(candidate.name).inserted { others.append(candidate) }
        }
        others.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return Choices(defaultApp: defaultApp, others: Array(others.prefix(maxOthers)))
    }

    private static func app(_ url: URL) -> App {
        App(url: url, name: FileManager.default.displayName(atPath: url.path(percentEncoded: false))
            .replacingOccurrences(of: ".app", with: "", options: [.anchored, .backwards]))
    }

    /// "Other…": an app chosen in /Applications; nil = cancelled.
    static func chooseOtherApp() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(filePath: "/Applications", directoryHint: .isDirectory)
        panel.prompt = String(localized: "Open")
        panel.message = String(localized: "Choose an application")
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// The "Open With" submenu for `item`; a choice calls `open` with the app (nil = default).
    static func menu(for item: RemoteItem, preferred: URL?, open: @escaping @MainActor (URL?) -> Void) -> NSMenu {
        let choices = choices(for: item, preferred: preferred)
        let menu = NSMenu(title: String(localized: "Open With"))
        menu.autoenablesItems = false
        let first = entry(choices.defaultTitle, app: choices.defaultApp) { open(nil) }
        first.keyEquivalent = String(Character(UnicodeScalar(NSDownArrowFunctionKey)!))
        first.keyEquivalentModifierMask = [.command, .option]
        menu.addItem(first)
        for app in choices.others {
            menu.addItem(entry(app.name, app: app) { open(app.url) })
        }
        menu.addItem(.separator())
        menu.addItem(entry(String(localized: "Other…"), app: nil) {
            if let url = chooseOtherApp() { open(url) }
        })
        return menu
    }

    /// The submenu's items as a pop-up menu at the pointer ("Open With…" buttons).
    static func popUp(for item: RemoteItem, preferred: URL?, open: @escaping @MainActor (URL?) -> Void) {
        menu(for: item, preferred: preferred, open: open).popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    private static func entry(_ title: String, app: App?, perform: @escaping @MainActor () -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(MenuTarget.perform(_:)), keyEquivalent: "")
        item.target = MenuTarget.shared
        item.representedObject = FileTableView.MenuAction(perform)
        if let app {
            let icon = NSWorkspace.shared.icon(forFile: app.url.path(percentEncoded: false))
            icon.size = NSSize(width: 16, height: 16)
            item.image = icon
        }
        return item
    }

    /// Opens `file` in `app`, or (nil) in `preferred`, or in the system's default app for it
    /// (TextEdit when there is none). Returns an error message, nil on success.
    static func open(_ file: URL, in app: URL?, preferred: URL? = nil) async -> String? {
        let workspace = NSWorkspace.shared
        guard let target = app ?? preferred ?? workspace.urlForApplication(toOpen: file)
                ?? workspace.urlForApplication(withBundleIdentifier: textEditID) else {
            return String(localized: "No application found for this file.")
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        do {
            _ = try await workspace.open([file], withApplicationAt: target, configuration: configuration)
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}

/// Performs the closure of an "Open With" item.
@MainActor
private final class MenuTarget: NSObject {
    static let shared = MenuTarget()

    @objc func perform(_ sender: NSMenuItem) {
        (sender.representedObject as? FileTableView.MenuAction)?.perform()
    }
}
