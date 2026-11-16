import Foundation
import CoreImage
import CryptoKit

/// Where a Look came from. Bundled Looks are packaged with Kromora and are immutable; all other
/// sources are user-owned or session-owned values and retain the existing import/save semantics.
enum LUTSource: String, Sendable, Equatable {
    case bundled
    case user
    case derived

    var displayName: String {
        switch self {
        case .bundled: return "Starter"
        case .user: return "User"
        case .derived: return "Session"
        }
    }

    var accessibilityDescription: String {
        switch self {
        case .bundled: return "Starter Look, read-only"
        case .user: return "User Look"
        case .derived: return "Session Look"
        }
    }
}

/// Parses a .cube 3D LUT file and creates a CIFilter for GPU-accelerated color grading.
struct CubeLUT: Identifiable, Hashable, Sendable {
    /// Core Image handles the common 3D cube resolutions through 65³ reliably. Larger files are
    /// valid according to the interchange specification, but expanding them into a
    /// `CIColorCubeWithColorSpace` table is not a practical macOS editor operation (and would let
    /// an accidentally huge file allocate unbounded memory). The supported boundary is deliberately
    /// explicit so an unsupported file fails before any large allocation.
    static let minimumSupportedSize = 2
    static let maximumSupportedSize = 65
    /// A 65³ text cube is normally well below this limit. Keep malformed imports from becoming
    /// general-purpose large-file reads before their contents are checked.
    static let maximumFileBytes = 16 * 1024 * 1024
    /// Lines are parsed into a temporary String, so bound that allocation independently.
    static let maximumLineBytes = 64 * 1024
    /// Comments and non-table vendor metadata are useful, but do not need an unbounded budget.
    static let maximumMetadataBytes = 1 * 1024 * 1024
    static let maximumMetadataLines = 4096
    static let supportedFileExtensions = Set(["cube", "look"])

    let id: String          // full file path for user Looks, the manifest id for starter Looks, or a synthetic id for in-memory LUTs
    let name: String        // display name (cleaned)
    let category: String    // folder name or "General"
    let url: URL
    let size: Int
    let source: LUTSource
    /// The space this table's values are written in and interpolated in
    /// (`CIColorCubeWithColorSpace.inputColorSpace`). It is Look metadata: it comes from the file's
    /// authoring-space header (sRGB when unstamped) or from the sampler that built the table, and is
    /// independent of the canvas/export target. See `authoringSpaceHeaderKey`.
    let authoringSpace: WorkingSpace
    private let tableData: Data  // flattened RGBARGBA... float32 for Core Image

    /// SHA-256 of the `.cube` file bytes this table was parsed from (of the table itself for an
    /// in-memory LUT). File bytes are the domain of `PortablePackageLookReference.contentHash`, so
    /// a live Look and a saved revision that embeds the same file report the same hash. Computed
    /// once while parsing, off the main actor; reading it is free.
    let contentHash: String

    /// Includes table contents and authoring space as well as the stable LUT ID, so replacing a file
    /// in place cannot reuse a final preview merely because the path stayed the same.
    var cacheFingerprint: String {
        contentHash + ":" + authoringSpace.rawValue + ":" + id
    }

    // MARK: - Authoring-space header

    /// The comment key that stamps a `.cube` file with its authoring space:
    ///
    ///     # KROMORA_AUTHORING_SPACE: displayP3
    ///
    /// It is an ordinary `#` comment, so other tools ignore it. The key is case-sensitive; the value
    /// is a `WorkingSpace` raw value, `sRGB` or `displayP3`. The line must precede the table, appear
    /// at most once, and carries a recognized value, otherwise parsing fails. A file without it is
    /// interpreted as sRGB.
    static let authoringSpaceHeaderKey = "KROMORA_AUTHORING_SPACE"

    /// The header line that stamps `space`, without a trailing newline.
    static func authoringSpaceHeader(_ space: WorkingSpace) -> String {
        "# \(authoringSpaceHeaderKey): \(space.rawValue)"
    }

    /// The declaration in one trimmed comment line, `nil` when the line is not a declaration.
    /// Throws when the line names the key but its value is missing or unrecognized.
    private static func authoringSpaceDeclaration(inComment trimmed: String) throws -> WorkingSpace? {
        let body = trimmed.drop(while: { $0 == "#" || $0 == " " || $0 == "\t" })
        guard body.hasPrefix(authoringSpaceHeaderKey) else { return nil }
        let rest = body.dropFirst(authoringSpaceHeaderKey.count)
            .drop(while: { $0 == " " || $0 == "\t" })
        guard rest.first == ":" else {
            throw LUTError.invalidFormat("malformed \(authoringSpaceHeaderKey) declaration; expected `\(authoringSpaceHeaderKey): <space>`")
        }
        let value = rest.dropFirst().trimmingCharacters(in: .whitespaces)
        guard let space = WorkingSpace(rawValue: value) else {
            let known = WorkingSpace.allCases.map(\.rawValue).joined(separator: ", ")
            throw LUTError.invalidFormat(
                "unknown authoring space “\(value)” in \(authoringSpaceHeaderKey); use one of \(known)"
            )
        }
        return space
    }

    // MARK: - Encoding header

    /// The comment key that declares the transfer encoding of the table's node coordinates and values:
    ///
    ///     # KROMORA_ENCODING: sRGBTransfer
    ///
    /// The runtime interprets every table through the sRGB/Display P3 piecewise transfer function
    /// (`CIColorCubeWithColorSpace` in the authoring space). `sRGBTransfer` is therefore the only
    /// supported value, and an absent header means the same. Any other value (for example `hlg`) is
    /// rejected at parse time rather than silently rendered with the wrong transfer function.
    static let encodingHeaderKey = "KROMORA_ENCODING"
    static let supportedEncoding = "sRGBTransfer"

    /// Validates a `KROMORA_ENCODING` comment line; `false` when the line is not a declaration.
    private static func validateEncodingDeclaration(inComment trimmed: String) throws -> Bool {
        let body = trimmed.drop(while: { $0 == "#" || $0 == " " || $0 == "\t" })
        guard body.hasPrefix(encodingHeaderKey) else { return false }
        let suffix = body.dropFirst(encodingHeaderKey.count)
        // Do not mistake similarly named vendor comments for this key, but fail closed when the
        // exact key is present without its required colon. Otherwise a malformed HLG declaration
        // would be treated as absent and the table could render with the sRGB transfer function.
        guard suffix.isEmpty || suffix.first == ":" || suffix.first == " " || suffix.first == "\t" else {
            return false
        }
        let rest = suffix.drop(while: { $0 == " " || $0 == "\t" })
        guard rest.first == ":" else {
            throw LUTError.invalidFormat(
                "malformed \(encodingHeaderKey) declaration; expected `\(encodingHeaderKey): <encoding>`"
            )
        }
        let value = rest.dropFirst().trimmingCharacters(in: .whitespaces)
        guard value == supportedEncoding else {
            throw LUTError.unsupported(
                "\(encodingHeaderKey): \(value) is not supported; only \(supportedEncoding) tables can be rendered"
            )
        }
        return true
    }

    // MARK: - Hashable

    static func == (lhs: CubeLUT, rhs: CubeLUT) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    // MARK: - In-memory init (used by RecipeExtractor before the user saves)

    /// Build a CubeLUT directly from cube values, without touching disk.
    /// `cube` must be `size * size * size` SIMD3<Float> entries with R varying
    /// fastest, then G, then B (same ordering as the .cube file format).
    init(
        cube: [SIMD3<Float>],
        size: Int,
        name: String,
        category: String = "Derived",
        sourceURL: URL? = nil,
        source: LUTSource = .derived,
        authoringSpace: WorkingSpace = .current
    ) {
        precondition(cube.count == size * size * size, "cube count must equal size^3")
        self.size = size
        self.name = name
        self.category = category
        self.url = sourceURL ?? URL(fileURLWithPath: "/dev/null")
        self.source = source
        self.authoringSpace = authoringSpace

        var floats = [Float]()
        floats.reserveCapacity(cube.count * 4)
        for v in cube {
            floats.append(v.x)
            floats.append(v.y)
            floats.append(v.z)
            floats.append(1.0)
        }
        let table = floats.withUnsafeBufferPointer { Data(buffer: $0) }
        self.tableData = table
        // The same numbers in another space are another Look. sRGB hashes the bare table so existing
        // identities do not move.
        let identity = authoringSpace == .sRGB
            ? table : table + Data("space:\(authoringSpace.rawValue)".utf8)
        self.contentHash = RenderCacheHash.digest(identity)
        // The table has to be built before the ID, because the ID is made from it.
        self.id = sourceURL.map(Self.canonicalPath) ?? Self.derivedID(name: name, table: identity)
    }

    /// The identity of a LUT that exists only in memory: `derived://<name>/<hash of the table>`.
    ///
    /// **Content-derived, not random.** `docs/architecture/engineering.md` rules out a `UUID` because it
    /// mints fresh identity on construction, and that argument does not stop at the library scan it
    /// is written about — a `UUID()` here did the same thing one level down. Hashing the table means
    /// the same cube is always the same LUT, which is also the honest answer: two cubes with the same
    /// contents render identically and are interchangeable in `LUTFilterCache`.
    ///
    /// **`CryptoKit`, not `Hasher`.** Swift's `Hasher` is seeded per process, so an ID built from it
    /// would be stable within a launch and silently different across launches — the failure mode
    /// §4.3 exists to prevent, and one no single-process test can see.
    /// `LUTIDTests.testTheDerivedIDIsStableAcrossProcesses` pins a literal for that reason.
    ///
    /// The name is included because it identifies the source pair a derive came from, and two
    /// unrelated derives should not share a registry slot on the strength of a coincidence.
    ///
    /// 64 bits of the digest. This distinguishes the handful of derives in one session, not the
    /// world's LUTs.
    private static func derivedID(name: String, table: Data) -> String {
        let digest = SHA256.hash(data: table)
        let hex = digest.prefix(8).hexString
        return "derived://\(name)/\(hex)"
    }

    // MARK: - Parsing

    init(
        url: URL,
        category: String = "General",
        source: LUTSource = .user,
        displayName: String? = nil,
        stableID: String? = nil
    ) throws {
        self.url = url
        self.id = stableID ?? Self.canonicalPath(url)
        self.category = category
        self.source = source

        let rawName = url.deletingPathExtension().lastPathComponent
        // Clean common suffixes
        var cleaned = rawName
        for suffix in ["_33_Rec709", "_65_Rec709", "_Rec709"] {
            cleaned = cleaned.replacingOccurrences(of: suffix, with: "")
        }
        self.name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? displayName!
            : cleaned

        let fileSize: UInt64
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let byteCount = (attributes[.size] as? NSNumber)?.uint64Value else {
                throw LUTError.unreadable("file size is unavailable")
            }
            fileSize = byteCount
        } catch {
            if let error = error as? LUTError { throw error }
            throw LUTError.unreadable(error.localizedDescription)
        }
        guard fileSize <= UInt64(Self.maximumFileBytes) else {
            throw LUTError.invalidFormat(
                "file exceeds the maximum import size"
            )
        }

        var lutSize = 0
        var domainMin: SIMD3<Float> = .zero
        var domainMax: SIMD3<Float> = .one
        var expected = 0
        var floats: [Float] = []
        var normalizationMin: SIMD3<Float> = .zero
        var normalizationScale: SIMD3<Float> = .one
        var sawSize = false
        var sawTableData = false
        var declaredSpace: WorkingSpace?
        var metadataBytes = 0
        var metadataLines = 0
        var lineNumber = 0
        var reader: LUTLineReader
        do {
            reader = try LUTLineReader(url: url, maximumFileBytes: Self.maximumFileBytes,
                                       maximumLineBytes: Self.maximumLineBytes)
        } catch {
            if let error = error as? LUTError { throw error }
            throw LUTError.unreadable(error.localizedDescription)
        }

        func accountForMetadata(_ line: String) throws {
            metadataLines += 1
            metadataBytes += line.utf8.count
            guard metadataLines <= Self.maximumMetadataLines else {
                throw LUTError.invalidFormat(
                    "metadata exceeds the maximum metadata line count"
                )
            }
            guard metadataBytes <= Self.maximumMetadataBytes else {
                throw LUTError.invalidFormat(
                    "metadata exceeds the maximum metadata size"
                )
            }
        }

        while let rawLine = try reader.readLine() {
            lineNumber += 1
            // A UTF-8 BOM is legal in files emitted by some Windows tools. It is metadata, not part
            // of the first keyword. The parser otherwise treats the file as ordinary UTF-8 text.
            let line = lineNumber == 1
                ? rawLine.replacingOccurrences(of: "\u{FEFF}", with: "")
                : rawLine
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                if trimmed.hasPrefix("#") { _ = try Self.validateEncodingDeclaration(inComment: trimmed) }
                if trimmed.hasPrefix("#"), let space = try Self.authoringSpaceDeclaration(inComment: trimmed) {
                    guard !sawTableData else {
                        throw LUTError.invalidFormat(
                            "\(Self.authoringSpaceHeaderKey) must appear before table data (line \(lineNumber))"
                        )
                    }
                    guard declaredSpace == nil else {
                        throw LUTError.invalidFormat("\(Self.authoringSpaceHeaderKey) appears more than once")
                    }
                    declaredSpace = space
                }
                try accountForMetadata(line)
                continue
            }

            // Vendors commonly put a trailing comment after a data row. The `TITLE` value is not
            // used as the identity, so treating a # in metadata as a comment is harmless here.
            let withoutComment = trimmed.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)[0]
                .trimmingCharacters(in: .whitespaces)
            if withoutComment.isEmpty {
                try accountForMetadata(line)
                continue
            }

            // Once the declared table is full, no further semantic content is valid. Comments and
            // blank lines are accepted above, but an extra row is rejected before it is stored.
            if expected > 0 && floats.count == expected * 4 {
                throw LUTError.invalidFormat(
                    "trailing content after the expected table entries"
                )
            }
            let parts = withoutComment.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let first = parts.first else { continue }

            if first == "LUT_3D_SIZE" {
                guard !sawTableData else {
                    throw LUTError.invalidFormat("LUT_3D_SIZE must appear before table data (line \(lineNumber + 1))")
                }
                guard !sawSize else {
                    throw LUTError.invalidFormat("LUT_3D_SIZE appears more than once")
                }
                guard parts.count == 2, let s = Int(parts[1]) else {
                    throw LUTError.invalidFormat("invalid LUT_3D_SIZE on line \(lineNumber + 1)")
                }
                guard s >= Self.minimumSupportedSize, s <= Self.maximumSupportedSize else {
                    throw LUTError.invalidFormat(
                        "3D size \(s) is unsupported; use a size from \(Self.minimumSupportedSize) through \(Self.maximumSupportedSize)"
                    )
                }
                lutSize = s
                expected = s * s * s
                sawSize = true
                try accountForMetadata(line)
                continue
            }

            if first == "LUT_1D_SIZE" {
                throw LUTError.unsupported("1D .cube LUTs are not supported; import a 3D LUT")
            }

            if first == "DOMAIN_MIN" || first == "DOMAIN_MAX" {
                guard !sawTableData else {
                    throw LUTError.invalidFormat("\(first) must appear before table data (line \(lineNumber + 1))")
                }
                guard parts.count == 4,
                      let r = Float(parts[1]), let g = Float(parts[2]), let b = Float(parts[3]),
                      r.isFinite, g.isFinite, b.isFinite
                else {
                    throw LUTError.invalidFormat("\(first) requires three finite numbers (line \(lineNumber + 1))")
                }
                let value = SIMD3(r, g, b)
                if first == "DOMAIN_MIN" {
                    domainMin = value
                } else {
                    domainMax = value
                }
                try accountForMetadata(line)
                continue
            }

            // `LUT_3D_INPUT_RANGE` is a widely emitted compatibility spelling for a uniform
            // DOMAIN_MIN/DOMAIN_MAX pair. It is not needed for files using the standard keywords,
            // but accepting it makes vendor exports interoperable without changing the render path.
            if first == "LUT_3D_INPUT_RANGE" {
                guard !sawTableData, parts.count == 3,
                      let minimum = Float(parts[1]), let maximum = Float(parts[2]),
                      minimum.isFinite, maximum.isFinite
                else {
                    throw LUTError.invalidFormat("LUT_3D_INPUT_RANGE requires two finite numbers (line \(lineNumber + 1))")
                }
                domainMin = SIMD3(repeating: minimum)
                domainMax = SIMD3(repeating: maximum)
                try accountForMetadata(line)
                continue
            }

            if first == "TITLE" {
                // TITLE is display metadata. Kromora keeps the filename as the stable, predictable
                // browser name because it must not change when a vendor rewrites metadata in place.
                guard !sawTableData else {
                    throw LUTError.invalidFormat("TITLE must appear before table data")
                }
                try accountForMetadata(line)
                continue
            }

            let numericValues = parts.compactMap { Float($0) }
            if numericValues.count == parts.count {
                guard sawSize else {
                    throw LUTError.invalidFormat("table data appears before LUT_3D_SIZE (line \(lineNumber + 1))")
                }
                guard parts.count == 3,
                      numericValues.allSatisfy(\.isFinite)
                else {
                    throw LUTError.invalidFormat("table row must contain three finite numbers (line \(lineNumber + 1))")
                }

                if !sawTableData {
                    for axis in 0..<3 where domainMax[axis] < domainMin[axis] {
                        throw LUTError.invalidFormat("DOMAIN_MAX must not be below DOMAIN_MIN")
                    }
                    normalizationMin = domainMin
                    normalizationScale = domainMax - domainMin
                    for axis in 0..<3 where !(normalizationScale[axis] > 0) {
                        normalizationMin[axis] = 0
                        normalizationScale[axis] = 1
                    }
                    // The dimension, file, line, and metadata limits have all been checked before
                    // this allocation. Rows go directly into the final RGBA table.
                    floats.reserveCapacity(expected * 4)
                }

                let r = (numericValues[0] - normalizationMin.x) / normalizationScale.x
                let g = (numericValues[1] - normalizationMin.y) / normalizationScale.y
                let b = (numericValues[2] - normalizationMin.z) / normalizationScale.z
                floats.append(contentsOf: [r, g, b, 1.0])
                sawTableData = true
            } else if numericValues.isEmpty {
                // Unknown vendor metadata is safe to ignore. Numeric-looking malformed rows are
                // rejected above so a broken LUT cannot be silently shortened or partially applied.
                guard !sawTableData else {
                    throw LUTError.invalidFormat("metadata must appear before table data")
                }
                try accountForMetadata(line)
                continue
            } else {
                throw LUTError.invalidFormat("unrecognized numeric line (line \(lineNumber + 1))")
            }
        }

        guard lutSize > 0 else {
            throw LUTError.invalidFormat("LUT_3D_SIZE not found")
        }
        let actualRows = floats.count / 4
        guard actualRows == expected else {
            throw LUTError.invalidFormat("Expected \(expected) entries, got \(actualRows)")
        }

        self.size = lutSize
        self.authoringSpace = declaredSpace ?? .sRGB

        self.tableData = floats.withUnsafeBufferPointer { buffer in
            Data(buffer: buffer)
        }
        // The reader has now consumed the whole file, so this is the hash of exactly the bytes
        // that were parsed — a file replaced mid-parse cannot pair old bytes with a new hash.
        self.contentHash = reader.contentHash()
    }

    private static func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    // MARK: - Inspection

    /// The flattened RGBA float table handed to Core Image, as floats.
    ///
    /// Exists for tests: rendering through Core Image clamps NaN to 0, so a
    /// corrupt table is invisible from the output side and has to be inspected
    /// directly.
    var tableFloats: [Float] {
        tableData.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    /// Up to `count` evenly-spaced RGB samples from the table, without materializing the full float
    /// array. A 65³ table is ~4.4 MB; a SwiftUI preview swatch that copied `tableFloats` on every
    /// row render would do that on every scroll/selection update instead of once per LUT.
    func previewSamples(count: Int) -> [SIMD3<Float>] {
        guard count > 0 else { return [] }
        return tableData.withUnsafeBytes { raw -> [SIMD3<Float>] in
            let floats = raw.bindMemory(to: Float.self)
            let entries = floats.count / 4
            guard entries > 0 else { return [] }
            var result: [SIMD3<Float>] = []
            result.reserveCapacity(count)
            for i in 0..<count {
                let entryIndex = i == count - 1 ? entries - 1 : min(i * entries / count, entries - 1)
                let offset = entryIndex * 4
                result.append(SIMD3(floats[offset], floats[offset + 1], floats[offset + 2]))
            }
            return result
        }
    }

    // MARK: - Core Image Filter

    /// Creates a CIColorCube filter configured with this LUT.
    ///
    /// The cube is interpolated in its **authoring space**, never in the canvas/export target: an
    /// sRGB Look keeps its sRGB meaning in a Display P3 pipeline. See `WorkingSpace`.
    func makeFilter() -> CIFilter? {
        guard let filter = CIFilter(name: "CIColorCubeWithColorSpace") else { return nil }
        filter.setValue(size, forKey: "inputCubeDimension")
        filter.setValue(tableData as NSData, forKey: "inputCubeData")
        filter.setValue(authoringSpace.cgColorSpace, forKey: "inputColorSpace")
        return filter
    }

    /// Apply this LUT to a CIImage and return the result.
    func apply(to image: CIImage) -> CIImage? {
        guard let filter = makeFilter() else { return nil }
        filter.setValue(image, forKey: kCIInputImageKey)
        return filter.outputImage
    }

    /// Apply this LUT at a given strength and return the result.
    ///
    /// `intensity` is clamped to 0...1: `1` is the full LUT, `0` is the
    /// untouched original, and values in between crossfade the graded result
    /// back toward the original via `CIDissolveTransition`. The graded image
    /// and the source share the same extent (a color cube is a per-pixel
    /// remap), so the dissolve is a clean opacity blend.
    ///
    /// Note the crossfade happens in the `CIContext`'s working space (≈ linear light), **not** in
    /// the authoring space, which governs cube interpolation only. Measured: a to-black LUT over white
    /// reads 188 at intensity 0.5, where a perceptual mix would read ~128. See `docs/architecture/engineering.md`
    /// §8.1; changing it later is a visible look change for every sub-100% render.
    func apply(to image: CIImage, intensity: Double) -> CIImage? {
        let t = max(0, min(1, intensity))
        // Build nothing when the LUT contributes nothing — a 65³ cube is ~4.4 MB to hand over.
        if t <= 0 { return image }
        return apply(to: image, intensity: t, using: makeFilter())
    }

    /// The shared body of the two `apply` overloads, taking a cube filter rather than making one.
    ///
    /// Exists so `RenderPipeline` can pass a filter from `LUTFilterCache` without a second copy of the
    /// dissolve logic. Two implementations of a crossfade would be two things to keep in step, and
    /// §8.1 of the spec is explicit that the blend's behaviour is shipping behaviour — a divergence
    /// here would be a visible look change on one path only.
    func apply(to image: CIImage, intensity: Double, using cubeFilter: CIFilter?) -> CIImage? {
        let t = max(0, min(1, intensity))
        if t <= 0 { return image }
        guard let cubeFilter else { return nil }

        cubeFilter.setValue(image, forKey: kCIInputImageKey)
        guard let graded = cubeFilter.outputImage else { return nil }
        if t >= 1 { return graded }

        guard let mix = CIFilter(name: "CIDissolveTransition") else { return graded }
        mix.setValue(image, forKey: kCIInputImageKey)
        mix.setValue(graded, forKey: kCIInputTargetImageKey)
        mix.setValue(t, forKey: kCIInputTimeKey)
        return mix.outputImage ?? graded
    }

    // MARK: - Writing

    /// Serialize a cube to .cube text format. Inverse of the parser above.
    /// Index ordering: R fastest, G middle, B slowest.
    static func cubeFileContents(
        cube: [SIMD3<Float>],
        size: Int,
        title: String,
        authoringSpace: WorkingSpace = .sRGB,
        comments: [String] = []
    ) -> String {
        precondition(cube.count == size * size * size, "cube count must equal size^3")
        var lines: [String] = []
        lines.reserveCapacity(cube.count + comments.count + 6)
        lines.append("# Generated by Kromora")
        lines.append(authoringSpaceHeader(authoringSpace))
        for comment in comments {
            lines.append(contentsOf: comment.components(separatedBy: .newlines).map {
                "# \($0.replacingOccurrences(of: "#", with: ""))"
            })
        }
        let safeTitle = title.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
        lines.append("TITLE \"\(safeTitle)\"")
        lines.append("LUT_3D_SIZE \(size)")
        lines.append("DOMAIN_MIN 0.0 0.0 0.0")
        lines.append("DOMAIN_MAX 1.0 1.0 1.0")
        for v in cube {
            let r = max(0, min(1, v.x))
            let g = max(0, min(1, v.y))
            let b = max(0, min(1, v.z))
            lines.append(String(format: "%.6f %.6f %.6f", r, g, b))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Write a cube to disk in .cube format.
    static func write(
        cube: [SIMD3<Float>],
        size: Int,
        title: String,
        authoringSpace: WorkingSpace = .sRGB,
        to url: URL
    ) throws {
        let text = cubeFileContents(cube: cube, size: size, title: title, authoringSpace: authoringSpace)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Write already-serialized cube text. Look export uses this overload to retain its support
    /// matrix and conversion-limit comments while the ordinary writer remains unchanged.
    static func write(text: String, to url: URL) throws {
        try text.write(to: url, atomically: true, encoding: .utf8)
    }
}

/// Small, bounded line reader for user-provided LUT text. It never loads more than one chunk and
/// one line, and checks the byte limit again while reading to cover a file that grows after its
/// attributes were inspected.
private final class LUTLineReader {
    private let handle: FileHandle
    private let maximumFileBytes: Int
    private let maximumLineBytes: Int
    private var bytesRead = 0
    private var chunk: [UInt8] = []
    private var chunkIndex = 0
    private var reachedEOF = false
    private var hasher = SHA256()

    init(url: URL, maximumFileBytes: Int, maximumLineBytes: Int) throws {
        do {
            self.handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw LUTError.unreadable(error.localizedDescription)
        }
        self.maximumFileBytes = maximumFileBytes
        self.maximumLineBytes = maximumLineBytes
    }

    deinit {
        try? handle.close()
    }

    func readLine() throws -> String? {
        var line: [UInt8] = []
        line.reserveCapacity(min(maximumLineBytes, 4096))

        while true {
            if chunkIndex >= chunk.count {
                guard !reachedEOF else {
                    return line.isEmpty ? nil : try decode(line)
                }

                if bytesRead >= maximumFileBytes {
                    let extra = try read(upToCount: 1)
                    guard extra.isEmpty else {
                        throw LUTError.invalidFormat("file exceeds the maximum import size")
                    }
                    reachedEOF = true
                    return line.isEmpty ? nil : try decode(line)
                }

                let amount = min(64 * 1024, maximumFileBytes - bytesRead)
                let data = try read(upToCount: amount)
                guard !data.isEmpty else {
                    reachedEOF = true
                    return line.isEmpty ? nil : try decode(line)
                }
                chunk = Array(data)
                chunkIndex = 0
            }

            let byte = chunk[chunkIndex]
            chunkIndex += 1
            bytesRead += 1
            if byte == 0x0A { // LF; CRLF is handled by removing the preceding CR below.
                if line.last == 0x0D { line.removeLast() }
                return try decode(line)
            }
            guard line.count < maximumLineBytes else {
                throw LUTError.invalidFormat("line exceeds the maximum import line length")
            }
            line.append(byte)
        }
    }

    private func decode(_ bytes: [UInt8]) throws -> String {
        guard let line = String(bytes: bytes, encoding: .utf8) else {
            throw LUTError.unreadable("file is not valid UTF-8")
        }
        return line
    }

    /// SHA-256 (lowercase hex) of every byte read so far. Meaningful once `readLine` has returned
    /// `nil`, i.e. after end of file.
    func contentHash() -> String {
        hasher.finalize().hexString
    }

    private func read(upToCount count: Int) throws -> Data {
        do {
            let data = try handle.read(upToCount: count) ?? Data()
            hasher.update(data: data)
            return data
        } catch {
            throw LUTError.unreadable(error.localizedDescription)
        }
    }
}

// MARK: - Errors

enum LUTError: LocalizedError, Sendable {
    case invalidFormat(String)
    case unsupported(String)
    case unreadable(String)

    var errorDescription: String? {
        switch self {
        case .invalidFormat(let msg): return "Invalid .cube file: \(msg)"
        case .unsupported(let msg): return "Unsupported LUT file: \(msg)"
        case .unreadable(let msg): return "Could not read LUT file: \(msg)"
        }
    }
}
