#!/bin/bash
# Research only: compile the job scheduler model for Mac, device and simulator, run it on the Mac.
set -euo pipefail
cd "$(dirname "$0")/../.."
out=${1:?Usage: build.sh OUTPUT_DIRECTORY}
mkdir -p "$out"; out=$(cd "$out" && pwd)
src=(Prototypes/MobileJobs/Jobs.swift Prototypes/MobileJobs/main.swift)
for platform in macosx iphoneos iphonesimulator; do
    case "$platform" in
        macosx) target=arm64-apple-macosx26.0 ;;
        iphoneos) target=arm64-apple-ios26.0 ;;
        iphonesimulator) target=arm64-apple-ios26.0-simulator ;;
    esac
    xcrun --sdk "$platform" swiftc -swift-version 6 -warnings-as-errors -target "$target" \
        -sdk "$(xcrun --sdk "$platform" --show-sdk-path)" -o "$out/MobileJobs-$platform" "${src[@]}"
    echo "BUILD $platform ok"
done
"$out/MobileJobs-macosx"
