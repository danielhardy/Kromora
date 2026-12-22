import Foundation
import XCTest

final class IOSPresentationProbeTests: XCTestCase {
    func testCompilerFailureWithoutSourceDiagnosticFailsProbe() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("kromora-ios-probe-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let scripts = root.appendingPathComponent("scripts", isDirectory: true)
        let sources = root.appendingPathComponent("Sources/KromoraKit", isDirectory: true)
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        for directory in [scripts, sources, bin] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = scripts.appendingPathComponent("ios-presentation-probe.sh")
        try FileManager.default.copyItem(
            at: packageRoot.appendingPathComponent("scripts/ios-presentation-probe.sh"), to: script)
        try "struct Stub {}\n".write(
            to: sources.appendingPathComponent("Stub.swift"), atomically: true, encoding: .utf8)
        let xcrun = bin.appendingPathComponent("xcrun")
        try """
            #!/bin/sh
            case "$*" in
              *--show-sdk-path*) echo /tmp; exit 0 ;;
              *swiftc*) echo 'simulated compiler failure' >&2; exit 42 ;;
            esac
            exit 42
            """.write(to: xcrun, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: xcrun.path)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path]
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "\(bin.path):\(environment["PATH"] ?? "/usr/bin:/bin")"
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertNotEqual(process.terminationStatus, 0, text)
        XCTAssertTrue(text.contains("Compiler exited with status 42"), text)
        XCTAssertTrue(text.contains("simulated compiler failure"), text)
        XCTAssertFalse(text.contains("PASS:"), text)
    }
}
