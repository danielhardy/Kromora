#!/bin/bash
# Typechecks the whole KromoraKit module for the iOS device and simulator SDKs to prove the Mac
# presentation and input boundary (P1-11, KRMA-1308). Native Mac views, windows, menus, event surfaces
# and adapters are wrapped in `#if os(macOS)`, so the only errors left must come from the composition
# files listed in scripts/ios-presentation-probe/residual.txt, which P1-05 (KRMA-1309) owns. An error
# in any other file fails the probe.
#
# Files that still import AppKit outside a macOS guard would hide every other diagnostic behind
# "no such module 'AppKit'", so the probe works on a scratch copy with that import removed from files
# that are not wholly guarded. The missing native types then show up as ordinary errors in those files.
# `Bundle.module` exists only under SwiftPM, so Support/KromoraKitResourceBundle.swift is listed too.
#
# Diagnostic only: this is a typecheck, not a build or a run. It does not replace `swift build` or
# `scripts/test-affected.sh`. It takes a few minutes per SDK.
set -uo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
residual="$root/scripts/ios-presentation-probe/residual.txt"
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

probe_status=0
for entry in "iphoneos arm64-apple-ios26.0" "iphonesimulator arm64-apple-ios26.0-simulator"; do
    read -r sdk target <<<"$entry"
    log="$(mktemp)"
    (cd "$scratch" && xcrun --sdk "$sdk" swiftc -swift-version 6 -typecheck -continue-building-after-errors \
        -target "$target" -sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" "${files[@]}") >"$log" 2>&1
    errors="$(sed 's/\x1b\[[0-9;]*m//g' "$log" | grep -E '^[^ |`]+\.swift:[0-9]+:[0-9]+: error' | sort -u || true)"
    failing="$(printf '%s\n' "$errors" | cut -d: -f1 | sort -u | grep . || true)"
    unexpected="$(printf '%s\n' "$failing" | grep -Fvx -f "$residual" | grep . || true)"

    echo "== $sdk ($target): $(printf '%s\n' "$errors" | grep -c . || true) errors in $(printf '%s\n' "$failing" | grep -c . || true) files"
    if [ -n "$unexpected" ]; then
        echo "FAIL: errors outside the P1-05 composition residual:"
        printf '%s\n' "$errors" | while IFS= read -r line; do
            file="${line%%:*}"
            if printf '%s\n' "$unexpected" | grep -Fxq "$file"; then echo "  ${line:0:240}"; fi
        done
        probe_status=1
    else
        echo "PASS: Mac presentation and input are isolated; remaining errors are the P1-05 composition residual"
    fi
    echo "Residual files with errors (P1-05):"
    printf '%s\n' "$failing" | sed 's/^/  /'
    rm -f "$log"
done
exit $probe_status
