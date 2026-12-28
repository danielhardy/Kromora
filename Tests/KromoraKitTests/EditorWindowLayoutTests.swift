import SwiftUI
import XCTest
@testable import KromoraKit

final class EditorWindowLayoutTests: XCTestCase {
    func testWindowArrangements() {
        let cases: [(CGSize, EditorWindowLayout.Arrangement)] = [
            (CGSize(width: 390, height: 844), .stacked),
            (CGSize(width: 844, height: 390), .sideBySideShort),
            (CGSize(width: 834, height: 1194), .stacked),
            (CGSize(width: 1194, height: 834), .sideBySide),
            (CGSize(width: 1032, height: 1376), .stacked),
            (CGSize(width: 1376, height: 1032), .sideBySide),
            (CGSize(width: 500, height: 800), .stacked),
            (CGSize(width: 800, height: 650), .sideBySideShort),
            (CGSize(width: 900, height: 600), .sideBySide),
            (CGSize(width: 899, height: 600), .sideBySideShort),
            (CGSize(width: 900, height: 599), .sideBySideShort),
            (CGSize(width: 600, height: 600), .stacked),
        ]
        for (size, expected) in cases {
            XCTAssertEqual(EditorWindowLayout(size: size).arrangement, expected, "\(size)")
        }
    }

    func testOnlyTallWindowsRaiseTheStackedControlsLimit() {
        func limit(_ width: CGFloat, _ height: CGFloat) -> CGFloat {
            EditorWindowLayout(size: CGSize(width: width, height: height))
                .stackedControlsHeightLimit
        }
        XCTAssertEqual(limit(402, 874), 250, "iPhone")
        XCTAssertEqual(limit(440, 956), 250, "Large iPhone")
        XCTAssertEqual(limit(834, 1194), 360, "11-inch iPad")
        XCTAssertEqual(limit(1032, 1376), 360, "13-inch iPad")
    }
}

@MainActor
final class EditorValueListTests: XCTestCase {
    func testSelectionFallsBackToFirstAvailableValue() {
        typealias List = EditorValueList<EmptyView, EmptyView>
        XCTAssertEqual(List.selectedID(in: ["exposure", "contrast"], selection: "contrast"), "contrast")
        XCTAssertEqual(List.selectedID(in: ["exposure", "contrast"], selection: "missing"), "exposure")
        XCTAssertNil(List.selectedID(in: [], selection: "missing"))
    }
}
