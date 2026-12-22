#if os(iOS)
    import Foundation
    import UIKit
    import XCTest

    @testable import KromoraKit

    /// KRMA-1324 (P2-13): the UIKit adapter maps `UIApplication` notifications to the shared
    /// lifecycle events. Runs in the iOS portable bundle; on macOS the file is empty and the
    /// shared shell behaviour is covered by `ApplicationLifecycleTests`.
    @MainActor
    final class UIKitApplicationLifecycleTests: XCTestCase {
        @MainActor
        private final class MutableApplicationState {
            var value: UIApplication.State

            init(_ value: UIApplication.State) { self.value = value }
        }

        private func waitUntil(
            _ description: String,
            timeout: Duration = .seconds(5),
            _ condition: @escaping @MainActor () -> Bool
        ) async throws {
            let deadline = ContinuousClock.now + timeout
            while !condition() {
                if ContinuousClock.now >= deadline {
                    throw TestSynchronizationError.timedOut(
                        description, "condition did not settle")
                }
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        func testNotificationsMapToLifecycleEventsInOrderAndCancelStopsDelivery() async throws {
            let center = NotificationCenter()
            // A reference box, not a captured var: the iOS build rejects mutating a
            // variable the stored state closure captured.
            let state = MutableApplicationState(.active)
            let lifecycle = UIKitApplicationLifecycle(
                notificationCenter: center,
                applicationState: { state.value }
            )
            var events: [ApplicationLifecycleEvent] = []
            let subscription = lifecycle.observe { events.append($0) }

            XCTAssertTrue(lifecycle.isApplicationActive)
            center.post(name: UIApplication.willResignActiveNotification, object: nil)
            center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            try await waitUntil("all four events") { events.count == 4 }
            XCTAssertEqual(
                events,
                [
                    .didResignActive, .didEnterBackground, .willEnterForeground, .didBecomeActive,
                ])

            state.value = .background
            XCTAssertFalse(lifecycle.isApplicationActive)

            subscription.cancel()
            center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(events.count, 4, "a cancelled subscription delivers nothing further")
        }
    }
#endif
