/// The app-shell appearance requested by the user. `.system` deliberately maps to no
/// window override so AppKit can follow the current macOS appearance.
public enum KromoraAppearanceMode: String, CaseIterable, Equatable, Sendable {
    case system
    case light
    case dark

    /// Maps the retired "Always dark mode" Boolean.
    public init(alwaysDarkMode: Bool) {
        self = alwaysDarkMode ? .dark : .system
    }

    public var title: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }
}
