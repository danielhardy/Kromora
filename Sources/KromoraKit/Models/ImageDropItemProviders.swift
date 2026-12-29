import Foundation
import Synchronization
import UniformTypeIdentifiers

/// The item-provider side of a drop (iPad). Only what the mobile import path already takes is
/// accepted: images, staged into a drop directory like the Mac's file promises, and folders.
extension ImageDrop {
    static let providerTypes: [UTType] = [.image, .folder]

    /// What a drop holds, decided before anything is loaded or changed.
    struct ProviderPlan {
        var images: [NSItemProvider] = []
        var folder: NSItemProvider?

        var isEmpty: Bool { images.isEmpty && folder == nil }
    }

    static func plan(for providers: [NSItemProvider]) -> ProviderPlan {
        var plan = ProviderPlan()
        for provider in providers {
            if imageTypeIdentifier(of: provider) != nil {
                plan.images.append(provider)
            } else if plan.folder == nil,
                provider.hasItemConformingToTypeIdentifier(UTType.folder.identifier)
            {
                plan.folder = provider
            }
        }
        return plan
    }

    /// The first registered image type, which providers list in order of fidelity, so a RAW
    /// original wins over its rendered preview.
    private static func imageTypeIdentifier(of provider: NSItemProvider) -> String? {
        provider.registeredTypeIdentifiers.first {
            UTType($0)?.conforms(to: .image) == true
        }
    }

    /// Copies each provider's file into `directory`. A failed item is reported by name and the
    /// rest still arrive; cancelling the task stops the remaining loads.
    static func receive(
        providers: [NSItemProvider], into directory: URL
    ) async -> PromiseReceiveResult {
        var urls: [URL] = []
        var failures: [String] = []
        for (index, provider) in providers.enumerated() {
            if Task.isCancelled { break }
            let name = provider.suggestedName ?? "Dropped item \(index + 1)"
            guard let type = imageTypeIdentifier(of: provider) else {
                failures.append("\(name): not an image")
                continue
            }
            // Each item has its own folder, so two files with one name both survive.
            let slot = directory.appendingPathComponent("\(index)", isDirectory: true)
            switch await copy(provider, type: type, into: slot) {
            case .success(let url): urls.append(url)
            case .failure(let failure): failures.append("\(name): \(failure.reason)")
            }
        }
        return PromiseReceiveResult(urls: urls, failures: failures)
    }

    private struct LoadFailure: Error {
        let reason: String
    }

    private static func copy(
        _ provider: NSItemProvider, type: String, into slot: URL
    ) async -> Result<URL, LoadFailure> {
        let progress = Mutex<Progress?>(nil)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let started = provider.loadFileRepresentation(forTypeIdentifier: type) {
                    url, error in
                    // The provider deletes `url` when this returns, so copy here.
                    guard let url else {
                        continuation.resume(
                            returning: .failure(
                                LoadFailure(
                                    reason: error?.localizedDescription
                                        ?? "The item could not be read.")))
                        return
                    }
                    do {
                        try FileManager.default.createDirectory(
                            at: slot, withIntermediateDirectories: true)
                        let destination = slot.appendingPathComponent(url.lastPathComponent)
                        try FileManager.default.copyItem(at: url, to: destination)
                        continuation.resume(returning: .success(destination))
                    } catch {
                        continuation.resume(
                            returning: .failure(LoadFailure(reason: error.localizedDescription)))
                    }
                }
                progress.withLock { $0 = started }
                if Task.isCancelled { started.cancel() }
            }
        } onCancel: {
            progress.withLock { $0?.cancel() }
        }
    }
}

extension AppViewModel {
    /// Imports what an item-provider drop delivered. False, with nothing changed, when the drop
    /// holds nothing Kromora imports.
    @discardableResult
    func handleDrop(providers: [NSItemProvider]) -> Bool {
        let plan = ImageDrop.plan(for: providers)
        guard !plan.isEmpty, canImportIntoPortableLibrary else { return false }
        if !plan.images.isEmpty {
            let images = plan.images
            importDroppedItems { directory in
                let received = await ImageDrop.receive(providers: images, into: directory)
                // A provider-backed drop is one user action. Do not import a partial subset when
                // any item failed; the shared coordinator reports the failures and purges staging.
                guard received.failures.isEmpty else {
                    return ImageDrop.PromiseReceiveResult(urls: [], failures: received.failures)
                }
                return received
            }
        } else if let folder = plan.folder {
            _ = folder.loadInPlaceFileRepresentation(
                forTypeIdentifier: UTType.folder.identifier
            ) { @Sendable [weak self] url, _, _ in
                // The scope must start before the handler returns.
                guard let url else { return }
                let access = SecurityScopedResourceAccess.startAccessing(url)
                Task { @MainActor in self?.openFolderImport(url, access: access) }
            }
        }
        return true
    }
}
