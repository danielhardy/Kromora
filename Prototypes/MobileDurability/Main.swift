import Foundation
import UIKit
import os.lock

enum ProbeError: Error { case failed(String) }

func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    guard try condition() else { throw ProbeError.failed(message) }
}

func expectFailure(_ action: () throws -> Void, matching expected: MobileLeaseError) throws {
    do {
        try action()
        throw ProbeError.failed("expected \(expected)")
    } catch let error as MobileLeaseError where error == expected {}
}

final class Availability {
    var available = true
}

struct Probe {
    let output: URL
    let instance = UUID(uuidString: "F2418D9E-96FD-44C4-8020-E4061F1BC3D5")!
    let old = Data("acknowledged revision A".utf8)
    let new = Data("pending revision B".utf8)
    let path = "Assets/record.json"

    func root(_ name: String) -> URL { output.appendingPathComponent(name) }

    func create(_ name: String) throws -> URL {
        let url = root(name)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("Assets"),
                                                withIntermediateDirectories: true)
        try write(old, to: url.appendingPathComponent(path))
        return url
    }

    func write(_ data: Data, to url: URL) throws {
        try data.write(to: url)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.synchronize()
    }

    func verify(_ root: URL, equals bytes: Data) throws {
        try require(Data(contentsOf: root.appendingPathComponent(path)) == bytes, "revision bytes")
        for relativePath in ["Recovery/Transactions", "Recovery/Staging"] {
            let directory = root.appendingPathComponent(relativePath)
            if FileManager.default.fileExists(atPath: directory.path) {
                try require(FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty,
                            "cleanup of \(relativePath)")
            }
        }
    }

    func interrupt(_ root: URL, lease: PortablePackageLease,
                   boundary: PortablePackageTransactionBoundary) throws {
        var txn = try PortablePackageTransaction.begin(at: root, lease: lease,
            faultInjector: PortablePackageFaultInjector(failingAt: boundary))
        do {
            try txn.stage(data: new, at: path)
            try txn.commit()
            throw ProbeError.failed("boundary did not fire: \(boundary)")
        } catch PortablePackageTransactionError.injectedFailure(let reached) where reached == boundary {}
    }

    func acquire(_ root: URL) throws -> PortablePackageLease {
        try PortablePackageLease.acquire(at: root, instanceID: instance)
    }

    func run() throws -> [String] {
        var lines: [String] = []
        for boundary in [PortablePackageTransactionBoundary.diskFull, .stage, .flush,
                         .checksum, .publish, .leaseLoss] {
            let url = try create(boundary.rawValue)
            let lease = try acquire(url)
            try interrupt(url, lease: lease, boundary: boundary)
            lease.closeSession()
            let recovered = try acquire(url)
            try verify(url, equals: old)
            recovered.closeSession()
            lines.append("PASS rollback after \(boundary.rawValue)")
        }
        let url = try create("ownership")
        let lease = try acquire(url)
        try lease.assertOwnership(at: Date().addingTimeInterval(3600))
        try expectFailure({ _ = try acquire(url) }, matching: .busy)
        // A different open file description is also rejected by the OS, independently of registry.
        let fd = open(url.path, O_RDONLY | O_DIRECTORY)
        try require(fd >= 0, "second directory open")
        let result = flock(fd, LOCK_EX | LOCK_NB)
        let reason = errno
        close(fd)
        try require(result != 0 && reason == EWOULDBLOCK, "kernel excludes second descriptor")
        var stale = try PortablePackageTransaction.begin(at: url, lease: lease)
        try stale.stage(data: new, at: path)
        let previous = lease.marker
        lease.closeSession()
        let next = try acquire(url)
        try require(previous.ownerID != next.marker.ownerID, "fresh session token")
        try expectFailure({ try lease.assertOwnership(at: .now) }, matching: .stale)
        try expectFailure({ try stale.commit() }, matching: .stale)
        try expectFailure({ try stale.abort() }, matching: .stale)
        try verify(url, equals: old)
        var txn = try PortablePackageTransaction.begin(at: url, lease: next)
        try txn.stage(data: new, at: path)
        try txn.commit()
        next.closeSession()
        let reopened = try acquire(url)
        try verify(url, equals: new)
        reopened.closeSession()
        lines.append("PASS expiry ignored, registry and kernel contention, stale commit and abort denied, acknowledged commit")

        let protected = try create("protection")
        let availability = Availability()
        let protectedLease = try PortablePackageLease.acquire(at: protected, instanceID: instance,
            isAvailable: { availability.available })
        try interrupt(protected, lease: protectedLease, boundary: .publish)
        availability.available = false
        try expectFailure({ try protectedLease.assertOwnership(at: .now) }, matching: .unavailable)
        protectedLease.closeSession()
        try expectFailure({
            _ = try PortablePackageLease.acquire(at: protected, instanceID: instance,
                isAvailable: { availability.available })
        }, matching: .unavailable)
        try require(Data(contentsOf: protected.appendingPathComponent(path)) == new,
                    "unavailable recovery left interrupted bytes untouched")
        availability.available = true
        let recovered = try acquire(protected)
        try verify(protected, equals: old)
        recovered.closeSession()
        lines.append("PASS modeled protection denial pauses writes and recovery; unlock recovers")

        let uncertain = try create("uncertain")
        let marker = uncertain.appendingPathComponent("manifest.lock")
        guard let macLock = Bundle.main.url(forResource: "MacLock", withExtension: "json") else {
            throw ProbeError.failed("missing Mac lock fixture")
        }
        let legacy = try Data(contentsOf: macLock)
        try write(legacy, to: marker)
        try expectFailure({ _ = try acquire(uncertain) }, matching: .uncertain)
        try require(Data(contentsOf: marker) == legacy, "legacy lock preserved")
        try write(Data("invalid marker".utf8), to: marker)
        try expectFailure({ _ = try acquire(uncertain) }, matching: .uncertain)
        try require(Data(contentsOf: marker) == Data("invalid marker".utf8), "malformed lock preserved")
        lines.append("PASS Mac-encoded expired legacy lock and malformed lock rejected without mutation")
        let wrongInstance = try create("wrong-instance")
        let wrongLease = try acquire(wrongInstance)
        wrongLease.closeSession()
        try expectFailure({
            _ = try PortablePackageLease.acquire(at: wrongInstance, instanceID: UUID())
        }, matching: .uncertain)
        lines.append("PASS marker from a different local instance rejected")

        let retryRoot = try create("rollback-retry")
        let retryLease = try acquire(retryRoot)
        try interrupt(retryRoot, lease: retryLease, boundary: .publish)
        do {
            _ = try retryLease.withOwnershipFence(at: .now) {
                try PortablePackageTransaction.recover(at: retryRoot) { point in
                    if point == .afterRestoreMove(entry: .file, path: path) {
                        throw ProbeError.failed("interrupted rollback after restore rename")
                    }
                }
            }
            throw ProbeError.failed("missing restore fault")
        } catch ProbeError.failed("interrupted rollback after restore rename") {}
        retryLease.closeSession()
        let retried = try acquire(retryRoot)
        try verify(retryRoot, equals: old)
        retried.closeSession()
        lines.append("PASS interrupted rollback retried after restored-file rename")

        let relocated = try create("relocation")
        let originalLease = try acquire(relocated)
        try interrupt(relocated, lease: originalLease, boundary: .publish)
        originalLease.closeSession()
        let moved = root("relocated")
        try FileManager.default.moveItem(at: relocated, to: moved)
        do {
            _ = try acquire(moved)
            throw ProbeError.failed("absolute backup path accepted after root relocation")
        } catch PortablePackageTransactionError.unsafeJournal {}
        try require(Data(contentsOf: moved.appendingPathComponent(path)) == new,
                    "relocation rejection preserved interrupted state")
        try FileManager.default.moveItem(at: moved, to: relocated)
        let movedBack = try acquire(relocated)
        try verify(relocated, equals: old)
        movedBack.closeSession()
        lines.append("PASS existing absolute backup path rejects relocated dirty package; recover at original path")

        let migration = try create("migration")
        let manifestURL = migration.appendingPathComponent("manifest.json")
        let first = PortablePackageManifest()
        var second = first
        second.formatVersion = 2
        let firstBytes = try PackageJSONCoder.encode(first)
        let secondBytes = try PackageJSONCoder.encode(second)
        try write(firstBytes, to: manifestURL)
        for failingPublishCount in [1, 2] {
            let migrationLease = try acquire(migration)
            let publications = OSAllocatedUnfairLock(initialState: 0)
            let fault = PortablePackageFaultInjector { boundary in
                guard boundary == .publish else { return }
                let count = publications.withLock {
                    $0 += 1
                    return $0
                }
                if count == failingPublishCount {
                    throw PortablePackageTransactionError.injectedFailure(.publish)
                }
            }
            var mutation = try PortablePackageTransaction.begin(at: migration,
                packageID: first.libraryID, lease: migrationLease, faultInjector: fault)
            try mutation.stage(data: new, at: path)
            try mutation.stage(data: secondBytes, at: "manifest.json")
            do {
                try mutation.commit()
                throw ProbeError.failed("migration fault missing")
            } catch PortablePackageTransactionError.injectedFailure(.publish) {}
            migrationLease.closeSession()
            let recoveredMigration = try acquire(migration)
            try verify(migration, equals: old)
            try require(Data(contentsOf: manifestURL) == firstBytes, "old manifest preserved")
            recoveredMigration.closeSession()
        }
        let migrationRecovery = try acquire(migration)
        var retry = try PortablePackageTransaction.begin(at: migration,
            packageID: first.libraryID, lease: migrationRecovery)
        try retry.stage(data: new, at: path)
        try retry.stage(data: secondBytes, at: "manifest.json")
        try retry.commit()
        migrationRecovery.closeSession()
        let migrationReopen = try acquire(migration)
        try verify(migration, equals: new)
        try require(Data(contentsOf: manifestURL) == secondBytes, "committed manifest preserved")
        migrationReopen.closeSession()
        lines.append("PASS modeled migration rollback before and after manifest publish; successful retry")

        try cleanMacSnapshot()
        lines.append("PASS Mac-encoded clean manifest remains identical across independent local instances")

        try missingManifestGap()
        lines.append("PASS observed recovery stop preserves missing-manifest backup gap")

        try committedJournalCleanup()
        lines.append("PASS committed journal cleanup retains published revision")

        try checkpointReplay()
        lines.append("PASS durable checkpoint replay, idempotence and conflicting base preservation")

        return lines
    }

    func cleanMacSnapshot() throws {
        guard let source = Bundle.main.url(forResource: "MacManifest", withExtension: "json") else {
            throw ProbeError.failed("missing Mac manifest fixture")
        }
        let bytes = try Data(contentsOf: source)
        let manifest = try PackageJSONCoder.decode(PortablePackageManifest.self, from: bytes)
        try require(manifest.libraryID.uuidString == "DA0E78A5-5FC8-423B-8A34-DA9E44D620CF",
                    "Mac fixture logical ID")
        let first = try create("mac-snapshot-a")
        let second = try create("mac-snapshot-b")
        try write(bytes, to: first.appendingPathComponent("manifest.json"))
        try write(bytes, to: second.appendingPathComponent("manifest.json"))
        let firstLease = try acquire(first)
        let secondLease = try PortablePackageLease.acquire(at: second, instanceID: UUID())
        try require(firstLease.marker.instanceID != secondLease.marker.instanceID, "local identity")
        try require(Data(contentsOf: first.appendingPathComponent("manifest.json")) == bytes,
                    "first copy manifest preserved")
        try require(Data(contentsOf: second.appendingPathComponent("manifest.json")) == bytes,
                    "second copy manifest preserved")
        firstLease.closeSession()
        secondLease.closeSession()
    }

    // Build exact journal states for two internal rename/cleanup gaps that the
    // existing fault injector cannot reach. These are synthetic crash fixtures.
    func missingManifestGap() throws {
        let url = try create("manifest-gap")
        let manifest = PortablePackageManifest()
        let bytes = try PackageJSONCoder.encode(manifest)
        let manifestURL = url.appendingPathComponent("manifest.json")
        try write(bytes, to: manifestURL)
        let lease = try acquire(url)
        var txn = try PortablePackageTransaction.begin(at: url,
            packageID: manifest.libraryID, lease: lease)
        var candidate = manifest
        candidate.formatVersion = 2
        let proposed = try PackageJSONCoder.encode(candidate)
        let staged = try txn.stage(data: proposed, at: "manifest.json")
        let staging = "Recovery/Staging/\(txn.transactionID.uuidString)"
        let backupPath = staging + "/Backups/0/manifest.json"
        let backup = url.appendingPathComponent(backupPath)
        let journalURL = url.appendingPathComponent("Recovery/Transactions/\(txn.transactionID.uuidString).json")
        let journal = PortablePackageTransactionJournal(transactionID: txn.transactionID,
            packageID: manifest.libraryID, createdAt: .now, stagingDirectory: staging,
            files: [PortablePackageTransactionFile(relativePath: "manifest.json",
                stagingPath: staging + "/manifest.json", backupPath: backupPath,
                byteCount: staged.byteCount, stagedChecksum: staged.checksum,
                publicationState: .started)], state: .publishing)
        try persistProbeIntent(PackageJSONCoder.encode(journal), to: journalURL)
        try FileManager.default.createDirectory(at: backup.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: manifestURL, to: backup)
        lease.closeSession()
        do {
            _ = try acquire(url)
            throw ProbeError.failed("missing manifest was unexpectedly recovered")
        } catch PortablePackageTransactionError.unsafeJournal {}
        try require(Data(contentsOf: backup) == bytes, "pre-migration backup preserved")
        try require(FileManager.default.fileExists(atPath: journalURL.path), "journal preserved")
    }

    func committedJournalCleanup() throws {
        let url = try create("committed-cleanup")
        let lease = try acquire(url)
        var txn = try PortablePackageTransaction.begin(at: url, lease: lease,
            faultInjector: PortablePackageFaultInjector(failingAt: .publish))
        try txn.stage(data: new, at: path)
        do {
            try txn.commit()
            throw ProbeError.failed("publish fault missing")
        } catch PortablePackageTransactionError.injectedFailure(.publish) {}
        let journalURL = url.appendingPathComponent("Recovery/Transactions/\(txn.transactionID.uuidString).json")
        var journal = try PackageJSONCoder.decode(PortablePackageTransactionJournal.self,
                                                   from: Data(contentsOf: journalURL))
        // One file was fully published; model the durable commit marker before cleanup.
        journal.state = .committed
        try persistProbeIntent(PackageJSONCoder.encode(journal), to: journalURL)
        lease.closeSession()
        let reopened = try acquire(url)
        try verify(url, equals: new)
        reopened.closeSession()
    }

    // Simplified revision model: the bytes stand for a single canonical revision ID.
    // The intent itself stays outside the package. Production must use actual asset IDs,
    // ancestry checks and a durable applied-operation ID in the canonical transaction.
    struct Intent: Codable {
        let instanceID: UUID
        let expected: Data
        let proposed: Data
    }

    enum ReplayResult { case committed, alreadyApplied, conflict }

    func replay(_ intent: Intent, at root: URL, lease: PortablePackageLease) throws -> ReplayResult {
        try require(intent.instanceID == instance, "intent instance")
        let current = try Data(contentsOf: root.appendingPathComponent(path))
        if current == intent.proposed { return .alreadyApplied }
        guard current == intent.expected else { return .conflict }
        var txn = try PortablePackageTransaction.begin(at: root, lease: lease)
        try txn.stage(data: intent.proposed, at: path)
        try txn.commit()
        return .committed
    }

    func checkpointReplay() throws {
        let url = try create("checkpoint")
        let intent = Intent(instanceID: instance, expected: old, proposed: new)
        let intentURL = output.appendingPathComponent("pending-intent.json")
        try persistProbeIntent(PackageJSONCoder.encode(intent), to: intentURL)
        let before = try acquire(url)
        before.closeSession() // modeled background checkpoint with no time to publish
        let after = try acquire(url)
        let stored = try PackageJSONCoder.decode(Intent.self, from: Data(contentsOf: intentURL))
        try require(replay(stored, at: url, lease: after) == .committed, "checkpoint replay")
        try require(replay(stored, at: url, lease: after) == .alreadyApplied, "idempotent replay")
        try verify(url, equals: new)
        let latest = Data("newer independent revision C".utf8)
        var txn = try PortablePackageTransaction.begin(at: url, lease: after)
        try txn.stage(data: latest, at: path)
        try txn.commit()
        try require(replay(stored, at: url, lease: after) == .conflict, "conflicting replay")
        try verify(url, equals: latest)
        try require(FileManager.default.fileExists(atPath: intentURL.path), "retain conflict intent")
        after.closeSession()
    }

    func holdInterrupted() throws -> PortablePackageLease {
        let url = try create("kill")
        let lease = try acquire(url)
        // Establish A with an actual transaction acknowledgement before publishing B.
        var baseline = try PortablePackageTransaction.begin(at: url, lease: lease)
        try baseline.stage(data: old, at: path)
        try baseline.commit()
        try interrupt(url, lease: lease, boundary: .publish)
        try require(Data(contentsOf: url.appendingPathComponent(path)) == new, "partial publish")
        return lease
    }

    func recoverInterrupted() throws {
        let url = root("kill")
        let lease = try acquire(url)
        try verify(url, equals: old)
        lease.closeSession()
    }
}

@main
@MainActor
final class App: UIResponder, UIApplicationDelegate {}

@MainActor
final class Scene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var heldLease: PortablePackageLease?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        controller.view.backgroundColor = .systemBackground
        window.rootViewController = controller
        self.window = window
        window.makeKeyAndVisible()
        let output = URL.documentsDirectory.appendingPathComponent("Durability")
        let probe = Probe(output: output)
        let arguments = CommandLine.arguments
        let mode = arguments.contains("--recover") ? "recover" : "hold"
        do {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            var lines: [String]
            if mode == "recover" {
                try probe.recoverInterrupted()
                lines = ["PASS relaunch after termination restored acknowledged revision"]
            } else {
                lines = try probe.run()
                heldLease = try probe.holdInterrupted()
                lines.append("PASS pending publish parked with OS lock held")
            }
            try Data((lines.joined(separator: "\n") + "\n").utf8)
                .write(to: output.appendingPathComponent("\(mode).txt"), options: .atomic)
        } catch {
            try? Data("FAIL \(error)\n".utf8)
                .write(to: output.appendingPathComponent("\(mode).txt"), options: .atomic)
        }
    }
}
