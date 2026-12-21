// Compare matching outputs from two probe runs. Normalize to the same tagged Display P3 RGB
// raster, then compare aligned channels in 8-bit code values. Keep original dimensions/profile
// in the report; resizing is a perceptual sampling aid and must not hide geometry mismatch.
import CoreGraphics
import CoreImage
import Foundation
import ImageIO

let args = CommandLine.arguments
guard args.count == 3 else {
    fatalError("usage: swift compare.swift MAC_RESULTS SIMULATOR_RESULTS")
}
let left = URL(fileURLWithPath: args[1]), right = URL(fileURLWithPath: args[2])
let space = CGColorSpace(name: CGColorSpace.displayP3)!
let context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!])

func load(_ file: URL) -> CGImage? {
    guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(source, 0, nil)
}

func sample(_ image: CGImage, width: Int, height: Int) -> [UInt8] {
    let source = CIImage(cgImage: image)
    let scaled = source.transformed(by: CGAffineTransform(scaleX: CGFloat(width) / source.extent.width,
                                                          y: CGFloat(height) / source.extent.height))
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    context.render(scaled, toBitmap: &bytes, rowBytes: width * 4,
                   bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .RGBA8, colorSpace: space)
    return bytes
}

func compare(_ a: CGImage, _ b: CGImage) -> String {
    let dimensionsMatch = a.width == b.width && a.height == b.height
    guard dimensionsMatch else { return "DIMENSION MISMATCH \(a.width)x\(a.height) vs \(b.width)x\(b.height)" }
    let factor = min(1, 256.0 / Double(max(a.width, a.height)))
    let width = max(1, Int(Double(a.width) * factor)), height = max(1, Int(Double(a.height) * factor))
    let aa = sample(a, width: width, height: height), bb = sample(b, width: width, height: height)
    var rgb = [Int](), alpha = 0
    for index in aa.indices {
        let error = abs(Int(aa[index]) - Int(bb[index]))
        if index % 4 == 3 { alpha = max(alpha, error) } else { rgb.append(error) }
    }
    rgb.sort()
    let mean = Double(rgb.reduce(0, +)) / Double(rgb.count)
    let p95 = rgb[Int(Double(rgb.count - 1) * 0.95)]
    let p99 = rgb[Int(Double(rgb.count - 1) * 0.99)]
    let above32 = rgb.filter { $0 > 32 }.count
    return "\(a.width)x\(a.height) profiles=\(a.colorSpace?.name as String? ?? "none")/\(b.colorSpace?.name as String? ?? "none") bits=\(a.bitsPerComponent)/\(b.bitsPerComponent) RGB mean=\(String(format: "%.3f", mean)) p95=\(p95) p99=\(p99) >32=\(above32)/\(rgb.count) max=\(rgb.last!) alphaMax=\(alpha)"
}

let leftNames = try FileManager.default.contentsOfDirectory(atPath: left.path)
let rightNames = try FileManager.default.contentsOfDirectory(atPath: right.path)
let names = Set(leftNames + rightNames).filter {
    $0.contains("-decoded.") || $0.contains("-preview.") || $0.contains("-full.") || $0.contains("-metal.")
}.sorted()
for name in names {
    guard let a = load(left.appendingPathComponent(name)), let b = load(right.appendingPathComponent(name)) else {
        print("MISSING \(name)")
        continue
    }
    print("\(name) \(compare(a, b))")
}
// Validate GPU presentation orientation/quantization against the same run's CI preview.
for directory in [left, right] {
    for name in try FileManager.default.contentsOfDirectory(atPath: directory.path).filter({ $0.hasSuffix("-metal.png") }).sorted() {
        let preview = name.replacingOccurrences(of: "-metal.png", with: "-preview.png")
        guard let a = load(directory.appendingPathComponent(preview)), let b = load(directory.appendingPathComponent(name)) else { continue }
        print("QUAD \(directory == left ? "Mac" : "Simulator") \(name) \(compare(a, b))")
    }
}
