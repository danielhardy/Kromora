import CoreGraphics
import Observation

/// What the Library preview needs to draw one photo with its current edit. Making a plan reads
/// the saved document; only `render` touches pixels. No editing session is opened.
struct LibraryPreviewPlan: Sendable {
    let document: EditDocument
    /// The Look the document names was found, so the render includes it.
    let resolvesLook: Bool
    let render: @Sendable () async -> CGImage?
}

/// Loads the bounded, edit-aware image behind the selected photo's thumbnail. One load is in
/// flight at a time: a newer request cancels the rest, and a result is published only for the
/// photo that is still selected.
@MainActor
@Observable
final class LibraryPreviewModel {
    private(set) var assetID: PhotoAssetID?
    /// The larger rendered image of `assetID`.
    private(set) var image: CGImage?
    /// The saved document of `assetID` changes no pixels, so its original thumbnail is current.
    private(set) var isUnedited = false
    private(set) var isLoading = false

    @ObservationIgnored private let makePlan: (PhotoAssetID) async -> LibraryPreviewPlan?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var revision: String?
    @ObservationIgnored private var rendered: (document: EditDocument, resolvesLook: Bool)?

    init(makePlan: @escaping (PhotoAssetID) async -> LibraryPreviewPlan?) {
        self.makePlan = makePlan
    }

    /// Shows `id`. `revision` is any value that changes when the photo's edit does.
    func show(_ id: PhotoAssetID?, revision newRevision: String?) {
        let isNewPhoto = id != assetID
        guard isNewPhoto || newRevision != revision else { return }
        revision = newRevision
        if isNewPhoto {
            assetID = id
            image = nil
            isUnedited = false
            rendered = nil
        }
        task?.cancel()
        guard let id else {
            isLoading = false
            return
        }
        isLoading = true
        let previous = task
        task = Task { [weak self] in
            // A render cannot always be interrupted, so wait rather than stacking renders.
            await previous?.value
            await self?.load(id)
        }
    }

    /// Waits for the newest requested load.
    func settle() async { await task?.value }

    private func load(_ id: PhotoAssetID) async {
        guard !Task.isCancelled, assetID == id else { return }
        guard let plan = await makePlan(id), !Task.isCancelled, assetID == id else {
            finish(id)
            return
        }
        if let rendered, rendered.document == plan.document,
            rendered.resolvesLook == plan.resolvesLook, image != nil
        {
            finish(id)
            return
        }
        // An image from before the first edit would now be an unedited one.
        if rendered?.document.isIdentity == true, !plan.document.isIdentity { image = nil }
        isUnedited = plan.document.isIdentity
        let result = await plan.render()
        guard !Task.isCancelled, assetID == id else { return }
        if let result {
            image = result
            rendered = (plan.document, plan.resolvesLook)
        }
        finish(id)
    }

    private func finish(_ id: PhotoAssetID) {
        guard assetID == id, !Task.isCancelled else { return }
        isLoading = false
    }
}
