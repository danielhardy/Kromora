import Foundation

/// Bundle metadata used by the About screens. Missing values identify an unbundled development run.
struct KromoraAboutMetadata: Equatable {
    let version: String
    let commitIdentifier: String?

    init(infoDictionary: [String: Any]) {
        version = Self.value(for: "CFBundleShortVersionString", in: infoDictionary)
            ?? "Development build"
        commitIdentifier = Self.value(for: "KromoraGitCommit", in: infoDictionary)
    }

    init(bundle: Bundle = .main) {
        self.init(infoDictionary: bundle.infoDictionary ?? [:])
    }

    var versionLabel: String {
        guard let commitIdentifier else { return "Version \(version)" }
        return "Version \(version) · \(commitIdentifier)"
    }

    private static func value(for key: String, in infoDictionary: [String: Any]) -> String? {
        guard let value = infoDictionary[key] as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Text shown by the About screens' acknowledgements and license.
enum KromoraAboutContent {
    static let lutzyCredit =
        "Kromora began as a fork of LUTzy by tsvb. Original LUTzy copyright attribution to Tim is retained in the license."

    static let copyright = "Copyright © 2026 Last8 LLC. Developed by Last8 LLC."

    /// The Starter Looks acknowledgement from the bundled manifest.
    static func starterLooksAcknowledgement() -> String {
        struct Manifest: Decodable { let acknowledgement: String }
        let bundle = KromoraKitResourceBundle.bundle
        guard let url = bundle.url(
                forResource: "manifest", withExtension: "json", subdirectory: "KromoraResources/StarterLooks"
              ) ?? bundle.url(
                forResource: "manifest", withExtension: "json", subdirectory: "StarterLooks"
              ),
              let data = try? Data(contentsOf: url),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data)
        else { return "Starter Looks are original Kromora assets released under the MIT License." }
        return manifest.acknowledgement
    }

    /// The complete bundled MIT license text.
    static func licenseText() -> String {
        guard let url = KromoraKitResourceBundle.url(forResource: "LICENSE", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8)
        else { return "The MIT License text could not be loaded." }
        return text
    }
}
