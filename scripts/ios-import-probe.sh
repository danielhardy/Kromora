#!/bin/bash
# Typechecks KromoraKit's non-AppKit sources with the fake-service probe for the iOS device and
# simulator SDKs (P1-04, KRMA-1306). Fails when an error lands in the shared import closure
# (scripts/ios-import-probe/closure.txt) or in the fake-service probe itself. Errors in other
# non-AppKit files are listed for visibility; they belong to later P1 tickets (views, composition).
#
# Diagnostic only: this is a typecheck, not a build or a run. It does not replace `swift build` or
# `scripts/test-affected.sh`.
set -uo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
src="$root/Sources/KromoraKit"
probe="$root/scripts/ios-import-probe/FakeImportServices.swift"
closure="$root/scripts/ios-import-probe/closure.txt"

files=()
while IFS= read -r file; do
    grep -q '^import AppKit' "$src/$file" || files+=("$file")
done < <(cd "$src" && find . -name '*.swift' | sed 's#^\./##' | sort)

# Not "status": that name is read-only under zsh, and the repo's other scripts run under zsh.
probe_status=0
for entry in "iphoneos arm64-apple-ios26.0" "iphonesimulator arm64-apple-ios26.0-simulator"; do
    read -r sdk target <<<"$entry"
    log="$(mktemp)"
    (cd "$src" && xcrun --sdk "$sdk" swiftc -swift-version 6 -typecheck -continue-building-after-errors \
        -target "$target" -sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" "${files[@]}" "$probe") >"$log" 2>&1
    errors="$(sed 's/\x1b\[[0-9;]*m//g' "$log" | grep -E '^[^ |`]+\.swift:[0-9]+:[0-9]+: error' | sort -u)"
    failing="$(printf '%s\n' "$errors" | cut -d: -f1 | sort -u | grep -v '^$' || true)"
    # One pipeline keeps the two gated sources on separate lines: concatenating the
    # command substitutions directly glues the probe path onto the last closure entry
    # whenever the probe file itself fails, corrupting both keys.
    gated="$(
        {
            printf '%s\n' "$failing" | grep -Fx -f "$closure" || true
            printf '%s\n' "$failing" | grep -Fx "$probe" || true
        } | grep -v '^$'
    )"
    later="$(printf '%s\n' "$failing" | grep -Fvx -f "$closure" | grep -Fvx "$probe" | grep -v '^$' || true)"

    echo "== $sdk ($target): $(printf '%s\n' "$errors" | grep -c . || true) errors in $(printf '%s\n' "$failing" | grep -c . || true) files"
    if [ -n "$gated" ]; then
        echo "FAIL: errors in the shared import closure or the fake-service probe:"
        # The gated list travels through a file: awk's -v assignment rejects raw newlines, which
        # crash the FAIL branch whenever more than one gated file fails.
        gated_list="$(mktemp)"
        printf '%s\n' "$gated" > "$gated_list"
        printf '%s\n' "$errors" | awk -F: -v gated_file="$gated_list" '
            BEGIN {
                while ((getline gated_line < gated_file) > 0) {
                    if (gated_line != "") hit[gated_line] = 1
                }
                close(gated_file)
            }
            ($1 in hit) { print "  " substr($0, 1, 240) }'
        rm -f "$gated_list"
        probe_status=1
    else
        echo "PASS: shared import closure and fake-service probe typecheck clean"
    fi
    echo "Outside the closure (later P1 tickets), files with errors:"
    printf '%s\n' "$later" | sed 's/^/  /'
    rm -f "$log"
done
exit $probe_status
