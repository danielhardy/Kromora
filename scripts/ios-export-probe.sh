#!/bin/bash
# Typechecks KromoraKit's non-AppKit sources with the fake export delivery for the iOS device and
# simulator SDKs (P1-10, KRMA-1307). Fails when an error lands in the shared export closure
# (scripts/ios-export-probe/closure.txt) or in the fake-delivery probe itself. Errors in other
# non-AppKit files are listed for visibility; they belong to later P1 tickets.
#
# Diagnostic only: this is a typecheck, not a build or a run. It does not replace `swift build` or
# `scripts/test-affected.sh`.
set -uo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
src="$root/Sources/KromoraKit"
probe="$root/scripts/ios-export-probe/FakeExportDelivery.swift"
closure="$root/scripts/ios-export-probe/closure.txt"

files=()
while IFS= read -r file; do
    grep -q '^import AppKit' "$src/$file" || files+=("$file")
done < <(cd "$src" && find . -name '*.swift' | sed 's#^\./##' | sort)

# A closure file that imports AppKit is dropped from the typecheck set above, so it would pass
# silently. Refuse it outright, and refuse a manifest entry that names no file.
while IFS= read -r file; do
    [ -n "$file" ] || continue
    if [ ! -f "$src/$file" ]; then
        echo "FAIL: closure entry does not exist: $file"
        exit 1
    fi
    if grep -q '^import AppKit' "$src/$file"; then
        echo "FAIL: closure file imports AppKit and would be skipped by the probe: $file"
        exit 1
    fi
done < "$closure"

probe_status=0
for entry in "iphoneos arm64-apple-ios26.0" "iphonesimulator arm64-apple-ios26.0-simulator"; do
    read -r sdk target <<<"$entry"
    log="$(mktemp)"
    (cd "$src" && xcrun --sdk "$sdk" swiftc -swift-version 6 -typecheck -continue-building-after-errors \
        -target "$target" -sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" "${files[@]}" "$probe") >"$log" 2>&1
    errors="$(sed 's/\x1b\[[0-9;]*m//g' "$log" | grep -E '^[^ |`]+\.swift:[0-9]+:[0-9]+: error' | sort -u || true)"
    failing="$(printf '%s\n' "$errors" | cut -d: -f1 | sort -u | grep . || true)"
    gated="$(printf '%s\n' "$failing" | grep -Fx -f "$closure" || true)"
    gated="$(printf '%s\n%s\n' "$gated" "$(printf '%s\n' "$failing" | grep -Fx "$probe" || true)" | grep . || true)"

    echo "== $sdk ($target): $(printf '%s\n' "$errors" | grep -c . || true) errors in $(printf '%s\n' "$failing" | grep -c . || true) files"
    if [ -n "$gated" ]; then
        echo "FAIL: errors in the shared export closure or the fake-delivery probe:"
        printf '%s\n' "$errors" | while IFS= read -r line; do
            file="${line%%:*}"
            if printf '%s\n' "$gated" | grep -Fxq "$file"; then echo "  ${line:0:240}"; fi
        done
        probe_status=1
    else
        echo "PASS: shared export closure and fake-delivery probe typecheck clean"
    fi
    echo "Outside the closure (later P1 tickets), files with errors:"
    printf '%s\n' "$failing" | grep -Fvx -f "$closure" | grep -Fvx "$probe" | sed 's/^/  /' || true
    rm -f "$log"
done
exit $probe_status
