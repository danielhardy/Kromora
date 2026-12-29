import Foundation
import ImageIO
import Observation

/// The preview's state. Generating a report never shares it: text leaves only when the user asks,
/// through ``requestShare()``, and it is the exact text on screen.
@MainActor
@Observable
final class DiagnosticReportModel {
    enum State: Equatable {
        case generating
        case ready(String)
        case failed
    }

    private(set) var state = State.generating
    /// Text the platform share sheet should present; `nil` while nothing is being shared.
    private(set) var shareRequest: String?
    @ObservationIgnored private let makeReport: @MainActor () async throws -> String
    @ObservationIgnored private var generation = 0

    init(makeReport: @escaping @MainActor () async throws -> String) {
        self.makeReport = makeReport
    }

    func generate() async {
        generation += 1
        let current = generation
        state = .generating
        shareRequest = nil
        do {
            let text = try await makeReport()
            guard current == generation else { return }
            state = text.isEmpty ? .failed : .ready(text)
        } catch {
            guard current == generation else { return }
            state = .failed
        }
    }

    func requestShare() {
        guard case .ready(let text) = state else { return }
        shareRequest = text
    }

    func finishSharing() {
        shareRequest = nil
    }

    /// Abandons the report, including one still being generated.
    func cancel() {
        generation += 1
        shareRequest = nil
        state = .generating
    }
}

extension DiagnosticSources {
    /// Reads the running app. Library facts are absent while no library is open.
    @MainActor
    static func current(launch: AppLaunch, deviceClass: DeviceClass) async -> DiagnosticSources {
        var sources = DiagnosticSources(deviceClass: deviceClass)
        sources.outputDestinations =
            CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
        sources.librarySwitchFailed = launch.replacementError != nil
        var ledger = ExportJobLedger.appDefault
        if let viewModel = launch.viewModel {
            sources.rawCapabilities = viewModel.capabilities.rawCapabilities
            sources.libraryOpen = viewModel.libraryOpen.state
            sources.editStore = await viewModel.editStore.status
            sources.previewFailed = viewModel.previewState == .failed
            sources.photosAccessDenied = viewModel.photosImportReview.isAccessDenied
            ledger = viewModel.exportWorkflow.ledger ?? ledger
        }
        sources.exports = ledger?.exports ?? []
        sources.transfers = ledger?.transfers ?? []
        return sources
    }
}
