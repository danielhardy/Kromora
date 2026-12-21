// Diagnostic-only fake for scripts/ios-export-probe.sh. This file is never part of the app or the
// test target. It proves that the shared export workflow and coordinator construct and typecheck
// against a delivery with no AppKit panel, sharing picker, pasteboard, or file promise involved.
import Foundation

/// SwiftPM generates `Bundle.module`; a direct swiftc typecheck of the sources must supply it.
extension Bundle {
    static var module: Bundle { .main }
}

@MainActor
final class ProbeExportDelivery: ExportDelivering {
    func chooseBatchExport(_ setup: BatchExportSetup) async -> BatchExportChoice? { nil }

    func chooseExternalEditorFile(suggestedName: String, directory: URL?) async -> URL? { nil }

    func confirmOriginalBundleMetadata(
        message: String, informativeText: String, buttons: [String]
    ) async -> Bool { false }

    func chooseOriginalBundleLocation(directory: URL?) async -> URL? { nil }

    func openInExternalEditor(_ url: URL) {}

    func presentShare(_ share: ExportShare) -> Bool { false }

    func writeToPasteboard(_ images: [Data]) -> Bool { false }
}

/// The shared workflow as the composition root builds it, with the fake delivery in place of the Mac one.
@MainActor
func probeExportWorkflow() -> ExportWorkflowCoordinator {
    ExportWorkflowCoordinator(
        export: ExportCoordinator(photosDelivery: nil),
        delivery: ProbeExportDelivery()
    )
}
