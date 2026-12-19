import Foundation
import XCTest
@testable import KromoraKit

final class LibraryQueryControllerTests: TempDirectoryTestCase {

    func testGeneratedPackageQueriesAtOneAndTenThousandNeverOpenAssetRecordCanaries() async throws {
        for scale in [SyntheticLibraryGenerator.Scale.oneThousand, .tenThousand] {
            let generated = try await SyntheticLibraryGenerator.generate(
                scale: scale,
                seed: SyntheticLibraryGenerator.defaultSeed,
                in: tempDirectory,
                yieldEvery: 256
            )
            defer { try? generated.cleanup() }

            let fixture = try generated.makePortableLibraryPackage(
                at: tempDirectory.appendingPathComponent(
                    "QueryScale-\(scale.assetCount).kromoralibrary"
                ),
                addAssetRecordCanaries: true
            )
            XCTAssertEqual(fixture.assetIDs.count, scale.assetCount)
            XCTAssertEqual(fixture.assetRecordCanaryURLs.count, scale.assetCount)
            XCTAssertTrue(fixture.assetRecordCanaryURLs.allSatisfy {
                FileManager.default.fileExists(atPath: $0.path)
            })

            let projection = try LibraryIndexProjection(package: fixture.package)
            XCTAssertEqual(projection.count, scale.assetCount)
            let indexURL = tempDirectory.appendingPathComponent(
                "QueryScale-\(scale.assetCount)-index/LibraryIndex.store"
            )
            try projection.write(to: indexURL)

            // The canaries are deliberately not valid asset records. Opening any one of them
            // would throw, so a successful package-backed query is an executable no-record-read
            // assertion rather than a source inspection or an object-count estimate.
            let package = try PortableLibraryPackage.openForQuery(at: fixture.package.rootURL)
            let session = try await LibraryIndexSession.open(
                package: package,
                indexURL: indexURL,
                pageSize: 500,
                query: .init(sort: .init(key: .assetID, direction: .ascending))
            )
            let source = await session.source
            XCTAssertEqual(source, .warm)

            let firstPage = try await session.firstPage()
            XCTAssertEqual(firstPage.items.count, 500)
            XCTAssertEqual(firstPage.totalCount, scale.assetCount)

            let query = LibraryQuery(
                filter: .init(flag: .picks, rating: .minimum(3)),
                searchText: "photo",
                sort: .init(key: .rating, direction: .descending)
            )
            let filteredPage = await session.page(at: 0, query: query)
            let nextFilteredPage = await session.page(at: 1, query: query)
            XCTAssertEqual(
                filteredPage.totalCount,
                (0..<scale.assetCount).filter { $0.isMultiple(of: 3) && $0 % 6 >= 3 }.count
            )
            XCTAssertEqual(filteredPage.items.count, min(500, filteredPage.totalCount))
            if !nextFilteredPage.items.isEmpty {
                XCTAssertTrue(
                    Set(filteredPage.items.map(\.assetID))
                        .intersection(nextFilteredPage.items.map(\.assetID)).isEmpty
                )
            }
            let nextPage = await session.page(at: 1)
            XCTAssertEqual(nextPage.items.count, 500)
            XCTAssertTrue(
                Set(firstPage.items.map(\.assetID)).intersection(nextPage.items.map(\.assetID)).isEmpty
            )
            XCTAssertTrue(
                zip(filteredPage.items, filteredPage.items.dropFirst()).allSatisfy {
                    ($0.summary.rating ?? 0) >= ($1.summary.rating ?? 0)
                }
            )

            var controller = await session.currentController()
            controller.selectAll(query: query)
            XCTAssertEqual(controller.selectedIDs.count, filteredPage.totalCount)
            XCTAssertTrue(controller.selectedIDs.isSubset(of: Set(fixture.assetIDs)))

            // Reaching this point means filtering, sorting, paging, and select-all all ran while
            // every full-record path was an invalid canary. Originals are likewise never needed:
            // the query projection contains only the generated membership summaries.
            XCTAssertTrue(fixture.assetRecordCanaryURLs.allSatisfy {
                (try? Data(contentsOf: $0)) == Data("asset-record-canary".utf8)
            })
        }
    }

    func testProjectionReadsMembershipSummariesWithoutAssetRecordsAndPagesAt500() throws {
        let packageURL = tempDirectory.appendingPathComponent("IndexOnly.kromoralibrary")
        let package = try PortableLibraryPackage.create(at: packageURL)
        var entriesByShard = Dictionary(
            uniqueKeysWithValues: PortableLibraryPackage.allShards.map {
                ($0, [PortablePackageMembershipEntry]())
            }
        )

        for index in 0..<1_200 {
            let assetID = PortablePhotoAssetID()
            let shard = PortableLibraryPackage.shard(for: assetID)
            entriesByShard[shard, default: []].append(.init(
                assetID: assetID,
                recordPath: "Assets/" + shard + "/" + assetID.raw + "/asset.json",
                summary: .init(
                    rating: index % 6,
                    flag: index % 3 == 0 ? PhotoFlag.pick.rawValue : PhotoFlag.none.rawValue,
                    displayName: String(format: "Photo-%04d.jpg", index)
                )
            ))
        }
        for shard in PortableLibraryPackage.allShards {
            var membership = try package.readMembershipShard(shard)
            membership.entries = entriesByShard[shard, default: []]
            try package.writeMembershipShard(membership)
        }

        let projection = try LibraryIndexProjection(package: package)
        XCTAssertEqual(projection.count, 1_200)
        let controller = LibraryQueryController(index: projection)
        let firstPage = controller.page(at: 0)
        let thirdPage = controller.page(at: 2)
        XCTAssertEqual(firstPage.items.count, 500)
        XCTAssertEqual(thirdPage.items.count, 200)
        XCTAssertEqual(firstPage.totalCount, 1_200)
        XCTAssertTrue(firstPage.hasNextPage)
        XCTAssertFalse(thirdPage.hasNextPage)
    }

    func testPagesOfOneQueryShareOneOrderedBuildAndANewQueryRebuilds() throws {
        let ids = (0..<7).map { _ in PortablePhotoAssetID() }
        let entries = ids.enumerated().map { index, assetID in
            LibraryIndexEntry(from: .init(
                assetID: assetID,
                recordPath: "Assets/" + PortableLibraryPackage.shard(for: assetID)
                    + "/" + assetID.raw + "/asset.json",
                summary: .init(rating: index % 3, displayName: "Frame \(index)")
            ))
        }
        let index = try LibraryIndexProjection(libraryID: UUID(), entries: entries)
        var controller = LibraryQueryController(index: index, pageSize: 3)
        let query = LibraryQuery(sort: .init(key: .displayName, direction: .descending))

        let first = controller.page(at: 0, query: query)
        let second = controller.page(at: 1, query: query)
        XCTAssertEqual(controller.orderedEntriesBuildCount, 1)
        XCTAssertEqual(first.items.count + second.items.count, 6)

        controller.select(ids[0])
        let selected = controller.page(at: 0, query: query)
        XCTAssertEqual(controller.orderedEntriesBuildCount, 1)
        XCTAssertEqual(selected.items.map(\.assetID), first.items.map(\.assetID))
        XCTAssertEqual(selected.selectedIDs.union(controller.page(at: 2, query: query).selectedIDs), [ids[0]])

        let other = LibraryQuery(sort: .init(key: .displayName, direction: .ascending))
        let descending = first.items.map(\.assetID)
            + second.items.map(\.assetID)
            + controller.page(at: 2, query: query).items.map(\.assetID)
        XCTAssertEqual(controller.orderedEntriesBuildCount, 1)
        // The planner's read sorts for itself and leaves the paged ordering cached.
        XCTAssertEqual(controller.orderedAssetIDs(query: other), descending.reversed())
        XCTAssertEqual(controller.orderedEntriesBuildCount, 1)
        XCTAssertEqual(controller.page(at: 0, query: other).items.map(\.assetID),
                       Array(descending.reversed().prefix(3)))
        XCTAssertEqual(controller.orderedEntriesBuildCount, 2)

        let rebuilt = LibraryQueryController(index: index, pageSize: 3)
        _ = rebuilt.page(at: 0, query: query)
        XCTAssertEqual(rebuilt.orderedEntriesBuildCount, 1)
    }

    private func lookupEntries(count: Int) -> [LibraryIndexEntry] {
        (0..<count).map { index in
            let assetID = PortablePhotoAssetID()
            return LibraryIndexEntry(from: .init(
                assetID: assetID,
                recordPath: "Assets/" + PortableLibraryPackage.shard(for: assetID)
                    + "/" + assetID.raw + "/asset.json",
                summary: .init(rating: index % 3, displayName: "Frame \(index)")
            ))
        }
    }

    func testProjectionLookupsResolveEveryEntryAndSurviveDeltasAndCodableRoundTrip() throws {
        let entries = lookupEntries(count: 40)
        let projection = try LibraryIndexProjection(libraryID: UUID(), entries: entries)
        for entry in entries {
            XCTAssertEqual(projection.entry(for: entry.assetID), entry)
            XCTAssertTrue(projection.contains(entry.assetID))
        }
        XCTAssertNil(projection.entry(for: PortablePhotoAssetID()))

        let removed = entries[3].assetID
        let added = lookupEntries(count: 1)[0]
        let updated = try projection.applying(.init(upserts: [added], removals: [removed]))
        XCTAssertNil(updated.entry(for: removed))
        XCTAssertEqual(updated.entry(for: added.assetID), added)
        XCTAssertEqual(updated.entry(for: entries[4].assetID), entries[4])
        XCTAssertEqual(updated.count, 40)

        let decoded = try JSONDecoder().decode(
            LibraryIndexProjection.self, from: JSONEncoder().encode(updated))
        XCTAssertEqual(decoded, updated)
        XCTAssertEqual(decoded.entry(for: added.assetID), added)
        XCTAssertNil(decoded.entry(for: removed))
    }

    func testProjectionRejectsDuplicateAssetIDsAcrossInitAndDecode() throws {
        let entry = lookupEntries(count: 1)[0]
        XCTAssertThrowsError(try LibraryIndexProjection(libraryID: UUID(), entries: [entry, entry])) {
            XCTAssertEqual(
                $0 as? LibraryQueryError, .duplicateAsset(entry.assetID.raw))
        }
        let projection = try LibraryIndexProjection(libraryID: UUID(), entries: [entry])
        var json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(projection)) as? [String: Any])
        json["entries"] = [try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(entry))), try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)))]
        let data = try JSONSerialization.data(withJSONObject: json)
        XCTAssertThrowsError(try JSONDecoder().decode(LibraryIndexProjection.self, from: data))
    }

    func testPageIndexLookupsReuseOneOrderedBuildAndMatchPageContents() throws {
        let entries = lookupEntries(count: 50)
        let controller = LibraryQueryController(
            index: try LibraryIndexProjection(libraryID: UUID(), entries: entries), pageSize: 7)
        let query = LibraryQuery(sort: .init(key: .displayName, direction: .descending))
        let copy = controller

        for entry in entries {
            let pageIndex = try XCTUnwrap(controller.pageIndex(of: entry.assetID, query: query))
            XCTAssertTrue(
                controller.page(at: pageIndex, query: query).items.contains { $0.assetID == entry.assetID })
        }
        // K lookups and K page reads share the single ordering built for this query.
        XCTAssertEqual(controller.orderedEntriesBuildCount, 1)
        XCTAssertEqual(copy.orderedEntriesBuildCount, 1)
        XCTAssertNil(controller.pageIndex(of: PortablePhotoAssetID(), query: query))

        let narrowed = LibraryQuery(filter: .init(flag: .all, rating: .minimum(2)))
        let excluded = try XCTUnwrap(entries.first { ($0.summary.rating ?? 0) < 2 })
        XCTAssertNil(controller.pageIndex(of: excluded.assetID, query: narrowed))
        XCTAssertEqual(controller.orderedEntriesBuildCount, 2)
    }

    func testSelectionValidationUsesTheIndexForSelectionAndReconcile() throws {
        let entries = lookupEntries(count: 5)
        let index = try LibraryIndexProjection(libraryID: UUID(), entries: entries)
        let stranger = PortablePhotoAssetID()
        var controller = LibraryQueryController(
            index: index, pageSize: 3,
            selectedAssetIDs: [entries[0].assetID, stranger], activeAssetID: stranger)
        XCTAssertEqual(controller.selectedIDs, [entries[0].assetID])
        XCTAssertEqual(controller.activeID, entries[0].assetID)

        controller.setSelection([entries[1].assetID, stranger], activeID: entries[1].assetID)
        XCTAssertEqual(controller.selectedIDs, [entries[1].assetID])
        controller.select(stranger)
        XCTAssertEqual(controller.selectedIDs, [entries[1].assetID])
        controller.reconcileSelection()
        XCTAssertEqual(controller.activeID, entries[1].assetID)
    }

    func testOrderedAssetIDsMatchTheConcatenatedPagesForAnyQuery() throws {
        let ids = (0..<7).map { _ in PortablePhotoAssetID() }
        let entries = ids.enumerated().map { index, assetID in
            LibraryIndexEntry(from: .init(
                assetID: assetID,
                recordPath: "Assets/" + PortableLibraryPackage.shard(for: assetID)
                    + "/" + assetID.raw + "/asset.json",
                summary: .init(rating: index % 3, displayName: "Frame \(index % 4)")
            ))
        }
        let controller = LibraryQueryController(
            index: try LibraryIndexProjection(libraryID: UUID(), entries: entries), pageSize: 3
        )
        let query = LibraryQuery(sort: .init(key: .displayName, direction: .descending))
        let paged = (0..<3).flatMap { controller.page(at: $0, query: query).items.map(\.assetID) }
        XCTAssertEqual(controller.orderedAssetIDs(query: query), paged)
    }

    func testFilteringAndSortingUseSummaryValuesAndSelectionStaysUUIDKeyed() throws {
        let ids = (0..<6).map { _ in PortablePhotoAssetID() }
        let names = ["Zeta", "Alpha", "Echo", "Bravo", "Delta", "Charlie"]
        let entries = ids.enumerated().map { index, assetID in
            LibraryIndexEntry(from: .init(
                assetID: assetID,
                recordPath: "Assets/" + PortableLibraryPackage.shard(for: assetID)
                    + "/" + assetID.raw + "/asset.json",
                summary: .init(
                    rating: index,
                    flag: index.isMultiple(of: 2) ? PhotoFlag.pick.rawValue : PhotoFlag.none.rawValue,
                    cameraModel: index.isMultiple(of: 2) ? "Camera A" : "Camera B",
                    displayName: names[index]
                )
            ))
        }
        let projection = try LibraryIndexProjection(libraryID: UUID(), entries: entries)
        var controller = LibraryQueryController(index: projection, pageSize: 2)
        let selectedID = ids[4]
        controller.select(selectedID)

        let picks = controller.page(
            at: 0,
            query: .init(
                filter: .init(flag: .picks),
                sort: .init(key: .rating, direction: .descending)
            )
        )
        XCTAssertEqual(picks.items.map(\.summary.rating), [4, 2])
        XCTAssertEqual(picks.items.map(\.assetID), [ids[4], ids[2]])
        XCTAssertTrue(picks.items[0].isSelected)

        let resorted = controller.page(
            at: 0,
            query: .init(sort: .init(key: .displayName, direction: .ascending))
        )
        XCTAssertEqual(resorted.items.map(\.displayName), ["Alpha", "Bravo"])
        XCTAssertFalse(resorted.items.contains { $0.assetID == selectedID })
        XCTAssertEqual(controller.selectedAssetIDs, [selectedID])

        let selectedPage = controller.page(
            at: 1,
            query: .init(sort: .init(key: .displayName, direction: .ascending))
        )
        XCTAssertTrue(selectedPage.items.contains { $0.assetID == selectedID && $0.isSelected })
    }

    func testRemovingEntriesMatchesARebuildFromTheRemainingEntries() throws {
        func id(_ number: Int) -> PortablePhotoAssetID {
            PortablePhotoAssetID(
                uuid: UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", number))!)
        }
        func entry(_ assetID: PortablePhotoAssetID) -> LibraryIndexEntry {
            let shard = PortableLibraryPackage.shard(for: assetID)
            return LibraryIndexEntry(from: .init(
                assetID: assetID,
                recordPath: "Assets/\(shard)/\(assetID.raw)/asset.json",
                summary: .init(displayName: "photo-\(assetID.raw)")
            ))
        }

        let libraryID = UUID()
        let entries = (1...40).map { entry(id($0)) }
        let index = try LibraryIndexProjection(libraryID: libraryID, entries: entries)
        let removed = entries.enumerated().filter { $0.offset % 3 == 0 }.map(\.element.assetID)
        let kept = entries.filter { !removed.contains($0.assetID) }

        // An absent ID is ignored rather than tripping the removal.
        let removing = index.removing(removed + [id(999)])
        XCTAssertEqual(removing, try LibraryIndexProjection(libraryID: libraryID, entries: kept))
        XCTAssertEqual(removing.count, kept.count)
        for assetID in removed {
            XCTAssertNil(removing.entry(for: assetID))
        }
        for survivor in kept {
            XCTAssertEqual(removing.entry(for: survivor.assetID), survivor)
        }
        XCTAssertEqual(try index.applying(.init(removals: removed)), removing)
        XCTAssertEqual(index.removing([]), index)
    }

    func testDisplayNameSortOrdersFoldedDuplicatesWithoutRecursing() throws {
        func id(_ suffix: String) -> PortablePhotoAssetID {
            PortablePhotoAssetID(uuid: UUID(uuidString: "00000000-0000-4000-8000-0000000000\(suffix)")!)
        }
        func entry(_ assetID: PortablePhotoAssetID, _ name: String) -> LibraryIndexEntry {
            LibraryIndexEntry(from: .init(
                assetID: assetID,
                recordPath: "Assets/00/\(assetID.raw)/asset.json",
                summary: .init(displayName: name)
            ))
        }

        let alpha = id("01")
        let cafe = id("02")
        let cafeLater = id("04")
        let cafeAccent = id("03")
        let cafeLower = id("05")
        let zebra = id("06")
        let projection = try LibraryIndexProjection(libraryID: UUID(), entries: [
            entry(zebra, "zebra.jpg"),
            entry(cafeLower, "cafe.jpg"),
            entry(cafeLater, "Cafe.jpg"),
            entry(cafeAccent, "Café.jpg"),
            entry(cafe, "Cafe.jpg"),
            entry(alpha, "Alpha.jpg"),
        ])
        let page = LibraryQueryController(index: projection, pageSize: 10).page(
            at: 0,
            query: .init(sort: .init(key: .displayName, direction: .ascending))
        )

        XCTAssertEqual(
            page.items.map(\.displayName),
            ["Alpha.jpg", "Cafe.jpg", "Cafe.jpg", "Café.jpg", "cafe.jpg", "zebra.jpg"]
        )
        XCTAssertEqual(
            page.items.filter { $0.displayName == "Cafe.jpg" }.map(\.assetID),
            [cafe, cafeLater]
        )
    }

    func testReconcileAdoptsBackfilledCaptureMetadataIntoStaleProjection() throws {
        let package = try PortableLibraryPackage.create(
            at: tempDirectory.appendingPathComponent("BackfilledProjection.kromoralibrary")
        )
        let assetID = PortablePhotoAssetID()
        let shardName = PortableLibraryPackage.shard(for: assetID)
        var shard = try package.readMembershipShard(shardName)
        let recordPath = "Assets/\(shardName)/\(assetID.raw)/asset.json"
        shard.entries = [.init(assetID: assetID, recordPath: recordPath, summary: .init(
            sourceFingerprint: .init(contentHash: "test", decoderVersion: "test"),
            displayName: "backfilled.jpg"
        ))]
        try package.writeMembershipShard(shard)

        // Keep the index as it was before the package's canonical summary was repaired.
        let staleProjection = try LibraryIndexProjection(package: package)
        shard = try package.readMembershipShard(shardName)
        let entryIndex = try XCTUnwrap(shard.entries.firstIndex { $0.assetID == assetID })
        shard.entries[entryIndex].summary.captureDateISO = "2026-10-12T12:00:00Z"
        shard.entries[entryIndex].summary.cameraMake = "Kromora"
        shard.entries[entryIndex].summary.cameraModel = "Test Body"
        shard.entries[entryIndex].summary.lens = "Prime 35mm"
        shard.entries[entryIndex].summary.coarseLocation = "≈38° N, 122° W"
        shard.entries[entryIndex].summary.captureSettings = PortablePackageCaptureSettings()
        try package.writeMembershipShard(shard)

        let reconciled = try staleProjection.reconcilingMembership(with: package)
        let summary = try XCTUnwrap(reconciled.entry(for: assetID)?.summary)
        XCTAssertEqual(summary.captureDateISO, "2026-10-12T12:00:00Z")
        XCTAssertEqual(summary.cameraMake, "Kromora")
        XCTAssertEqual(summary.cameraModel, "Test Body")
        XCTAssertEqual(summary.lens, "Prime 35mm")
        XCTAssertEqual(summary.coarseLocation, "≈38° N, 122° W")
        XCTAssertNotNil(summary.captureSettings)
    }

    /// KRMA-1245: a warm index is an optimization, so reconciling it must produce what a cold
    /// rebuild produces. Ratings, flags, labels, and presented geometry all change in the package
    /// after the index was written (an interrupted index write leaves it behind), including
    /// non-nil-to-non-nil changes and resets to nil. Asset records are canaries, so any record read
    /// fails the reconcile: it must be shard-only.
    func testWarmReconcileMatchesColdRebuildAfterPackageCullingAndGeometryChanges() throws {
        let package = try PortableLibraryPackage.create(
            at: tempDirectory.appendingPathComponent("WarmCulling.kromoralibrary")
        )
        var assetIDs: [PortablePhotoAssetID] = []
        var indexByID: [PortablePhotoAssetID: Int] = [:]
        var entriesByShard = Dictionary(
            uniqueKeysWithValues: PortableLibraryPackage.allShards.map { ($0, [PortablePackageMembershipEntry]()) }
        )
        for index in 0..<120 {
            let assetID = PortablePhotoAssetID(uuid: UUID(uuidString: String(
                format: "%08x-0000-4000-8000-%012x", index, index
            ))!)
            assetIDs.append(assetID)
            indexByID[assetID] = index
            let shard = PortableLibraryPackage.shard(for: assetID)
            entriesByShard[shard, default: []].append(.init(
                assetID: assetID,
                recordPath: "Assets/\(shard)/\(assetID.raw)/asset.json",
                summary: .init(
                    rating: index % 6,
                    flag: index.isMultiple(of: 3) ? PhotoFlag.pick.rawValue : PhotoFlag.none.rawValue,
                    presentedAspectRatio: 1.5,
                    displayName: String(format: "Photo-%04d.jpg", index),
                    assetRevision: 1
                )
            ))
        }
        for shard in PortableLibraryPackage.allShards {
            var membership = try package.readMembershipShard(shard)
            membership.entries = entriesByShard[shard, default: []]
            try package.writeMembershipShard(membership)
        }
        for assetID in assetIDs {
            let url = package.rootURL.appendingPathComponent(
                "Assets/\(PortableLibraryPackage.shard(for: assetID))/\(assetID.raw)/asset.json"
            )
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try Data("asset-record-canary".utf8).write(to: url)
        }

        // The index as it was when the package last agreed with it.
        let staleIndex = try LibraryIndexProjection(package: package)

        // Package-side changes committed after that index was written.
        for shard in PortableLibraryPackage.allShards {
            var membership = try package.readMembershipShard(shard)
            for entryIndex in membership.entries.indices {
                let index = try XCTUnwrap(indexByID[membership.entries[entryIndex].assetID])
                var summary = membership.entries[entryIndex].summary
                switch index % 4 {
                case 0:  // non-nil to non-nil culling
                    summary.rating = 5
                    summary.flag = PhotoFlag.pick.rawValue
                case 1:  // reset culling to the empty state
                    summary.rating = 0
                    summary.flag = PhotoFlag.none.rawValue
                case 2:  // non-nil to non-nil geometry
                    summary.presentedAspectRatio = 0.75
                default:  // reset geometry to unknown, and a label the index never saw
                    summary.presentedAspectRatio = nil
                    summary.label = "Reset"
                }
                summary.assetRevision += 1
                membership.entries[entryIndex].summary = summary
            }
            try package.writeMembershipShard(membership)
        }

        let reconciled = try staleIndex.reconcilingMembership(with: package)
        let cold = try LibraryIndexProjection(package: package)
        XCTAssertEqual(reconciled, cold)
        XCTAssertNotEqual(reconciled, staleIndex)

        let culled = try XCTUnwrap(reconciled.entry(for: assetIDs[4]))
        XCTAssertEqual(culled.summary.rating, 5)
        XCTAssertEqual(culled.summary.flag, PhotoFlag.pick.rawValue)
        XCTAssertEqual(reconciled.entry(for: assetIDs[2])?.summary.presentedAspectRatio, 0.75)
        XCTAssertNil(reconciled.entry(for: assetIDs[3])?.summary.presentedAspectRatio)
        XCTAssertEqual(reconciled.entry(for: assetIDs[3])?.summary.label, "Reset")

        let queries = [
            LibraryQuery(
                filter: .init(flag: .picks, rating: .minimum(3)),
                sort: .init(key: .rating, direction: .descending)
            ),
            LibraryQuery(searchText: "Reset", sort: .init(key: .assetRevision, direction: .ascending)),
            LibraryQuery(filter: .init(rating: .exact(0)), sort: .init(key: .displayName)),
        ]
        let warmController = LibraryQueryController(index: reconciled, pageSize: 25)
        let coldController = LibraryQueryController(index: cold, pageSize: 25)
        for query in queries {
            XCTAssertEqual(
                warmController.page(at: 0, query: query), coldController.page(at: 0, query: query)
            )
            XCTAssertEqual(
                warmController.orderedAssetIDs(query: query),
                coldController.orderedAssetIDs(query: query)
            )
        }
        XCTAssertEqual(warmController.facetCounts(query: .all), coldController.facetCounts(query: .all))

        // The reconcile opened membership shards only: every asset record is still a canary.
        XCTAssertTrue(assetIDs.allSatisfy { assetID in
            let url = package.rootURL.appendingPathComponent(
                "Assets/\(PortableLibraryPackage.shard(for: assetID))/\(assetID.raw)/asset.json"
            )
            return (try? Data(contentsOf: url)) == Data("asset-record-canary".utf8)
        })
    }

    /// The durable projection must equal a rebuild from membership, so projection-only ratios are
    /// removed from the entries they were resolved for and nothing else changes.
    func testClearingPresentedAspectRatiosRemovesOnlyTheNamedProjectionValues() throws {
        let kept = PortablePhotoAssetID()
        let hydrated = PortablePhotoAssetID()
        func entry(_ assetID: PortablePhotoAssetID, ratio: Double?) -> LibraryIndexEntry {
            LibraryIndexEntry(from: .init(
                assetID: assetID,
                recordPath: "Assets/" + PortableLibraryPackage.shard(for: assetID) + "/"
                    + assetID.raw + "/asset.json",
                summary: .init(rating: 4, flag: "pick", presentedAspectRatio: ratio, displayName: "x.jpg")
            ))
        }
        let projection = try LibraryIndexProjection(
            libraryID: UUID(), entries: [entry(kept, ratio: 1.5), entry(hydrated, ratio: 0.5)]
        )

        let cleared = projection.clearingPresentedAspectRatios(for: [hydrated])
        XCTAssertEqual(cleared.entry(for: kept), projection.entry(for: kept))
        XCTAssertNil(cleared.entry(for: hydrated)?.summary.presentedAspectRatio)
        XCTAssertEqual(cleared.entry(for: hydrated)?.summary.rating, 4)
        XCTAssertEqual(cleared.entry(for: hydrated)?.summary.flag, "pick")
        XCTAssertEqual(cleared.entries.map(\.assetID), projection.entries.map(\.assetID))
        XCTAssertEqual(projection.clearingPresentedAspectRatios(for: []), projection)
    }

    func testIndexProjectionExcludesTombstonesAndKeepsSelectionUUIDBased() throws {
        let packageURL = tempDirectory.appendingPathComponent("DeletionProjection.kromoralibrary")
        let package = try PortableLibraryPackage.create(at: packageURL)
        let liveID = PortablePhotoAssetID(uuid: UUID(uuidString: "00000001-0000-4000-8000-000000000001")!)
        let deletedID = PortablePhotoAssetID(uuid: UUID(uuidString: "00000002-0000-4000-8000-000000000002")!)
        var membership = try package.readMembershipShard("00")
        membership.entries = [
            .init(
                assetID: liveID,
                recordPath: "Assets/00/\(liveID.raw)/asset.json",
                summary: .init(displayName: "live.jpg")
            ),
            .init(
                assetID: deletedID,
                recordPath: "Assets/00/\(deletedID.raw)/asset.json",
                deletedRevision: 4,
                isTombstone: true,
                summary: .init(displayName: "deleted.jpg")
            ),
        ]
        try package.writeMembershipShard(membership)

        let projection = try LibraryIndexProjection(package: package)
        var controller = LibraryQueryController(index: projection, pageSize: 60)
        controller.select(deletedID)
        XCTAssertEqual(projection.count, 1)
        XCTAssertFalse(controller.contains(deletedID))
        XCTAssertTrue(controller.selectedIDs.isEmpty)
        XCTAssertEqual(controller.page(at: 0).items.map(\.assetID), [liveID])
    }

    func testProjectionRoundTripsAsARebuildableLocalIndex() throws {
        let assetID = PortablePhotoAssetID()
        let entry = LibraryIndexEntry(from: .init(
            assetID: assetID,
            recordPath: "Assets/" + PortableLibraryPackage.shard(for: assetID)
                + "/" + assetID.raw + "/asset.json",
            summary: .init(displayName: "Indexed")
        ))
        let projection = try LibraryIndexProjection(libraryID: UUID(), entries: [entry])
        let indexURL = tempDirectory.appendingPathComponent("Indexes/LibraryIndex.store")
        try projection.write(to: indexURL)

        XCTAssertEqual(try LibraryIndexProjection.load(from: indexURL), projection)
    }

    func testWarmSessionReadsOnlyTheIndexAndDoesNotRequireAssetRecords() async throws {
        let package = try packageWithMembership(count: 1_200)
        let expected = try LibraryIndexProjection(package: package)
        let indexURL = tempDirectory.appendingPathComponent("Indexes/LibraryIndex.store")
        try expected.write(to: indexURL)

        // There are intentionally no Assets/**/asset.json files in this fixture. The query-safe
        // package open and warm session must not try to validate or materialise them.
        let openedPackage = try PortableLibraryPackage.openForQuery(at: package.rootURL)
        let session = try await LibraryIndexSession.open(
            package: openedPackage, indexURL: indexURL
        )

        let source = await session.source
        let firstPage = await session.page(at: 0)
        let thirdPage = await session.page(at: 2)
        let publishedFirstPage = try await session.firstPage()
        XCTAssertEqual(source, .warm)
        XCTAssertEqual(firstPage.items, LibraryQueryController(index: expected).page(at: 0).items)
        XCTAssertEqual(publishedFirstPage.items, firstPage.items)
        XCTAssertEqual(thirdPage.items.count, 200)
    }

    func testMissingIndexRebuildsFromShardsPublishesFirstPageAndPreservesContent() async throws {
        let package = try packageWithMembership(count: 1_200)
        let expected = try LibraryIndexProjection(package: package)
        let indexURL = tempDirectory.appendingPathComponent("Indexes/LibraryIndex.store")
        let openedPackage = try PortableLibraryPackage.openForQuery(at: package.rootURL)

        let session = try await LibraryIndexSession.open(
            package: openedPackage, indexURL: indexURL
        )
        let source = await session.source
        let rebuilt = try await session.waitForRebuild()
        XCTAssertEqual(source, .rebuilt)
        XCTAssertEqual(rebuilt, expected)
        XCTAssertTrue(FileManager.default.fileExists(atPath: indexURL.path))
        let rebuiltPage = await session.page(at: 0)
        XCTAssertEqual(rebuiltPage.items.count, 500)

        // Deleting the projection is safe: opening again reconstructs the same values from the
        // canonical membership shards, not from the previous local index.
        try FileManager.default.removeItem(at: indexURL)
        let reopened = try await LibraryIndexSession.open(
            package: openedPackage, indexURL: indexURL
        )
        let reopenedProjection = try await reopened.waitForRebuild()
        XCTAssertEqual(reopenedProjection, expected)
    }

    func testCorruptIndexAutomaticallyFallsBackToShardRebuild() async throws {
        let package = try packageWithMembership(count: 12)
        let expected = try LibraryIndexProjection(package: package)
        let indexURL = tempDirectory.appendingPathComponent("Indexes/LibraryIndex.store")
        try FileManager.default.createDirectory(
            at: indexURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data("not an index".utf8).write(to: indexURL)

        let session = try await LibraryIndexSession.open(
            package: try PortableLibraryPackage.openForQuery(at: package.rootURL),
            indexURL: indexURL
        )
        let source = await session.source
        let rebuilt = try await session.waitForRebuild()
        XCTAssertEqual(source, .rebuilt)
        XCTAssertEqual(rebuilt, expected)
    }

    func testFailedRebuildClearsIsRebuilding() async throws {
        // 1,200 entries publish a first page well before the last shard is read, so the session
        // opens successfully; corrupting the last shard fails the background rebuild afterward.
        let package = try packageWithMembership(count: 1_200)
        let indexURL = tempDirectory.appendingPathComponent("Indexes/LibraryIndex.store")
        let lastShard = PortableLibraryPackage.allShards.last!
        try Data("not json".utf8).write(to: try package.membershipURL(for: lastShard))

        let session = try await LibraryIndexSession.open(
            package: try PortableLibraryPackage.openForQuery(at: package.rootURL),
            indexURL: indexURL
        )
        do {
            _ = try await session.waitForRebuild()
            XCTFail("expected the rebuild to throw for a corrupt membership shard")
        } catch {
            // expected
        }
        let stillRebuilding = await session.isRebuilding
        XCTAssertFalse(stillRebuilding)
    }

    func testRebuildProgressPublishesACompletePageBeforeCompletion() async throws {
        let package = try packageWithMembership(count: 1_200)
        let indexURL = tempDirectory.appendingPathComponent("Indexes/LibraryIndex.store")
        let (stream, continuation) = AsyncStream<LibraryIndexRebuildProgress>.makeStream()
        let rebuild = Task {
            try await LibraryIndexProjection.rebuild(
                from: package,
                to: indexURL,
                progress: { progress in continuation.yield(progress) }
            )
        }

        var iterator = stream.makeAsyncIterator()
        let firstProgress = await iterator.next()
        let first = try XCTUnwrap(firstProgress)
        XCTAssertFalse(first.isComplete)
        XCTAssertEqual(first.page.items.count, 500)
        XCTAssertLessThan(first.shardsRead, first.totalShards)

        let finalProgress = await iterator.next()
        let final = try XCTUnwrap(finalProgress)
        XCTAssertTrue(final.isComplete)
        XCTAssertEqual(final.projection.count, 1_200)
        continuation.finish()
        let rebuilt = try await rebuild.value
        XCTAssertEqual(rebuilt.count, 1_200)
    }

    private func packageWithMembership(count: Int) throws -> PortableLibraryPackage {
        let packageURL = tempDirectory.appendingPathComponent("Rebuild-\(count).kromoralibrary")
        let package = try PortableLibraryPackage.create(at: packageURL)
        var entriesByShard = Dictionary(
            uniqueKeysWithValues: PortableLibraryPackage.allShards.map { ($0, [PortablePackageMembershipEntry]()) }
        )
        for index in 0..<count {
            let assetID = PortablePhotoAssetID(uuid: UUID(uuidString: String(
                format: "%08x-0000-4000-8000-%012x", index, index
            ))!)
            let shard = PortableLibraryPackage.shard(for: assetID)
            entriesByShard[shard, default: []].append(.init(
                assetID: assetID,
                recordPath: "Assets/\(shard)/\(assetID.raw)/asset.json",
                summary: .init(
                    captureDate: String(format: "2026-01-%02d", (index % 28) + 1),
                    rating: index % 6,
                    flag: index.isMultiple(of: 3) ? PhotoFlag.pick.rawValue : PhotoFlag.none.rawValue,
                    cameraModel: "Camera \(index % 4)",
                    displayName: String(format: "Photo-%04d.jpg", index),
                    assetRevision: UInt64(index)
                )
            ))
        }
        for shard in PortableLibraryPackage.allShards {
            var membership = try package.readMembershipShard(shard)
            membership.entries = entriesByShard[shard, default: []]
            try package.writeMembershipShard(membership)
        }
        return package
    }
}
