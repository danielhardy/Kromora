import Foundation

/// Launch-time confirmation before breaking an expired portable-library writer lease.
///
/// The library opens off the main actor, so the question is asked first, through the sheet seam,
/// and the answer is handed to the open as a ``ResolvedLeaseRecoveryConfirmer``.
@MainActor
struct PortablePackageLeaseRecoveryPrompt {
    let sheets: any SheetPresenting

    /// `nil` when opening needs no decision (no lock, a live lease, or a conclusively dead local
    /// writer). Otherwise whether the user chose to take over the expired lease.
    func decision(for packageURL: URL, now: Date = Date()) async -> ResolvedLeaseRecoveryConfirmer?
    {
        guard let info = PortablePackageLease.existingInfo(at: packageURL.standardizedFileURL),
            info.expiresAt <= now, info.localWriterState != .dead
        else { return nil }
        let accepted = await sheets.confirm(
            message: "Take over this library?",
            informativeText:
                "The previous Kromora session on \(info.deviceName) did not close cleanly, so the writer lock expired.\n\n"
                + "Kromora will recover any interrupted writes, then open \(packageURL.lastPathComponent).",
            style: .warning,
            buttons: ["Take Over Library", "Not Now"]
        )
        return ResolvedLeaseRecoveryConfirmer(allowBreak: accepted)
    }
}

/// A lease-recovery answer that was already collected asynchronously.
struct ResolvedLeaseRecoveryConfirmer: PortablePackageLeaseRecoveryConfirming {
    let allowBreak: Bool

    func confirmBreakExpiredWriterLease(
        packageURL: URL,
        info: PortablePackageLeaseInfo
    ) -> Bool {
        allowBreak
    }
}

/// Answers the open's synchronous lease question; see ``PortablePackageLeaseRecoveryPrompt``.
@MainActor
protocol PortablePackageLeaseRecoveryConfirming {
    func confirmBreakExpiredWriterLease(
        packageURL: URL,
        info: PortablePackageLeaseInfo
    ) -> Bool
}
