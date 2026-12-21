#!/bin/bash
# Research only: compile-check the CloudKit sync API surface that the sync proposal depends on,
# for the iOS 26 device and macOS 26 SDKs, in Swift 6 mode with warnings as errors. No container,
# entitlement, account or network is involved. A negative control must fail, which shows that the
# gate can detect an API mismatch rather than passing vacuously.
set -euo pipefail
cd "$(dirname "$0")/../.."
out=${1:?Usage: build.sh OUTPUT_DIRECTORY}
mkdir -p "$out"; out=$(cd "$out" && pwd)
src=Prototypes/MobileCloudKitProbe/CloudKitSyncProbe.swift
for platform in iphoneos macosx; do
    case "$platform" in
        iphoneos) target=arm64-apple-ios26.0 ;;
        macosx) target=arm64-apple-macosx26.0 ;;
    esac
    xcrun --sdk "$platform" swiftc -c -swift-version 6 -warnings-as-errors -target "$target" \
        -sdk "$(xcrun --sdk "$platform" --show-sdk-path)" -o "$out/CloudKitSyncProbe-$platform.o" "$src"
    echo "COMPILE $platform ok"
done

# Negative control: a misspelled scope case must be rejected by the same command.
negative="$out/NegativeControl.swift"
sed 's/\.allExcluding(/.allExcludingMissing(/' "$src" > "$negative"
if xcrun --sdk iphoneos swiftc -typecheck -swift-version 6 -warnings-as-errors -target arm64-apple-ios26.0 \
    -sdk "$(xcrun --sdk iphoneos --show-sdk-path)" "$negative" > "$out/negative-control.log" 2>&1; then
    echo "NEGATIVE CONTROL FAILED: a broken probe compiled" >&2
    exit 1
fi
echo "NEGATIVE CONTROL rejected as expected: $(grep -c 'error:' "$out/negative-control.log") error(s)"
