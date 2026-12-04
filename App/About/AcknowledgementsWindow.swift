import HostdeckCore
import SwiftUI

/// The "Acknowledgements" window: the packages from `THIRD_PARTY_NOTICES.md` in a list, the selected
/// one's version, web page and license text beside it.
struct AcknowledgementsWindow: View {
    static let windowID = "acknowledgements"

    @State private var selection: ThirdPartyPackage.ID?

    var body: some View {
        Group {
            if Self.packages.isEmpty {
                ContentUnavailableView("The list of acknowledgements is missing from the app.", systemImage: "doc.text")
            } else {
                NavigationSplitView {
                    List(Self.packages, selection: $selection) { package in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(package.name)
                            Text(package.version)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                    .navigationSplitViewColumnWidth(min: 180, ideal: 210, max: 280)
                } detail: {
                    if let package = Self.packages.first(where: { $0.id == selection }) {
                        PackageNotice(package: package)
                    }
                }
                .onAppear {
                    if selection == nil { selection = Self.packages.first?.id }
                }
            }
        }
        .frame(minWidth: 720, minHeight: 420)
    }

    private static let packages: [ThirdPartyPackage] = {
        guard let url = Bundle.main.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "md"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return ThirdPartyNotices.parse(text)
    }()
}

/// One package: name, version and web page on top, then each license file under its name.
private struct PackageNotice: View {
    let package: ThirdPartyPackage

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(package.name)
                        .font(.title2.weight(.semibold))
                    HStack(spacing: 6) {
                        Text("Version \(package.version)")
                        if let url = package.webURL {
                            Text(verbatim: "·")
                            Link(package.displayURL, destination: url)
                        }
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
                ForEach(package.licenses, id: \.fileName) { license in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(license.fileName)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Text(license.text)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .id(package.id) // a new package starts at the top
    }
}
