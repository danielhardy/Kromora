#if os(iOS)
    import UIKit

    /// The iOS source of ``ApplicationLifecycleEvent`` (KRMA-1324, P2-13): `UIApplication`
    /// notifications, deliberately not SwiftUI `scenePhase`. The mobile bundle declares one
    /// scene (`KromoraMobileScene`), so app-level notifications and the scene phase coincide,
    /// and the notification stream reaches `ApplicationShellCoordinator` exactly as the Mac
    /// `NSApplication` notifications do — including when no window is on screen to observe a
    /// SwiftUI environment. Per-scene phases join if a second scene ever appears.
    ///
    /// Event order on iOS: `willResignActive` (inactive: interruptions, the app switcher)
    /// precedes `didEnterBackground`; `willEnterForeground` precedes `didBecomeActive`.
    /// The shell maps those to deactivation, background checkpoint, and foreground ownership
    /// verification respectively. The notification center and the application-state reader
    /// are injectable so tests drive the same notifications the system posts.
    @MainActor
    final class UIKitApplicationLifecycle: ApplicationLifecycleObserving {
        private let notificationCenter: NotificationCenter
        private let applicationState: @MainActor () -> UIApplication.State

        init(
            notificationCenter: NotificationCenter = .default,
            applicationState: @escaping @MainActor () -> UIApplication.State = {
                UIApplication.shared.applicationState
            }
        ) {
            self.notificationCenter = notificationCenter
            self.applicationState = applicationState
        }

        var isApplicationActive: Bool { applicationState() == .active }

        func observe(
            _ handler: @escaping @MainActor (ApplicationLifecycleEvent) -> Void
        ) -> any ApplicationLifecycleSubscription {
            let subscription = Subscription(notificationCenter: notificationCenter)
            subscription.addObserver(
                name: UIApplication.didBecomeActiveNotification, event: .didBecomeActive,
                handler: handler)
            subscription.addObserver(
                name: UIApplication.willResignActiveNotification, event: .didResignActive,
                handler: handler)
            subscription.addObserver(
                name: UIApplication.didEnterBackgroundNotification, event: .didEnterBackground,
                handler: handler)
            subscription.addObserver(
                name: UIApplication.willEnterForegroundNotification, event: .willEnterForeground,
                handler: handler)
            return subscription
        }

        /// Owns the observer tokens, so cancelling removes exactly what this subscription added.
        @MainActor
        private final class Subscription: ApplicationLifecycleSubscription {
            private let notificationCenter: NotificationCenter
            private var observers: [NSObjectProtocol] = []
            /// An event already queued to the main actor when the subscription is cancelled is dropped.
            private var isCancelled = false

            init(notificationCenter: NotificationCenter) {
                self.notificationCenter = notificationCenter
            }

            func addObserver(
                name: Notification.Name, event: ApplicationLifecycleEvent,
                handler: @escaping @MainActor (ApplicationLifecycleEvent) -> Void
            ) {
                observers.append(
                    notificationCenter.addObserver(forName: name, object: nil, queue: .main) {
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
                for observer in observers { notificationCenter.removeObserver(observer) }
                observers.removeAll()
            }
        }
    }
#endif
