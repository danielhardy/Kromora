import Foundation

extension PortableLibraryPackage {
    /// Publishes a manifest migration as one package transaction (P2-03, contract rule 7).
    ///
    /// The transform mutates a copy of the current manifest; the logical `libraryID` must be
    /// preserved, and the result must pass the same validation and admission gate as any open,
    /// so this build cannot publish a format it cannot itself read. Before anything is staged,
    /// the current manifest bytes are copied to package recovery storage and verified by
    /// read-back; that copy is returned for the caller to keep until the migrated package has
    /// been reopened and validated, then delete. The migrated manifest is staged in the
    /// transaction journal and published by the transaction machinery, which publishes
    /// `manifest.json` last and rolls every staged file back to its pre-migration bytes if
    /// the commit fails before its commit marker, so an interrupted migration leaves the
    /// pre-migration package selectable and recoverable. `stageAdditionalFiles` stages any
    /// further files the migration must publish atomically with the manifest.
    ///
    /// The returned copy is inside `Recovery/PreMigration`. Deleting it is the caller's
    /// decision after reopen validation; it remains after a transaction has started, even
    /// when that transaction needs recovery.
    @discardableResult
    func migrateManifest(
        lease: PortablePackageLease,
        now: Date = Date(),
        faultInjector: PortablePackageFaultInjector? = nil,
        transform: @Sendable (inout PortablePackageManifest) throws -> Void,
        stageAdditionalFiles: (@Sendable (inout PortablePackageTransaction) throws -> Void)? = nil
    ) throws -> URL {
        try lease.withWriterMutationLock {
            try migrateManifestUnderWriterLock(
                lease: lease, now: now, faultInjector: faultInjector,
                transform: transform, stageAdditionalFiles: stageAdditionalFiles)
        }
    }

    private func migrateManifestUnderWriterLock(
        lease: PortablePackageLease,
        now: Date,
        faultInjector: PortablePackageFaultInjector?,
        transform: (inout PortablePackageManifest) throws -> Void,
        stageAdditionalFiles: ((inout PortablePackageTransaction) throws -> Void)?
    ) throws -> URL {
        // Read the manifest as it is on disk now, not as this value cached it at open.
        let current = try Self.openForQuery(at: rootURL).manifest
        var migrated = current
        try transform(&migrated)
        guard migrated.libraryID == current.libraryID else {
            throw PortablePackageError.invalidManifest(
                "a migration must preserve the logical library ID")
        }
        // Admission included: a migration target this build cannot read is refused here,
        // before a copy is made or anything is staged.
        try validateManifest(migrated)
        let migratedData = try encodedManifest(migrated)

        let transactionID = UUID()
        let copyDirectory = rootURL.appendingPathComponent("Recovery/PreMigration")
        try FileManager.default.createDirectory(
            at: copyDirectory, withIntermediateDirectories: true)
        let preMigrationCopyURL = copyDirectory.appendingPathComponent(
            "\(transactionID.uuidString).manifest.json")
        let currentData = try Data(
            contentsOf: try packageURL(for: "manifest.json"))
        try writeDurably(currentData, to: preMigrationCopyURL)
        guard (try? Data(contentsOf: preMigrationCopyURL)) == currentData else {
            try? FileManager.default.removeItem(at: preMigrationCopyURL)
            throw PortablePackageError.invalidManifest("pre-migration copy could not be verified")
        }

        var transaction: PortablePackageTransaction
        do {
            transaction = try beginTransaction(
                lease: lease, transactionID: transactionID, now: now,
                faultInjector: faultInjector)
        } catch {
            try? FileManager.default.removeItem(at: preMigrationCopyURL)
            throw error
        }
        do {
            try transaction.stage(data: migratedData, at: "manifest.json")
            if let stageAdditionalFiles {
                try stageAdditionalFiles(&transaction)
            }
            try transaction.commit(now: now)
        } catch {
            // Rollback restores every staged file (manifest included) from its journal
            // backup; the verified copy in Recovery/PreMigration remains as a second resort.
            try? transaction.abort(now: now)
            throw error
        }
        return preMigrationCopyURL
    }
}
