import Foundation

/// The bundled sample photos offered from the empty Library and the welcome flow.
///
/// This lives outside the Mac-only onboarding views so the shared Library empty state can
/// offer the samples on every platform. The URLs are bundle resources; opening them goes
/// through the shared import path like any other import.
enum StarterSampleLibrary {
    static var urls: [URL] {
        ["DSC01979", "DSC03161", "DSC06905"].compactMap { name in
            KromoraKitResourceBundle.bundle.url(
                forResource: name, withExtension: "jpg",
                subdirectory: "KromoraResources/SamplePhotos")
        }
    }

    @MainActor
    static func openForEditing(
        viewModel: AppViewModel, completion: (@MainActor (ImportOutcomeSummary?) -> Void)? = nil
    ) {
        viewModel.inspectorState.isPresented = true
        viewModel.openImages(urls: urls, completion: completion)
    }

    @MainActor
    static func prepareTour(
        viewModel: AppViewModel, completion: @escaping @MainActor (Bool) -> Void
    ) {
        if let library = viewModel.portableLibrary, library.assetCount > 0 {
            completion(true)
            return
        }
        let sampleURLs = urls
        guard !sampleURLs.isEmpty else {
            viewModel.presentError("The included sample photos could not be found.")
            completion(false)
            return
        }
        viewModel.openImages(urls: sampleURLs) { outcome in
            completion((outcome?.imported ?? 0) + (outcome?.duplicates ?? 0) > 0)
        }
    }
}
