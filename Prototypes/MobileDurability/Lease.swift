// Included in the generated transaction source. This lease is intentionally a research adapter.
enum MobileLeaseError: Error, Equatable {
    case busy, unavailable, uncertain, stale
}

struct MobileWriterMarker: Codable, Equatable {
    let version: Int
    let instanceID: UUID
    let ownerID: UUID
}

final class PortablePackageLease {
    // The registry uses the locked inode, including aliases of the same directory.
    private static let registry = OSAllocatedUnfairLock(initialState: Set<String>())
    let packageRoot: URL
    let marker: MobileWriterMarker
    private let inodeKey: String
    private var descriptor: Int32
    private let gate = NSRecursiveLock()
    private let isAvailable: () -> Bool

    private init(root: URL, marker: MobileWriterMarker, descriptor: Int32,
                 inodeKey: String, isAvailable: @escaping () -> Bool) {
        packageRoot = root
        self.marker = marker
        self.descriptor = descriptor
        self.inodeKey = inodeKey
        self.isAvailable = isAvailable
    }

    static func acquire(at root: URL, instanceID: UUID,
                        isAvailable: @escaping () -> Bool = { true }) throws -> PortablePackageLease {
        guard isAvailable() else { throw MobileLeaseError.unavailable }
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw MobileLeaseError.uncertain }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            close(fd)
            throw MobileLeaseError.uncertain
        }
        let key = "\(info.st_dev):\(info.st_ino)"
        guard registry.withLock({ $0.insert(key).inserted }) else {
            close(fd)
            throw MobileLeaseError.busy
        }
        do {
            while flock(fd, LOCK_EX | LOCK_NB) != 0 {
                if errno == EINTR { continue }
                throw errno == EWOULDBLOCK ? MobileLeaseError.busy : MobileLeaseError.uncertain
            }
            let markerURL = root.appendingPathComponent("manifest.lock")
            // The local instance registry is the source of the instance ID. An unknown,
            // malformed, unreadable or transferred legacy lock is a recovery stop.
            do {
                let old = try PackageJSONCoder.decode(
                    MobileWriterMarker.self, from: Data(contentsOf: markerURL))
                guard old.version == 1, old.instanceID == instanceID else { throw MobileLeaseError.uncertain }
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                // Missing is permissible only for the already validated app-local root.
            } catch {
                throw MobileLeaseError.uncertain
            }
            guard isAvailable() else { throw MobileLeaseError.unavailable }
            _ = try PortablePackageTransaction.recover(at: root)
            let marker = MobileWriterMarker(version: 1, instanceID: instanceID, ownerID: UUID())
            try writeDurably(PackageJSONCoder.encode(marker), to: markerURL)
            return PortablePackageLease(root: root, marker: marker, descriptor: fd,
                                        inodeKey: key, isAvailable: isAvailable)
        } catch {
            close(fd)
            registry.withLock { _ = $0.remove(key) }
            throw error
        }
    }

    func assertOwnership(at date: Date, faultInjector: PortablePackageFaultInjector? = nil) throws {
        try gate.withLock {
            try faultInjector?.check(.leaseLoss)
            guard descriptor >= 0 else { throw MobileLeaseError.stale }
            guard isAvailable() else { throw MobileLeaseError.unavailable }
            var current = stat()
            guard lstat(packageRoot.path, &current) == 0,
                  "\(current.st_dev):\(current.st_ino)" == inodeKey else {
                throw MobileLeaseError.stale
            }
            let data = try Data(contentsOf: packageRoot.appendingPathComponent("manifest.lock"))
            guard try PackageJSONCoder.decode(MobileWriterMarker.self, from: data) == marker else {
                throw MobileLeaseError.stale
            }
            // Dates are diagnostics only. A suspended holder remains the owner.
        }
    }

    func withOwnershipFence<T>(
        at date: Date, faultInjector: PortablePackageFaultInjector? = nil,
        afterOwnershipCheck: @Sendable () throws -> Void = {}, _ body: () throws -> T
    ) throws -> T {
        try gate.withLock {
            try assertOwnership(at: date, faultInjector: faultInjector)
            try afterOwnershipCheck()
            return try body()
        }
    }

    // Call only after the worker has drained. Leave the marker as a crash-style
    // witness so the next owner runs recovery even when the old lease was released.
    func closeSession() {
        gate.withLock {
            guard descriptor >= 0 else { return }
            close(descriptor)
            descriptor = -1
            let key = inodeKey
            Self.registry.withLock { _ = $0.remove(key) }
        }
    }

    deinit { closeSession() }
}

// Use the production durable-write primitive for the standalone checkpoint record.
func persistProbeIntent(_ data: Data, to url: URL) throws {
    try writeDurably(data, to: url)
}
