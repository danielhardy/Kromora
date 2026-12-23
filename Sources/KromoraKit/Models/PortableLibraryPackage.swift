import Foundation

/// The package-level manifest for a portable Kromora library.
///
/// This is deliberately a value type. The package format is not the application's catalog and this
/// layer is not referenced by any view or view model. Later package phases can use these values as
/// their storage contract without making this format the canonical source of library state yet.
struct PortablePackageManifest: Codable, Equatable, Sendable {
    static let currentFormatVersion = 1
    static let currentShardCount = 256
    static let currentShardPrefixLength = 2
    /// The dotted-numeric reader version this build satisfies. A package whose
    /// `minimumReaderVersion` is numerically greater is refused before any shard is read, any
    /// journal is replayed or any lease is taken (P2-03 admission, contract rules 1-2).
    static let currentReaderVersion = "1.0"
    /// The newest `Recovery/` journal layout this build can replay. A newer layout is refused
    /// before recovery runs, because replaying an unknown journal could corrupt the package.
    static let supportedRecoveryFormatVersion = 1
    /// Feature flags set `true` that this build understands well enough to open. Empty today:
    /// no required feature has shipped, so every `true` flag is an unknown required feature and
    /// the package is refused. A flag set `false` or absent means unused and is always ignored.
    /// Shipping a required feature means adding it here in the same change that teaches this
    /// build to read it; removing an entry that has shipped is forbidden.
    static let requiredFeatureAllowlist: Set<String> = []

    var formatVersion: Int
    var libraryID: UUID
    var createdAt: Date
    var createdBy: String
    var writerVersion: String
    var minimumReaderVersion: String
    var membershipShardCount: Int
    var membershipShardPrefixLength: Int
    var featureFlags: [String: Bool]
    var recoveryFormatVersion: Int

    /// Raw top-level members written by a newer producer. They are not interpreted, but they are
    /// retained verbatim when this manifest is rewritten.
    var unknownJSONFields: [String: Data] = [:]

    init(
        formatVersion: Int = Self.currentFormatVersion,
        libraryID: UUID = UUID(),
        createdAt: Date = Date(),
        createdBy: String = "Kromora",
        writerVersion: String = PortablePackageManifest.currentReaderVersion,
        minimumReaderVersion: String = PortablePackageManifest.currentReaderVersion,
        membershipShardCount: Int = Self.currentShardCount,
        membershipShardPrefixLength: Int = Self.currentShardPrefixLength,
        featureFlags: [String: Bool] = [:],
        recoveryFormatVersion: Int = 1
    ) {
        self.formatVersion = formatVersion
        self.libraryID = libraryID
        self.createdAt = createdAt
        self.createdBy = createdBy
        self.writerVersion = writerVersion
        self.minimumReaderVersion = minimumReaderVersion
        self.membershipShardCount = membershipShardCount
        self.membershipShardPrefixLength = membershipShardPrefixLength
        self.featureFlags = featureFlags
        self.recoveryFormatVersion = recoveryFormatVersion
    }

    enum CodingKeys: String, CodingKey, CaseIterable {
        case formatVersion, libraryID, createdAt, createdBy, writerVersion, minimumReaderVersion
        case membershipShardCount, membershipShardPrefixLength, featureFlags, recoveryFormatVersion
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        formatVersion = try c.decode(Int.self, forKey: .formatVersion)
        libraryID = try c.decode(UUID.self, forKey: .libraryID)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        createdBy = try c.decode(String.self, forKey: .createdBy)
        writerVersion = try c.decode(String.self, forKey: .writerVersion)
        minimumReaderVersion = try c.decode(String.self, forKey: .minimumReaderVersion)
        membershipShardCount = try c.decode(Int.self, forKey: .membershipShardCount)
        membershipShardPrefixLength = try c.decode(Int.self, forKey: .membershipShardPrefixLength)
        featureFlags = try c.decode([String: Bool].self, forKey: .featureFlags)
        recoveryFormatVersion = try c.decode(Int.self, forKey: .recoveryFormatVersion)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(formatVersion, forKey: .formatVersion)
        try c.encode(libraryID, forKey: .libraryID)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(createdBy, forKey: .createdBy)
        try c.encode(writerVersion, forKey: .writerVersion)
        try c.encode(minimumReaderVersion, forKey: .minimumReaderVersion)
        try c.encode(membershipShardCount, forKey: .membershipShardCount)
        try c.encode(membershipShardPrefixLength, forKey: .membershipShardPrefixLength)
        try c.encode(featureFlags, forKey: .featureFlags)
        try c.encode(recoveryFormatVersion, forKey: .recoveryFormatVersion)
    }

    /// Numeric, component-wise comparison of dotted versions (`"1.10"` is greater than
    /// `"1.9"`, which a lexical comparison gets wrong). Missing components count as zero.
    /// Returns nil when either version is not dot-separated non-negative integers.
    static func versionComparison(_ lhs: String, _ rhs: String) -> ComparisonResult? {
        func components(_ version: String) -> [Int]? {
            guard !version.isEmpty else { return nil }
            var values: [Int] = []
            for part in version.split(separator: ".", omittingEmptySubsequences: false) {
                guard !part.isEmpty, part.allSatisfy({ $0.isNumber && $0.isASCII }),
                    let value = Int(part)
                else { return nil }
                values.append(value)
            }
            return values
        }
        guard let left = components(lhs), let right = components(rhs) else { return nil }
        for index in 0..<max(left.count, right.count) {
            let a = index < left.count ? left[index] : 0
            let b = index < right.count ? right[index] : 0
            if a != b { return a < b ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }

    /// Admission (contract rules 1-2): this build opens the package only when its format and
    /// recovery layouts are no newer than supported, its minimum reader version is no greater
    /// than this build's reader version, and every required feature flag is understood. Throws
    /// a typed `incompatiblePackage` before the caller reads a shard, replays a journal or
    /// takes a lease, so an incompatible package is never mutated by being opened.
    func evaluateCompatibility() throws {
        // Positivity here as well as in `validateManifest`: transaction recovery evaluates
        // admission without the structural checks, and a non-positive version is never a
        // format this build (or any build) wrote.
        guard formatVersion > 0 else {
            throw PortablePackageError.invalidManifest("formatVersion must be positive")
        }
        guard recoveryFormatVersion > 0 else {
            throw PortablePackageError.invalidManifest("recoveryFormatVersion must be positive")
        }
        guard formatVersion <= Self.currentFormatVersion else {
            throw PortablePackageError.incompatiblePackage(
                .unsupportedFormatVersion(
                    found: formatVersion, supported: Self.currentFormatVersion))
        }
        guard recoveryFormatVersion <= Self.supportedRecoveryFormatVersion else {
            throw PortablePackageError.incompatiblePackage(
                .unsupportedRecoveryFormatVersion(
                    found: recoveryFormatVersion,
                    supported: Self.supportedRecoveryFormatVersion))
        }
        guard
            let comparison = Self.versionComparison(
                minimumReaderVersion, Self.currentReaderVersion)
        else {
            throw PortablePackageError.invalidManifest(
                "minimumReaderVersion '\(minimumReaderVersion)' is not a dotted numeric version")
        }
        guard comparison != .orderedDescending else {
            throw PortablePackageError.incompatiblePackage(
                .minimumReaderVersion(
                    required: minimumReaderVersion, supported: Self.currentReaderVersion))
        }
        for key in featureFlags.keys.sorted()
        where featureFlags[key] == true && !Self.requiredFeatureAllowlist.contains(key) {
            throw PortablePackageError.incompatiblePackage(.unsupportedRequiredFeature(key))
        }
    }
}

/// Numeric capture settings denormalized for Library range filters. A nil field means the
/// original carries no such value; the whole struct being absent from a summary means the original
/// has not been read yet.
struct PortablePackageCaptureSettings: Codable, Equatable, Hashable, Sendable {
    /// Physical focal length in millimetres.
    var focalLength: Double?
    var iso: Int?
    /// Aperture as an f-number.
    var aperture: Double?
    /// Members written by a newer producer, retained so a rewrite by this build does not
    /// delete them (P2-03). Excluded from equality and hashing: identity is the known
    /// capture values, not uninterpreted additive data.
    var unknownJSONValues: [String: PortablePackageRawJSONValue] = [:]

    init(
        focalLength: Double? = nil, iso: Int? = nil, aperture: Double? = nil,
        unknownJSONValues: [String: PortablePackageRawJSONValue] = [:]
    ) {
        self.focalLength = focalLength
        self.iso = iso
        self.aperture = aperture
        self.unknownJSONValues = unknownJSONValues
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.focalLength == rhs.focalLength && lhs.iso == rhs.iso
            && lhs.aperture == rhs.aperture
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(focalLength)
        hasher.combine(iso)
        hasher.combine(aperture)
    }

    private enum KnownKeys {
        static let all: Set<String> = ["focalLength", "iso", "aperture"]
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: PortablePackageDynamicKey.self)
        focalLength = try c.decodeIfPresent(Double.self, forKey: "focalLength")
        iso = try c.decodeIfPresent(Int.self, forKey: "iso")
        aperture = try c.decodeIfPresent(Double.self, forKey: "aperture")
        unknownJSONValues = try c.decodeUnknownJSONValues(excludingKnownKeys: KnownKeys.all)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: PortablePackageDynamicKey.self)
        try c.encodeIfPresent(focalLength, forKey: "focalLength")
        try c.encodeIfPresent(iso, forKey: "iso")
        try c.encodeIfPresent(aperture, forKey: "aperture")
        try c.encodeUnknownJSONValues(unknownJSONValues)
    }

    init(_ metadata: ImageMetadata) {
        self.init(
            focalLength: metadata.focalLengthValue, iso: metadata.isoValue,
            aperture: metadata.apertureValue
        )
    }
}

/// The denormalised fields available without opening an asset record.
struct PortablePackageAssetSummary: Codable, Equatable, Hashable, Sendable {
    var captureDate: String?
    /// Sortable "yyyy-MM-dd'T'HH:mm:ss" capture time (camera-local, no zone) for the Library date
    /// range facet; `captureDate` is a locale-formatted display string and is not comparable. Nil
    /// means the original has not been read yet; the empty string means it was read and carries
    /// no valid capture date.
    var captureDateISO: String?
    var rating: Int?
    var flag: String?
    var label: String?
    var cameraMake: String?
    var cameraModel: String?
    var lens: String?
    /// Coarse, on-device location cell (one-degree grid) for the Library location facet. Nil means
    /// the original has not been read for GPS yet (packages written before this field decode
    /// unchanged); the empty string means it was read and carries no location. Precise
    /// coordinates are never stored here and no geocoding or network lookup is performed.
    var coarseLocation: String?
    /// Focal length, ISO, and aperture for the Library range facets. Nil means the original has not
    /// been read yet (every package written before this field); the resumable metadata repair fills it.
    var captureSettings: PortablePackageCaptureSettings?
    var dimensions: PhotoPixelDimensions?
    var aspectRatio: Double?
    /// The aspect ratio of the pixels a library cell presents: the source aspect with the current
    /// edit's crop and rotation applied. Denormalized from the current edit sidecar and published
    /// in the same package transaction that advances the edit revision, so a cell can reserve its
    /// final geometry before any raster arrives. Nil means "same as `aspectRatio`" — packages
    /// written before this field decode unchanged and are repaired on the next edit commit or an
    /// explicit `repairPresentedAspectRatios`.
    var presentedAspectRatio: Double?
    /// The complete source identity copied from `asset.json` so browsing can build the same
    /// cache identity without opening the asset record. Rebuildable from that record; legacy
    /// packages leave it nil until the resumable source fingerprint repair runs.
    var sourceFingerprint: PortablePhotoSourceFingerprint?
    var displayName: String
    var assetRevision: UInt64
    /// Members written by a newer producer, retained on rewrite (P2-03). Excluded from
    /// equality and hashing for the same reason as in `PortablePackageCaptureSettings`.
    var unknownJSONValues: [String: PortablePackageRawJSONValue] = [:]

    init(
        captureDate: String? = nil,
        captureDateISO: String? = nil,
        rating: Int? = nil,
        flag: String? = nil,
        label: String? = nil,
        cameraMake: String? = nil,
        cameraModel: String? = nil,
        lens: String? = nil,
        coarseLocation: String? = nil,
        captureSettings: PortablePackageCaptureSettings? = nil,
        dimensions: PhotoPixelDimensions? = nil,
        aspectRatio: Double? = nil,
        presentedAspectRatio: Double? = nil,
        sourceFingerprint: PortablePhotoSourceFingerprint? = nil,
        displayName: String,
        assetRevision: UInt64 = 0,
        unknownJSONValues: [String: PortablePackageRawJSONValue] = [:]
    ) {
        self.captureDate = captureDate
        self.captureDateISO = captureDateISO
        self.rating = rating
        self.flag = flag
        self.label = label
        self.cameraMake = cameraMake
        self.cameraModel = cameraModel
        self.lens = lens
        self.coarseLocation = coarseLocation
        self.captureSettings = captureSettings
        self.dimensions = dimensions
        self.aspectRatio = aspectRatio
        self.presentedAspectRatio = presentedAspectRatio
        self.sourceFingerprint = sourceFingerprint
        self.displayName = displayName
        self.assetRevision = assetRevision
        self.unknownJSONValues = unknownJSONValues
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.captureDate == rhs.captureDate && lhs.captureDateISO == rhs.captureDateISO
            && lhs.rating == rhs.rating && lhs.flag == rhs.flag && lhs.label == rhs.label
            && lhs.cameraMake == rhs.cameraMake && lhs.cameraModel == rhs.cameraModel
            && lhs.lens == rhs.lens && lhs.coarseLocation == rhs.coarseLocation
            && lhs.captureSettings == rhs.captureSettings
            && lhs.dimensions == rhs.dimensions && lhs.aspectRatio == rhs.aspectRatio
            && lhs.presentedAspectRatio == rhs.presentedAspectRatio
            && lhs.sourceFingerprint == rhs.sourceFingerprint
            && lhs.displayName == rhs.displayName && lhs.assetRevision == rhs.assetRevision
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(captureDate)
        hasher.combine(captureDateISO)
        hasher.combine(rating)
        hasher.combine(flag)
        hasher.combine(label)
        hasher.combine(cameraMake)
        hasher.combine(cameraModel)
        hasher.combine(lens)
        hasher.combine(coarseLocation)
        hasher.combine(captureSettings)
        hasher.combine(dimensions)
        hasher.combine(aspectRatio)
        hasher.combine(presentedAspectRatio)
        hasher.combine(sourceFingerprint)
        hasher.combine(displayName)
        hasher.combine(assetRevision)
    }

    private enum KnownKeys {
        static let all: Set<String> = [
            "captureDate", "captureDateISO", "rating", "flag", "label", "cameraMake",
            "cameraModel", "lens", "coarseLocation", "captureSettings", "dimensions",
            "aspectRatio", "presentedAspectRatio", "sourceFingerprint", "displayName",
            "assetRevision",
        ]
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: PortablePackageDynamicKey.self)
        captureDate = try c.decodeIfPresent(String.self, forKey: "captureDate")
        captureDateISO = try c.decodeIfPresent(String.self, forKey: "captureDateISO")
        rating = try c.decodeIfPresent(Int.self, forKey: "rating")
        flag = try c.decodeIfPresent(String.self, forKey: "flag")
        label = try c.decodeIfPresent(String.self, forKey: "label")
        cameraMake = try c.decodeIfPresent(String.self, forKey: "cameraMake")
        cameraModel = try c.decodeIfPresent(String.self, forKey: "cameraModel")
        lens = try c.decodeIfPresent(String.self, forKey: "lens")
        coarseLocation = try c.decodeIfPresent(String.self, forKey: "coarseLocation")
        captureSettings = try c.decodeIfPresent(
            PortablePackageCaptureSettings.self, forKey: "captureSettings")
        dimensions = try c.decodeIfPresent(PhotoPixelDimensions.self, forKey: "dimensions")
        aspectRatio = try c.decodeIfPresent(Double.self, forKey: "aspectRatio")
        presentedAspectRatio = try c.decodeIfPresent(
            Double.self, forKey: "presentedAspectRatio")
        sourceFingerprint = try c.decodeIfPresent(
            PortablePhotoSourceFingerprint.self, forKey: "sourceFingerprint")
        displayName = try c.decode(String.self, forKey: "displayName")
        assetRevision = try c.decode(UInt64.self, forKey: "assetRevision")
        unknownJSONValues = try c.decodeUnknownJSONValues(excludingKnownKeys: KnownKeys.all)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: PortablePackageDynamicKey.self)
        try c.encodeIfPresent(captureDate, forKey: "captureDate")
        try c.encodeIfPresent(captureDateISO, forKey: "captureDateISO")
        try c.encodeIfPresent(rating, forKey: "rating")
        try c.encodeIfPresent(flag, forKey: "flag")
        try c.encodeIfPresent(label, forKey: "label")
        try c.encodeIfPresent(cameraMake, forKey: "cameraMake")
        try c.encodeIfPresent(cameraModel, forKey: "cameraModel")
        try c.encodeIfPresent(lens, forKey: "lens")
        try c.encodeIfPresent(coarseLocation, forKey: "coarseLocation")
        try c.encodeIfPresent(captureSettings, forKey: "captureSettings")
        try c.encodeIfPresent(dimensions, forKey: "dimensions")
        try c.encodeIfPresent(aspectRatio, forKey: "aspectRatio")
        try c.encodeIfPresent(presentedAspectRatio, forKey: "presentedAspectRatio")
        try c.encodeIfPresent(sourceFingerprint, forKey: "sourceFingerprint")
        try c.encode(displayName, forKey: "displayName")
        try c.encode(assetRevision, forKey: "assetRevision")
        try c.encodeUnknownJSONValues(unknownJSONValues)
    }

    /// The source aspect ratio the summary knows about. Pixel dimensions win because the library
    /// cell derives its own source ratio from them; the explicit ratio is the fallback.
    var sourceAspectRatio: Double? {
        if let dimensions, dimensions.width > 0, dimensions.height > 0 {
            return Double(dimensions.width) / Double(dimensions.height)
        }
        if let aspectRatio, aspectRatio.isFinite, aspectRatio > 0 { return aspectRatio }
        return nil
    }

    /// The ratio a cell should reserve: the published presented ratio, else the source ratio.
    var libraryCellAspectRatio: Double? { presentedAspectRatio ?? sourceAspectRatio }
}

/// One entry in a membership shard. Tombstones remain in the shard so deletion history can be
/// reconciled by the transaction layer that is implemented in the sibling package ticket.
struct PortablePackageMembershipEntry: Codable, Equatable, Sendable {
    let assetID: PortablePhotoAssetID
    let recordPath: String
    var addedRevision: UInt64
    var deletedRevision: UInt64?
    var isTombstone: Bool
    var summary: PortablePackageAssetSummary
    /// Members written by a newer producer, retained on rewrite (P2-03). Excluded from
    /// equality for the same reason as in `PortablePackageCaptureSettings`.
    var unknownJSONValues: [String: PortablePackageRawJSONValue] = [:]

    init(
        assetID: PortablePhotoAssetID,
        recordPath: String,
        addedRevision: UInt64 = 0,
        deletedRevision: UInt64? = nil,
        isTombstone: Bool = false,
        summary: PortablePackageAssetSummary,
        unknownJSONValues: [String: PortablePackageRawJSONValue] = [:]
    ) {
        self.assetID = assetID
        self.recordPath = recordPath
        self.addedRevision = addedRevision
        self.deletedRevision = deletedRevision
        self.isTombstone = isTombstone
        self.summary = summary
        self.unknownJSONValues = unknownJSONValues
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.assetID == rhs.assetID && lhs.recordPath == rhs.recordPath
            && lhs.addedRevision == rhs.addedRevision
            && lhs.deletedRevision == rhs.deletedRevision
            && lhs.isTombstone == rhs.isTombstone && lhs.summary == rhs.summary
    }

    private enum KnownKeys {
        static let all: Set<String> = [
            "assetID", "recordPath", "addedRevision", "deletedRevision", "isTombstone",
            "summary",
        ]
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: PortablePackageDynamicKey.self)
        assetID = try c.decode(PortablePhotoAssetID.self, forKey: "assetID")
        recordPath = try c.decode(String.self, forKey: "recordPath")
        addedRevision = try c.decode(UInt64.self, forKey: "addedRevision")
        deletedRevision = try c.decodeIfPresent(UInt64.self, forKey: "deletedRevision")
        isTombstone = try c.decode(Bool.self, forKey: "isTombstone")
        summary = try c.decode(PortablePackageAssetSummary.self, forKey: "summary")
        unknownJSONValues = try c.decodeUnknownJSONValues(excludingKnownKeys: KnownKeys.all)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: PortablePackageDynamicKey.self)
        try c.encode(assetID, forKey: "assetID")
        try c.encode(recordPath, forKey: "recordPath")
        try c.encode(addedRevision, forKey: "addedRevision")
        try c.encodeIfPresent(deletedRevision, forKey: "deletedRevision")
        try c.encode(isTombstone, forKey: "isTombstone")
        try c.encode(summary, forKey: "summary")
        try c.encodeUnknownJSONValues(unknownJSONValues)
    }
}

/// A membership shard is selected by the first two lowercase hexadecimal characters of the
/// opaque asset UUID. Empty shards are real files, not an implicit fallback, so a cold open always
/// has a bounded 256-file scan.
struct PortablePackageMembershipShard: Codable, Equatable, Sendable {
    let shard: String
    var entries: [PortablePackageMembershipEntry]
    var unknownJSONFields: [String: Data] = [:]

    init(shard: String, entries: [PortablePackageMembershipEntry] = []) throws {
        guard PortableLibraryPackage.isValidShard(shard) else {
            throw PortablePackageError.invalidShard(shard)
        }
        self.shard = shard
        self.entries = entries
    }

    enum CodingKeys: String, CodingKey, CaseIterable { case shard, entries }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        shard = try c.decode(String.self, forKey: .shard)
        guard PortableLibraryPackage.isValidShard(shard) else {
            throw PortablePackageError.invalidShard(shard)
        }
        entries = try c.decode([PortablePackageMembershipEntry].self, forKey: .entries)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(shard, forKey: .shard)
        try c.encode(entries, forKey: .entries)
    }
}

/// A source locator is operational state, not identity. Embedded sources use a package-relative
/// path. Referenced sources reserve a security-scoped bookmark for the future referenced-asset
/// resolver; no product UI exposes that capability in this phase.
struct PortablePackageSourceReference: Codable, Equatable, Sendable {
    enum Storage: String, Codable, Sendable { case embedded, referenced }

    var storage: Storage
    var relativePath: String?
    var securityScopedBookmark: Data?
    /// Members written by a newer producer, retained on rewrite (P2-03). Excluded from
    /// equality for the same reason as in `PortablePackageCaptureSettings`.
    var unknownJSONValues: [String: PortablePackageRawJSONValue] = [:]

    init(
        storage: Storage,
        relativePath: String?,
        securityScopedBookmark: Data?,
        unknownJSONValues: [String: PortablePackageRawJSONValue] = [:]
    ) {
        self.storage = storage
        self.relativePath = relativePath
        self.securityScopedBookmark = securityScopedBookmark
        self.unknownJSONValues = unknownJSONValues
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.storage == rhs.storage && lhs.relativePath == rhs.relativePath
            && lhs.securityScopedBookmark == rhs.securityScopedBookmark
    }

    static func embedded(relativePath: String) -> Self {
        Self(storage: .embedded, relativePath: relativePath, securityScopedBookmark: nil)
    }

    static func referenced(bookmark: Data? = nil) -> Self {
        Self(storage: .referenced, relativePath: nil, securityScopedBookmark: bookmark)
    }

    private enum KnownKeys {
        static let all: Set<String> = ["storage", "relativePath", "securityScopedBookmark"]
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: PortablePackageDynamicKey.self)
        storage = try c.decode(Storage.self, forKey: "storage")
        relativePath = try c.decodeIfPresent(String.self, forKey: "relativePath")
        securityScopedBookmark = try c.decodeIfPresent(Data.self, forKey: "securityScopedBookmark")
        unknownJSONValues = try c.decodeUnknownJSONValues(excludingKnownKeys: KnownKeys.all)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: PortablePackageDynamicKey.self)
        try c.encode(storage, forKey: "storage")
        try c.encodeIfPresent(relativePath, forKey: "relativePath")
        try c.encodeIfPresent(securityScopedBookmark, forKey: "securityScopedBookmark")
        try c.encodeUnknownJSONValues(unknownJSONValues)
    }
}

struct PortablePackageEditPointer: Codable, Equatable, Sendable {
    let revision: UInt64
    let relativePath: String
    /// The interoperable metadata half of the revision. This is optional so a reader can still
    /// open records written by the format-only phase before XMP sidecars existed.
    var xmpRelativePath: String?
    /// Whether this revision is a named snapshot. Nil identifies pointers written before this
    /// metadata was added, so maintenance can preserve their historical sidecar-based behavior.
    var isNamedSnapshot: Bool?
    /// The durable edit operation that produced this revision (KRMA-1320), stamped in the same
    /// transaction as the revision itself. Nil for revisions committed without a persisted
    /// intent (snapshots, direct saves, records written before this field existed). This is the
    /// applied-operation ledger replay consults: an intent whose operation ID appears here was
    /// already applied, even if the process died before deleting the intent file.
    var operationID: UUID?
    /// Members written by a newer producer, retained on rewrite (P2-03). Excluded from
    /// equality for the same reason as in `PortablePackageCaptureSettings`.
    var unknownJSONValues: [String: PortablePackageRawJSONValue] = [:]

    init(
        revision: UInt64,
        relativePath: String,
        xmpRelativePath: String? = nil,
        isNamedSnapshot: Bool? = false,
        operationID: UUID? = nil,
        unknownJSONValues: [String: PortablePackageRawJSONValue] = [:]
    ) {
        self.revision = revision
        self.relativePath = relativePath
        self.xmpRelativePath = xmpRelativePath
        self.isNamedSnapshot = isNamedSnapshot
        self.operationID = operationID
        self.unknownJSONValues = unknownJSONValues
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.revision == rhs.revision && lhs.relativePath == rhs.relativePath
            && lhs.xmpRelativePath == rhs.xmpRelativePath
            && lhs.isNamedSnapshot == rhs.isNamedSnapshot
            && lhs.operationID == rhs.operationID
    }

    private enum KnownKeys {
        static let all: Set<String> = [
            "revision", "relativePath", "xmpRelativePath", "isNamedSnapshot", "operationID",
        ]
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PortablePackageDynamicKey.self)
        revision = try container.decode(UInt64.self, forKey: "revision")
        relativePath = try container.decode(String.self, forKey: "relativePath")
        xmpRelativePath = try container.decodeIfPresent(String.self, forKey: "xmpRelativePath")
        isNamedSnapshot = try container.decodeIfPresent(Bool.self, forKey: "isNamedSnapshot")
        operationID = try container.decodeIfPresent(UUID.self, forKey: "operationID")
        unknownJSONValues = try container.decodeUnknownJSONValues(
            excludingKnownKeys: KnownKeys.all)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: PortablePackageDynamicKey.self)
        try container.encode(revision, forKey: "revision")
        try container.encode(relativePath, forKey: "relativePath")
        try container.encodeIfPresent(xmpRelativePath, forKey: "xmpRelativePath")
        try container.encodeIfPresent(isNamedSnapshot, forKey: "isNamedSnapshot")
        try container.encodeIfPresent(operationID, forKey: "operationID")
        try container.encodeUnknownJSONValues(unknownJSONValues)
    }
}

/// Pointers only: edit JSON sidecars are written by the sibling edit-sidecar ticket.
struct PortablePackageEditHistoryPointers: Codable, Equatable, Sendable {
    var currentRevision: UInt64
    var edits: [PortablePackageEditPointer]
    /// Members written by a newer producer, retained on rewrite (P2-03). Excluded from
    /// equality for the same reason as in `PortablePackageCaptureSettings`.
    var unknownJSONValues: [String: PortablePackageRawJSONValue] = [:]

    init(
        currentRevision: UInt64 = 0, edits: [PortablePackageEditPointer] = [],
        unknownJSONValues: [String: PortablePackageRawJSONValue] = [:]
    ) {
        self.currentRevision = currentRevision
        self.edits = edits
        self.unknownJSONValues = unknownJSONValues
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.currentRevision == rhs.currentRevision && lhs.edits == rhs.edits
    }

    private enum KnownKeys {
        static let all: Set<String> = ["currentRevision", "edits"]
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: PortablePackageDynamicKey.self)
        currentRevision = try c.decode(UInt64.self, forKey: "currentRevision")
        edits = try c.decode([PortablePackageEditPointer].self, forKey: "edits")
        unknownJSONValues = try c.decodeUnknownJSONValues(excludingKnownKeys: KnownKeys.all)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: PortablePackageDynamicKey.self)
        try c.encode(currentRevision, forKey: "currentRevision")
        try c.encode(edits, forKey: "edits")
        try c.encodeUnknownJSONValues(unknownJSONValues)
    }
}

/// The full durable identity and locators for one asset. The original bytes and edit sidecars are
/// intentionally not embedded in this record; this record only points at them.
struct PortablePackageAssetRecord: Codable, Equatable, Sendable {
    let identity: PortablePhotoIdentity
    var source: PortablePackageSourceReference
    /// Bounded snapshot of the embedded original when its persisted content hash was produced.
    /// Older records omit this and are rehashed once when opened.
    var sourceChangeSignature: PhotoSourceFingerprint?
    /// A quarantined record remains durable so the package can restore it before reclaim.
    var isRemoved: Bool
    var currentRevision: UInt64
    var editHistory: PortablePackageEditHistoryPointers
    /// Parent source asset for a virtual copy. The copy has its own asset UUID and edit history.
    var copyOfAssetID: PortablePhotoAssetID?
    var unknownJSONFields: [String: Data] = [:]

    init(
        identity: PortablePhotoIdentity,
        source: PortablePackageSourceReference,
        sourceChangeSignature: PhotoSourceFingerprint? = nil,
        isRemoved: Bool = false,
        currentRevision: UInt64 = 0,
        editHistory: PortablePackageEditHistoryPointers = .init(),
        copyOfAssetID: PortablePhotoAssetID? = nil
    ) {
        self.identity = identity
        self.source = source
        self.sourceChangeSignature = sourceChangeSignature
        self.isRemoved = isRemoved
        self.currentRevision = currentRevision
        self.editHistory = editHistory
        self.copyOfAssetID = copyOfAssetID
    }

    enum CodingKeys: String, CodingKey, CaseIterable {
        case identity, source, sourceChangeSignature, isRemoved, currentRevision, editHistory,
             copyOfAssetID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        identity = try c.decode(PortablePhotoIdentity.self, forKey: .identity)
        source = try c.decode(PortablePackageSourceReference.self, forKey: .source)
        sourceChangeSignature = try c.decodeIfPresent(
            PhotoSourceFingerprint.self, forKey: .sourceChangeSignature
        )
        // Added with package-native trash; old package records are active by default.
        isRemoved = try c.decodeIfPresent(Bool.self, forKey: .isRemoved) ?? false
        currentRevision = try c.decode(UInt64.self, forKey: .currentRevision)
        editHistory = try c.decode(PortablePackageEditHistoryPointers.self, forKey: .editHistory)
        copyOfAssetID = try c.decodeIfPresent(PortablePhotoAssetID.self, forKey: .copyOfAssetID)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(identity, forKey: .identity)
        try c.encode(source, forKey: .source)
        try c.encodeIfPresent(sourceChangeSignature, forKey: .sourceChangeSignature)
        try c.encode(isRemoved, forKey: .isRemoved)
        try c.encode(currentRevision, forKey: .currentRevision)
        try c.encode(editHistory, forKey: .editHistory)
        try c.encodeIfPresent(copyOfAssetID, forKey: .copyOfAssetID)
    }
}

/// Why a package (or one of its records) is newer than this build can correctly open.
/// Admission failures are typed so callers can tell the user which newer app is required
/// instead of surfacing a generic decode failure.
enum PortablePackageIncompatibility: Equatable, Sendable {
    case unsupportedFormatVersion(found: Int, supported: Int)
    case unsupportedRecoveryFormatVersion(found: Int, supported: Int)
    case minimumReaderVersion(required: String, supported: String)
    case unsupportedRequiredFeature(String)
    case unsupportedRevisionSchemaVersion(found: Int, supported: Int)
}

enum PortablePackageError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case invalidPackageRoot
    case invalidManifest(String)
    case incompatiblePackage(PortablePackageIncompatibility)
    case invalidShard(String)
    case missingShard(String)
    case invalidRelativePath(String)
    case assetShardMismatch(asset: String, shard: String)
    case duplicateAsset(String)
    case invalidVirtualCopy(String)
    case recordPathMismatch(String)
    case invalidEditRevision(String)
    case malformedXMP(String)
    case immutableRevisionExists(String)
    case invalidLookReference(String)
    case lookChecksumMismatch(expected: String, actual: String)
    case missingLook(String)
    /// An intent-carrying commit found the asset at a different current revision than the base
    /// the proposed document was derived from, so committing would overwrite a newer revision.
    case conflictingEditBase(assetID: String, expected: UInt64, actual: UInt64)

    var description: String {
        switch self {
        case .invalidPackageRoot: return "The package root is not a directory"
        case .invalidManifest(let message): return "Invalid package manifest: \(message)"
        case .incompatiblePackage(let reason):
            switch reason {
            case .unsupportedFormatVersion(let found, let supported):
                return
                    "This library uses package format \(found), newer than the format \(supported) this app can open. Update Kromora to open it."
            case .unsupportedRecoveryFormatVersion(let found, let supported):
                return
                    "This library uses recovery format \(found), newer than the recovery format \(supported) this app can open. Update Kromora to open it."
            case .minimumReaderVersion(let required, let supported):
                return
                    "This library requires Kromora reader version \(required) or newer; this app provides reader version \(supported). Update Kromora to open it."
            case .unsupportedRequiredFeature(let feature):
                return
                    "This library requires the feature '\(feature)', which this app does not support. Update Kromora to open it."
            case .unsupportedRevisionSchemaVersion(let found, let supported):
                return
                    "An edit revision uses schema \(found), newer than schema \(supported) this app can read. Update Kromora to open it."
            }
        case .invalidShard(let shard): return "Invalid membership shard '\(shard)'"
        case .missingShard(let shard): return "Missing membership shard '\(shard)'"
        case .invalidRelativePath(let path): return "Unsafe package-relative path '\(path)'"
        case .assetShardMismatch(let asset, let shard):
            return "Asset \(asset) does not belong to membership shard \(shard)"
        case .duplicateAsset(let asset): return "Membership shard contains duplicate asset \(asset)"
        case .invalidVirtualCopy(let reason): return "Invalid virtual copy: \(reason)"
        case .recordPathMismatch(let path): return "Invalid asset record path '\(path)'"
        case .invalidEditRevision(let message): return "Invalid edit revision: \(message)"
        case .malformedXMP(let message): return "Malformed XMP edit sidecar: \(message)"
        case .immutableRevisionExists(let path):
            return "Immutable edit revision already exists at '\(path)'"
        case .invalidLookReference(let message): return "Invalid embedded Look reference: \(message)"
        case .lookChecksumMismatch(let expected, let actual):
            return "Embedded Look checksum mismatch: expected \(expected), got \(actual)"
        case .missingLook(let hash): return "Embedded Look blob is missing: \(hash)"
        case .conflictingEditBase(let assetID, let expected, let actual):
            return
                "Edit for asset \(assetID) was based on revision \(expected), but the package is at revision \(actual); refusing to overwrite the newer revision"
        }
    }

    var errorDescription: String? { description }
}

/// Read/write access to the format-only portion of a portable library package.
///
/// This type owns no transaction journal, lease, import pipeline, or UI integration. Writes use
/// Foundation's atomic single-file write as a convenience, but commit ordering and crash recovery
/// belong to the sibling transaction ticket.
struct PortableLibraryPackage: Sendable {
    let rootURL: URL
    private(set) var manifest: PortablePackageManifest

    /// Independent package identity kept beside the membership catalog. Unlike `manifest.json`,
    /// this file is not replaced by the two-rename publication sequence, so rename-gap recovery
    /// can bind a journal candidate to this package without trusting the journal alone.
    static let libraryIdentityRelativePath = "Catalog/LibraryID"

    static func recordedLibraryID(at rootURL: URL) -> UUID? {
        let url = rootURL.appendingPathComponent(libraryIdentityRelativePath)
        guard let data = try? Data(contentsOf: url),
            let text = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
            let libraryID = UUID(uuidString: text)
        else { return nil }
        return libraryID
    }

    func writeLibraryIdentity() throws {
        let url = try packageURL(for: Self.libraryIdentityRelativePath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try writeDurably(Data(manifest.libraryID.uuidString.lowercased().utf8), to: url)
    }

    static func create(
        at rootURL: URL,
        manifest: PortablePackageManifest = .init()
    ) throws -> Self {
        let fm = FileManager.default
        try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try fm.createDirectory(
            at: try PackagePath("Catalog/Membership").url(in: rootURL),
            withIntermediateDirectories: true
        )
        try fm.createDirectory(
            at: try PackagePath("Assets").url(in: rootURL),
            withIntermediateDirectories: true
        )
        var package = try Self(validatingRoot: rootURL, manifest: manifest)
        try package.validateManifest(manifest)
        package.manifest = manifest
        try package.writeManifest()
        for shard in Self.allShards {
            let shardURL = try package.membershipURL(for: shard)
            if !fm.fileExists(atPath: shardURL.path) {
                let empty = try PortablePackageMembershipShard(shard: shard)
                try package.writeJSON(empty, to: shardURL)
            }
        }
        return package
    }

    static func open(at rootURL: URL) throws -> Self {
        let package = try openForQuery(at: rootURL)
        // Membership shards are the eager structural boundary. Asset records remain lazy so a
        // normal open does not turn into a full record scrub; reads validate their own record.
        for shard in Self.allShards {
            _ = try package.readMembershipShard(shard)
        }
        return package
    }

    /// Opens the package boundary needed by the library query path.
    ///
    /// This intentionally reads only `manifest.json`. A warm launch must be able to obtain its
    /// first page from the local index without enumerating package directories, opening asset
    /// records, parsing XMP, or reading originals. Callers that need eager membership validation
    /// should use `open(at:)`; asset records are validated when their records are read.
    static func openForQuery(at rootURL: URL) throws -> Self {
        let manifestURL = try PackagePath("manifest.json").url(in: rootURL)
        let data = try Data(contentsOf: manifestURL)
        let manifest = try PortablePackageJSON.decode(PortablePackageManifest.self, from: data)
        var package = try Self(validatingRoot: rootURL, manifest: manifest)
        var loaded = manifest
        loaded.unknownJSONFields = PortablePackageJSON.unknownFields(in: data, excluding: PortablePackageManifest.knownJSONKeys)
        package.manifest = loaded
        try package.validateManifest(loaded)
        return package
    }

    mutating func rewriteManifest(_ manifest: PortablePackageManifest) throws {
        try validateManifest(manifest)
        self.manifest = manifest
        try writeManifest()
    }

    func readMembershipShard(_ shard: String) throws -> PortablePackageMembershipShard {
        guard Self.isValidShard(shard) else { throw PortablePackageError.invalidShard(shard) }
        let data = try Data(contentsOf: packageURL(for: "Catalog/Membership/\(shard).json"))
        var value = try PortablePackageJSON.decode(PortablePackageMembershipShard.self, from: data)
        guard value.shard == shard else { throw PortablePackageError.invalidShard(value.shard) }
        value.unknownJSONFields = PortablePackageJSON.unknownFields(
            in: data, excluding: PortablePackageMembershipShard.knownJSONKeys
        )
        try validate(value)
        return value
    }

    func writeMembershipShard(_ shard: PortablePackageMembershipShard) throws {
        try validate(shard)
        try writeJSON(shard, to: packageURL(for: "Catalog/Membership/\(shard.shard).json"))
    }

    /// Encodes a shard with the same forward-compatible writer used by direct package writes.
    /// Import uses this value to stage the catalog mutation in the package transaction.
    func encodedMembershipShard(_ shard: PortablePackageMembershipShard) throws -> Data {
        try validate(shard)
        return try PortablePackageJSON.encoded(shard)
    }

    func readAssetRecord(for assetID: PortablePhotoAssetID) throws -> PortablePackageAssetRecord {
        let url = try packageURL(for: "Assets/\(Self.shard(for: assetID))/\(assetID.raw)/asset.json")
        let data = try Data(contentsOf: url)
        var record = try PortablePackageJSON.decode(PortablePackageAssetRecord.self, from: data)
        guard record.identity.assetID == assetID else {
            throw PortablePackageError.recordPathMismatch(url.path)
        }
        record.unknownJSONFields = PortablePackageJSON.unknownFields(
            in: data, excluding: PortablePackageAssetRecord.knownJSONKeys
        )
        try validate(record)
        return record
    }

    func writeAssetRecord(_ record: PortablePackageAssetRecord) throws {
        try validate(record)
        let url = try packageURL(
            for: "Assets/\(Self.shard(for: record.identity.assetID))/\(record.identity.assetID.raw)/asset.json"
        )
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try writeJSON(record, to: url)
    }

    /// Encodes an asset record using the package writer, including any retained future fields.
    /// Transactions use this instead of a second JSON encoder so an edit commit cannot discard
    /// fields written by a newer package producer.
    func encodedAssetRecord(_ record: PortablePackageAssetRecord) throws -> Data {
        try validate(record)
        return try PortablePackageJSON.encoded(record)
    }

    /// Resolve an embedded source only at the render boundary. The returned URL is never part of
    /// the portable identity or the asset record.
    func embeddedSourceURL(for record: PortablePackageAssetRecord) throws -> URL {
        guard record.source.storage == .embedded, let relativePath = record.source.relativePath else {
            throw PortablePackageError.invalidRelativePath(record.source.relativePath ?? "<referenced>")
        }
        return try packageURL(for: relativePath)
    }

    /// The writer's filename rule, shared so the browsing derivation below cannot drift from the
    /// import layout. Internal (not private): PortablePackageImporter stages originals with this
    /// rule and the session derives the same path when a record has not been opened.
    static func safeFilename(_ name: String) -> String {
        let lastPathComponent = URL(fileURLWithPath: name).lastPathComponent
        let candidate = lastPathComponent.isEmpty ? "original" : lastPathComponent
        return candidate.replacingOccurrences(of: "/", with: "_")
    }

    /// Best-effort browsing locator for an embedded original, derived from the index summary
    /// without opening the asset record. This performs no file I/O and never hashes bytes: it is
    /// only the writer-layout join of shard, asset directory, and staged filename. It is not
    /// canonical identity — the record remains authoritative — so open/export/edit paths must use
    /// `verifiedEmbeddedSourceURL(for:displayName:)` (record fallback) or resolve the record.
    func browsingOriginalURL(
        for assetID: PortablePhotoAssetID, displayName: String
    ) throws -> URL {
        let shard = Self.shard(for: assetID)
        let filename = Self.safeFilename(displayName)
        return try packageURL(for: "Assets/\(shard)/\(assetID.raw)/Original/\(filename)")
    }

    /// Canonical source URL for one asset with a cheap fast path: the derived browsing locator
    /// when the file exists, otherwise the record's stored locator. Browsing keeps zero record
    /// reads; opening pays exactly one record read for assets whose layout predates the current
    /// writer or whose original was relocated outside the package transaction layer.
    func verifiedEmbeddedSourceURL(
        for assetID: PortablePhotoAssetID, displayName: String
    ) throws -> URL {
        let derived = try browsingOriginalURL(for: assetID, displayName: displayName)
        if FileManager.default.fileExists(atPath: derived.path) { return derived }
        return try embeddedSourceURL(for: readAssetRecord(for: assetID))
    }

    static let allShards: [String] = (0..<256).map { String(format: "%02x", $0) }

    static func shard(for assetID: PortablePhotoAssetID) -> String {
        String(assetID.raw.prefix(PortablePackageManifest.currentShardPrefixLength)).lowercased()
    }

    static func isValidShard(_ shard: String) -> Bool {
        shard.count == PortablePackageManifest.currentShardPrefixLength
            && shard.unicodeScalars.allSatisfy { "0123456789abcdef".unicodeScalars.contains($0) }
    }

    private init(validatingRoot rootURL: URL, manifest: PortablePackageManifest) throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: rootURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw PortablePackageError.invalidPackageRoot
        }
        self.rootURL = rootURL
        self.manifest = manifest
    }

    private func writeManifest() throws {
        try writeJSON(manifest, to: packageURL(for: "manifest.json"))
        try writeLibraryIdentity()
    }

    // internal (not private): LibraryQueryControllerTests corrupts a specific shard file on disk
    // to exercise the rebuild-failure path.
    func membershipURL(for shard: String) throws -> URL {
        try packageURL(for: "Catalog/Membership/\(shard).json")
    }

    func assetRecordURL(for assetID: PortablePhotoAssetID) throws -> URL {
        try packageURL(for: "Assets/\(Self.shard(for: assetID))/\(assetID.raw)/asset.json")
    }

    // Internal package-native trash helpers. The active asset directory is moved as one unit so
    // originals and their edit sidecars have one recoverable location.
    func assetDirectoryURL(for assetID: PortablePhotoAssetID) throws -> URL {
        try packageURL(for: "Assets/\(Self.shard(for: assetID))/\(assetID.raw)")
    }

    func quarantineDirectoryURL(for assetID: PortablePhotoAssetID) throws -> URL {
        try packageURL(for: "Recovery/Quarantine/\(assetID.raw)")
    }

    func readAssetRecord(atRelativePath relativePath: String) throws -> PortablePackageAssetRecord {
        let url = try packageURL(for: relativePath)
        let data = try Data(contentsOf: url)
        var record = try PortablePackageJSON.decode(PortablePackageAssetRecord.self, from: data)
        record.unknownJSONFields = PortablePackageJSON.unknownFields(
            in: data, excluding: PortablePackageAssetRecord.knownJSONKeys
        )
        try validate(record)
        return record
    }

    // Internal (not private): the manifest-migration primitive in
    // PortablePackageMigration.swift validates its staged manifest through the same gate.
    func validateManifest(_ manifest: PortablePackageManifest) throws {
        guard manifest.formatVersion > 0 else {
            throw PortablePackageError.invalidManifest("formatVersion must be positive")
        }
        guard manifest.recoveryFormatVersion > 0 else {
            throw PortablePackageError.invalidManifest("recoveryFormatVersion must be positive")
        }
        guard manifest.membershipShardCount == PortablePackageManifest.currentShardCount,
            manifest.membershipShardPrefixLength == PortablePackageManifest.currentShardPrefixLength
        else {
            throw PortablePackageError.invalidManifest(
                "this build requires 256 two-character hexadecimal shards")
        }
        guard !manifest.writerVersion.isEmpty, !manifest.minimumReaderVersion.isEmpty else {
            throw PortablePackageError.invalidManifest("compatibility versions must not be empty")
        }
        // Admission runs last, after structural checks, and before the caller does anything
        // with the package (open reads shards next; session open takes the lease next;
        // transaction recovery checks the same gate before replaying a journal).
        try manifest.evaluateCompatibility()
    }

    /// Encodes a manifest using the package writer, including retained future fields.
    /// Migration stages this encoding so a format migration cannot discard fields written by
    /// a newer producer.
    func encodedManifest(_ manifest: PortablePackageManifest) throws -> Data {
        try validateManifest(manifest)
        return try PortablePackageJSON.encoded(manifest)
    }

    private func validate(_ shard: PortablePackageMembershipShard) throws {
        // Entry paths are pinned to `Assets/<shard>/<uuid>/asset.json` below, so lexical safety
        // is implied and the symlink-escape check needs to run once for the shard directory
        // rather than once per entry (an lstat walk per entry made every dense-shard read,
        // write and repair pay O(entries) filesystem calls). Each asset directory is still
        // resolved through `packageURL(for:)` whenever its record is actually opened.
        guard (try? packageURL(for: "Assets/\(shard.shard)")) != nil else {
            throw PortablePackageError.invalidRelativePath("Assets/\(shard.shard)")
        }
        var ids = Set<PortablePhotoAssetID>()
        for entry in shard.entries {
            guard Self.shard(for: entry.assetID) == shard.shard else {
                throw PortablePackageError.assetShardMismatch(asset: entry.assetID.raw, shard: shard.shard)
            }
            guard ids.insert(entry.assetID).inserted else {
                throw PortablePackageError.duplicateAsset(entry.assetID.raw)
            }
            let expectedPath = "Assets/\(shard.shard)/\(entry.assetID.raw)/asset.json"
            guard entry.recordPath == expectedPath else {
                throw PortablePackageError.recordPathMismatch(entry.recordPath)
            }
        }
    }

    private func validate(_ record: PortablePackageAssetRecord) throws {
        switch record.source.storage {
        case .embedded:
            guard let path = record.source.relativePath, (try? packageURL(for: path)) != nil else {
                throw PortablePackageError.invalidRelativePath(record.source.relativePath ?? "<missing>")
            }
        case .referenced:
            guard record.source.relativePath == nil else {
                throw PortablePackageError.invalidRelativePath(record.source.relativePath ?? "<referenced>")
            }
        }
        // Revision pointers are checked lexically only. `packageURL(for:)` resolves symlinks for
        // every path component, so running it over a long edit history made each record read cost
        // O(revisions) filesystem work (a load reads the record several times). The containment
        // check still runs when a pointer's file is actually opened.
        for pointer in record.editHistory.edits {
            guard PackagePath.isLexicallySafe(pointer.relativePath) else {
                throw PortablePackageError.invalidRelativePath(pointer.relativePath)
            }
            if let xmpPath = pointer.xmpRelativePath, !PackagePath.isLexicallySafe(xmpPath) {
                throw PortablePackageError.invalidRelativePath(xmpPath)
            }
        }
    }

    static func isSafeRelativePath(_ path: String) -> Bool {
        (try? PackagePath(path)) != nil
    }

    /// Resolves a package-relative path and rejects symlink escapes from the package root.
    func packageURL(for relativePath: String) throws -> URL {
        do {
            return try PackagePath(relativePath).url(in: rootURL)
        } catch {
            throw PortablePackageError.invalidRelativePath(relativePath)
        }
    }

    private func writeJSON<T: PortablePackageJSONRecord>(_ value: T, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PortablePackageJSON.write(value, to: url)
    }
}

private protocol PortablePackageJSONRecord: Codable {
    static var knownJSONKeys: Set<String> { get }
    var unknownJSONFields: [String: Data] { get set }
}

private enum PortablePackageJSON {
    static func decode<T: PortablePackageJSONRecord>(_ type: T.Type, from data: Data) throws -> T {
        var value = try PackageJSONCoder.decode(type, from: data)
        value.unknownJSONFields = unknownFields(in: data, excluding: type.knownJSONKeys)
        return value
    }

    static func write<T: PortablePackageJSONRecord>(_ value: T, to url: URL) throws {
        let data = try encoded(value)
        try data.write(to: url, options: .atomic)
    }

    static func encoded<T: PortablePackageJSONRecord>(_ value: T) throws -> Data {
        var data = try PackageJSONCoder.encode(value)
        let unknown = value.unknownJSONFields
        if !unknown.isEmpty {
            guard data.first == 123, data.last == 125 else { throw PortablePackageError.invalidManifest("JSON record is not an object") }
            data.removeLast()
            let members = unknown
                .filter { !T.knownJSONKeys.contains($0.key) }
                .sorted(by: { $0.key < $1.key })
                .map(\.value)
            for member in members {
                if data.count > 1 { data.append(44) }
                data.append(contentsOf: member)
            }
            data.append(125)
        }
        return data
    }

    static func unknownFields(in data: Data, excluding knownKeys: Set<String>) -> [String: Data] {
        guard let members = try? JSONMembers(data: data) else { return [:] }
        return members.fields.reduce(into: [:]) { result, field in
            if !knownKeys.contains(field.key) { result[field.key] = field.rawMember }
        }
    }
}

private extension PortablePackageManifest {
    static var knownJSONKeys: Set<String> { Set(CodingKeys.allCases.map(\.stringValue)) }
}

private extension PortablePackageMembershipShard {
    static var knownJSONKeys: Set<String> { Set(CodingKeys.allCases.map(\.stringValue)) }
}

private extension PortablePackageAssetRecord {
    static var knownJSONKeys: Set<String> { Set(CodingKeys.allCases.map(\.stringValue)) }
}

private struct JSONMembers {
    struct Field { let key: String; let rawMember: Data }
    let fields: [Field]

    init(data: Data) throws {
        var parser = JSONMemberParser(data: data)
        fields = try parser.parseObject()
    }
}

private struct JSONMemberParser {
    let bytes: [UInt8]
    var index = 0

    init(data: Data) { bytes = Array(data) }

    mutating func parseObject() throws -> [JSONMembers.Field] {
        skipWhitespace()
        guard consume(123) else { throw ParseError.invalidJSON }
        skipWhitespace()
        if consume(125) { return [] }
        var fields: [JSONMembers.Field] = []
        while true {
            skipWhitespace()
            let memberStart = index
            let keyData = try parseString()
            guard let key = try? JSONDecoder().decode(String.self, from: keyData) else { throw ParseError.invalidJSON }
            skipWhitespace()
            guard consume(58) else { throw ParseError.invalidJSON }
            skipWhitespace()
            _ = try parseValue()
            let memberEnd = index
            fields.append(JSONMembers.Field(key: key, rawMember: Data(bytes[memberStart..<memberEnd])))
            skipWhitespace()
            if consume(125) { return fields }
            guard consume(44) else { throw ParseError.invalidJSON }
        }
    }

    /// Validates a nested object without materialising its members. Only the top-level members
    /// are kept as raw data, so building (and copying) fields for every nested level would make
    /// the cost grow with nesting depth for no benefit.
    private mutating func skipObject() throws {
        guard consume(123) else { throw ParseError.invalidJSON }
        skipWhitespace()
        if consume(125) { return }
        while true {
            skipWhitespace()
            try skipString()
            skipWhitespace()
            guard consume(58) else { throw ParseError.invalidJSON }
            skipWhitespace()
            try parseValue()
            skipWhitespace()
            if consume(125) { return }
            guard consume(44) else { throw ParseError.invalidJSON }
        }
    }

    private mutating func skipString() throws {
        guard consume(34) else { throw ParseError.invalidJSON }
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            if byte == 92 { guard index < bytes.count else { throw ParseError.invalidJSON }; index += 1 }
            else if byte == 34 { return }
            else if byte < 32 { throw ParseError.invalidJSON }
        }
        throw ParseError.invalidJSON
    }

    private mutating func parseString() throws -> Data {
        let start = index
        guard consume(34) else { throw ParseError.invalidJSON }
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            if byte == 92 { guard index < bytes.count else { throw ParseError.invalidJSON }; index += 1 }
            else if byte == 34 { return Data(bytes[start..<index]) }
            else if byte < 32 { throw ParseError.invalidJSON }
        }
        throw ParseError.invalidJSON
    }

    private mutating func parseValue() throws -> Void {
        guard index < bytes.count else { throw ParseError.invalidJSON }
        switch bytes[index] {
        case 34: try skipString()
        case 123: try skipObject()
        case 91:
            index += 1
            skipWhitespace()
            if consume(93) { return }
            while true {
                try parseValue()
                skipWhitespace()
                if consume(93) { return }
                guard consume(44) else { throw ParseError.invalidJSON }
                skipWhitespace()
            }
        default:
            let start = index
            while index < bytes.count && ![44, 93, 125].contains(bytes[index]) { index += 1 }
            let token = bytes[start..<index]
            guard !token.allSatisfy({ $0 == 32 || $0 == 9 || $0 == 10 || $0 == 13 }) else {
                throw ParseError.invalidJSON
            }
        }
    }

    private mutating func skipWhitespace() {
        while index < bytes.count && [32, 9, 10, 13].contains(bytes[index]) { index += 1 }
    }

    @discardableResult
    private mutating func consume(_ expected: UInt8) -> Bool {
        guard index < bytes.count, bytes[index] == expected else { return false }
        index += 1
        return true
    }

    private enum ParseError: Error { case invalidJSON }
}

extension PortablePackageManifest: PortablePackageJSONRecord {}
extension PortablePackageMembershipShard: PortablePackageJSONRecord {}
extension PortablePackageAssetRecord: PortablePackageJSONRecord {}
