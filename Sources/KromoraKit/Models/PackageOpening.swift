import Foundation

/// A library package that is open and whose writer lease this process holds, but that no session
/// owns yet. Both members are `Sendable`, so the blocking open can run off the main actor and hand
/// the result to the main actor, which builds the non-`Sendable` ``PortableLibrarySession``.
///
/// Whoever holds one must either build a session from it or release the lease.
struct OpenedPackage: Sendable {
    let package: PortableLibraryPackage
    let lease: PortablePackageLease
    var recoveredPreviousWriter = false
    /// The local instance this package was opened as, when opened by instance ID. Legacy
    /// path-based opens leave it nil and keep logical-ID index routing.
    var instanceID: UUID?
    /// A resolved external root's access scope, held so the grant outlives the open.
    var libraryAccess: SecurityScopedResourceAccess?

    /// Releases a lease that was acquired but never bound. Idempotent: a released lease is a no-op.
    func releaseUnbound() { try? lease.release() }
}

/// Opens the library package without occupying the main actor.
protocol PackageOpening: Sendable {
    /// `allowsExpiredLeaseTakeover` answers the question about a lease that expired under a writer
    /// that is not conclusively dead; a conclusively dead local writer is always recovered.
    func open(at url: URL, allowsExpiredLeaseTakeover: Bool) async throws -> OpenedPackage

    /// Opens a registered local instance by instance ID. Resolution through the registry
    /// refuses missing or displaced roots before any lease is touched, so opening an
    /// instance can never create a replacement package at its path.
    func open(
        instanceID: UUID, in registry: LocalLibraryRegistry, allowsExpiredLeaseTakeover: Bool
    ) async throws -> OpenedPackage
}

extension PackageOpening {
    /// Default instance route for conformers that only implement the path-based open.
    /// `PortablePackageOpener` overrides this with the policy-aware route below, which is
    /// what selects the session-lifetime OS lock for app-local instances on iOS.
    func open(
        instanceID: UUID, in registry: LocalLibraryRegistry, allowsExpiredLeaseTakeover: Bool
    ) async throws -> OpenedPackage {
        let resolved = try registry.resolve(instanceID)
        var opened = try await open(
            at: resolved.url, allowsExpiredLeaseTakeover: allowsExpiredLeaseTakeover)
        opened.instanceID = instanceID
        opened.libraryAccess = resolved.access
        // Re-check after the lease is held: a root swapped between resolution and open must
        // not be bound as this instance, and its lease is released unbound.
        guard opened.package.manifest.libraryID == resolved.logicalLibraryID else {
            opened.releaseUnbound()
            throw LocalLibraryRegistryError.displacedPackage(instanceID: instanceID)
        }
        return opened
    }
}

struct PortablePackageOpener: PackageOpening {
    /// Instance route: resolves through the registry, then opens with the resolved entry's
    /// lease policy (session-lifetime OS lock for app-local instances on iOS, the Mac
    /// heartbeat lease otherwise). Mirrors the protocol default's stamping and displaced-
    /// root re-check after the lease is held.
    @concurrent
    func open(
        instanceID: UUID, in registry: LocalLibraryRegistry, allowsExpiredLeaseTakeover: Bool
    ) async throws -> OpenedPackage {
        let resolved = try registry.resolve(instanceID)
        var opened = try Self.openBlocking(
            at: resolved.url, asynchronousIndexLoading: true,
            leasePolicy: PortablePackageLeasePolicy.defaultForOpen(
                instanceID: instanceID, kind: resolved.entry.kind)
        ) { _ in
            allowsExpiredLeaseTakeover
        }
        opened.instanceID = instanceID
        opened.libraryAccess = resolved.access
        guard opened.package.manifest.libraryID == resolved.logicalLibraryID else {
            opened.releaseUnbound()
            throw LocalLibraryRegistryError.displacedPackage(instanceID: instanceID)
        }
        return opened
    }

    @concurrent
    func open(at url: URL, allowsExpiredLeaseTakeover: Bool) async throws -> OpenedPackage {
        try Task.checkCancellation()
        // Cancellation cannot interrupt this call: recovery checksums staged files and the
        // filesystem calls block. A cancelled open is therefore detected by the caller after the
        // fact, which releases the lease instead of binding it.
        return try Self.openBlocking(at: url, asynchronousIndexLoading: true) { _ in
            allowsExpiredLeaseTakeover
        }
    }

    /// Acquires the lease, recovering a dead or (confirmed) expired writer first.
    nonisolated static func openBlocking(
        at url: URL,
        asynchronousIndexLoading: Bool,
        leasePolicy: PortablePackageLeasePolicy? = nil,
        confirmTakeover: (PortablePackageLeaseInfo) -> Bool
    ) throws -> OpenedPackage {
        func acquire(recoverExpiredLease: Bool = false) throws -> OpenedPackage {
            try PortableLibrarySession.acquire(
                at: url, now: Date(), recoverExpiredLease: recoverExpiredLease,
                asynchronousIndexLoading: asynchronousIndexLoading, leasePolicy: leasePolicy)
        }
        do {
            return try acquire()
        } catch let error as PortablePackageLeaseError {
            switch error {
            case .contended(let info) where info.localWriterState == .dead:
                try PortablePackageLease.recoverDeadWriter(at: url)
                var opened = try acquire()
                opened.recoveredPreviousWriter = true
                return opened
            case .expired(let info):
                let shouldRecover: Bool
                switch info.localWriterState {
                case .dead:
                    shouldRecover = true
                case .live, .remoteOrUnknown:
                    shouldRecover = confirmTakeover(info)
                }
                guard shouldRecover else { throw error }
                var opened = try acquire(recoverExpiredLease: true)
                opened.recoveredPreviousWriter = true
                return opened
            default:
                throw error
            }
        }
    }
}
