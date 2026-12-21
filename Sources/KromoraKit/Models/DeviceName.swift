#if os(macOS)
import SystemConfiguration
#endif

/// The user-visible device name recorded as the owner of a package writer lease.
///
/// On macOS the name is read from the local dynamic store. System hostname APIs can trigger reverse
/// DNS and block for seconds on some networks, so none are used here. The dynamic store API is
/// macOS-only, and no other platform offers a synchronous, non-blocking equivalent. Native shells
/// pass their own name to the lease API instead, for example from `UIDevice`, which is main-actor
/// isolated. The fallback below only labels leases that were recorded without one.
enum DeviceName {
    static func current() -> String {
        #if os(macOS)
        if let name = SCDynamicStoreCopyComputerName(nil, nil) as String?, !name.isEmpty {
            return name
        }
        // `ProcessInfo.hostName` can also block on a network lookup, so fall back to a literal.
        return "This Mac"
        #else
        return "This device"
        #endif
    }
}
