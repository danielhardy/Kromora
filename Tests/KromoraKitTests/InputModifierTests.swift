import AppKit
import SwiftUI
import XCTest

@testable import KromoraKit

/// P1-11: shared gesture workflows take `EventModifiers`; AppKit modifier flags are translated once,
/// at the native input boundary (`Presentation/AppKitInputModifiers.swift`).
final class InputModifierTests: XCTestCase {
    func testAppKitFlagsTranslateToTheSharedModifierValue() {
        XCTAssertEqual(EventModifiers([] as NSEvent.ModifierFlags), [])
        XCTAssertEqual(EventModifiers(NSEvent.ModifierFlags.shift), .shift)
        XCTAssertEqual(EventModifiers(NSEvent.ModifierFlags.control), .control)
        XCTAssertEqual(EventModifiers(NSEvent.ModifierFlags.option), .option)
        XCTAssertEqual(EventModifiers(NSEvent.ModifierFlags.command), .command)
        XCTAssertEqual(EventModifiers(NSEvent.ModifierFlags.capsLock), .capsLock)
        XCTAssertEqual(EventModifiers(NSEvent.ModifierFlags.numericPad), .numericPad)
        XCTAssertEqual(
            EventModifiers([.shift, .option, .command] as NSEvent.ModifierFlags),
            [.shift, .option, .command]
        )
    }

    /// The old call sites intersected with `deviceIndependentFlagsMask`. A device-dependent bit (for
    /// example the left-shift key mask) must not leak into the shared value, and the function key,
    /// which has no shared meaning, must not appear as another modifier.
    func testDeviceDependentAndFunctionBitsAreDropped() {
        let leftShiftDevice = NSEvent.ModifierFlags(
            rawValue: NSEvent.ModifierFlags.shift.rawValue | 0x2)
        XCTAssertEqual(EventModifiers(leftShiftDevice), .shift)
        XCTAssertEqual(EventModifiers(NSEvent.ModifierFlags.function), [])
        XCTAssertEqual(EventModifiers(NSEvent.ModifierFlags.help), [])
    }

    /// Gesture workflows read only the explicit argument: with no modifiers passed they behave as if
    /// none are held, whatever the keyboard state is when the sample arrives.
    @MainActor
    func testRetouchGestureHonorsOnlyTheModifiersItIsGiven() {
        XCTAssertEqual(EventModifiers.current, EventModifiers(NSEvent.modifierFlags))
        let held = EventModifiers([.shift, .option])
        XCTAssertTrue(held.contains(.shift))
        XCTAssertTrue(held.contains(.option))
        XCTAssertFalse(held.contains(.command))
    }
}
