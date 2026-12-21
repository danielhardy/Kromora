#!/bin/bash
# Creates and deletes only its own simulator. No user library/account is accessed.
set -euo pipefail
cd "$(dirname "$0")/../.."
out=${1:?Usage: run.sh NEW_OUTPUT_DIRECTORY [APPROVED_RAW ...]}
shift
mkdir -p "$out"
out=$(cd "$out" && pwd)
project=Prototypes/MobileImport/MobileImport.xcodeproj
derived="$out/DerivedData"
bundle=com.kromora.research.mobileimport
if [[ -e "$derived" || -e "$out/Results.xcresult" ]]; then
    echo "Choose a new output directory" >&2
    exit 1
fi
xcodebuild -project "$project" -scheme MobileImport -sdk iphonesimulator \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath "$derived" \
    -parallel-testing-enabled NO build-for-testing -quiet
fixtures="$derived/Build/Products/Debug-iphonesimulator/MobileImport.app/Fixtures"
mkdir "$fixtures"
index=0
for fixture in "$@"; do
    index=$((index + 1))
    cp "$fixture" "$fixtures/raw-$index.${fixture##*.}"
done
sim=$(xcrun simctl create KromoraImportProbe com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro com.apple.CoreSimulator.SimRuntime.iOS-26-0)
cleanup() {
    local status=$?
    xcrun simctl shutdown "$sim" || status=1
    xcrun simctl delete "$sim" || status=1
    exit "$status"
}
trap cleanup EXIT
xcrun simctl boot "$sim"
xcrun simctl bootstatus "$sim" -b
status=0
xcodebuild -project "$project" -scheme MobileImport -sdk iphonesimulator \
    -destination "platform=iOS Simulator,id=$sim" -derivedDataPath "$derived" \
    -parallel-testing-enabled NO -resultBundlePath "$out/Results.xcresult" test-without-building || status=$?
container=$(xcrun simctl get_app_container "$sim" "$bundle" data)
for file in results.txt picker-results.txt files-results.txt; do
    if [[ -f "$container/Documents/$file" ]]; then
        cp "$container/Documents/$file" "$out/$file"
        cat "$out/$file"
    fi
done
exit "$status"
