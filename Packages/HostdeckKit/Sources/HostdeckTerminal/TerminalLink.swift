import Foundation

/// What a link in the terminal's output may open on this Mac. The output is untrusted, and a bare
/// path or a `file:` link names a file on the server, so only web and mail links are taken.
enum TerminalLink {
    /// The URL to open for `link`, or nil when it is not a web or mail link, has no target, or has
    /// characters that hide where it really goes (line breaks, invisible or direction marks).
    static func url(for link: String) -> URL? {
        guard !link.unicodeScalars.contains(where: isHidden), let url = URL(string: link) else { return nil }
        switch url.scheme?.lowercased() {
        case "http", "https":
            return url.host()?.isEmpty == false ? url : nil
        case "mailto":
            let address = URLComponents(url: url, resolvingAgainstBaseURL: false)?.path ?? ""
            return address.isEmpty ? nil : url
        default:
            return nil
        }
    }

    private static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: true
        default: false
        }
    }
}
