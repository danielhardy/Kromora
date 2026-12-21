import CoreImage
import XCTest
@testable import KromoraKit

/// P1-09 (KRMA-1304): each build destination names exactly one compiled Core Image library, and every
/// checked-in destination artifact is bundled, declares the expected kernel functions, and
/// instantiates each kernel in its declared class. The Mac host can read the iOS artifacts' kernel
/// tables (the libraries are format-compatible for inspection and instantiation), so symbol coverage
/// for all three destinations is checked here without a simulator or device. Running a kernel on a
/// real iOS GPU remains release qualification (P3-01, B5-02).
final class CIKernelDestinationTests: XCTestCase {
    func testEachDestinationNamesItsOwnDistinctArtifact() {
        XCTAssertEqual(CIKernelDestination.macosx.libraryResourceName, "KromoraCIKernels.ci")
        XCTAssertEqual(CIKernelDestination.iphoneos.libraryResourceName, "KromoraCIKernels-iphoneos.ci")
        XCTAssertEqual(
            CIKernelDestination.iphonesimulator.libraryResourceName, "KromoraCIKernels-iphonesimulator.ci"
        )
        let names = CIKernelDestination.allCases.map(\.libraryResourceName)
        XCTAssertEqual(Set(names).count, names.count, "two destinations share a library name")
    }

    func testRunningDestinationIsTheMacOSArtifactOnThisHost() {
        #if os(macOS)
        XCTAssertEqual(CIKernelDestination.current, .macosx)
        XCTAssertTrue(CIKernelLibrary.isAvailable, "the macOS artifact must load on the macOS destination")
        #endif
    }

    func testEveryDestinationArtifactIsBundledAndDeclaresTheExpectedKernels() throws {
        for destination in CIKernelDestination.allCases {
            let data = try bundledLibrary(for: destination)
            let declared = Set(CIKernel.kernelNames(fromMetalLibraryData: data))
            let missing = Set(CIKernelLibrary.expectedKernelNames).subtracting(declared)
            XCTAssertEqual(
                missing, [],
                "\(destination.libraryResourceName).metallib is missing kernel functions; run scripts/build-metal-libraries.sh"
            )
        }
    }

    func testEveryDestinationArtifactInstantiatesEachKernelInItsDeclaredClass() throws {
        for destination in CIKernelDestination.allCases {
            let data = try bundledLibrary(for: destination)
            for name in CIKernelLibrary.expectedKernelNames {
                if CIKernelLibrary.colorKernelNames.contains(name) {
                    XCTAssertNoThrow(
                        try CIColorKernel(functionName: name, fromMetalLibraryData: data),
                        "\(destination.libraryResourceName): color kernel \(name) does not instantiate"
                    )
                } else {
                    XCTAssertNoThrow(
                        try CIKernel(functionName: name, fromMetalLibraryData: data),
                        "\(destination.libraryResourceName): kernel \(name) does not instantiate"
                    )
                }
            }
        }
    }

    private func bundledLibrary(for destination: CIKernelDestination) throws -> Data {
        try XCTUnwrap(
            KromoraKitResourceBundle.data(forResource: destination.libraryResourceName, withExtension: "metallib"),
            "\(destination.libraryResourceName).metallib is missing from the bundle; run scripts/build-metal-libraries.sh"
        )
    }
}
