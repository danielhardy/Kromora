@testable import KromoraKit

extension ExportWorkflowCoordinator {
    /// The Mac delivery behind a workflow a test built with `AppKitExportDelivery`. The Share picker,
    /// pasteboard, and anchor knobs live there, so tests reach them through this accessor.
    @MainActor
    var macDelivery: AppKitExportDelivery {
        guard let delivery = delivery as? AppKitExportDelivery else {
            fatalError("this test workflow was not built with AppKitExportDelivery")
        }
        return delivery
    }
}
