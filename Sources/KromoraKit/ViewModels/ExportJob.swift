import Foundation

typealias ExportJobID = UUID

/// The kinds of work `ExportCoordinator` owns from acceptance until it finishes.
enum ExportJobKind: Equatable, Sendable {
    case single
    case batch
    /// One lazy Share render, started when the chosen service loads an item.
    case share
    case originalBundle
    /// One lazy Library drag render, started when the destination asks for a dropped file. Unlike
    /// Share renders it never overlaps another job, so a drop cannot start a second full-size render.
    case libraryDrag
}

enum ExportJobOutcome: Equatable, Sendable {
    case completed
    case cancelled
    case failed
}

/// One accepted export, Share render, or original-bundle job.
///
/// The input snapshot (document, Look, items, options) is captured by value in the job's task at
/// admission, so later edits to the open photo or selection never change a running job.
struct ExportJob: Identifiable {
    let id: ExportJobID
    let kind: ExportJobKind
    let itemCount: Int
    var cancellationRequested = false
    /// Lifecycle ownership of a user-started export. Share and drag renders have none.
    var background: BackgroundJob?
    var cancel: (@Sendable () -> Void)?
    var settled: (@Sendable () async -> Void)?
}

/// What the last job to reach a terminal state did, for status and tests.
struct ExportJobRecord: Equatable, Sendable {
    let id: ExportJobID
    let kind: ExportJobKind
    let outcome: ExportJobOutcome
}

/// A job the coordinator refused: another job is running, or Kromora is quitting. A lazy Share or
/// drag requester receives this as its one terminal result, so the quit case names itself.
struct ExportJobBusyError: LocalizedError {
    var isQuitting = false

    var errorDescription: String? {
        isQuitting
            ? "Export is unavailable while Kromora is quitting."
            : "Another export is already running."
    }
}
