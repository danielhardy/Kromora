#!/bin/bash
# Research only: compile the exact transaction implementation with an experimental mobile lease.
set -euo pipefail
cd "$(dirname "$0")/../.."
out=${1:?Usage: build.sh OUTPUT_DIRECTORY}
mkdir -p "$out"
out=$(cd "$out" && pwd)
models=Sources/KromoraKit/Models
prototype=Prototypes/MobileDurability
python3 - "$models" "$prototype" "$out" <<'PY'
from pathlib import Path
import sys
models, prototype, out = map(Path, sys.argv[1:])
source = (models / "PortablePackageTransaction.swift").read_text()
start = source.index("struct PortablePackageLeaseInfo:")
end = source.index("struct PortablePackageTransactionFile:")
lease_info_end = source.index("enum PortablePackageLeaseError:", start)
(out / "MacLeaseInfo.swift").write_text(
    "import Foundation\nimport Darwin\n" + source[start:lease_info_end]
)
# Replace only the platform-dependent lease types, retaining the fault injector,
# transaction, journal, rollback, checksum and durability implementation.
(out / "Transaction.swift").write_text(
    source[:start] + (prototype / "Lease.swift").read_text() + "\n" + source[end:]
)
manifest = (models / "PortableLibraryPackage.swift").read_text()
end = manifest.index("/// Numeric capture settings")
(out / "Manifest.swift").write_text(manifest[:end] + """
struct PortableLibraryPackage {
    let rootURL: URL
    let manifest: PortablePackageManifest
}
""")
PY
xcrun --sdk macosx swiftc -swift-version 6 -warnings-as-errors -target arm64-apple-macosx26.0 \
    -sdk "$(xcrun --sdk macosx --show-sdk-path)" -o "$out/MacFixture" \
    "$out/Manifest.swift" "$out/MacLeaseInfo.swift" "$models/PackageJSONCoder.swift" "$prototype/MacFixture.swift"
"$out/MacFixture" "$out/MacManifest.json" "$out/MacLock.json"
for platform in iphoneos iphonesimulator; do
    case "$platform" in
        iphoneos) target=arm64-apple-ios26.0; app="$out/device/MobileDurability.app" ;;
        iphonesimulator) target=arm64-apple-ios26.0-simulator; app="$out/simulator/MobileDurability.app" ;;
    esac
    mkdir -p "$app"
    xcrun --sdk "$platform" swiftc -swift-version 6 -warnings-as-errors -target "$target" \
        -sdk "$(xcrun --sdk "$platform" --show-sdk-path)" -module-name MobileDurability \
        -o "$app/MobileDurability" "$out/Transaction.swift" "$out/Manifest.swift" \
        "$models/PackagePath.swift" "$models/PackageJSONCoder.swift" "$models/HexEncoding.swift" \
        "$models/PortablePackageImportMeasurement.swift" "$prototype/Main.swift"
    cp "$prototype/Info.plist" "$out/MacManifest.json" "$out/MacLock.json" "$app/"
done
