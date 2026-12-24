import XCTest

@testable import KromoraKit

final class RenderCapabilityContractTests: XCTestCase {
    func testRasterDoesNotRequireAnImageIODestination() {
        XCTAssertNoThrow(try RenderCapabilityContract.validateOutput(.raster, destinations: []))
    }

    func testRegisteredEncoderIsAdmitted() {
        let output = RenderOutput.encoded(format: .png, quality: 1)
        XCTAssertNoThrow(
            try RenderCapabilityContract.validateOutput(
                output, destinations: [ExportFormat.png.utType.identifier]
            ))
    }

    func testEveryOfferedExportFormatIsAdmittedByTheRunningPlatform() {
        for format in ExportFormat.allCases {
            XCTAssertNoThrow(
                try RenderCapabilityContract.validateOutput(
                    .encoded(format: format, quality: 0.9)),
                "\(format.rawValue)")
        }
    }

    func testMissingEncoderFailsExplicitlyWithoutChangingRequestValues() throws {
        let document = EditDocument(adjustments: [.exposure(ev: 1.25)])
        let output = RenderOutput.encoded(format: .heif, quality: 0.9)
        let original = document

        XCTAssertThrowsError(try RenderCapabilityContract.validateOutput(output, destinations: []))
        { error in
            XCTAssertEqual(error as? RenderCapabilityError, .unsupportedOutputFormat(.heif))
            XCTAssertTrue(
                error.localizedDescription.contains("Your edits and original are unchanged"))
        }
        XCTAssertEqual(document, original)
    }
}
