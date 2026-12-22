#!/bin/bash
# Typechecks the whole KromoraKit module for the iOS device and simulator SDKs. Native Mac views,
# windows, menus, event surfaces and adapters (P1-11, KRMA-1308) and the Mac composition services
# (P1-05, KRMA-1309) are wrapped in `#if os(macOS)`, so the shared module must typecheck for iOS with no
# error at all. Any error fails the probe.
#
# Files that still import AppKit outside a macOS guard would hide every other diagnostic behind
# "no such module 'AppKit'", so the probe works on a scratch copy with that import removed from files
# that are not wholly guarded. The missing native types then show up as ordinary errors in those files.
# `Bundle.module` exists only under SwiftPM's generated resource accessor, which a bare `swiftc`
# typecheck does not have, so the scratch copy gets a one-line stand-in for it. The real accessor is
# exercised by the unsigned `xcodebuild -scheme KromoraKit` build (docs/operations/testing.md).
#
# Diagnostic only: this is a typecheck, not a build or a run. It does not replace `swift build` or
# `scripts/test-affected.sh`. It takes a few minutes per SDK.
set -uo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
cp -R "$root/Sources/KromoraKit/." "$scratch/"

files=()
while IFS= read -r file; do
    files+=("$file")
    if ! head -1 "$scratch/$file" | grep -q '^#if os(macOS)$'; then
        sed -i '' '/^import AppKit$/d' "$scratch/$file"
    fi
done < <(cd "$scratch" && find . -name '*.swift' | sed 's#^\./##' | sort)

printf 'import Foundation\nextension Bundle { static var module: Bundle { .main } }\n' \
    >"$scratch/SwiftPMResourceAccessorStandIn.swift"
files+=("SwiftPMResourceAccessorStandIn.swift")

probe_status=0
for entry in "iphoneos arm64-apple-ios26.0" "iphonesimulator arm64-apple-ios26.0-simulator"; do
    read -r sdk target <<<"$entry"
    log="$(mktemp)"
    compiler_status=0
    (cd "$scratch" && xcrun --sdk "$sdk" swiftc -swift-version 6 -typecheck -continue-building-after-errors \
        -target "$target" -sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" "${files[@]}") >"$log" 2>&1 || compiler_status=$?
    errors="$(sed 's/\x1b\[[0-9;]*m//g' "$log" | grep -E '^[^ |`]+\.swift:[0-9]+:[0-9]+: error' | sort -u || true)"
    count="$(printf '%s\n' "$errors" | grep -c . || true)"

    echo "== $sdk ($target): $count errors"
    if [ "$compiler_status" -ne 0 ] || [ "$count" -ne 0 ]; then
        echo "FAIL: the shared module must typecheck for iOS with no error:"
        if [ "$count" -ne 0 ]; then
            printf '%s\n' "$errors" | while IFS= read -r line; do echo "  ${line:0:240}"; done
        else
            echo "  Compiler exited with status $compiler_status without a source diagnostic:"
            tail -n 20 "$log"
        fi
        probe_status=1
    else
        echo "PASS: the shared module typechecks for $sdk"
    fi
    rm -f "$log"
done
exit $probe_status
