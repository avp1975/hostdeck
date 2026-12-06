/// Which look the whole app uses: the system's current one, or always light or dark.
public enum AppAppearance: String, Codable, CaseIterable, Sendable {
    case system, light, dark
}
