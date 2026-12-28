#if os(iOS)
    import BackgroundTasks
    import Foundation

    /// `BGContinuedProcessingTask` behind ``ContinuedProcessingScheduling``. Compiled, but never
    /// asked while ``BackgroundContinuationPolicy/isEnabledByDefault`` is off. Qualifying it
    /// (KRMA-1373/1374) also needs `<bundle id>.export.*` in `BGTaskSchedulerPermittedIdentifiers`
    /// and the continued-processing GPU entitlement, neither of which is declared today.
    @MainActor
    final class UIKitContinuedProcessing: ContinuedProcessingScheduling {
        var isSupported: Bool { Bundle.main.bundleIdentifier != nil }
        var supportsGPU: Bool { BGTaskScheduler.supportedResources.contains(.gpu) }

        func submit(
            _ request: ContinuedProcessingRequest,
            onExpiration: @escaping @MainActor () -> Void
        ) -> (any ContinuedProcessingGrant)? {
            guard let bundleID = Bundle.main.bundleIdentifier else { return nil }
            let identifier = "\(bundleID).export.\(UUID().uuidString)"
            let grant = Grant(identifier: identifier, onExpiration: onExpiration)
            let registered = BGTaskScheduler.shared.register(
                forTaskWithIdentifier: identifier, using: .main
            ) { task in
                MainActor.assumeIsolated {
                    grant.attach(task)
                }
            }
            guard registered else { return nil }
            let taskRequest = BGContinuedProcessingTaskRequest(
                identifier: identifier, title: request.title, subtitle: "")
            // A queued grant could start long after the user moved on; fall back at once instead.
            taskRequest.strategy = .fail
            taskRequest.requiredResources = .gpu
            do {
                try BGTaskScheduler.shared.submit(taskRequest)
            } catch {
                return nil
            }
            return grant
        }

        /// The system hands over the task after submission, so progress and completion that
        /// arrive first are held and applied when it does.
        @MainActor
        private final class Grant: ContinuedProcessingGrant {
            private let identifier: String
            private let onExpiration: @MainActor () -> Void
            private var task: BGContinuedProcessingTask?
            private var progress = (completed: 0, total: 1)
            private var result: Bool?

            init(identifier: String, onExpiration: @escaping @MainActor () -> Void) {
                self.identifier = identifier
                self.onExpiration = onExpiration
            }

            func attach(_ launched: BGTask) {
                guard let launched = launched as? BGContinuedProcessingTask, result == nil else {
                    launched.setTaskCompleted(success: result ?? false)
                    return
                }
                task = launched
                launched.expirationHandler = { [weak self] in
                    Task { @MainActor in self?.onExpiration() }
                }
                apply()
            }

            func report(completed: Int, total: Int) {
                progress = (completed, max(total, 1))
                apply()
            }

            func finish(success: Bool) {
                guard result == nil else { return }
                result = success
                if let task {
                    task.setTaskCompleted(success: success)
                } else {
                    BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
                }
                task = nil
            }

            private func apply() {
                task?.progress.totalUnitCount = Int64(progress.total)
                task?.progress.completedUnitCount = Int64(progress.completed)
            }
        }
    }
#endif
