import Foundation

/// A published release newer than the running app.
public struct ReleaseInfo: Equatable, Sendable {
    public var version: AppVersion
    public var notes: String
    public var url: URL

    public init(version: AppVersion, notes: String, url: URL) {
        self.version = version
        self.notes = notes
        self.url = url
    }
}

public enum UpdateCheckResult: Equatable, Sendable {
    case available(ReleaseInfo)
    case upToDate
    case failed
}

/// Asks GitHub for the latest release. The request carries only the two documented headers.
public struct UpdateChecker: Sendable {
    public static let endpoint = URL(string: "https://api.github.com/repos/avp1975/hostdeck/releases/latest")!
    /// Automatic checks run at most once in this time.
    static let interval: TimeInterval = 24 * 60 * 60

    private let currentVersion: AppVersion
    private let fetch: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    public init(currentVersion: AppVersion,
                fetch: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) {
        self.currentVersion = currentVersion
        self.fetch = fetch
    }

    public func request() -> URLRequest {
        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "GET"
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Hostdeck/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        // Fixed, so the session's default Accept-Language (the user's languages) is not sent.
        request.setValue("en", forHTTPHeaderField: "Accept-Language")
        return request
    }

    private struct Payload: Decodable {
        var tag_name: String?
        var body: String?
        var html_url: String?
    }

    public func check() async -> UpdateCheckResult {
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await fetch(request())
        } catch {
            return .failed
        }
        switch response.statusCode {
        case 200:
            break
        case 404:
            return .upToDate  // no release published yet
        default:
            return .failed
        }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data),
              let tag = payload.tag_name, let version = AppVersion(tag),
              let page = payload.html_url, let url = URL(string: page),
              url.scheme == "https", url.host == "github.com" else { return .failed }
        guard version > currentVersion else { return .upToDate }
        return .available(ReleaseInfo(version: version, notes: payload.body ?? "", url: url))
    }

    /// Whether an automatic check is due: never checked, 24 hours passed, or the clock moved back.
    public static func isDue(lastCheck: Date?, now: Date) -> Bool {
        guard let lastCheck else { return true }
        return lastCheck > now || now.timeIntervalSince(lastCheck) >= interval
    }
}
