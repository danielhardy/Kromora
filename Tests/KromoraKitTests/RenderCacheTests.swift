import XCTest
import CoreGraphics
import ImageIO
@testable import KromoraKit

/// Cache contract tests: cache hits are observable, keys are complete, and resource use stays
/// bounded without ever caching the final full-resolution export path.
final class RenderCacheTests: TempDirectoryTestCase {

    private func makeSource() throws -> ImageSource {
        let url = try Fixtures.writeGradientPNG(width: 96, height: 64, named: "cache.png", in: tempDirectory)
        return ImageSource(url: url, nativeExtent: CGSize(width: 96, height: 64))
    }

    /// KRMA-1101: keys come from the memoized document identity, so an exposure tick must reuse the
    /// developed source and mask payload while a brush, develop, or crop edit misses the right cache.
    func testDocumentIdentityKeysReuseAndInvalidateTheRightCaches() async throws {
        let source = try makeSource()
        let samples = (0..<8).map {
            BrushSample(point: CGPoint(x: 0.1 + Double($0) * 0.1, y: 0.5), pressure: 0.8)
        }
        func brush(radius: Double) -> [LocalAdjustmentLayer] {
            [LocalAdjustmentLayer(
                name: "Brush",
                components: [MaskComponent(
                    name: "Brush",
                    source: .brush(BrushMaskDefinition(strokes: [
                        BrushStroke(samples: samples, radius: radius, feather: 0.5, flow: 0.8, density: 1)
                    ])))],
                adjustments: LocalAdjustments(exposure: 0.4))]
        }
        let layers = brush(radius: 0.04)
        let engine = RenderEngine()
        func render(_ document: EditDocument) async throws -> RenderCacheStatistics {
            _ = try await engine.render(RenderRequest(
                source: source, document: document, targetSize: CGSize(width: 48, height: 32),
                quality: .preview
            ))
            return await engine.cacheStatistics()
        }

        let base = try await render(EditDocument(localAdjustments: layers))

        var tick = EditDocument(localAdjustments: layers)
        tick.light.exposure = 0.5
        let afterTick = try await render(tick)
        XCTAssertEqual(afterTick.developedSource.misses, base.developedSource.misses,
                       "an exposure tick reuses the developed source")
        XCTAssertEqual(afterTick.localMask.misses, base.localMask.misses,
                       "an exposure tick reuses the mask payload")

        let afterBrush = try await render(EditDocument(localAdjustments: brush(radius: 0.08)))
        XCTAssertGreaterThan(afterBrush.localMask.misses, afterTick.localMask.misses,
                             "a brush edit misses the mask payload cache")
        XCTAssertEqual(afterBrush.developedSource.misses, afterTick.developedSource.misses)

        var develop = EditDocument(localAdjustments: layers)
        develop.rawDevelop.exposure = 0.5
        let afterDevelop = try await render(develop)
        XCTAssertGreaterThan(afterDevelop.developedSource.misses, afterBrush.developedSource.misses,
                             "a RAW-develop edit misses the developed-source cache")

        var cropped = EditDocument(localAdjustments: layers)
        cropped.crop = CropAdjustments(normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.6, height: 0.6))
        let afterCrop = try await render(cropped)
        XCTAssertGreaterThan(afterCrop.preview.misses, afterDevelop.preview.misses,
                             "a crop edit misses the preview cache")
    }

    func testDuplicateMaskComponentIDsDoNotAliasDistinctDefinitions() async throws {
        let source = try makeSource()
        let sharedID = UUID()
        func component(radius: Double) -> MaskComponent {
            MaskComponent(
                id: sharedID,
                source: .brush(BrushMaskDefinition(strokes: [
                    BrushStroke(
                        samples: [BrushSample(point: CGPoint(x: 0.5, y: 0.5), pressure: 0.8)],
                        radius: radius, feather: 0.5, flow: 0.8, density: 1
                    )
                ]))
            )
        }
        let document = EditDocument(localAdjustments: [
            LocalAdjustmentLayer(
                components: [component(radius: 0.08)],
                adjustments: LocalAdjustments(exposure: 0.4)
            ),
            LocalAdjustmentLayer(
                components: [component(radius: 0.2)],
                adjustments: LocalAdjustments(exposure: -0.4)
            ),
        ])
        let engine = RenderEngine()
        _ = try await engine.render(RenderRequest(
            source: source, document: document, targetSize: CGSize(width: 48, height: 32),
            quality: .preview
        ))

        let stats = await engine.cacheStatistics()
        XCTAssertEqual(stats.localMask.misses, 2)
    }

    private func makeNoisySource() throws -> ImageSource {
        let width = 96
        let height = 64
        var state: UInt32 = 0x714
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                state = state &* 1_664_525 &+ 1_013_904_223
                let luminanceNoise = (Float(state >> 8) / Float(0x00FF_FFFF) - 0.5) * 0.20
                state = state &* 1_664_525 &+ 1_013_904_223
                let chromaNoise = (Float(state >> 8) / Float(0x00FF_FFFF) - 0.5) * 0.20
                let base: Float = x < width / 2 ? 0.32 : 0.68
                let offset = (y * width + x) * 4
                let channels = [
                    base + luminanceNoise + chromaNoise,
                    base + luminanceNoise - chromaNoise * 0.7,
                    base + luminanceNoise - chromaNoise * 0.3,
                ]
                for channel in 0..<3 {
                    pixels[offset + channel] = UInt8(
                        min(max(channels[channel] * 255, 0), 255).rounded()
                    )
                }
            }
        }

        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        let image = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )!
        let url = try Fixtures.writePNG(image, named: "noisy-cache.png", in: tempDirectory)
        return ImageSource(url: url, nativeExtent: CGSize(width: width, height: height))
    }

    private func assertDetailEditMissesProcessingPrefix(
        source: ImageSource,
        baseline: DetailAdjustments,
        changed: DetailAdjustments,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let engine = RenderEngine()
        let baselineDocument = EditDocument(
            light: LightAdjustments(exposure: 0.4),
            effects: EffectsAdjustments(detail: baseline)
        )
        let changedDocument = EditDocument(
            light: LightAdjustments(exposure: 0.4),
            effects: EffectsAdjustments(detail: changed)
        )
        let renderRequest = { (document: EditDocument) in
            self.request(
                source: source,
                document: document,
                targetSize: CGSize(width: 96, height: 64)
            )
        }

        let baselineRendered = await engine.makeCGImage(renderRequest(baselineDocument))
        let baselineImage = try XCTUnwrap(baselineRendered, file: file, line: line)
        let changedRendered = await engine.makeCGImage(renderRequest(changedDocument))
        let changedImage = try XCTUnwrap(changedRendered, file: file, line: line)
        XCTAssertNotEqual(
            try Pixels.bytes(of: baselineImage), try Pixels.bytes(of: changedImage),
            "a changed detail control must change preview pixels", file: file, line: line
        )

        let stats = await engine.cacheStatistics()
        XCTAssertEqual(stats.processingPrefix.misses, 2, file: file, line: line)
        XCTAssertEqual(stats.processingPrefix.hits, 0, file: file, line: line)

        _ = await engine.makeCGImage(renderRequest(changedDocument))
        let reused = await engine.cacheStatistics()
        XCTAssertEqual(reused.processingPrefix.misses, 2, file: file, line: line)
        XCTAssertEqual(reused.processingPrefix.hits, 1, file: file, line: line)
    }

    private func request(
        source: ImageSource,
        document: EditDocument = EditDocument(),
        targetSize: CGSize = CGSize(width: 32, height: 32),
        quality: RenderQuality = .preview,
        space: WorkingSpace = .sRGB
    ) -> RenderRequest {
        RenderRequest(
            source: source, document: document, targetSize: targetSize,
            quality: quality, output: .raster, space: space
        )
    }

    private func semanticDocument(generationVersion: Int = 1) -> EditDocument {
        EditDocument(localAdjustments: [
            LocalAdjustmentLayer(
                components: [MaskComponent(source: .semantic(SemanticMaskDefinition(
                    target: .person, generationVersion: generationVersion
                )))],
                adjustments: LocalAdjustments(exposure: 1)
            )
        ])
    }

    private func semanticRequest(
        source: ImageSource,
        document: EditDocument,
        maskResolution: MaskResolutionPolicy = .resolved,
        requestRevision: UInt64 = 0
    ) -> RenderRequest {
        RenderRequest(
            source: source, document: document, targetSize: CGSize(width: 48, height: 32),
            quality: .preview, maskResolution: maskResolution, requestRevision: requestRevision
        )
    }

    func testIdenticalPreviewRequestsHitAndExposeCounters() async throws {
        let source = try makeSource()
        let engine = RenderEngine()
        let request = request(source: source)
        let sourceKeyBefore = RenderSourceFingerprint(source)

        _ = try await engine.render(request)
        let sourceKeyAfter = RenderSourceFingerprint(source)
        _ = try await engine.render(request)

        XCTAssertEqual(sourceKeyBefore, sourceKeyAfter)
        let stats = await engine.cacheStatistics()
        XCTAssertEqual(stats.preview.misses, 1)
        XCTAssertEqual(stats.preview.hits, 1)
        XCTAssertEqual(stats.preview.count, 1)
    }

    func testPreviewKeyIncludesDocumentSizeQualityAndWorkingSpace() async throws {
        let source = try makeSource()
        let engine = RenderEngine()
        let document = EditDocument(adjustments: [.exposure(ev: 0.25)])

        _ = try await engine.render(request(source: source))
        _ = try await engine.render(request(source: source, document: document))
        _ = try await engine.render(request(source: source, targetSize: CGSize(width: 48, height: 48)))
        _ = try await engine.render(request(source: source, quality: .interactive))
        _ = try await engine.render(request(source: source, space: .displayP3))

        let stats = await engine.cacheStatistics()
        XCTAssertEqual(stats.preview.misses, 5)
        XCTAssertEqual(stats.preview.hits, 0)
    }

    func testPreviewKeyIncludesAllGrainParameters() async throws {
        let source = try makeSource()
        let engine = RenderEngine()
        let neutral = request(source: source)
        let amount = request(source: source, document: EditDocument(effects: EffectsAdjustments(
            grain: GrainAdjustments(amount: 35)
        )))
        let size = request(source: source, document: EditDocument(effects: EffectsAdjustments(
            grain: GrainAdjustments(amount: 35, size: 80)
        )))
        let roughness = request(source: source, document: EditDocument(effects: EffectsAdjustments(
            grain: GrainAdjustments(amount: 35, size: 80, roughness: 15)
        )))

        _ = try await engine.render(neutral)
        _ = try await engine.render(amount)
        _ = try await engine.render(size)
        _ = try await engine.render(roughness)

        let stats = await engine.cacheStatistics()
        XCTAssertEqual(stats.preview.misses, 4)
        XCTAssertEqual(stats.preview.hits, 0)
    }

    func testFullResolutionRequestsNeverEnterThePreviewCache() async throws {
        let source = try makeSource()
        let engine = RenderEngine()
        let full = RenderRequest(source: source, document: EditDocument(), quality: .export, output: .raster)

        _ = try await engine.render(full)
        _ = try await engine.render(full)

        let stats = await engine.cacheStatistics()
        XCTAssertEqual(stats.preview.hits, 0)
        XCTAssertEqual(stats.preview.misses, 0)
        XCTAssertEqual(stats.preview.count, 0)
    }

    func testDevelopedSourceIsReusedAcrossDifferentEdits() async throws {
        let source = try makeSource()
        let engine = RenderEngine()

        _ = try await engine.render(request(source: source))
        _ = try await engine.render(request(
            source: source, document: EditDocument(adjustments: [.vibrance(amount: 0.3)])
        ))

        let stats = await engine.cacheStatistics()
        XCTAssertEqual(stats.developedSource.misses, 1)
        XCTAssertEqual(stats.developedSource.hits, 1)
    }

    func testPartitionSurvivalTest() async throws {
        let source = try makeSource()
        let engine = RenderEngine()
        let previewRequests = (0..<4).map { offset in
            request(
                source: source,
                targetSize: CGSize(width: 28 + offset * 4, height: 28 + offset * 4)
            )
        }

        for previewRequest in previewRequests {
            _ = await engine.makeCIImage(previewRequest)
        }
        let beforeThumbnails = await engine.cacheStatistics()

        for size in 8...57 {
            _ = await engine.makeCIImage(RenderRequest(
                source: source,
                document: EditDocument(),
                targetSize: CGSize(width: size, height: size),
                quality: .thumbnail,
                output: .raster
            ))
        }

        let afterThumbnails = await engine.cacheStatistics()
        XCTAssertEqual(afterThumbnails.developedSource.count, 4)
        XCTAssertEqual(afterThumbnails.developedSource.evictions,
                       beforeThumbnails.developedSource.evictions,
                       "thumbnail churn must not evict editor developed sources")

        for previewRequest in previewRequests {
            _ = await engine.makeCIImage(previewRequest)
        }
        let afterHits = await engine.cacheStatistics()
        XCTAssertEqual(afterHits.developedSource.hits - afterThumbnails.developedSource.hits, 4)
    }

    func testEvictionAccountingTest() async throws {
        let source = try makeSource()
        let engine = RenderEngine()
        _ = await engine.makeCIImage(request(source: source, targetSize: CGSize(width: 32, height: 32)))
        let before = await engine.cacheStatistics()

        for size in 8...57 {
            _ = await engine.makeCIImage(RenderRequest(
                source: source,
                document: EditDocument(),
                targetSize: CGSize(width: size, height: size),
                quality: .thumbnail,
                output: .raster
            ))
        }

        let after = await engine.cacheStatistics()
        XCTAssertEqual(after.developedSource.evictions, before.developedSource.evictions)
        XCTAssertGreaterThanOrEqual(after.thumbnailDevelopedSource.evictions, 49)
    }

    func testByteCapTest() async throws {
        let sourceURL = try Fixtures.writeGradientPNG(
            width: 512, height: 512, named: "thumbnail-byte-cap.png", in: tempDirectory
        )
        let source = ImageSource(url: sourceURL, nativeExtent: CGSize(width: 512, height: 512))
        let cap = 100_000
        let engine = RenderEngine(configuration: RenderCacheConfiguration(
            thumbnailDevelopedSourceMaxEntries: 256,
            thumbnailDevelopedSourceMaxCostBytes: cap
        ))

        for size in 100...149 {
            _ = await engine.makeCIImage(RenderRequest(
                source: source,
                document: EditDocument(),
                targetSize: CGSize(width: size, height: size),
                quality: .thumbnail,
                output: .raster
            ))
        }

        let stats = await engine.cacheStatistics()
        XCTAssertLessThanOrEqual(stats.thumbnailDevelopedSource.costBytes, cap)
    }

    func testMaskedPrefixHitTest() async throws {
        let source = try makeSource()
        let document = semanticDocument()
        let engine = RenderEngine(maskResolver: VersionedSemanticMaskResolver(
            sourceFingerprint: source.cacheFingerprint, providerVersion: "mask-v1",
            coverage: 1
        ))
        let renderRequest = semanticRequest(source: source, document: document)

        let first = await engine.makeCGImage(renderRequest)
        let second = await engine.makeCGImage(renderRequest)
        XCTAssertNotNil(first)
        XCTAssertNotNil(second)

        let stats = await engine.cacheStatistics()
        XCTAssertEqual(stats.developedSource.misses, 1)
        XCTAssertEqual(stats.developedSource.hits, 1,
                       "a settled semantic mask must not force source re-development")
        XCTAssertGreaterThanOrEqual(stats.processingPrefix.hits, 1,
                                    "the post-local prefix should be reusable")
    }

    func testMaskVersionMissTest() async throws {
        let source = try makeSource()
        let firstDocument = semanticDocument(generationVersion: 1)
        let secondDocument = semanticDocument(generationVersion: 2)
        let engine = RenderEngine(maskResolver: VersionedSemanticMaskResolver(
            sourceFingerprint: source.cacheFingerprint, providerVersion: "mask-v1",
            coverage: 1
        ))

        let firstImage = await engine.makeCGImage(
            semanticRequest(source: source, document: firstDocument)
        )
        let secondImage = await engine.makeCGImage(
            semanticRequest(source: source, document: secondDocument)
        )
        let first = try XCTUnwrap(firstImage)
        let second = try XCTUnwrap(secondImage)

        XCTAssertNotEqual(try Pixels.bytes(of: first), try Pixels.bytes(of: second),
                          "a changed semantic definition must not reuse the old local prefix")
        let stats = await engine.cacheStatistics()
        XCTAssertEqual(stats.developedSource.misses, 1)
        XCTAssertEqual(stats.processingPrefix.misses, 2,
                       "each semantic version gets its own post-local entry")
    }

    func testMidResolutionPoisonTest() async throws {
        let source = try makeSource()
        let document = semanticDocument()
        let engine = RenderEngine(maskResolver: VersionedSemanticMaskResolver(
            sourceFingerprint: source.cacheFingerprint, providerVersion: "mask-v1",
            coverage: 1
        ))

        let deferredImage = await engine.makeCGImage(semanticRequest(
            source: source, document: document, maskResolution: .deferSemantic,
            requestRevision: 1
        ))
        let resolvedImage = await engine.makeCGImage(semanticRequest(
            source: source, document: document, requestRevision: 2
        ))
        let deferred = try XCTUnwrap(deferredImage)
        let resolved = try XCTUnwrap(resolvedImage)

        XCTAssertNotEqual(try Pixels.bytes(of: deferred), try Pixels.bytes(of: resolved),
                          "the resolved frame must not hit the deferred mask-less prefix")
        let stats = await engine.cacheStatistics()
        XCTAssertEqual(stats.processingPrefix.count, 1,
                       "the deferred fast path must not materialize a settled-mask entry")
    }

    func testUnmaskedNoOpTest() async throws {
        let source = try makeSource()
        let engine = RenderEngine()
        let first = request(source: source)
        let second = request(source: source)

        _ = try await engine.render(first)
        _ = try await engine.render(second)

        let stats = await engine.cacheStatistics()
        XCTAssertEqual(stats.preview.hits, 1,
                       "unmasked preview key behavior must remain unchanged")
    }

    func testTextureWarmupPrimesDevelopedSourceForTheNextPreview() async throws {
        let source = try makeSource()
        let engine = RenderEngine()
        let request = request(source: source)

        _ = await engine.makeCIImage(request)
        let warmStats = await engine.cacheStatistics()
        _ = await engine.makeCIImage(request)
        let nextPreviewStats = await engine.cacheStatistics()

        XCTAssertEqual(warmStats.developedSource.misses, 1)
        XCTAssertEqual(nextPreviewStats.developedSource.hits, 1)
    }

    func testDownstreamOnlyEditsReuseTheCompletedProcessingPrefix() async throws {
        let source = try makeSource()
        let engine = RenderEngine()
        let firstDocument = EditDocument(
            light: LightAdjustments(exposure: 0.25),
            effects: EffectsAdjustments(texture: 20, grain: GrainAdjustments(amount: 15))
        )
        let secondDocument = EditDocument(
            light: LightAdjustments(exposure: 0.25),
            effects: EffectsAdjustments(texture: 20, grain: GrainAdjustments(amount: 65))
        )

        _ = await engine.makeCGImage(request(source: source, document: firstDocument))
        _ = await engine.makeCGImage(request(source: source, document: secondDocument))

        let stats = await engine.cacheStatistics()
        XCTAssertEqual(stats.developedSource.misses, 1)
        XCTAssertEqual(stats.developedSource.hits, 1)
        XCTAssertEqual(stats.processingPrefix.misses, 1)
        XCTAssertEqual(stats.processingPrefix.hits, 1,
                       "grain-only edits must not rebuild the completed graded prefix")
    }

    func testRetouchEditMissesTheProcessingPrefixAndChangesPixels() async throws {
        let source = try makeSource()
        let engine = RenderEngine()
        let plain = EditDocument(light: LightAdjustments(exposure: 0.4))
        let healed = EditDocument(
            light: LightAdjustments(exposure: 0.4),
            retouch: RetouchSettings(spots: [
                RetouchSpot(
                    mode: .clone,
                    region: RetouchRegion(
                        samples: [BrushSample(point: CGPoint(x: 0.35, y: 0.45))],
                        radius: 0.12
                    ),
                    source: .manual(offset: CGVector(dx: 0.28, dy: -0.05)),
                    feather: 0.1
                )
            ])
        )

        let plainRendered = await engine.makeCGImage(request(source: source, document: plain))
        let plainImage = try XCTUnwrap(plainRendered)
        let healedRendered = await engine.makeCGImage(request(source: source, document: healed))
        let healedImage = try XCTUnwrap(healedRendered)
        XCTAssertNotEqual(
            try Pixels.bytes(of: plainImage), try Pixels.bytes(of: healedImage),
            "a spot has to change the preview instead of reusing the pre-retouch prefix"
        )
        let stats = await engine.cacheStatistics()
        XCTAssertEqual(stats.processingPrefix.misses, 2,
                       "retouch is inside the cached prefix, so a new spot needs its own entry")
        XCTAssertEqual(stats.processingPrefix.hits, 0)

        _ = await engine.makeCGImage(request(source: source, document: healed))
        let reused = await engine.cacheStatistics()
        XCTAssertEqual(reused.processingPrefix.hits, 1,
                       "an unchanged spot can still reuse its prefix")
    }

    func testDetailEditsMissTheProcessingPrefixAndChangePixels() async throws {
        let source = try makeNoisySource()

        try await assertDetailEditMissesProcessingPrefix(
            source: source,
            baseline: .neutral,
            changed: DetailAdjustments(luminanceNoise: 100)
        )
        try await assertDetailEditMissesProcessingPrefix(
            source: source,
            baseline: .neutral,
            changed: DetailAdjustments(colorNoise: 100)
        )
        try await assertDetailEditMissesProcessingPrefix(
            source: source,
            baseline: .neutral,
            changed: DetailAdjustments(sharpeningAmount: 100)
        )
    }

    func testDetailOnlyEditUsesTheProcessingPrefixCache() async throws {
        let source = try makeNoisySource()
        let engine = RenderEngine()
        let plainRequest = request(source: source, targetSize: CGSize(width: 96, height: 64))
        let detailDocument = EditDocument(
            effects: EffectsAdjustments(
                detail: DetailAdjustments(luminanceNoise: 100)
            ))
        let detailRequest = request(
            source: source, document: detailDocument, targetSize: CGSize(width: 96, height: 64)
        )

        let plainRendered = await engine.makeCGImage(plainRequest)
        let plainImage = try XCTUnwrap(plainRendered)
        let detailRendered = await engine.makeCGImage(detailRequest)
        let detailImage = try XCTUnwrap(detailRendered)
        XCTAssertNotEqual(
            try Pixels.bytes(of: plainImage), try Pixels.bytes(of: detailImage),
            "a detail-only edit must run and materialize the processing prefix"
        )

        let firstStats = await engine.cacheStatistics()
        XCTAssertEqual(firstStats.processingPrefix.misses, 1)
        XCTAssertEqual(firstStats.processingPrefix.hits, 0)

        _ = await engine.makeCGImage(detailRequest)
        let reused = await engine.cacheStatistics()
        XCTAssertEqual(reused.processingPrefix.misses, 1)
        XCTAssertEqual(reused.processingPrefix.hits, 1)
    }

    func testCachedPrefixPreservesDownstreamCropGrainAndLUTPixels() async throws {
        let source = try makeSource()
        let lut = TestImages.warmLUT()
        let engine = RenderEngine()
        let first = EditDocument(
            light: LightAdjustments(contrast: 25),
            effects: EffectsAdjustments(
                texture: 18,
                vignette: VignetteAdjustments(amount: 30),
                grain: GrainAdjustments(amount: 15)
            ),
            crop: CropAdjustments(normalizedRect: CGRect(x: 0.1, y: 0.15, width: 0.75, height: 0.7)),
            lut: LUTSettings(lutID: lut.lutID, intensity: 0.8)
        )
        let second = EditDocument(
            light: LightAdjustments(contrast: 25),
            effects: EffectsAdjustments(
                texture: 18,
                vignette: VignetteAdjustments(amount: 30),
                grain: GrainAdjustments(amount: 70)
            ),
            crop: first.crop,
            lut: LUTSettings(lutID: lut.lutID, intensity: 0.8)
        )
        func makeRequest(_ document: EditDocument) -> RenderRequest {
            RenderRequest(
                source: source, document: document, lut: lut,
                targetSize: CGSize(width: 64, height: 64), quality: .preview
            )
        }

        _ = await engine.makeCGImage(makeRequest(first))
        let cachedImage = await engine.makeCGImage(makeRequest(second))
        let cached = try XCTUnwrap(cachedImage)
        let freshEngine = RenderEngine()
        let freshImage = await freshEngine.makeCGImage(makeRequest(second))
        let fresh = try XCTUnwrap(freshImage)

        XCTAssertEqual(cached.width, fresh.width)
        XCTAssertEqual(cached.height, fresh.height)
        assertPixelsEqual(
            try Pixels.bytes(of: cached), try Pixels.bytes(of: fresh), tolerance: 2,
            "a materialized graded prefix must preserve the Look and sliders before crop, vignette, and grain"
        )
        let stats = await engine.cacheStatistics()
        XCTAssertEqual(stats.processingPrefix.hits, 1)
    }

    func testSharedPrefixTest() async throws {
        let source = try makeSource()
        let engine = RenderEngine()
        let base = EditDocument(light: LightAdjustments(exposure: 0.35))
        let looks = [
            TestImages.identityLUT(name: "shared-identity"),
            TestImages.warmLUT(name: "shared-warm"),
            CubeLUT(
                cube: TestImages.toBlackCube(), size: 4, name: "shared-black"
            ),
        ]

        let images = await withTaskGroup(of: CGImage?.self, returning: [CGImage].self) { group in
            for look in looks {
                group.addTask {
                    await engine.makeLookPreviewCGImage(LookPreviewRequest(
                        source: source, document: base, look: look,
                        targetSize: CGSize(width: 48, height: 32)
                    ))
                }
            }
            var result: [CGImage] = []
            for await image in group {
                if let image { result.append(image) }
            }
            return result
        }

        XCTAssertEqual(images.count, looks.count)
        for lhs in 0..<images.count {
            for rhs in (lhs + 1)..<images.count {
                XCTAssertNotEqual(
                    try Pixels.bytes(of: images[lhs]), try Pixels.bytes(of: images[rhs]),
                    "each candidate LUT must produce a distinct thumbnail"
                )
            }
        }
        let stats = await engine.cacheStatistics()
        // Candidates share only the developed source: the Look heads the graded prefix, so each
        // candidate builds (and materializes) its own.
        XCTAssertEqual(stats.thumbnailDevelopedSource.misses, 1)
        XCTAssertEqual(stats.thumbnailDevelopedSource.count, 1)
        XCTAssertEqual(stats.processingPrefix.misses, looks.count)
        XCTAssertEqual(stats.processingPrefix.count, looks.count)
        let work = await engine.workStatistics()
        XCTAssertEqual(work.processingPrefixMaterializations, looks.count)
    }

    func testCandidatePreviewMatchesFullBuild() async throws {
        let source = try makeSource()
        let look = TestImages.warmLUT(name: "fallback")
        let base = EditDocument()
        let candidate = EditDocument(
            light: LightAdjustments(exposure: 0.6),
            lut: LUTSettings(lutID: look.lutID, intensity: 1)
        )
        let request = LookPreviewRequest(
            source: source, baseDocument: base, candidateDocument: candidate,
            look: look, targetSize: CGSize(width: 48, height: 32)
        )

        let lookPreviewEngine = RenderEngine()
        let fullEngine = RenderEngine()
        let lookPreviewImage = await lookPreviewEngine.makeLookPreviewCGImage(request)
        let fullImage = await fullEngine.makeCGImage(request.renderRequest)
        let lookPreviewEntry = try XCTUnwrap(lookPreviewImage)
        let fullEntry = try XCTUnwrap(fullImage)
        assertPixelsEqual(
            try Pixels.bytes(of: lookPreviewEntry), try Pixels.bytes(of: fullEntry), tolerance: 1,
            "the Look candidate thumbnail must match the full render of its selected document"
        )
    }

    func testUpstreamEditsInvalidateOnlyTheProcessingPrefix() async throws {
        let source = try makeSource()
        let engine = RenderEngine()
        let first = EditDocument(light: LightAdjustments(exposure: 0.25))
        let second = EditDocument(light: LightAdjustments(exposure: 0.75))

        _ = await engine.makeCGImage(request(source: source, document: first))
        _ = await engine.makeCGImage(request(source: source, document: second))

        let stats = await engine.cacheStatistics()
        XCTAssertEqual(stats.developedSource.misses, 1)
        XCTAssertEqual(stats.developedSource.hits, 1,
                       "a Light edit must reuse the unchanged developed source")
        XCTAssertEqual(stats.processingPrefix.misses, 2)
        XCTAssertEqual(stats.processingPrefix.hits, 0)
    }

    func testFullResolutionWorkNeverEntersTheProcessingPrefixCache() async throws {
        let source = try makeSource()
        let engine = RenderEngine()
        let document = EditDocument(light: LightAdjustments(exposure: 0.5))
        let request = RenderRequest(
            source: source, document: document, quality: .export,
            output: .encoded(format: .png, quality: 1)
        )

        _ = try await engine.render(request)
        let stats = await engine.cacheStatistics()
        XCTAssertEqual(stats.processingPrefix.count, 0)
        XCTAssertEqual(stats.processingPrefix.misses, 0)
    }

    func testProcessingPrefixEvictionHonorsItsIndependentBudget() async throws {
        let source = try makeSource()
        let engine = RenderEngine(configuration: RenderCacheConfiguration(
            previewMaxEntries: 12, previewMaxCostBytes: 10_000_000,
            developedSourceMaxEntries: 2, developedSourceMaxCostBytes: 10_000_000,
            processingPrefixMaxEntries: 1, processingPrefixMaxCostBytes: 10_000_000
        ))

        _ = await engine.makeCGImage(request(
            source: source, document: EditDocument(light: LightAdjustments(exposure: 0.1))
        ))
        _ = await engine.makeCGImage(request(
            source: source, document: EditDocument(light: LightAdjustments(exposure: 0.2))
        ))

        let stats = await engine.cacheStatistics()
        XCTAssertEqual(stats.processingPrefix.count, 1)
        XCTAssertGreaterThanOrEqual(stats.processingPrefix.evictions, 1)
    }

    /// A 3,000×2,000 RGBA-half prefix is 48 MB on the CPU and another 48 MB when consumed as a
    /// Metal texture. With a 64 MB working-set budget it must stay fused; rendering it repeatedly
    /// must not allocate and then reject the same intermediate on every downstream edit.
    func testAboveBudgetStandardPrefixStaysFusedWithoutMaterializationStorm() async throws {
        let url = try Fixtures.writeGradientPNG(
            width: 3_000, height: 2_000, named: "uncacheable-standard.png", in: tempDirectory
        )
        let source = ImageSource(url: url, nativeExtent: CGSize(width: 3_000, height: 2_000))
        let engine = RenderEngine(configuration: RenderCacheConfiguration(
            previewMaxEntries: 12, previewMaxCostBytes: 10_000_000,
            developedSourceMaxEntries: 2, developedSourceMaxCostBytes: 256 * 1024 * 1024,
            processingPrefixMaxEntries: 1, processingPrefixMaxCostBytes: 64 * 1024 * 1024
        ))
        let request = { (grain: Double) in
            RenderRequest(
                source: source,
                document: EditDocument(
                    light: LightAdjustments(exposure: 0.25),
                    effects: EffectsAdjustments(grain: GrainAdjustments(amount: grain))
                ),
                targetSize: CGSize(width: 3_000, height: 2_000), quality: .preview
            )
        }

        let first = await engine.makeCGImage(request(10))
        let second = await engine.makeCGImage(request(40))
        let third = await engine.makeCGImage(request(80))
        XCTAssertNotNil(first)
        XCTAssertNotNil(second)
        XCTAssertNotNil(third)

        let stats = await engine.cacheStatistics()
        let work = await engine.workStatistics()
        XCTAssertEqual(stats.processingPrefix.count, 0)
        XCTAssertEqual(work.processingPrefixMaterializations, 0)
        XCTAssertEqual(work.materializationBudgetSkips, 3)
    }

    /// The RAW session has the same no-retain fallback. This is opt-in because Core Image needs a
    /// licensed camera file, but when one is available every edit must avoid the rejected half-float
    /// allocation while still returning a renderable frame.
    func testAboveBudgetRAWSessionDoesNotMaterializeOnEveryEdit() async throws {
        guard let rawURL = Fixtures.localRAWURL else {
            throw XCTSkip("no local RAW to develop; see Fixtures.localRAWURL")
        }
        let source = ImageSource(url: rawURL, nativeExtent: CGSize(width: 6_000, height: 4_000))
        let engine = RenderEngine(configuration: RenderCacheConfiguration(
            previewMaxEntries: 12, previewMaxCostBytes: 10_000_000,
            developedSourceMaxEntries: 2, developedSourceMaxCostBytes: 1_024 * 1_024,
            processingPrefixMaxEntries: 1, processingPrefixMaxCostBytes: 1_024 * 1_024
        ))
        let request = { (exposure: Double) in
            RenderRequest(
                source: source,
                document: EditDocument(rawDevelop: RAWDevelopSettings(exposure: exposure)),
                targetSize: CGSize(width: 3_000, height: 2_000), quality: .interactive
            )
        }

        let first = await engine.makeCGImage(request(0.0))
        let second = await engine.makeCGImage(request(0.5))
        let third = await engine.makeCGImage(request(1.0))
        XCTAssertNotNil(first)
        XCTAssertNotNil(second)
        XCTAssertNotNil(third)

        let work = await engine.workStatistics()
        XCTAssertEqual(work.rawOutputRequests, 3)
        XCTAssertEqual(work.materializationBudgetSkips, 3)
    }

    func testCacheCostAccountingCannotOverflow() {
        let cache = BoundedLRUCache<Int, Int>(maxEntries: 2, maxCostBytes: Int.max)
        cache.insert(1, for: 1, cost: Int.max)
        cache.insert(2, for: 2, cost: Int.max)

        XCTAssertEqual(cache.count, 2)
        XCTAssertEqual(cache.statistics.costBytes, Int.max)
    }

    func testEffectiveInteractiveScaleCannotReuseSettledDevelopedSource() async throws {
        let url = try Fixtures.writeGradientPNG(
            width: 3_000, height: 2_000, named: "above-cap-cache.png", in: tempDirectory
        )
        let source = ImageSource(url: url, nativeExtent: CGSize(width: 3_000, height: 2_000))
        let engine = RenderEngine()
        let settled = request(source: source, targetSize: CGSize(width: 2_400, height: 1_600))
        let interactive = request(
            source: source, targetSize: CGSize(width: 2_400, height: 1_600), quality: .interactive
        )

        func extent(of image: CIImage?) -> CGSize {
            image?.extent.integral.size ?? .zero
        }

        let interactiveFirst = await engine.makeCIImage(interactive)
        let settledSecond = await engine.makeCIImage(settled)
        XCTAssertEqual(extent(of: interactiveFirst), CGSize(width: 1_500, height: 1_000))
        XCTAssertEqual(extent(of: settledSecond), CGSize(width: 2_400, height: 1_600))

        let reverseEngine = RenderEngine()
        let settledFirst = await reverseEngine.makeCIImage(settled)
        let interactiveSecond = await reverseEngine.makeCIImage(interactive)
        XCTAssertEqual(extent(of: settledFirst), CGSize(width: 2_400, height: 1_600))
        XCTAssertEqual(extent(of: interactiveSecond), CGSize(width: 1_500, height: 1_000))
    }

    func testInteractiveBudgetsWithDifferentEffectiveScalesDoNotCollide() async throws {
        let url = try Fixtures.writeGradientPNG(
            width: 3_000, height: 2_000, named: "budget-cache.png", in: tempDirectory
        )
        let source = ImageSource(url: url, nativeExtent: CGSize(width: 3_000, height: 2_000))
        let engine = RenderEngine()
        let request = { (budget: Double) in
            RenderRequest(
                source: source, document: EditDocument(), targetSize: CGSize(width: 2_400, height: 1_600),
                quality: .interactive, frameBudgetMilliseconds: budget
            )
        }

        let short = await engine.makeCIImage(request(16.7))
        let generous = await engine.makeCIImage(request(33.4))
        XCTAssertEqual(short?.extent.integral.size, CGSize(width: 1_500, height: 1_000))
        XCTAssertEqual(generous?.extent.integral.size, CGSize(width: 2_122, height: 1_415))
    }

    func testSourceContentFingerprintSeparatesDataBackedImages() async throws {
        let firstURL = try Fixtures.writeGradientPNG(width: 96, height: 64, named: "first.png", in: tempDirectory)
        let secondURL = try Fixtures.writeGradientPNG(width: 64, height: 96, named: "second.png", in: tempDirectory)
        let first = ImageSource(data: try Data(contentsOf: firstURL), nativeExtent: CGSize(width: 96, height: 64))
        let second = ImageSource(data: try Data(contentsOf: secondURL), nativeExtent: CGSize(width: 64, height: 96))
        let engine = RenderEngine()

        _ = try await engine.render(request(source: first))
        _ = try await engine.render(request(source: second))

        let stats = await engine.cacheStatistics()
        XCTAssertEqual(stats.preview.misses, 2)
        XCTAssertEqual(stats.preview.hits, 0)
    }

    func testReplacingAURLBackedSourceCannotReuseItsPreview() async throws {
        let url = try Fixtures.writeGradientPNG(width: 96, height: 64, named: "mutable.png", in: tempDirectory)
        let source = ImageSource(url: url, nativeExtent: CGSize(width: 96, height: 64))
        let engine = RenderEngine()
        let request = request(source: source)
        let first = try await engine.render(request)

        let replacement = try Fixtures.makeCGImage(width: 96, height: 64, red: 0.1, green: 0.8, blue: 0.2)
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            url as CFURL, "public.png" as CFString, 1, nil
        ))
        CGImageDestinationAddImage(destination, replacement, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        let second = try await engine.render(request)
        XCTAssertNotEqual(first.data, second.data)
        let stats = await engine.cacheStatistics()
        XCTAssertEqual(stats.preview.hits, 0)
        XCTAssertEqual(stats.preview.misses, 2)
    }

    func testExplicitInvalidationForcesTheNextPreviewToMiss() async throws {
        let source = try makeSource()
        let engine = RenderEngine()
        let request = request(source: source)

        _ = try await engine.render(request)
        await engine.invalidateRenderCaches()
        _ = try await engine.render(request)

        let stats = await engine.cacheStatistics()
        XCTAssertEqual(stats.preview.misses, 2)
        XCTAssertEqual(stats.preview.hits, 0)
    }

    func testConfiguredLimitEvictsLeastRecentlyUsedPreviewEntries() async throws {
        let source = try makeSource()
        let engine = RenderEngine(configuration: RenderCacheConfiguration(
            previewMaxEntries: 1, previewMaxCostBytes: 1_000_000,
            developedSourceMaxEntries: 2, developedSourceMaxCostBytes: 1_000_000
        ))

        _ = try await engine.render(request(source: source, targetSize: CGSize(width: 24, height: 24)))
        _ = try await engine.render(request(source: source, targetSize: CGSize(width: 32, height: 32)))
        _ = try await engine.render(request(source: source, targetSize: CGSize(width: 24, height: 24)))

        let stats = await engine.cacheStatistics()
        XCTAssertEqual(stats.preview.count, 1)
        XCTAssertGreaterThanOrEqual(stats.preview.evictions, 1)
        XCTAssertEqual(stats.preview.misses, 3)
    }

    func testMemoryPressurePurgesRenderAndThumbnailCaches() async throws {
        let source = try makeSource()
        let engine = RenderEngine()
        _ = try await engine.render(request(source: source))
        _ = Thumbnails.generateCGImage(from: sourceURL(for: source))

        await engine.evictForMemoryPressure()
        let renderStats = await engine.cacheStatistics()
        XCTAssertEqual(renderStats.preview.count, 0)
        XCTAssertGreaterThanOrEqual(renderStats.preview.evictions, 1)
        XCTAssertEqual(Thumbnails.cacheStatistics().count, 0)
    }

    func testThumbnailRequestsHitAndFileChangesMiss() throws {
        Thumbnails.invalidateCache()
        let url = try Fixtures.writeGradientPNG(width: 96, height: 64, named: "thumb-cache.png", in: tempDirectory)
        let before = Thumbnails.cacheStatistics()

        XCTAssertNotNil(Thumbnails.generateCGImage(from: url, maxPixelSize: 40))
        XCTAssertNotNil(Thumbnails.generateCGImage(from: url, maxPixelSize: 40))
        let afterHit = Thumbnails.cacheStatistics()
        XCTAssertEqual(afterHit.hits - before.hits, 1)

        // Replacing the file changes its resource fingerprint even though its path and dimensions
        // remain the same, so the old pixels cannot be served from the thumbnail cache.
        let replacement = try Fixtures.makeCGImage(width: 96, height: 64, red: 0.1, green: 0.8, blue: 0.2)
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            url as CFURL, "public.png" as CFString, 1, nil
        ))
        CGImageDestinationAddImage(destination, replacement, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        XCTAssertNotNil(Thumbnails.generateCGImage(from: url, maxPixelSize: 40))
        let afterChange = Thumbnails.cacheStatistics()
        XCTAssertEqual(afterChange.misses - afterHit.misses, 1)
    }

    private func sourceURL(for source: ImageSource) -> URL {
        guard case .url(let url) = source.backing else { fatalError("test source must be URL-backed") }
        return url
    }
}

private struct VersionedSemanticMaskResolver: LocalMaskResolving {
    let sourceFingerprint: String
    let providerVersion: String
    let coverage: Float

    func resolve(_ request: LocalMaskResolveRequest) async throws -> LocalMaskPayload {
        let count = request.targetSize.width * request.targetSize.height
        let resolvedCoverage: Float = {
            guard case .semantic(let definition) = request.component.source else { return coverage }
            return definition.generationVersion == 1 ? coverage : coverage * 0.25
        }()
        let mask = try NormalizedMask(
            size: request.targetSize,
            values: Array(repeating: resolvedCoverage, count: count)
        )
        return LocalMaskPayload(
            sourceFingerprint: sourceFingerprint,
            definitionHash: RenderCacheHash.digest(request.component.source),
            targetSize: request.targetSize,
            quality: request.quality,
            providerVersion: providerVersion,
            descriptor: .raster(mask)
        )
    }
}
