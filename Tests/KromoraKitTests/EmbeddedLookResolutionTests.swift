import CoreGraphics
import ImageIO
import XCTest
@testable import KromoraKit

/// KRMA-1156: a package edit reproduces its Look from the package alone. The embedded, content-
/// addressed bytes are what a revision renders with; the external Look file is only an import
/// source, so moving, deleting or replacing it must not change or invalidate a saved edit.
@MainActor
final class EmbeddedLookResolutionTests: TempDirectoryTestCase {
    private struct Harness {
        let fixture: EditPackageFixture
        let reference: EditSourceReference
        let sourceURL: URL
        let looksDirectory: URL
        let lookID: LUTID
        let lookBytes: Data
        let look: CubeLUT
    }

    /// A non-identity table so a wrong or missing Look changes pixels.
    private func cubeText(red: Float, blue: Float) -> String {
        var lines = ["TITLE \"graded\"", "LUT_3D_SIZE 4"]
        for b in 0..<4 {
            for g in 0..<4 {
                for r in 0..<4 {
                    lines.append(String(
                        format: "%.6f %.6f %.6f",
                        min(1, Float(r) / 3 * red), Float(g) / 3, min(1, Float(b) / 3 * blue)))
                }
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func makeHarness(name: String = "Warm.cube") throws -> Harness {
        let directory = tempDirectory.appendingPathComponent("looks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lookURL = try Fixtures.writeCube(cubeText(red: 1.3, blue: 0.7), named: name, in: directory)
        let look = try CubeLUT(url: lookURL)
        let sourceURL = try Fixtures.writeGradientPNG(
            width: 24, height: 16, named: "photo-\(UUID().uuidString).png", in: tempDirectory)
        let fixture = makeEditPackageFixture()
        try fixture.register(sourceURL)
        return Harness(
            fixture: fixture, reference: EditSourceReference(assetID: .file(sourceURL), url: sourceURL),
            sourceURL: sourceURL, looksDirectory: directory, lookID: look.lutID,
            lookBytes: try Data(contentsOf: lookURL), look: look)
    }

    private func lookedDocument(_ harness: Harness, exposure: Double? = nil) -> EditDocument {
        var document = EditDocument(
            adjustments: exposure.map { [.exposure(ev: $0)] } ?? [],
            lut: LUTSettings(lutID: harness.lookID, intensity: 1))
        document.lut.intensity = 1
        return document
    }

    /// A store as a fresh launch of a profile without the external Look folder would have: it never
    /// saw the Look browser's bytes.
    private func freshStore(_ harness: Harness) -> EditDocumentStore { harness.fixture.store() }

    private func currentReferences(_ harness: Harness) throws -> [PortablePackageLookReference] {
        try harness.fixture.package.readEditRevision(for: harness.reference.portableAssetID).lookReferences
    }

    private func coordinator(
        _ looks: [CubeLUT] = [], store: EditDocumentStore? = nil
    ) -> LookSelectionCoordinator {
        let library = makeLUTLibrary()
        library.allLUTs = looks
        return LookSelectionCoordinator(library: library, store: store)
    }

    // MARK: Reopen

    func testFreshStoreResolvesTheLookFromThePackageWithoutTheExternalFile() async throws {
        let h = try makeHarness()
        let writer = h.fixture.store()
        await writer.setEmbeddedLookBytes([h.lookID.raw: h.lookBytes])
        try await writer.save(lookedDocument(h), for: h.reference)
        try FileManager.default.removeItem(at: h.looksDirectory)

        let reopened = freshStore(h)
        let loaded = await reopened.load(for: h.reference)
        XCTAssertTrue(loaded.found)
        XCTAssertEqual(loaded.document.lut.lutID, h.lookID)
        let stored = try XCTUnwrap(reopened.storedLooks.storedLook(for: h.reference.portableAssetID))
        guard case .embedded(let embedded) = stored else { return XCTFail("expected embedded Look") }
        XCTAssertEqual(embedded.contentHash, h.look.contentHash)
        XCTAssertEqual(embedded.lutID, h.lookID)

        let resolver = coordinator(store: reopened)
        XCTAssertNil(resolver.resolve(h.lookID), "the library alone cannot resolve it: the file is gone")
        let resolved = try XCTUnwrap(resolver.resolve(h.lookID, for: h.reference))
        XCTAssertEqual(resolved.cacheFingerprint, h.look.cacheFingerprint)
        XCTAssertEqual(resolver.refreshStatus(for: h.lookID, reference: h.reference), .cleared)

        let input = try TestImages.gradient(width: 16, height: 8)
        let original = try Pixels.bytes(of: XCTUnwrap(h.look.apply(to: input, intensity: 1)))
        let reproduced = try Pixels.bytes(of: XCTUnwrap(resolved.apply(to: input, intensity: 1)))
        XCTAssertEqual(reproduced, original)
        let ungraded = try Pixels.bytes(of: input)
        XCTAssertNotEqual(ungraded, original, "the fixture Look must visibly grade the image")
    }

    func testOrdinaryEditAfterReopenKeepsTheEmbeddedReferenceWithoutTheExternalFile() async throws {
        let h = try makeHarness()
        let writer = h.fixture.store()
        await writer.setEmbeddedLookBytes([h.lookID.raw: h.lookBytes])
        try await writer.save(lookedDocument(h), for: h.reference)
        let original = try currentReferences(h)
        XCTAssertEqual(original.count, 1)
        try FileManager.default.removeItem(at: h.looksDirectory)

        let reopened = freshStore(h)
        _ = await reopened.load(for: h.reference)
        try await reopened.save(lookedDocument(h, exposure: 0.4), for: h.reference)

        XCTAssertEqual(try currentReferences(h), original, "the existing verified reference is carried forward")
        let revision = try h.fixture.package.readEditRevision(for: h.reference.portableAssetID)
        XCTAssertEqual(revision.revision, 2)
        XCTAssertEqual(try h.fixture.package.readEmbeddedLook(original[0]), h.lookBytes)
        XCTAssertEqual(revision.document.lut.lutID, h.lookID)
    }

    // MARK: Replacement and re-selection

    func testReplacedExternalFileDoesNotChangeASavedRevisionUntilTheUserReselects() async throws {
        let h = try makeHarness()
        let store = h.fixture.store()
        await store.setEmbeddedLookBytes([h.lookID.raw: h.lookBytes])
        try await store.save(lookedDocument(h), for: h.reference)
        let original = try currentReferences(h)

        // The file at the same path is replaced with a different grade and the browser rescans.
        let replacedURL = try Fixtures.writeCube(
            cubeText(red: 0.6, blue: 1.4), named: h.look.url.lastPathComponent, in: h.looksDirectory)
        let replaced = try CubeLUT(url: replacedURL)
        XCTAssertEqual(replaced.lutID, h.lookID)
        XCTAssertNotEqual(replaced.contentHash, h.look.contentHash)
        await store.setEmbeddedLookBytes([h.lookID.raw: try Data(contentsOf: replacedURL)])

        try await store.save(lookedDocument(h, exposure: 0.2), for: h.reference)
        XCTAssertEqual(try currentReferences(h), original, "an ordinary save must not adopt the replacement")
        let reopened = freshStore(h)
        _ = await reopened.load(for: h.reference)
        let stillOriginal = try XCTUnwrap(reopened.storedLooks.storedLook(for: h.reference.portableAssetID))
        XCTAssertEqual(stillOriginal.contentHash, h.look.contentHash)

        // Choosing the Look again in the browser is the deliberate act that adopts the new bytes.
        let selection = coordinator([replaced], store: store)
        XCTAssertTrue(selection.replacesStoredBytes(with: replaced, for: h.reference))
        XCTAssertFalse(selection.replacesStoredBytes(with: h.look, for: h.reference),
                       "re-selecting the bytes the revision already embeds is not a change")
        selection.adopt(.embedded(replaced), for: h.reference)
        try await store.save(lookedDocument(h, exposure: 0.2), for: h.reference)
        XCTAssertEqual(
            try currentReferences(h), [PortablePackageLookReference(data: try Data(contentsOf: replacedURL))])
        XCTAssertEqual(store.storedLooks.storedLook(for: h.reference.portableAssetID)?.contentHash,
                       replaced.contentHash)

        // The adoption is one-shot: the next ordinary save keeps the adopted bytes.
        await store.setEmbeddedLookBytes([h.lookID.raw: h.lookBytes])
        try await store.save(lookedDocument(h, exposure: 0.3), for: h.reference)
        XCTAssertEqual(
            try currentReferences(h), [PortablePackageLookReference(data: try Data(contentsOf: replacedURL))])
    }

    func testChoosingADifferentLookEmbedsTheNewLookNotTheOldReference() async throws {
        let h = try makeHarness()
        let store = h.fixture.store()
        await store.setEmbeddedLookBytes([h.lookID.raw: h.lookBytes])
        try await store.save(lookedDocument(h), for: h.reference)

        let otherURL = try Fixtures.writeCube(
            cubeText(red: 0.5, blue: 1.0), named: "Other.cube", in: h.looksDirectory)
        let other = try CubeLUT(url: otherURL)
        await store.setEmbeddedLookBytes([
            h.lookID.raw: h.lookBytes, other.lutID.raw: try Data(contentsOf: otherURL),
        ])
        var document = lookedDocument(h)
        document.lut.lutID = other.lutID
        try await store.save(document, for: h.reference)

        XCTAssertEqual(try currentReferences(h).map(\.contentHash), [other.contentHash])
    }

    // MARK: Snapshots and history

    func testSnapshotAndRestoreReproduceTheirOwnLook() async throws {
        let h = try makeHarness()
        let store = h.fixture.store()
        await store.setEmbeddedLookBytes([h.lookID.raw: h.lookBytes])
        try await store.save(lookedDocument(h), for: h.reference)
        let original = try currentReferences(h)
        try FileManager.default.removeItem(at: h.looksDirectory)

        let reopened = freshStore(h)
        _ = await reopened.load(for: h.reference)
        try await reopened.saveSnapshot(lookedDocument(h, exposure: 0.1), named: "Keep", for: h.reference)
        try await reopened.save(EditDocument(adjustments: [.exposure(ev: 0.5)]), for: h.reference)
        XCTAssertNil(reopened.storedLooks.storedLook(for: h.reference.portableAssetID),
                     "a revision with no Look pins nothing")

        let history = try await reopened.history(for: h.reference)
        let snapshot = try XCTUnwrap(history.first { $0.snapshotName == "Keep" })
        XCTAssertEqual(snapshot.lookReferences, original, "the snapshot embeds the carried-forward Look")

        try await reopened.selectRevision(snapshot.revision, for: h.reference)
        let restored = try XCTUnwrap(reopened.storedLooks.storedLook(for: h.reference.portableAssetID))
        XCTAssertEqual(restored.contentHash, h.look.contentHash)
        let resolved = try XCTUnwrap(coordinator().resolve(h.lookID, stored: restored))
        XCTAssertEqual(resolved.cacheFingerprint, h.look.cacheFingerprint)

        try await reopened.selectRevision(1, for: h.reference)
        XCTAssertEqual(reopened.storedLooks.storedLook(for: h.reference.portableAssetID)?.contentHash,
                       h.look.contentHash)
    }

    // MARK: Retired and unresolvable Looks

    func testRetiredStarterIDKeepsReproducingItsSavedBytes() async throws {
        let h = try makeHarness()
        let retired = LUTID(raw: "kromora.starter.silver-noir")
        let replacementURL = try Fixtures.writeCube(
            cubeText(red: 0.4, blue: 1.0), named: "fine-mono.cube", in: h.looksDirectory)
        let replacement = try CubeLUT(
            url: replacementURL, source: .bundled, stableID: "kromora.starter.fine-mono")
        var document = lookedDocument(h)
        document.lut.lutID = retired
        let store = h.fixture.store()
        await store.setEmbeddedLookBytes([retired.raw: h.lookBytes])
        try await store.save(document, for: h.reference)

        let reopened = freshStore(h)
        _ = await reopened.load(for: h.reference)
        let stored = try XCTUnwrap(reopened.storedLooks.storedLook(for: h.reference.portableAssetID))
        let resolver = coordinator([replacement])

        XCTAssertEqual(resolver.resolve(retired)?.contentHash, replacement.contentHash,
                       "browsing still maps a retired ID to its successor")
        let reproduced = try XCTUnwrap(resolver.resolve(retired, stored: stored))
        XCTAssertEqual(reproduced.contentHash, h.look.contentHash, "a saved revision is not re-pointed")
        XCTAssertEqual(reproduced.lutID, retired)
    }

    func testUnloadableEmbeddedLookStaysUnresolvedAndNeverSubstitutesAnotherLook() async throws {
        let h = try makeHarness()
        let store = h.fixture.store()
        await store.setEmbeddedLookBytes([h.lookID.raw: h.lookBytes])
        try await store.save(lookedDocument(h), for: h.reference)
        let reference = try XCTUnwrap(currentReferences(h).first)
        let blob = try h.fixture.package.packageURL(for: reference.relativePath)
        try Data("corrupt".utf8).write(to: blob)
        try FileManager.default.removeItem(at: h.looksDirectory)

        let reopened = freshStore(h)
        let loaded = await reopened.load(for: h.reference)
        XCTAssertEqual(loaded.document.lut.lutID, h.lookID, "the stored reference is kept")
        let stored = try XCTUnwrap(reopened.storedLooks.storedLook(for: h.reference.portableAssetID))
        XCTAssertEqual(stored, .unavailable(id: h.lookID, contentHash: reference.contentHash))

        // Neither an absent file nor a different file at the same path may stand in for it.
        let different = try CubeLUT(
            url: Fixtures.writeCube(
                cubeText(red: 0.5, blue: 0.5), named: h.look.url.lastPathComponent,
                in: tempDirectory))
        XCTAssertEqual(different.lutID.raw.hasSuffix(h.look.url.lastPathComponent), true)
        let resolver = coordinator([different])
        XCTAssertNil(resolver.resolve(different.lutID, stored: .unavailable(
            id: different.lutID, contentHash: reference.contentHash)))
        XCTAssertNil(coordinator().resolve(h.lookID, stored: stored))

        // A library file with exactly the saved bytes is an exact stand-in.
        let sameURL = try Fixtures.writeCube(
            cubeText(red: 1.3, blue: 0.7), named: "Same.cube", in: tempDirectory)
        let same = try CubeLUT(url: sameURL)
        XCTAssertEqual(
            coordinator([same]).resolve(
                same.lutID, stored: .unavailable(id: same.lutID, contentHash: same.contentHash))?.contentHash,
            same.contentHash)
    }

    // MARK: Virtual copies

    /// A virtual copy is a new asset with no revision of its own. Registering a second photo stands
    /// in for the copy the library creates; the store sees only the asset identity.
    private func registerCopy(_ h: Harness) throws -> EditSourceReference {
        let copyURL = try Fixtures.writeGradientPNG(
            width: 24, height: 16, named: "copy-\(UUID().uuidString).png", in: tempDirectory)
        try h.fixture.register(copyURL)
        return EditSourceReference(assetID: .file(copyURL), url: copyURL)
    }

    private func references(
        of source: EditSourceReference, _ h: Harness
    ) throws -> [PortablePackageLookReference] {
        try h.fixture.package.readEditRevision(for: source.portableAssetID).lookReferences
    }

    func testVirtualCopyCarriesTheSourceLookWhenTheExternalFileIsGone() async throws {
        let h = try makeHarness()
        let source = h.fixture.store()
        await source.setEmbeddedLookBytes([h.lookID.raw: h.lookBytes])
        try await source.save(lookedDocument(h), for: h.reference)
        let sourceReferences = try currentReferences(h)
        try FileManager.default.removeItem(at: h.looksDirectory)
        let copy = try registerCopy(h)

        // A fresh store never saw the Look browser's bytes, as after a relaunch without the folder.
        let copier = freshStore(h)
        try await copier.saveVirtualCopy(
            lookedDocument(h, exposure: 0.2), for: copy, copiedFrom: h.reference
        )
        XCTAssertEqual(
            try references(of: copy, h), sourceReferences, "the copy pins the source's Look"
        )

        // Editing the source afterwards leaves the copy's edit and its Look untouched.
        try await source.save(lookedDocument(h, exposure: 0.9), for: h.reference)
        XCTAssertEqual(try references(of: copy, h), sourceReferences)

        let reopened = freshStore(h)
        let loaded = await reopened.load(for: copy)
        XCTAssertTrue(loaded.found)
        XCTAssertEqual(loaded.document.lut.lutID, h.lookID)
        XCTAssertEqual(loaded.document.adjustments, [.exposure(ev: 0.2)])
        let stored = try XCTUnwrap(reopened.storedLooks.storedLook(for: copy.portableAssetID))
        guard case .embedded(let embedded) = stored else {
            return XCTFail("the copy should reproduce its Look from the package")
        }
        XCTAssertEqual(embedded.contentHash, h.look.contentHash)

        let resolved = try XCTUnwrap(coordinator(store: reopened).resolve(h.lookID, for: copy))
        let input = try TestImages.gradient(width: 16, height: 8)
        let original = try Pixels.bytes(of: XCTUnwrap(h.look.apply(to: input, intensity: 1)))
        let reproduced = try Pixels.bytes(of: XCTUnwrap(resolved.apply(to: input, intensity: 1)))
        XCTAssertEqual(reproduced, original)

        // Export the copy from the package alone, and compare with the session that authored it.
        let expectedFolder = tempDirectory.appendingPathComponent("copy-a", isDirectory: true)
        let actualFolder = tempDirectory.appendingPathComponent("copy-b", isDirectory: true)
        for folder in [expectedFolder, actualFolder] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let copyURL = try XCTUnwrap(copy.url)
        let authored = ExportCoordinator(exportEngine: RenderEngine(), photosDelivery: nil)
        let authoredItem = ExportCoordinator.BatchItem(
            url: copyURL, data: nil, name: "copy",
            document: lookedDocument(h, exposure: 0.2), lut: h.look
        )
        let expected = await authored.performBatchExport(
            [authoredItem],
            document: EditDocument(), lut: nil, format: .png, to: expectedFolder
        )
        XCTAssertEqual(expected.exported, 1)

        let copyResolver = coordinator(store: reopened)
        let exporter = ExportCoordinator(
            exportEngine: RenderEngine(), editStore: reopened,
            lutResolver: { id, reference in copyResolver.resolve(id, for: reference) },
            photosDelivery: nil
        )
        let actual = await exporter.performBatchExport(
            [ExportCoordinator.BatchItem(url: copyURL, data: nil, name: "copy")],
            document: EditDocument(), lut: nil, format: .png, to: actualFolder
        )
        XCTAssertEqual(actual.exported, 1)
        XCTAssertEqual(actual.failed, 0)
        let exportedPixels = try pixels(inOnlyFileOf: actualFolder)
        XCTAssertEqual(exportedPixels, try pixels(inOnlyFileOf: expectedFolder))
    }

    func testVirtualCopyOfAnUnloadableLookKeepsTheReferenceWithoutSubstitution() async throws {
        let h = try makeHarness()
        let source = h.fixture.store()
        await source.setEmbeddedLookBytes([h.lookID.raw: h.lookBytes])
        try await source.save(lookedDocument(h), for: h.reference)
        let reference = try XCTUnwrap(currentReferences(h).first)
        let blob = try h.fixture.package.packageURL(for: reference.relativePath)
        try Data("corrupt".utf8).write(to: blob)

        // A different grade now sits at the same path under the same ID.
        let replacementURL = try Fixtures.writeCube(
            cubeText(red: 0.5, blue: 0.5), named: h.look.url.lastPathComponent, in: h.looksDirectory
        )
        let replacement = try CubeLUT(url: replacementURL)
        XCTAssertEqual(replacement.lutID, h.lookID)
        let copy = try registerCopy(h)

        let copier = freshStore(h)
        try await copier.saveVirtualCopy(
            lookedDocument(h, exposure: 0.2), for: copy, copiedFrom: h.reference
        )
        XCTAssertEqual(
            try references(of: copy, h), [reference], "the copy retains the unresolved reference"
        )

        let reopened = freshStore(h)
        let loaded = await reopened.load(for: copy)
        XCTAssertEqual(loaded.document.lut.lutID, h.lookID)
        XCTAssertEqual(
            reopened.storedLooks.storedLook(for: copy.portableAssetID),
            .unavailable(id: h.lookID, contentHash: reference.contentHash)
        )
        XCTAssertNil(
            coordinator([replacement], store: reopened).resolve(h.lookID, for: copy),
            "a different file under the same ID must not stand in for the copy's Look"
        )

        // The copy's next ordinary edit carries the same unresolved reference forward.
        try await reopened.save(lookedDocument(h, exposure: 0.4), for: copy)
        XCTAssertEqual(try references(of: copy, h), [reference])
        XCTAssertEqual(
            reopened.storedLooks.storedLook(for: copy.portableAssetID),
            .unavailable(id: h.lookID, contentHash: reference.contentHash)
        )
    }

    func testVirtualCopyOfACorruptBlobKeepsTheReferenceDespiteBrowserBytes() async throws {
        let h = try makeHarness()
        let source = h.fixture.store()
        await source.setEmbeddedLookBytes([h.lookID.raw: h.lookBytes])
        try await source.save(lookedDocument(h), for: h.reference)
        let reference = try XCTUnwrap(currentReferences(h).first)
        let blob = try h.fixture.package.packageURL(for: reference.relativePath)
        try Data("corrupt".utf8).write(to: blob)
        let copy = try registerCopy(h)

        // The browser holds exactly the saved bytes, but the existing blob is immutable: the save
        // must carry the reference rather than fail trying to write over it.
        let copier = h.fixture.store()
        await copier.setEmbeddedLookBytes([h.lookID.raw: h.lookBytes])
        try await copier.saveVirtualCopy(
            lookedDocument(h, exposure: 0.2), for: copy, copiedFrom: h.reference
        )
        XCTAssertEqual(try references(of: copy, h), [reference])
    }

    func testVirtualCopyRestoresAMissingBlobFromAMatchingBrowserFile() async throws {
        let h = try makeHarness()
        let source = h.fixture.store()
        await source.setEmbeddedLookBytes([h.lookID.raw: h.lookBytes])
        try await source.save(lookedDocument(h), for: h.reference)
        let reference = try XCTUnwrap(currentReferences(h).first)
        let blob = try h.fixture.package.packageURL(for: reference.relativePath)
        try FileManager.default.removeItem(at: blob)
        let copy = try registerCopy(h)

        let copier = h.fixture.store()
        await copier.setEmbeddedLookBytes([h.lookID.raw: h.lookBytes])
        try await copier.saveVirtualCopy(
            lookedDocument(h, exposure: 0.2), for: copy, copiedFrom: h.reference
        )
        XCTAssertEqual(try references(of: copy, h), [reference])
        XCTAssertEqual(try h.fixture.package.readEmbeddedLook(reference), h.lookBytes)
    }

    // MARK: Bounded working set

    private struct DistinctLookPhoto {
        let reference: EditSourceReference
        let look: CubeLUT
    }

    /// Saves one photo per Look, each with its own grade, so no two photos share a table.
    private func savePhotosWithDistinctLooks(_ h: Harness, count: Int) async throws
        -> [DistinctLookPhoto]
    {
        var bytes: [String: Data] = [:]
        var photos: [DistinctLookPhoto] = []
        for index in 0..<count {
            let lookURL = try Fixtures.writeCube(
                cubeText(red: 0.5 + Float(index) * 0.03, blue: 0.7),
                named: "Distinct-\(index).cube", in: h.looksDirectory)
            let look = try CubeLUT(url: lookURL)
            bytes[look.lutID.raw] = try Data(contentsOf: lookURL)
            let photoURL = try Fixtures.writeGradientPNG(
                width: 24, height: 16, named: "distinct-\(index).png", in: tempDirectory)
            try h.fixture.register(photoURL)
            photos.append(
                DistinctLookPhoto(
                    reference: EditSourceReference(assetID: .file(photoURL), url: photoURL),
                    look: look))
        }
        let writer = h.fixture.store()
        await writer.setEmbeddedLookBytes(bytes)
        for photo in photos {
            try await writer.save(
                EditDocument(
                    adjustments: [], lut: LUTSettings(lutID: photo.look.lutID, intensity: 1)),
                for: photo.reference)
        }
        return photos
    }

    func testResidentLookTablesStayBoundedAndAnEvictedLookRevisitsToTheSameGrade() async throws {
        let h = try makeHarness()
        let capacity = StoredLookRegistry.defaultResidentCapacity
        let photos = try await savePhotosWithDistinctLooks(h, count: capacity + 8)

        let reopened = freshStore(h)
        for photo in photos { _ = await reopened.load(for: photo.reference) }
        XCTAssertEqual(reopened.storedLooks.count, photos.count)
        XCTAssertEqual(reopened.storedLooks.residentCount, capacity)

        // The first photo was evicted by the later loads. Reading it reparses the verified blob.
        let first = photos[0]
        let input = try TestImages.gradient(width: 16, height: 8)
        let original = try Pixels.bytes(of: XCTUnwrap(first.look.apply(to: input, intensity: 1)))
        let resolved = try XCTUnwrap(
            coordinator(store: reopened).resolve(first.look.lutID, for: first.reference))
        XCTAssertEqual(resolved.contentHash, first.look.contentHash)
        XCTAssertEqual(
            try Pixels.bytes(of: XCTUnwrap(resolved.apply(to: input, intensity: 1))), original)

        // Every photo keeps its own grade through any number of evictions and reloads.
        for photo in photos {
            let stored = reopened.storedLooks.storedLook(for: photo.reference.portableAssetID)
            XCTAssertEqual(stored?.contentHash, photo.look.contentHash)
            XCTAssertLessThanOrEqual(reopened.storedLooks.residentCount, capacity)
        }

        // Revisiting through the store makes the Look resident again, still within the bound.
        _ = await reopened.load(for: first.reference)
        guard
            case .embedded? = reopened.storedLooks.storedLook(for: first.reference.portableAssetID)
        else {
            return XCTFail("a revisited photo should hold its Look resident")
        }
        XCTAssertLessThanOrEqual(reopened.storedLooks.residentCount, capacity)
    }

    func testAnEvictedLookWhoseBlobIsGoneIsNeverSubstitutedByALibraryFileWithTheSameID()
        async throws
    {
        let h = try makeHarness()
        let capacity = StoredLookRegistry.defaultResidentCapacity
        let photos = try await savePhotosWithDistinctLooks(h, count: capacity + 1)
        let evicted = photos[0]
        let reference = try XCTUnwrap(
            h.fixture.package.readEditRevision(for: evicted.reference.portableAssetID)
                .lookReferences.first)
        let blob = try h.fixture.package.packageURL(for: reference.relativePath)

        let reopened = freshStore(h)
        for photo in photos { _ = await reopened.load(for: photo.reference) }
        try FileManager.default.removeItem(at: blob)

        XCTAssertEqual(
            reopened.storedLooks.storedLook(for: evicted.reference.portableAssetID),
            .unavailable(id: evicted.look.lutID, contentHash: evicted.look.contentHash)
        )

        // A different grade now sits at the same path under the same ID.
        let replacementURL = try Fixtures.writeCube(
            cubeText(red: 0.4, blue: 0.4), named: evicted.look.url.lastPathComponent,
            in: h.looksDirectory)
        let replacement = try CubeLUT(url: replacementURL)
        XCTAssertEqual(replacement.lutID, evicted.look.lutID)
        XCTAssertNil(
            coordinator([replacement], store: reopened).resolve(
                evicted.look.lutID, for: evicted.reference),
            "an evicted Look must not be replaced by a different file under the same ID"
        )
    }

    func testAnAdoptedLookIsPinnedWhileOtherLooksAreReleased() async throws {
        let h = try makeHarness()
        let capacity = StoredLookRegistry.defaultResidentCapacity
        let photos = try await savePhotosWithDistinctLooks(h, count: capacity + 8)

        // The browser adoption has no package reference until the next save, so it cannot be reloaded.
        let reopened = freshStore(h)
        let adoptedURL = try Fixtures.writeCube(
            cubeText(red: 1.5, blue: 1.5), named: "Adopted.cube", in: h.looksDirectory)
        let adopted = try CubeLUT(url: adoptedURL)
        reopened.adoptLook(AdoptedLook(look: .embedded(adopted)), for: photos[0].reference)
        for photo in photos.dropFirst() { _ = await reopened.load(for: photo.reference) }

        guard
            case .embedded(let pinned)? = reopened.storedLooks.storedLook(
                for: photos[0].reference.portableAssetID)
        else {
            return XCTFail("the adopted Look must stay resident until the next save")
        }
        XCTAssertEqual(pinned.contentHash, adopted.contentHash)
        XCTAssertLessThanOrEqual(reopened.storedLooks.residentCount, capacity)
    }

    // MARK: Export

    func testExportFromAPackageWithoutTheExternalLookMatchesTheOriginalRender() async throws {
        let h = try makeHarness()
        let writer = h.fixture.store()
        await writer.setEmbeddedLookBytes([h.lookID.raw: h.lookBytes])
        let document = lookedDocument(h)
        try await writer.save(document, for: h.reference)
        let expectedFolder = tempDirectory.appendingPathComponent("expected", isDirectory: true)
        let actualFolder = tempDirectory.appendingPathComponent("actual", isDirectory: true)
        let missingFolder = tempDirectory.appendingPathComponent("missing", isDirectory: true)
        for folder in [expectedFolder, actualFolder, missingFolder] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }

        // The session that authored the edit, with the Look in hand.
        let original = ExportCoordinator(exportEngine: RenderEngine(), photosDelivery: nil)
        let expected = await original.performBatchExport(
            [ExportCoordinator.BatchItem(
                url: h.sourceURL, data: nil, name: "photo", document: document, lut: h.look)],
            document: EditDocument(), lut: nil, format: .png, to: expectedFolder)
        XCTAssertEqual(expected.exported, 1)

        // The package opened in a profile with no Look folder: resolve through the stored Look only.
        try FileManager.default.removeItem(at: h.looksDirectory)
        let reopened = freshStore(h)
        let resolver = coordinator()
        let coordinatorUnderTest = ExportCoordinator(
            exportEngine: RenderEngine(), editStore: reopened,
            lutResolver: { id, reference in
                resolver.resolve(
                    id, stored: reference.flatMap { reopened.storedLooks.storedLook(for: $0.portableAssetID) })
            }, photosDelivery: nil)
        let item = ExportCoordinator.BatchItem(url: h.sourceURL, data: nil, name: "photo")
        let actual = await coordinatorUnderTest.performBatchExport(
            [item], document: EditDocument(), lut: nil, format: .png, to: actualFolder)
        XCTAssertEqual(actual.exported, 1)
        XCTAssertEqual(actual.failed, 0)

        let expectedPixels = try pixels(inOnlyFileOf: expectedFolder)
        let actualPixels = try pixels(inOnlyFileOf: actualFolder)
        XCTAssertEqual(actualPixels, expectedPixels, "the exported pixels must carry the saved grade")

        let neutralFolder = tempDirectory.appendingPathComponent("neutral", isDirectory: true)
        try FileManager.default.createDirectory(at: neutralFolder, withIntermediateDirectories: true)
        _ = await original.performBatchExport(
            [ExportCoordinator.BatchItem(
                url: h.sourceURL, data: nil, name: "photo", document: EditDocument())],
            document: EditDocument(), lut: nil, format: .png, to: neutralFolder)
        XCTAssertNotEqual(
            try pixels(inOnlyFileOf: neutralFolder), expectedPixels,
            "the fixture Look must change exported pixels, or the comparison proves nothing")

        // A resolver with no stored Look is the pre-fix behaviour: the item fails visibly.
        let bare = ExportCoordinator(
            exportEngine: RenderEngine(), editStore: reopened,
            lutResolver: { id, _ in resolver.resolve(id) }, photosDelivery: nil)
        let failed = await bare.performBatchExport(
            [item], document: EditDocument(), lut: nil, format: .png, to: missingFolder)
        XCTAssertEqual(failed.exported, 0)
        XCTAssertEqual(failed.failed, 1)
    }

    /// The export names its file after the source and Look, so find it rather than predict it.
    private func pixels(inOnlyFileOf folder: URL) throws -> [UInt8] {
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasSuffix(".png") }
        XCTAssertEqual(files.count, 1, "exported files: \(files)")
        return try pixels(at: folder.appendingPathComponent(try XCTUnwrap(files.first)))
    }

    private func pixels(at url: URL) throws -> [UInt8] {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try Pixels.bytes(of: XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil)))
    }

    // MARK: Browser-to-package wiring

    #if os(macOS)
    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            if Date() > deadline { throw TestSynchronizationError.timedOut(what, "not reached") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func openPhoto(_ viewModel: AppViewModel, _ fixture: EditPackageFixture) async throws {
        let url = try Fixtures.writeGradientPNG(
            width: 8, height: 8, named: "wiring-\(UUID().uuidString).png", in: tempDirectory)
        try fixture.register(url)
        viewModel.openImage(url: url)
        try await waitUntil("the photo") { viewModel.sourceImage != nil }
        try fixture.register(assetID: try XCTUnwrap(viewModel.maskingAssetID), url: url)
        for item in viewModel.collection.items { try fixture.register(item) }
    }

    /// Applies the only user Look, removes it from the browser and reads the saved edit back with
    /// a store that never saw the browser's bytes.
    private func assertSurvivesRemoval(
        _ viewModel: AppViewModel, _ fixture: EditPackageFixture,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let look = try XCTUnwrap(viewModel.library.allLUTs.first, file: file, line: line)
        viewModel.selectLook(id: look.lutID)
        viewModel.setLookIntensity(0.5)
        let flush = await viewModel.flushPendingWrites()
        XCTAssertEqual(flush, .success, file: file, line: line)
        viewModel.library.removeLookFromLibrary(look.lutID)
        XCTAssertTrue(viewModel.library.allLUTs.isEmpty, file: file, line: line)
        XCTAssertEqual(viewModel.selectedLook?.contentHash, look.contentHash, file: file, line: line)

        let item = try XCTUnwrap(viewModel.collection.items.first, file: file, line: line)
        let reference = EditSourceReference(assetID: item.id, url: item.url)
        let restored = fixture.store()
        let result = await restored.load(for: reference)
        XCTAssertEqual(
            result.document.lut, LUTSettings(lutID: look.lutID, intensity: 0.5),
            file: file, line: line)
        guard case .embedded(let embedded)? =
            restored.storedLooks.storedLook(for: reference.portableAssetID)
        else { return XCTFail("expected an embedded Look", file: file, line: line) }
        XCTAssertEqual(embedded.contentHash, look.contentHash, file: file, line: line)
    }

    /// KRMA-1358: a library moved from another device has its Looks only in the package. Pasting
    /// must give the destination its own reference to those bytes, not just the Look's ID.
    func testPastedEditsCarryALookThatExistsOnlyInThePackage() async throws {
        let h = try makeHarness()
        let viewModel = makeAppViewModel(engine: FakeRenderEngine(), editStore: h.fixture.store())
        func activeReference() throws -> EditSourceReference {
            let item = try XCTUnwrap(
                viewModel.collection.items.first { $0.id == viewModel.maskingAssetID })
            return EditSourceReference(assetID: item.id, url: item.url)
        }
        try await openPhoto(viewModel, h.fixture)
        let source = try activeReference()
        // `openPhoto` only waits for some source, so open the second one and wait for the switch.
        let second = try Fixtures.writeGradientPNG(
            width: 16, height: 12, named: "destination-\(UUID().uuidString).png", in: tempDirectory)
        try h.fixture.register(second)
        viewModel.openImage(url: second)
        try await waitUntil("the destination") {
            viewModel.maskingAssetID != source.assetID && viewModel.sourceName == second.lastPathComponent
                && !viewModel.isLoading
        }
        try h.fixture.register(assetID: try XCTUnwrap(viewModel.maskingAssetID), url: second)
        for item in viewModel.collection.items { try h.fixture.register(item) }
        let destination = try activeReference()
        // Reopen through the collection item, as production does, so the open photo and the
        // selection name the same file.
        viewModel.openImage(url: try XCTUnwrap(destination.url))
        try await waitUntil("the destination original") {
            !viewModel.isLoading && viewModel.clipboardActiveSourceReference == destination
        }
        XCTAssertNotEqual(source.portableAssetID, destination.portableAssetID)

        let writer = h.fixture.store()
        await writer.setEmbeddedLookBytes([h.lookID.raw: h.lookBytes])
        try await writer.save(lookedDocument(h), for: source)
        let sourceReferences = try references(of: source, h)
        try FileManager.default.removeItem(at: h.looksDirectory)
        viewModel.editClipboardWorkflow.copyAllEdits(from: source, name: "source")
        try await waitUntil("the copy") { viewModel.canPasteEdits }

        viewModel.pasteEdits()
        await viewModel.editClipboardWorkflow.waitForPendingPaste()

        XCTAssertEqual(viewModel.document.lut.lutID, h.lookID)
        XCTAssertEqual(viewModel.selectedLook?.contentHash, h.look.contentHash)
        let flush = await viewModel.flushPendingWrites()
        XCTAssertEqual(flush, .success)
        XCTAssertEqual(try references(of: destination, h), sourceReferences)

        viewModel.undo()
        XCTAssertNil(viewModel.document.lut.lutID)
        XCTAssertFalse(viewModel.canUndo, "a paste is one undo step")
    }

    // MARK: Package-only Looks through undo and paste (KRMA-1476)

    /// A library whose saved photo has a Look only the package holds, plus a browsable Look B.
    private func openPackageOnlyLookPhoto(_ h: Harness) async throws -> (
        viewModel: AppViewModel, photo: EditSourceReference, other: CubeLUT
    ) {
        let looks = tempDirectory.appendingPathComponent("browser-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: looks, withIntermediateDirectories: true)
        let other = try CubeLUT(
            url: Fixtures.writeCube(cubeText(red: 0.5, blue: 1), named: "Other.cube", in: looks))
        let viewModel = makeAppViewModel(engine: FakeRenderEngine(), editStore: h.fixture.store())
        viewModel.library.allLUTs = [other]
        try await openPhoto(viewModel, h.fixture)
        let item = try XCTUnwrap(viewModel.collection.items.first { $0.id == viewModel.maskingAssetID })
        let photo = EditSourceReference(assetID: item.id, url: item.url)
        viewModel.openImage(url: try XCTUnwrap(item.url))
        try await waitUntil("the photo") {
            !viewModel.isLoading && viewModel.clipboardActiveSourceReference == photo
        }
        return (viewModel, photo, other)
    }

    /// Saves Look A to `reference` through a store that is the only one ever to see its bytes.
    private func saveLook(_ h: Harness, to reference: EditSourceReference) async throws {
        let writer = h.fixture.store()
        await writer.setEmbeddedLookBytes([h.lookID.raw: h.lookBytes])
        try await writer.save(lookedDocument(h), for: reference)
    }

    private func flush(_ viewModel: AppViewModel) async {
        let result = await viewModel.flushPendingWrites()
        XCTAssertEqual(result, .success)
    }

    func testUndoingALookChangeRestoresThePackageOnlyLook() async throws {
        let h = try makeHarness()
        let (viewModel, photo, other) = try await openPackageOnlyLookPhoto(h)
        // Give the open session Look A by pasting it from a photo whose package holds the bytes.
        let source = try registerCopy(h)
        try await saveLook(h, to: source)
        try FileManager.default.removeItem(at: h.looksDirectory)
        viewModel.editClipboardWorkflow.copyAllEdits(from: source, name: "source")
        try await waitUntil("the copy") { viewModel.canPasteEdits }
        viewModel.pasteEdits()
        await viewModel.editClipboardWorkflow.waitForPendingPaste()
        await flush(viewModel)
        let saved = try references(of: photo, h)
        XCTAssertEqual(saved.map(\.contentHash), [h.look.contentHash])

        viewModel.selectLook(other)
        await flush(viewModel)
        XCTAssertEqual(try references(of: photo, h).map(\.contentHash), [other.contentHash])

        viewModel.undo()
        XCTAssertEqual(viewModel.document.lut.lutID, h.lookID)
        XCTAssertEqual(viewModel.selectedLook?.contentHash, h.look.contentHash, "shown again")
        await flush(viewModel)
        XCTAssertEqual(try references(of: photo, h), saved)

        // Redo and undo once more: each step keeps its own bytes.
        viewModel.redo()
        await flush(viewModel)
        XCTAssertEqual(try references(of: photo, h).map(\.contentHash), [other.contentHash])
        viewModel.undo()
        await flush(viewModel)
        XCTAssertEqual(try references(of: photo, h), saved)
    }

    /// An undo can land before the newly chosen Look has been saved.
    func testAPendingAdoptionDoesNotHideAnEarlierLook() async throws {
        let h = try makeHarness()
        try await saveLook(h, to: h.reference)
        let store = freshStore(h)
        _ = await store.load(for: h.reference)
        let other = try CubeLUT(url: Fixtures.writeCube(
            cubeText(red: 0.5, blue: 1), named: "Pending.cube", in: h.looksDirectory))

        store.adoptLook(AdoptedLook(look: .embedded(other)), for: h.reference)

        let asset = h.reference.portableAssetID
        XCTAssertEqual(
            store.storedLooks.storedLook(for: asset, lutID: h.lookID)?.contentHash,
            h.look.contentHash)
        XCTAssertEqual(
            store.storedLooks.storedLook(for: asset, lutID: other.lutID)?.contentHash,
            other.contentHash)
    }

    /// The history alone is enough: a store that never published Look A still finds it.
    func testAReturnToAnEarlierLookPinsTheBytesFromHistory() async throws {
        let h = try makeHarness()
        try await saveLook(h, to: h.reference)
        let original = try currentReferences(h)
        try FileManager.default.removeItem(at: h.looksDirectory)
        try await freshStore(h).save(EditDocument(), for: h.reference)

        try await freshStore(h).save(lookedDocument(h), for: h.reference)

        XCTAssertEqual(try currentReferences(h), original)
    }

    func testChoosingAReplacedFileForAnEarlierLookSavesTheChosenBytes() async throws {
        let h = try makeHarness()
        let (viewModel, photo, other) = try await openPackageOnlyLookPhoto(h)
        viewModel.selectLook(h.look)
        await flush(viewModel)
        viewModel.selectLook(other)
        await flush(viewModel)
        let replaced = try CubeLUT(url: Fixtures.writeCube(
            cubeText(red: 0.6, blue: 1.4), named: h.look.url.lastPathComponent, in: h.looksDirectory))
        viewModel.library.allLUTs = [other, replaced]

        viewModel.selectLook(replaced)
        await flush(viewModel)

        XCTAssertEqual(try references(of: photo, h).map(\.contentHash), [replaced.contentHash])
        XCTAssertEqual(viewModel.selectedLook?.contentHash, replaced.contentHash)
    }

    func testPastingTheSameIDWithDifferentBytesSavesTheSourceBytes() async throws {
        let h = try makeHarness()
        let (viewModel, photo, other) = try await openPackageOnlyLookPhoto(h)
        let replaced = try CubeLUT(url: Fixtures.writeCube(
            cubeText(red: 0.6, blue: 1.4), named: h.look.url.lastPathComponent, in: h.looksDirectory))
        viewModel.library.allLUTs = [other, replaced]
        viewModel.selectLook(replaced)
        await flush(viewModel)
        let source = try registerCopy(h)
        try await saveLook(h, to: source)
        try FileManager.default.removeItem(at: h.looksDirectory)
        viewModel.library.allLUTs = [other]
        let before = viewModel.document

        viewModel.editClipboardWorkflow.copyAllEdits(from: source, name: "source")
        try await waitUntil("the copy") { viewModel.canPasteEdits }
        viewModel.pasteEdits()
        await viewModel.editClipboardWorkflow.waitForPendingPaste()
        await flush(viewModel)

        XCTAssertEqual(viewModel.document, before, "only the bytes differ")
        XCTAssertEqual(viewModel.selectedLook?.contentHash, h.look.contentHash)
        XCTAssertEqual(try references(of: photo, h), try references(of: source, h))
    }

    func testPastingAnUnreadableLookKeepsItsReferenceAndSubstitutesNothing() async throws {
        let h = try makeHarness()
        let (viewModel, photo, other) = try await openPackageOnlyLookPhoto(h)
        let source = try registerCopy(h)
        try await saveLook(h, to: source)
        let sourceReferences = try references(of: source, h)
        let blob = try h.fixture.package.packageURL(for: XCTUnwrap(sourceReferences.first).relativePath)
        try Data("corrupt".utf8).write(to: blob)
        // A different grade sits at the same path under the same ID, and the browser offers it.
        let replaced = try CubeLUT(url: Fixtures.writeCube(
            cubeText(red: 0.5, blue: 0.5), named: h.look.url.lastPathComponent, in: h.looksDirectory))
        viewModel.library.allLUTs = [other, replaced]

        viewModel.editClipboardWorkflow.copyAllEdits(from: source, name: "source")
        try await waitUntil("the copy") { viewModel.canPasteEdits }
        viewModel.pasteEdits()
        await viewModel.editClipboardWorkflow.waitForPendingPaste()
        await flush(viewModel)

        XCTAssertEqual(viewModel.document.lut.lutID, h.lookID)
        XCTAssertNil(viewModel.selectedLook, "a different file must not stand in")
        XCTAssertEqual(try references(of: photo, h), sourceReferences)
    }

    func testALookSavedToMyLooksIsEmbeddedAndSurvivesRemoval() async throws {
        let fixture = makeEditPackageFixture()
        let viewModel = makeAppViewModel(engine: FakeRenderEngine(), editStore: fixture.store())
        try await openPhoto(viewModel, fixture)
        viewModel.presentSaveLook()
        try await waitUntil("the conversion") { viewModel.lookSave.conversion != nil }
        viewModel.lookSave.allowsApproximateSave = true
        await viewModel.lookSave.saveToLibrary().value
        try await waitUntil("the saved Look") { !viewModel.library.allLUTs.isEmpty }

        try await assertSurvivesRemoval(viewModel, fixture)
    }

    func testAnImportedLookRestoredAtLaunchIsEmbeddedAndSurvivesRemoval() async throws {
        let looks = tempDirectory.appendingPathComponent("imports", isDirectory: true)
        try FileManager.default.createDirectory(at: looks, withIntermediateDirectories: true)
        let cube = try Fixtures.writeCube(
            cubeText(red: 1.3, blue: 0.7), named: "Restored.cube", in: looks)
        let preferences = makeTestUserDefaults()
        let previousLaunch = LUTLibrary(preferences: preferences, userLookFolderURL: looks)
        previousLaunch.importLUT(from: cube, audition: false)
        try await waitUntil("the import") { !previousLaunch.isImporting }
        await previousLaunch.shutdown()

        let fixture = makeEditPackageFixture()
        let viewModel = makeAppViewModel(
            engine: FakeRenderEngine(), editStore: fixture.store(), preferences: preferences)
        try await waitUntil("the restored Look") { !viewModel.library.allLUTs.isEmpty }
        try await openPhoto(viewModel, fixture)

        try await assertSurvivesRemoval(viewModel, fixture)
    }
    #endif
}
