#!/bin/bash
# Build isolated probe with current SDKs and the production iOS 26 deployment floor.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
cd "$root"
out=${1:?Usage: build.sh OUTPUT_DIRECTORY [APPROVED_RAW_OR_STILL ...]}
shift
mkdir -p "$out"
out=$(cd "$out" && pwd)
resources=Sources/KromoraKit/KromoraResources
models=Sources/KromoraKit/Models
prototype=Prototypes/MobileRender
sources=("$prototype/Main.swift" "$prototype/Probe.swift"
    "$models/RAWDevelopSettings.swift" "$models/RenderScale.swift" "$models/WorkingSpace.swift"
    "$models/CompletedFrameTexture.swift" "$models/ExportRasterizer.swift" "$models/RenderEngine+RevisionLedger.swift")
for platform in iphoneos iphonesimulator macosx; do
    case "$platform" in
        iphoneos) target=arm64-apple-ios26.0; minimum=-mios-version-min=26.0; app="$out/device/MobileRender.app" ;;
        iphonesimulator) target=arm64-apple-ios26.0-simulator; minimum=-mios-simulator-version-min=26.0; app="$out/simulator/MobileRender.app" ;;
        macosx) target=arm64-apple-macosx26.0; minimum=-mmacosx-version-min=26.0; app="$out/mac" ;;
    esac
    mkdir -p "$app/Fixtures"
    xcrun --sdk "$platform" metal -fcikernel "$minimum" "$resources/KromoraCIKernels.ci.metal" -o "$app/ci.metallib"
    xcrun --sdk "$platform" metal "$minimum" "$resources/PreviewSurface.metal" "$resources/MaskDiscovery.metal" -o "$app/presentation.metallib"
    xcrun --sdk "$platform" swiftc -swift-version 6 -warnings-as-errors -target "$target" \
        -sdk "$(xcrun --sdk "$platform" --show-sdk-path)" -o "$app/MobileRender" "${sources[@]}"
    for fixture in Tests/KromoraKitTests/Resources/PhotoIntelligence/ai-clear-backlit-portrait.jpg "$@"; do
        cp "$fixture" "$app/Fixtures/"
    done
    if [[ "$platform" != macosx ]]; then
        cp "$prototype/Info.plist" "$app/"
    fi
done
