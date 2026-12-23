import Foundation

enum SaveFailureChoice {
    case retry
    case discard
    case cancel
}

/// Shared flush, discard-or-cancel, and shutdown ordering for library replacement and relaunch.
@MainActor
enum LibraryReleaseFlow {
    static func flushAndRelease(
        flush: @MainActor () async -> PersistenceFlushResult,
        chooseAfterFailure: @MainActor (PersistenceFlushResult) -> SaveFailureChoice,
        discard: @MainActor () async -> Void,
        shutdown: @MainActor () async -> Void
    ) async -> LibraryReleaseOutcome {
        var outcome = LibraryReleaseOutcome.released
        while true {
            let result = await flush()
            if case .success = result { break }
            switch chooseAfterFailure(result) {
            case .retry: continue
            case .discard:
                await discard()
                outcome = .releasedWithoutSaving
            case .cancel: return .declined
            }
            break
        }
        await shutdown()
        return outcome
    }
}
