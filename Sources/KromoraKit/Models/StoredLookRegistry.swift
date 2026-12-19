import Foundation
import os.lock

/// The Look a saved package revision was written with, as the package alone can reproduce it.
///
/// `EditDocument` stores only a `LUTID`. A path or starter ID names whatever file currently sits
/// there, so a moved profile, a deleted cube, or a file replaced in place would change an old
/// revision's pixels. The revision's content-addressed `PortablePackageLookReference` names the
/// exact bytes, and the package owns them under `Looks/<sha256>.cube`.
enum StoredLook: Sendable, Equatable {
    /// The embedded bytes were read, verified against the stored hash, and parsed.
    case embedded(CubeLUT)
    /// The revision names embedded bytes that could not be loaded (missing, corrupt, unparsable).
    /// Only a library Look with exactly these bytes may stand in; anything else would present a
    /// different grade as the saved one.
    case unavailable(id: LUTID, contentHash: String)

    var lutID: LUTID {
        switch self {
        case .embedded(let look): return look.lutID
        case .unavailable(let id, _): return id
        }
    }

    var contentHash: String {
        switch self {
        case .embedded(let look): return look.contentHash
        case .unavailable(_, let hash): return hash
        }
    }
}

/// Thread-safe, synchronous view of each asset's current stored Look.
///
/// `EditDocumentStore` (an actor) publishes here whenever it loads, saves or navigates to a
/// revision; the editor, thumbnails, preview admission, warm-up and export read it from the main
/// actor without awaiting. An asset with no entry has no embedded reference (a legacy revision, no
/// Look, or never loaded), so callers fall back to the Look library for it.
///
/// **Bounded parsed tables.** A parsed `CubeLUT` holds its whole table, and preview prefetch and
/// batch export load far more photos than the editor shows. The registry therefore keeps at most
/// `residentCapacity` package-backed tables, least recently used first. Its working set is the
/// photo being edited plus the prefetch and thumbnail window that is loaded right before it is
/// read. An evicted asset keeps its content-addressed reference, and the next read reparses that
/// blob from the package on the calling thread, so resolution stays synchronous and exact. The
/// reparse is verified against the stored hash, and nothing else may stand in for the table, so
/// eviction can change cost but never pixels. Adopted browser Looks have no package reference
/// until the next save, so they are pinned rather than evicted; the store already retains their
/// bytes until then.
final class StoredLookRegistry: Sendable {
    static let defaultResidentCapacity = 32

    /// Parses the verified blob that `reference` names. It runs on the reading thread when an
    /// evicted Look is read again, so it must read only the package, and it must verify the bytes.
    typealias Reloader = @Sendable (LUTID, PortablePackageLookReference) -> StoredLook

    private enum Entry {
        /// No package reference to reload from (a browser adoption not yet saved), or no table at
        /// all (`.unavailable`). Never evicted.
        case pinned(StoredLook)
        /// A package-backed table in the resident working set.
        case resident(CubeLUT, PortablePackageLookReference)
        /// A package-backed Look whose table was released. It reloads from `reference` on read.
        case released(LUTID, PortablePackageLookReference)
    }

    private enum Read {
        case look(StoredLook?)
        case reload(LUTID, PortablePackageLookReference, Reloader?)
    }

    private struct State: Sendable {
        var entries: [PortablePhotoAssetID: Entry] = [:]
        /// Assets with a `.resident` entry, least recently used first.
        var residentOrder: [PortablePhotoAssetID] = []
        var reloader: Reloader?

        mutating func touch(_ assetID: PortablePhotoAssetID) {
            residentOrder.removeAll { $0 == assetID }
            residentOrder.append(assetID)
        }

        mutating func install(
            _ look: StoredLook?, for assetID: PortablePhotoAssetID,
            reference: PortablePackageLookReference?, capacity: Int
        ) {
            residentOrder.removeAll { $0 == assetID }
            guard let look else {
                entries.removeValue(forKey: assetID)
                return
            }
            guard case .embedded(let table) = look, let reference else {
                entries[assetID] = .pinned(look)
                return
            }
            entries[assetID] = .resident(table, reference)
            residentOrder.append(assetID)
            while residentOrder.count > capacity {
                let victim = residentOrder.removeFirst()
                if case .resident(let evicted, let victimReference)? = entries[victim] {
                    entries[victim] = .released(evicted.lutID, victimReference)
                }
            }
        }
    }

    private let residentCapacity: Int
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(residentCapacity: Int = StoredLookRegistry.defaultResidentCapacity) {
        self.residentCapacity = max(1, residentCapacity)
    }

    /// Supplies the package reader for evicted Looks. The store calls this as soon as it knows its
    /// package, before it publishes anything that could be evicted.
    func setReloader(_ reloader: @escaping Reloader) {
        state.withLock { $0.reloader = reloader }
    }

    func storedLook(for assetID: PortablePhotoAssetID) -> StoredLook? {
        let read = state.withLock { state -> Read in
            switch state.entries[assetID] {
            case nil:
                return .look(nil)
            case .pinned(let look)?:
                return .look(look)
            case .resident(let table, _)?:
                state.touch(assetID)
                return .look(.embedded(table))
            case .released(let lutID, let reference)?:
                return .reload(lutID, reference, state.reloader)
            }
        }
        switch read {
        case .look(let look):
            return look
        case .reload(let lutID, let reference, let reloader):
            // Parsed outside the lock: the reader touches the package.
            let look =
                reloader?(lutID, reference)
                ?? .unavailable(id: lutID, contentHash: reference.contentHash)
            state.withLock { state in
                // Re-residency only if the asset still holds this released Look. A newer publish
                // has already replaced it, and that value stays.
                guard case .released(let currentID, let currentReference)? = state.entries[assetID],
                    currentID == lutID, currentReference == reference
                else { return }
                state.install(
                    look, for: assetID, reference: reference, capacity: residentCapacity
                )
            }
            return look
        }
    }

    /// Publishes `look` for `assetID`. `reference` is the package reference the Look was read from.
    /// Nil marks an adoption that has no package reference yet, so the entry is pinned.
    func set(
        _ look: StoredLook?, for assetID: PortablePhotoAssetID,
        reference: PortablePackageLookReference? = nil
    ) {
        state.withLock {
            $0.install(look, for: assetID, reference: reference, capacity: residentCapacity)
        }
    }

    /// True when `assetID` already has `lutID`'s table resident for `reference`, so a publish needs
    /// no reparse. A released entry is not resident, and a publish brings it back.
    func isResident(
        _ lutID: LUTID, reference: PortablePackageLookReference, for assetID: PortablePhotoAssetID
    ) -> Bool {
        state.withLock { state in
            guard case .resident(let table, let residentReference)? = state.entries[assetID] else {
                return false
            }
            return table.lutID == lutID && residentReference == reference
        }
    }

    /// Assets with any entry, including released and pinned Looks.
    var count: Int { state.withLock { $0.entries.count } }

    /// Parsed tables currently held. Never exceeds `residentCapacity`.
    var residentCount: Int { state.withLock { $0.residentOrder.count } }
}
