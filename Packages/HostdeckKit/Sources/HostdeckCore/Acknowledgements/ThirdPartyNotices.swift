import Foundation

/// One license or notice file of a third-party package, as written in `THIRD_PARTY_NOTICES.md`.
public struct ThirdPartyLicense: Equatable, Sendable {
    public let fileName: String
    public let text: String

    public init(fileName: String, text: String) {
        self.fileName = fileName
        self.text = text
    }
}

/// A third-party package: name, where it comes from, the pinned version and its license files.
public struct ThirdPartyPackage: Equatable, Sendable, Identifiable {
    public let name: String
    public let url: String
    public let version: String
    public let licenses: [ThirdPartyLicense]

    public var id: String { name }

    /// The repository's web page: the clone URL without `.git`.
    public var webURL: URL? {
        URL(string: url.hasSuffix(".git") ? String(url.dropLast(4)) : url)
    }

    /// The web page without the scheme, for showing: `github.com/owner/repo`.
    public var displayURL: String {
        guard let webURL else { return url }
        return (webURL.host() ?? "") + webURL.path()
    }
}

/// Reads `THIRD_PARTY_NOTICES.md` as `scripts/third-party-notices.sh` writes it:
/// `## name`, `- URL: …`, `- Version: …`, then `### file` with the text in a ```` ```text ```` fence.
/// Lines inside a fence are text, whatever they look like (the Apache exception starts with `## `).
public enum ThirdPartyNotices {
    public static func parse(_ markdown: String) -> [ThirdPartyPackage] {
        var packages: [ThirdPartyPackage] = []
        var name: String?
        var url = "", version = ""
        var licenses: [ThirdPartyLicense] = []
        var fileName: String?
        var fenced: [String]?

        func finishPackage() {
            if let name { packages.append(ThirdPartyPackage(name: name, url: url, version: version, licenses: licenses)) }
            name = nil
            url = ""
            version = ""
            licenses = []
            fileName = nil
        }

        for line in markdown.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if var lines = fenced {
                if line == "```" {
                    licenses.append(ThirdPartyLicense(fileName: fileName ?? "", text: lines.joined(separator: "\n")))
                    fenced = nil
                } else {
                    lines.append(line)
                    fenced = lines
                }
                continue
            }
            if line.hasPrefix("```") {
                if name != nil { fenced = [] }
            } else if line.hasPrefix("### ") {
                fileName = String(line.dropFirst(4))
            } else if line.hasPrefix("## ") {
                finishPackage()
                name = String(line.dropFirst(3))
            } else if line.hasPrefix("- URL: ") {
                url = String(line.dropFirst(7))
            } else if line.hasPrefix("- Version: ") {
                version = String(line.dropFirst(11))
            }
        }
        finishPackage()
        return packages
    }
}
