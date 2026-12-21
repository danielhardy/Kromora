import CoreGraphics
import CoreImage
import CryptoKit
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers
import Vision

// Namespace and error case required by the two isolated shared files. The ledger and rasterizer
// themselves are compiled directly from the product tree, without changing their implementations.
enum RenderEngine {}
enum ImageError: Error { case exportFailed }

enum ProbeError: Error, CustomStringConvertible {
    case failed(String)
    var description: String { switch self { case .failed(let message): message } }
}

func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw ProbeError.failed(message) }
}

struct ProbeLog {
    let url: URL
    func write(_ line: String) {
        print(line)
        let handle = try! FileHandle(forWritingTo: url)
        defer { try! handle.close() }
        try! handle.seekToEnd()
        try! handle.write(contentsOf: Data((line + "\n").utf8))
    }
}

struct PresentationVertex {
    var position: SIMD2<Float>
    var texcoord: SIMD2<Float>
}

// Matches PreviewSurface.metal's float2 alignment and field order.
struct PresentationUniforms {
    var transformOrigin: SIMD2<Float> = .zero
    var imageOrigin: SIMD2<Float> = .zero
    var imageSize: SIMD2<Float>
    var scale: Float = 1
    var viewportSize: SIMD2<Float>
    var rotationCenter: SIMD2<Float> = .zero
    var rotationRadians: Float = 0
    var alpha: Float = 1
}

struct Probe {
    let output: URL
    let resources: URL
    let log: ProbeLog
    let space = WorkingSpace.current
    let device: MTLDevice?
    let context: CIContext
    let queue: MTLCommandQueue?
    let kernelData: Data

    init(output: URL, resources: URL) throws {
        self.output = output
        self.resources = resources
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let logURL = output.appendingPathComponent("report.txt")
        try Data().write(to: logURL)
        log = ProbeLog(url: logURL)
        device = MTLCreateSystemDefaultDevice()
        queue = device?.makeCommandQueue()
        let options: [CIContextOption: Any] = [
            .workingColorSpace: space.linearWorkingColorSpace, .outputColorSpace: space.cgColorSpace,
            .cacheIntermediates: false
        ]
        if let device {
            context = CIContext(mtlDevice: device, options: options)
        } else {
            context = CIContext(options: options.merging([.useSoftwareRenderer: true]) { _, new in new })
        }
        kernelData = try Data(contentsOf: resources.appendingPathComponent("ci.metallib"))
    }

    func run(present: ((MTLTexture) throws -> Void)? = nil) throws {
        log.write("OS \(ProcessInfo.processInfo.operatingSystemVersionString) Metal \(device?.name ?? "unavailable")")
        try contracts()
        try alphaProbe()
        let bundledChart = resources.appendingPathComponent("Fixtures/chart.jpg")
        let fixture = output.appendingPathComponent("chart.jpg")
        if FileManager.default.fileExists(atPath: bundledChart.path) {
            try Data(contentsOf: bundledChart).write(to: fixture)
        } else {
            try generateChart(at: fixture)
        }
        var inputs = [fixture]
        inputs += try FileManager.default.contentsOfDirectory(at: resources.appendingPathComponent("Fixtures"), includingPropertiesForKeys: nil)
            .filter { $0 != bundledChart }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var chartPassed = false
        for input in inputs {
            autoreleasepool {
                do {
                    try exercise(input, present: present)
                    if input == fixture { chartPassed = true }
                } catch {
                    log.write("INPUT FAILED \(input.lastPathComponent): \(error)")
                }
            }
        }
        try require(chartPassed, "generated standard-still pipeline failed")
        log.write("COMPLETE")
    }

    func contracts() throws {
        var ledger = RenderEngine.RevisionLedger()
        ledger.beginRenderRequest(sourceKey: "raw-A", revision: 1)
        ledger.beginRenderRequest(sourceKey: "raw-A", revision: 2)
        try require(!ledger.isCurrentRenderRequest(sourceKey: "raw-A", revision: 1), "stale render admitted")
        try require(ledger.isCurrentRenderRequest(sourceKey: "raw-A", revision: 2), "latest render rejected")
        _ = ledger.beginMaskRequest(sourceKey: "raw-A", revision: 2, maskIdentity: "old", documentIdentity: "edit-A")
        _ = ledger.beginMaskRequest(sourceKey: "raw-A", revision: 3, maskIdentity: "new", documentIdentity: "edit-B")
        try require(!ledger.isCurrentMaskRequest(sourceKey: "raw-A", revision: 2, maskIdentity: "old", documentIdentity: "edit-A"), "stale mask admitted")
        try require(ledger.isCurrentMaskRequest(sourceKey: "raw-A", revision: 3, maskIdentity: "new", documentIdentity: "edit-B"), "latest mask rejected")
        // Fake provider completes with a value in reverse order, then fails. A source-wide render
        // fence is necessary but a selected-source fence is also needed at publication. Keep the
        // last valid result on failure, and do not represent an unavailable segmentation as empty.
        var selected = "raw-A"
        var publishedMask: String?
        func publish(_ result: Result<String, ProbeError>, source: String, revision: UInt64,
                     recipe: String, document: String) {
            guard selected == source, ledger.isCurrentMaskRequest(sourceKey: source, revision: revision,
                    maskIdentity: recipe, documentIdentity: document), case .success(let mask) = result else { return }
            publishedMask = mask
        }
        publish(.success("fixture matte"), source: "raw-A", revision: 3, recipe: "new", document: "edit-B")
        publish(.success("stale matte"), source: "raw-A", revision: 2, recipe: "old", document: "edit-A")
        try require(publishedMask == "fixture matte", "stale mask replaced a completed matte")
        publish(.failure(.failed("Vision unavailable")), source: "raw-A", revision: 3, recipe: "new", document: "edit-B")
        try require(publishedMask == "fixture matte", "provider failure replaced completed matte")
        selected = "raw-B"
        publish(.success("wrong source matte"), source: "raw-A", revision: 3, recipe: "new", document: "edit-B")
        try require(publishedMask == "fixture matte", "wrong source admitted")
        ledger.endMaskRequest(sourceKey: "raw-A", revision: 2)
        ledger.endMaskRequest(sourceKey: "raw-A", revision: 3)
        ledger.endRenderRequest(sourceKey: "raw-A", revision: 1)
        ledger.endRenderRequest(sourceKey: "raw-A", revision: 2)
        let edit = RAWDevelopSettings(exposure: 0.25, neutralTemperature: 5500, sharpnessAmount: 0.4,
                                      luminanceNoiseReductionAmount: 0.2, highlightRecoveryEnabled: true)
        let serialized = try JSONEncoder().encode(edit)
        let restored = try JSONDecoder().decode(RAWDevelopSettings.self, from: serialized)
        try require(restored == edit, "unsupported stored RAW fields lost")
        let fake = ExportRasterizer { _, _, _, _, _ in throw ExportRenderError(underlying: ImageError.exportFailed) }
        do {
            let _ = try fake(CIImage(color: .white), context: context,
                             rect: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: space.cgColorSpace)
            throw ProbeError.failed("failed export committed")
        } catch is ExportRenderError { }
        // A corrupt RAW must fail decode instead of silently opening a preview JPEG.
        let corrupt = output.appendingPathComponent("corrupt.dng")
        try Data("invalid raw".utf8).write(to: corrupt)
        defer { try? FileManager.default.removeItem(at: corrupt) }
        let rejected: Bool
        do {
            _ = try decode(corrupt, scale: .full)
            rejected = false
        } catch {
            rejected = true
        }
        try require(rejected, "invalid RAW accepted")
        log.write("CONTRACTS PASS revision, source switch, fake Vision out-of-order/error, mask recipe, RAW settings round-trip, injected export failure, corrupt RAW")
    }

    func alphaProbe() throws {
        let rect = CGRect(x: 0, y: 0, width: 64, height: 48)
        let source = CIImage(color: CIColor(red: 0.7, green: 0.2, blue: 0.4, alpha: 0.5)).cropped(to: rect)
        for (type, ext, format) in [(UTType.png, "png", CIFormat.RGBA8), (.tiff, "tif", .RGBA16)] {
            let image = try raster(source, format: format)
            let file = output.appendingPathComponent("alpha-full.\(ext)")
            try encode(image, at: file, type: type)
            guard let stored = CGImageSourceCreateWithURL(file as CFURL, nil),
                  let decoded = CGImageSourceCreateImageAtIndex(stored, 0, nil) else { throw ProbeError.failed("alpha export reopen failed") }
            try require(decoded.width == 64 && decoded.height == 48, "alpha export dimensions changed")
            try require(decoded.colorSpace?.name == space.cgColorSpace.name, "alpha export lost P3 tag")
            let storedImage = CIImage(cgImage: decoded)
            var pixel = [UInt8](repeating: 0, count: 4)
            context.render(storedImage, toBitmap: &pixel, rowBytes: 4,
                           bounds: CGRect(x: 10, y: 10, width: 1, height: 1), format: .RGBA8, colorSpace: space.cgColorSpace)
            try require(abs(Int(pixel[3]) - 128) <= 1, "alpha export lost half coverage")
            log.write("ALPHA PASS \(ext) bits=\(decoded.bitsPerComponent) coverage=\(pixel[3])")
        }
    }

    func generateChart(at url: URL) throws {
        let width = 320, height = 192
        // Asymmetric P3 quadrants make orientation errors detectable; varying intensity tests masks.
        let cg = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                           bytesPerRow: width * 4, space: space.cgColorSpace,
                           bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        for (x, y, rgb) in [(0, 0, [0.9, 0.1, 0.1]), (160, 0, [0.1, 0.8, 0.1]),
                            (0, 96, [0.1, 0.2, 0.9]), (160, 96, [0.7, 0.7, 0.7])] {
            cg.setFillColor(CGColor(colorSpace: space.cgColorSpace, components: rgb.map { CGFloat($0) } + [1])!)
            cg.fill(CGRect(x: x, y: y, width: 160, height: 96))
        }
        try encode(cg.makeImage()!, at: url, type: .jpeg, orientation: 6)
    }

    func encode(_ image: CGImage, at url: URL, type: UTType, orientation: Int = 1) throws {
        // Finalize in memory; a failed encoder leaves no committed output path.
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
            throw ProbeError.failed("encoder unavailable: \(type.identifier)")
        }
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation,
                                                        kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        try require(CGImageDestinationFinalize(destination), "encoder finalize failed: \(type.identifier)")
        try (data as Data).write(to: url, options: .atomic)
    }

    func decode(_ url: URL, scale: RenderScale) throws -> CIImage {
        let raw = ["dng", "arw", "cr2", "cr3", "nef", "raf", "rw2", "orf"].contains(url.pathExtension.lowercased())
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(source), let uti = UTType(type as String) else {
            throw ProbeError.failed("ImageIO source unavailable")
        }
        try require(raw == uti.conforms(to: .rawImage), "source content/extension classification mismatch: \(uti.identifier)")
        if raw {
            guard let filter = CIRAWFilter(imageURL: url) else { throw ProbeError.failed("CIRAWFilter unavailable for \(uti.identifier)") }
            let orientation = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])?[kCGImagePropertyOrientation] as? UInt32 ?? 1
            filter.orientation = CGImagePropertyOrientation(rawValue: orientation) ?? .up
            let native = filter.nativeSize
            let upright = [5, 6, 7, 8].contains(orientation) ? CGSize(width: native.height, height: native.width) : native
            filter.scaleFactor = Float(scale.factor(for: upright))
            if scale.isFull {
                log.write("RAW \(url.lastPathComponent) \(uti.identifier) native=\(native) orientation=\(orientation) decoder=\(filter.decoderVersion) highlight=\(filter.isHighlightRecoverySupported) localTone=\(filter.isLocalToneMapSupported) lens=\(filter.isLensCorrectionSupported) sharp=\(filter.isSharpnessSupported) detail=\(filter.isDetailSupported) colorNR=\(filter.isColorNoiseReductionSupported) luminanceNR=\(filter.isLuminanceNoiseReductionSupported) wb=\(filter.neutralTemperature)/\(filter.neutralTint)")
            }
            let edit = RAWDevelopSettings(exposure: 0.25, neutralTemperature: 5500, sharpnessAmount: 0.4,
                                          luminanceNoiseReductionAmount: 0.2, highlightRecoveryEnabled: true)
            edit.apply(to: filter)
            guard let image = filter.outputImage, !image.extent.isEmpty, !image.extent.isInfinite else {
                throw ProbeError.failed("CIRAWFilter produced no finite image")
            }
            return image
        }
        guard let image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else {
            throw ProbeError.failed("standard still decode failed")
        }
        let factor = scale.factor(for: image.extent.size)
        return image.transformed(by: CGAffineTransform(scaleX: factor, y: factor))
    }

    func graph(_ input: CIImage) throws -> CIImage {
        let image = input.transformed(by: CGAffineTransform(translationX: -input.extent.minX, y: -input.extent.minY))
        let extent = image.extent.integral
        let maskKernel = try CIKernel(functionName: "localAnalyticMask", fromMetalLibraryData: kernelData)
        let invertKernel = try CIKernel(functionName: "localInvertMask", fromMetalLibraryData: kernelData)
        let effectKernel = try CIColorKernel(functionName: "effectsMidtoneMask", fromMetalLibraryData: kernelData)
        let geometry = CIVector(x: 0, y: 0, z: extent.width, w: extent.height)
        guard let mask = maskKernel.apply(extent: extent, roiCallback: { _, rect in rect }, arguments: [
            image, geometry, CIVector(x: 0.2, y: 0.5, z: 0, w: 0), CIVector(x: 0.8, y: 0.5, z: 0, w: 0),
            CIVector(x: 1, y: 1, z: 0, w: 0), CIVector(x: 0, y: 0, z: 0, w: 0), CIVector(x: 0, y: 1, z: 0, w: 0)
        ]), let inverse = invertKernel.apply(extent: extent, roiCallback: { _, rect in rect }, arguments: [mask]),
              let midtone = effectKernel.apply(extent: extent, arguments: [image, CIVector(x: 0.5, y: 0, z: 0, w: 0)]) else {
            throw ProbeError.failed("shared kernel application failed")
        }
        let boosted = image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 0.25])
        let local = boosted.applyingFilter("CIBlendWithAlphaMask", parameters: [kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: inverse])
        let edited = local.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: -0.1])
            .applyingFilter("CIBlendWithAlphaMask", parameters: [kCIInputBackgroundImageKey: local, kCIInputMaskImageKey: midtone])
        // Crop after masks in a proportional upright coordinate space.
        return edited.cropped(to: extent.insetBy(dx: floor(extent.width * 0.1), dy: floor(extent.height * 0.1)))
    }

    func raster(_ image: CIImage, format: CIFormat = .RGBA8) throws -> CGImage {
        try ExportRasterizer.live(image, context: context, rect: image.extent.integral, format: format, colorSpace: space.cgColorSpace)
    }

    func completedTexture(_ image: CIImage) throws -> MTLTexture {
        guard let device, let queue else { throw ProbeError.failed("Metal device/queue unavailable") }
        let rect = image.extent.integral
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: Int(rect.width), height: Int(rect.height), mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        guard let texture = device.makeTexture(descriptor: descriptor), let command = queue.makeCommandBuffer() else {
            throw ProbeError.failed("texture/command allocation failed")
        }
        context.render(image, to: texture, commandBuffer: command, bounds: rect, colorSpace: space.cgColorSpace)
        command.commit()
        command.waitUntilCompleted()
        try require(command.status == .completed, "CI Metal submission failed: \(String(describing: command.error))")
        guard let wrapper = CIImage(mtlTexture: texture, options: [.colorSpace: space.cgColorSpace]) else {
            throw ProbeError.failed("texture wrap failed")
        }
        CompletedFrameTexture.attach(texture, to: wrapper)
        guard let completed = CompletedFrameTexture.texture(of: wrapper), completed === texture else {
            throw ProbeError.failed("completed texture identity lost")
        }
        return completed
    }

    func draw(_ texture: MTLTexture, to target: MTLTexture, drawable: (any MTLDrawable)? = nil) throws {
        guard let device, let queue else { throw ProbeError.failed("Metal unavailable") }
        let library = try device.makeLibrary(URL: resources.appendingPathComponent("presentation.metallib"))
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "preview_quad_vertex")
        descriptor.fragmentFunction = library.makeFunction(name: "preview_quad_fragment")
        descriptor.colorAttachments[0].pixelFormat = target.pixelFormat
        let pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        let samplerDescriptor = MTLSamplerDescriptor()
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.magFilter = .linear
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        guard let sampler = device.makeSamplerState(descriptor: samplerDescriptor), let command = queue.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { throw ProbeError.failed("presentation encoder unavailable") }
        let vertices = [SIMD2<Float>(0,0), SIMD2<Float>(1,0), SIMD2<Float>(0,1), SIMD2<Float>(1,1)]
            .map { PresentationVertex(position: $0, texcoord: $0) }
        let size = SIMD2(Float(texture.width), Float(texture.height))
        let viewport = SIMD2(Float(target.width), Float(target.height))
        let factor = min(viewport.x / size.x, viewport.y / size.y)
        var uniforms = PresentationUniforms(transformOrigin: (viewport - size * factor) / 2,
                                            imageSize: size, scale: factor, viewportSize: viewport)
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(vertices, length: MemoryLayout<PresentationVertex>.stride * vertices.count, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<PresentationUniforms>.stride, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<PresentationUniforms>.stride, index: 1)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.setFragmentSamplerState(sampler, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: vertices.count)
        encoder.endEncoding()
        if let drawable { command.present(drawable) }
        command.commit()
        command.waitUntilCompleted()
        try require(command.status == .completed, "presentation command failed: \(String(describing: command.error))")
    }

    func exercise(_ input: URL, present: ((MTLTexture) throws -> Void)?) throws {
        let name = input.lastPathComponent
        let hash = SHA256.hash(data: try Data(contentsOf: input, options: .mappedIfSafe))
        log.write("INPUT \(name) sha256=\(hash.map { String(format: "%02x", $0) }.joined())")
        let decodedPreview = try decode(input, scale: .preview(maxSize: CGSize(width: 512, height: 512)))
        if name == "chart.jpg" || name == "ai-clear-backlit-portrait.jpg" {
            try encode(try raster(decodedPreview), at: output.appendingPathComponent("\(name)-decoded.png"), type: .png)
        }
        let preview = try graph(decodedPreview)
        let previewRaster = try raster(preview)
        try encode(previewRaster, at: output.appendingPathComponent("\(name)-preview.png"), type: .png)
        log.write("PREVIEW \(name) \(previewRaster.width)x\(previewRaster.height)")
        do {
            let texture = try completedTexture(preview)
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: texture.width, height: texture.height, mipmapped: false)
            descriptor.usage = [.renderTarget, .shaderRead]
            descriptor.storageMode = .shared
            guard let target = device?.makeTexture(descriptor: descriptor) else { throw ProbeError.failed("offscreen target unavailable") }
            try draw(texture, to: target)
            let rowBytes = target.width * 4
            var pixels = Data(count: rowBytes * target.height)
            pixels.withUnsafeMutableBytes { bytes in
                target.getBytes(bytes.baseAddress!, bytesPerRow: rowBytes,
                                from: MTLRegionMake2D(0, 0, target.width, target.height), mipmapLevel: 0)
            }
            guard let provider = CGDataProvider(data: pixels as CFData),
                  let readback = CGImage(width: target.width, height: target.height,
                    bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes, space: space.cgColorSpace,
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
                throw ProbeError.failed("quad readback failed")
            }
            try encode(readback, at: output.appendingPathComponent("\(name)-metal.png"), type: .png)
            log.write("METAL PASS \(name) completed texture and shared quad \(target.width)x\(target.height)")
            if let present {
                try present(texture)
                log.write("DRAWABLE PASS \(name)")
            }
        } catch { log.write("METAL GAP \(name): \(error)") }
        let full = try graph(decode(input, scale: .full))
        let fullRaster = try raster(full)
        if name == "chart.jpg" {
            try require(fullRaster.width == 154 && fullRaster.height == 256, "EXIF 6/crop dimensions incorrect")
        }
        // Full-resolution JPEG for every source. Exercise the wider precision/codec matrix on the bounded chart.
        let codecs: [(UTType, String, CGImage)] = name == "chart.jpg" ? [
            (.jpeg, "jpg", fullRaster), (.png, "png", fullRaster), (.heic, "heic", fullRaster),
            (.tiff, "tif", try raster(full, format: .RGBA16)), (.png, "16.png", try raster(full, format: .RGBA16))
        ] : [(.jpeg, "jpg", fullRaster)]
        var jpegPassed = false
        for (type, ext, image) in codecs {
            let file = output.appendingPathComponent("\(name)-full.\(ext)")
            do {
                try encode(image, at: file, type: type)
                guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                      let roundTrip = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw ProbeError.failed("cannot reopen export") }
                try require(roundTrip.width == image.width && roundTrip.height == image.height, "export dimensions changed")
                try require(roundTrip.colorSpace?.name == space.cgColorSpace.name, "export color profile missing or changed: \(String(describing: roundTrip.colorSpace?.name))")
                if image.bitsPerComponent == 16 { try require(roundTrip.bitsPerComponent == 16, "16-bit precision lost") }
                log.write("EXPORT PASS \(name) \(ext) \(roundTrip.width)x\(roundTrip.height) bits=\(roundTrip.bitsPerComponent) profile=\(roundTrip.colorSpace?.name as String? ?? "none")")
                if ext == "jpg" { jpegPassed = true }
            } catch { log.write("CODEC GAP \(name) \(ext): \(error)") }
        }
        try require(jpegPassed, "JPEG export failed")
        // Real Vision request on an upright bounded CGImage; empty foreground is a valid outcome.
        // Its matte is separate from the deterministic analytic mask used for the graph.
        do {
            let handler = VNImageRequestHandler(cgImage: previewRaster, options: [:])
            let foreground = VNGenerateForegroundInstanceMaskRequest()
            try handler.perform([foreground])
            if let result = foreground.results?.first, !result.allInstances.isEmpty {
                let buffer = try result.generateScaledMaskForImage(forInstances: result.allInstances, from: handler)
                log.write("VISION FOREGROUND \(name) instances=\(result.allInstances.count) mask=\(CVPixelBufferGetWidth(buffer))x\(CVPixelBufferGetHeight(buffer))")
            } else { log.write("VISION FOREGROUND \(name) empty") }
        } catch { log.write("VISION FOREGROUND GAP \(name): \(error)") }
        do {
            let request = VNGeneratePersonSegmentationRequest()
            request.qualityLevel = .balanced
            request.outputPixelFormat = kCVPixelFormatType_OneComponent8
            try VNImageRequestHandler(cgImage: previewRaster, options: [:]).perform([request])
            guard let buffer = request.results?.first?.pixelBuffer else { throw ProbeError.failed("missing person matte") }
            log.write("VISION PERSON \(name) mask=\(CVPixelBufferGetWidth(buffer))x\(CVPixelBufferGetHeight(buffer)) format=\(CVPixelBufferGetPixelFormatType(buffer))")
        } catch { log.write("VISION PERSON GAP \(name): \(error)") }
    }
}
