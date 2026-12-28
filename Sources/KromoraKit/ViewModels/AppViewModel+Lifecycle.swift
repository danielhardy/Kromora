import Foundation

/// KRMA-1324 (P2-13) lifecycle wiring, split out of `AppViewModel.swift` like the other
/// `AppViewModel+…` workflow extensions. The shell owns admission timing; the library
/// lifecycle coordinator owns the checkpoint/verification sequences; this extension only
/// binds the coordinator to the model's flush, hints, session and status surface.
extension AppViewModel {
    /// Binds the lifecycle coordinator and the shell's background/foreground hooks.
    /// Called from `wireCoordinators()`, after every stored property exists, so the
    /// closures can capture the model weakly.
    func wireLibraryLifecycle() {
        let lifecycleCoordinator = libraryLifecycle
        lifecycleCoordinator.flushPendingWrites = { [weak self] in
            await self?.flushPendingWrites() ?? .cancelled
        }
        lifecycleCoordinator.flushLaunchHints = { [weak self] in
            await self?.libraryBrowsingCoordinator.flushLaunchHints()
        }
        lifecycleCoordinator.suspendLeaseForBackground = { [weak self] in
            await self?.portableLibrary?.suspendLeaseForBackground()
        }
        lifecycleCoordinator.verifyLeaseForForeground = { [weak self] in
            await self?.portableLibrary?.verifyLeaseForForeground() ?? true
        }
        lifecycleCoordinator.onCheckpointFailure = { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let message):
                persistenceFailureMessage = message
                statusMessage = "Could not save edits before backgrounding: \(message)"
            case .cancelled:
                statusMessage =
                    "Saving edits was interrupted before backgrounding; they will retry when Kromora returns."
            case .success:
                break
            }
        }
        lifecycleCoordinator.onWritePause = { [weak self] in
            guard let self else { return }
            let message = self.portableLibrary?.requiresLibraryReopen == true
                ? "This library changed while Kromora was in the background. Editing is paused; close and reopen the library to load the latest changes."
                : "Editing is paused: Kromora could not confirm it still owns this library, so no writes were attempted. Leave and return to retry."
            persistenceFailureMessage = message
            statusMessage = message
        }
        lifecycleCoordinator.onForegroundVerified = { [weak self] in
            if let lease = self?.portableLibrary?.lease {
                self?.applicationShell.bind(packageLease: lease)
            }
        }
        applicationShell.onBackgrounded = { [weak self] in
            self?.export.backgroundJobs.didEnterBackground()
        }
        applicationShell.onForegrounded = { [weak self] in
            self?.export.backgroundJobs.willEnterForeground()
        }
        applicationShell.onCheckpointForBackground = { [weak lifecycleCoordinator] in
            await lifecycleCoordinator?.checkpointForBackground() ?? false
        }
        applicationShell.onEnteringForeground = { [weak lifecycleCoordinator] in
            await lifecycleCoordinator?.enterForeground() ?? true
        }
    }
}

extension AppViewModel {
    /// The photo that owns the published `document`. `load` selects the incoming photo before
    /// `beginLoad` swaps the document, history and source reference together, so anything that
    /// writes or attributes the document uses this rather than the selection (KRMA-1335).
    var documentAssetID: PhotoAssetID? { activeSourceReference?.assetID }
}
