// Compile-only probe for the CloudKit proposal's API surface (P0-12). Nothing is executed
// against a container: no entitlement, account or network is involved.
import CloudKit
import Foundation

/// Actor-confined delegate: CloudKit objects never leave the sync actor (proposal §5.1).
actor SyncEngineDelegateProbe: CKSyncEngineDelegate {
    let mediaZoneID: CKRecordZone.ID

    init(mediaZoneID: CKRecordZone.ID) {
        self.mediaZoneID = mediaZoneID
    }

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {}

    func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext,
        syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        nil
    }

    // Gate G1 at the API level: keep the Media zone out of the automatic library fetch.
    func nextFetchChangesOptions(
        _ context: CKSyncEngine.FetchChangesContext,
        syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.FetchChangesOptions {
        CKSyncEngine.FetchChangesOptions(scope: .allExcluding([mediaZoneID]))
    }
}

/// Gate G2 at the type level: the engine is built from a private database and a delegate with
/// no concurrency opt-outs. `automaticallySync` is set explicitly for the manual-fetch fallback.
func makeLibrarySyncEngine(
    database: CKDatabase,
    delegate: SyncEngineDelegateProbe
) -> CKSyncEngine {
    var configuration = CKSyncEngine.Configuration(
        database: database,
        stateSerialization: nil,
        delegate: delegate
    )
    configuration.automaticallySync = false
    return CKSyncEngine(configuration)
}

/// Record and asset shapes from proposal §5.3: encrypted head document plus a verified original.
func makeAssetRecord(
    assetID: UUID,
    zoneID: CKRecordZone.ID,
    headDocument: Data,
    originalURL: URL
) -> CKRecord {
    let recordID = CKRecord.ID(recordName: assetID.uuidString.lowercased(), zoneID: zoneID)
    let record = CKRecord(recordType: "Asset", recordID: recordID)
    record.encryptedValues["headDocument"] = headDocument
    record["originalContentHash"] = "0000" as CKRecordValue
    record["originalByteCount"] = NSNumber(value: 0)
    record["originalFile"] = CKAsset(fileURL: originalURL)
    return record
}
