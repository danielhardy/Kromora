#if os(macOS)
    import AppKit
    import Foundation

    /// The Mac source of ``ApplicationLifecycleEvent``: volume mount and unmount notifications from
    /// `NSWorkspace` and activation notifications from `NSApplication`. The notification centers are
    /// injectable so tests post the same notifications the system does.
    @MainActor
    final class AppKitApplicationLifecycle: ApplicationLifecycleObserving {
        private let mediaNotificationCenter: NotificationCenter
        private let applicationNotificationCenter: NotificationCenter

        init(
            mediaNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
            applicationNotificationCenter: NotificationCenter = .default
        ) {
            self.mediaNotificationCenter = mediaNotificationCenter
            self.applicationNotificationCenter = applicationNotificationCenter
        }

        var isApplicationActive: Bool { NSApplication.shared.isActive }

        func observe(
            _ handler: @escaping @MainActor (ApplicationLifecycleEvent) -> Void
        ) -> any ApplicationLifecycleSubscription {
            let subscription = Subscription(
                mediaNotificationCenter: mediaNotificationCenter,
                applicationNotificationCenter: applicationNotificationCenter
            )
            for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
                subscription.addMediaObserver(
                    name: name, event: .mediaVolumesChanged, handler: handler)
            }
            subscription.addApplicationObserver(
                name: NSApplication.didBecomeActiveNotification, event: .didBecomeActive,
                handler: handler)
            subscription.addApplicationObserver(
                name: NSApplication.didResignActiveNotification, event: .didResignActive,
                handler: handler)
            return subscription
        }

        /// Owns the observer tokens, so cancelling removes exactly what this subscription added.
        @MainActor
        private final class Subscription: ApplicationLifecycleSubscription {
            private let mediaNotificationCenter: NotificationCenter
            private let applicationNotificationCenter: NotificationCenter
            private var mediaObservers: [NSObjectProtocol] = []
            private var applicationObservers: [NSObjectProtocol] = []
            /// An event already queued to the main actor when the subscription is cancelled is dropped.
            private var isCancelled = false

            init(
                mediaNotificationCenter: NotificationCenter,
                applicationNotificationCenter: NotificationCenter
            ) {
                self.mediaNotificationCenter = mediaNotificationCenter
                self.applicationNotificationCenter = applicationNotificationCenter
            }

            func addMediaObserver(
                name: Notification.Name, event: ApplicationLifecycleEvent,
                handler: @escaping @MainActor (ApplicationLifecycleEvent) -> Void
            ) {
                mediaObservers.append(
                    mediaNotificationCenter.addObserver(forName: name, object: nil, queue: .main) {
                        [weak self] _ in
                        Task { @MainActor [weak self] in
                            guard let self, !self.isCancelled else { return }
                            handler(event)
                        }
                    }
                )
            }

            func addApplicationObserver(
                name: Notification.Name, event: ApplicationLifecycleEvent,
                handler: @escaping @MainActor (ApplicationLifecycleEvent) -> Void
            ) {
                applicationObservers.append(
                    applicationNotificationCenter.addObserver(
                        forName: name, object: nil, queue: .main
                    ) {
                        [weak self] _ in
                        Task { @MainActor [weak self] in
                            guard let self, !self.isCancelled else { return }
                            handler(event)
                        }
                    }
                )
            }

            func cancel() {
                isCancelled = true
                for observer in mediaObservers { mediaNotificationCenter.removeObserver(observer) }
                for observer in applicationObservers {
                    applicationNotificationCenter.removeObserver(observer)
                }
                mediaObservers.removeAll()
                applicationObservers.removeAll()
            }
        }
    }

    extension ApplicationShellCoordinator {
        /// The Mac shell: lifecycle events come from the given notification centers.
        convenience init(
            mediaNotificationCenter: NotificationCenter,
            applicationNotificationCenter: NotificationCenter,
            scheduler: ImageWorkScheduler,
            maintenance: PortablePackageMaintenance,
            packageURL: URL?,
            packageLease: PortablePackageLease?,
            idleDelay: Duration
        ) {
            self.init(
                lifecycle: AppKitApplicationLifecycle(
                    mediaNotificationCenter: mediaNotificationCenter,
                    applicationNotificationCenter: applicationNotificationCenter),
                scheduler: scheduler, maintenance: maintenance, packageURL: packageURL,
                packageLease: packageLease, idleDelay: idleDelay)
        }
    }
#endif
