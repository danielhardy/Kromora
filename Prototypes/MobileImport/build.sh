#!/bin/bash
# Standalone research app. Optional arguments are locally approved RAW fixtures.
set -euo pipefail
cd "$(dirname "$0")/../.."
out=${1:?Usage: build.sh OUTPUT_DIRECTORY [APPROVED_RAW ...]}
shift
mkdir -p "$out"
out=$(cd "$out" && pwd)
prototype=Prototypes/MobileImport
for platform in iphoneos iphonesimulator; do
    case "$platform" in
        iphoneos) target=arm64-apple-ios26.0; app="$out/device/MobileImport.app" ;;
        iphonesimulator) target=arm64-apple-ios26.0-simulator; app="$out/simulator/MobileImport.app" ;;
    esac
    mkdir -p "$app/Fixtures"
    xcrun --sdk "$platform" swiftc -swift-version 6 -warnings-as-errors -target "$target" \
        -sdk "$(xcrun --sdk "$platform" --show-sdk-path)" -o "$app/MobileImport" "$prototype/App/"*.swift
    cp "$prototype/Info.plist" "$app/"
    plutil -insert UIDeviceFamily -json '[1,2]' "$app/Info.plist"
    index=0
    for fixture in "$@"; do
        index=$((index + 1))
        cp "$fixture" "$app/Fixtures/raw-$index.${fixture##*.}"
    done
done
