#!/bin/zsh
# Run only the XCTest suites that cover what you changed. This is the inner-loop command; the
# full `scripts/ci-tests.sh fast|serial` lanes normally run in CI, not at every local handoff.
#
# How suites are chosen (no hand-kept table):
#   1. Changed test files contribute their own XCTestCase classes.
#   2. A changed Sources/KromoraKit/**/Foo.swift contributes test files named Foo*Tests.swift
#      (name match). If none match, it falls back to test files that mention a type declared in
#      Foo.swift: all of them when few, otherwise the ones that mention those types most. Foo+Bar.swift
#      also falls back to FooTests.swift. --wide always adds every mention match.
#   3. A source file that no test mentions still runs the core suites, and says so.
#   Benchmark and performance suites are never selected; they are opt-in.
#
# `swift test --filter` runs serially, so real-engine and AppKit suites are safe to include.
#
# --mobile adds the iPhone simulator to the inner loop, in proportion to the change, after the host
# run passes: the selected suites that are in the portable bundle (not on the KromoraPortableTests
# exclusion list in Kromora.xcodeproj, not skipped by Config/KromoraPortableTests.xctestplan) run
# through `scripts/ci-mobile.sh affected` on the phone in a persistent incremental build; the plan
# audit is added when the plans, the project or the set of test files changed; the UI smoke and the
# Mac <-> simulator transfer are added when the iOS platform files, the mobile app or UI-test folders
# or the project changed. Anything else is left to the hosted mobile job. Add --pad for the iPad.

set -euo pipefail

project_root="${0:A:h}/.."
cd "$project_root"

tests_dir="Tests/KromoraKitTests"
mention_cap=8
core_suites=(AppViewModelTests)
base_ref="HEAD"
wide=0
list_only=0
want_mobile=0
mobile_pad=0
typeset -a explicit_suites

usage() {
    print -u2 "Usage: $0 [--base <ref>] [--wide] [--list] [--mobile [--pad]] [SuiteName[/testMethod] ...]"
    print -u2 "  --base <ref>  diff against <ref> instead of HEAD (e.g. main)"
    print -u2 "  --wide        also include suites that merely mention a changed type"
    print -u2 "  --list        print the selected filter and exit without running"
    print -u2 "  --mobile      after the host run, run the portable suites (and the audit/smoke when the"
    print -u2 "                change warrants them) on the iPhone simulator via scripts/ci-mobile.sh affected"
    print -u2 "  --pad         with --mobile, also run on the iPad simulator"
    print -u2 "  Names given explicitly bypass change detection."
}

while (( $# )); do
    case "$1" in
        --base) base_ref="${2:?--base needs a ref}"; shift 2 ;;
        --wide) wide=1; shift ;;
        --list) list_only=1; shift ;;
        --mobile) want_mobile=1; shift ;;
        --pad) mobile_pad=1; shift ;;
        -h|--help) usage; exit 0 ;;
        -*) usage; exit 2 ;;
        *) explicit_suites+=("$1"); shift ;;
    esac
done

# XCTestCase subclasses declared in a test file.
suites_in_file() {
    grep -hoE '^[[:space:]]*(@MainActor[[:space:]]+)?(final[[:space:]]+)?class[[:space:]]+[A-Za-z0-9_]+[[:space:]]*:[[:space:]]*(XCTestCase|TempDirectoryTestCase)' "$1" \
        | sed -E 's/.*class[[:space:]]+([A-Za-z0-9_]+).*/\1/' || true
}

is_selectable_test_file() {
    [[ "$1" == $tests_dir/*.swift && "$1" != *Benchmark* && "$1" != *Performance* ]]
}

is_selectable_suite() {
    [[ "$1" != TempDirectoryTestCase && "$1" != *Benchmark* && "$1" != *Performance* ]]
}

add_suites_in_file() {
    local suite
    for suite in "${(@f)$(suites_in_file "$1")}"; do
        is_selectable_suite "$suite" && selected+=("$suite")
    done
}

typeset -aU selected
typeset -a notes

if (( mobile_pad && ! want_mobile )); then
    print -u2 "--pad only applies with --mobile"
    exit 2
fi

# Paths whose changes can matter to the mobile gate beyond the Swift sources and tests.
typeset -a diff_paths
diff_paths=(Sources Tests)
(( want_mobile )) && diff_paths+=(Config Kromora.xcodeproj KromoraMobile KromoraMobileUITests scripts/ci-tests.sh scripts/ci-mobile.sh)

if (( ${#explicit_suites} )); then
    selected=("${explicit_suites[@]}")
else
    typeset -a changed
    changed=("${(@f)$( { git diff --name-only "$base_ref" -- "${diff_paths[@]}"; git ls-files -o --exclude-standard -- "${diff_paths[@]}"; } | sort -u )}")
    changed=(${changed:#})

    if (( ${#changed} == 0 )); then
        print "No changes under ${(j:, :)diff_paths} relative to $base_ref; nothing to run."
        exit 0
    fi

    for file in "${changed[@]}"; do
        [[ -f "$file" ]] || continue
        if [[ "$file" == $tests_dir/*.swift ]]; then
            is_selectable_test_file "$file" && add_suites_in_file "$file"
            continue
        fi
        [[ "$file" == Sources/KromoraKit/*.swift ]] || continue

        stem="${file:t:r}"
        typeset -a name_matches
        name_matches=($tests_dir/${stem}*Tests.swift(N))
        name_matches=(${name_matches:#})
        for match in "${name_matches[@]}"; do
            is_selectable_test_file "$match" && add_suites_in_file "$match"
        done

        # Foo+Bar.swift extends Foo, so FooTests covers it; mentions of its own types still count.
        typeset -a base_matches
        base_matches=()
        if (( ${#name_matches} == 0 )) && [[ "$stem" == *+* && -f "$tests_dir/${stem%%+*}Tests.swift" ]]; then
            base_matches=("$tests_dir/${stem%%+*}Tests.swift")
            add_suites_in_file "${base_matches[1]}"
        fi

        if (( wide || ${#name_matches} == 0 )); then
            typeset -a types mentions
            types=("${(@f)$(grep -hoE '^[[:space:]]*((public|internal|private|fileprivate|final)[[:space:]]+)*(struct|class|enum|actor|protocol)[[:space:]]+[A-Z][A-Za-z0-9_]+' "$file" \
                | sed -E 's/.*(struct|class|enum|actor|protocol)[[:space:]]+//' | sort -u || true)}")
            types=(${types:#})
            mentions=()
            for type_name in "${types[@]}" "$stem"; do
                mentions+=("${(@f)$(grep -rlw --include='*.swift' -- "$type_name" $tests_dir 2>/dev/null || true)}")
            done
            mentions=(${(u)mentions:#})
            typeset -a usable
            usable=()
            for match in "${mentions[@]}"; do
                is_selectable_test_file "$match" && [[ -n "$(suites_in_file "$match")" ]] && usable+=("$match")
            done
            if (( ${#usable} == 0 && ${#name_matches} == 0 && ${#base_matches} == 0 )); then
                selected+=("${core_suites[@]}")
                notes+=("$file: NO test mentions it; running only the core suites (${(j:, :)core_suites}). Add a focused test or document what covers it")
            elif (( wide || ${#usable} <= mention_cap )); then
                for match in "${usable[@]}"; do add_suites_in_file "$match"; done
                (( ${#name_matches} == 0 )) && notes+=("$file: no ${stem}*Tests.swift; used ${#usable} suite file(s) that mention it")
            else
                # Rank by outermost types only: nested names such as Phase match unrelated tests.
                typeset -a ranked outer
                outer=("${(@f)$(awk 'match($0, /^ *((public|internal|private|fileprivate|final) +)*(struct|class|enum|actor|protocol) +[A-Z][A-Za-z0-9_]+/) {
                    line = substr($0, RSTART, RLENGTH); indent = match(line, /[^ ]/); sub(/.* /, "", line)
                    if (best == "" || indent < best) { best = indent; names = "" }
                    if (indent == best) names = names line "\n" }
                    END { printf "%s", names }' "$file")}")
                outer=(${outer:#} "$stem")
                ranked=("${(@f)$(for match in "${usable[@]}"; do
                    print -r -- "$(grep -owE "(${(j:|:)outer})" "$match" | wc -l | tr -d ' ') $match"
                done | grep -v '^0 ' | sort -k1,1nr -k2 | head -n "$mention_cap" | cut -d' ' -f2-)}")
                ranked=(${ranked:#})
                for match in "${ranked[@]}"; do add_suites_in_file "$match"; done
                (( ${#ranked} < 3 )) && selected+=("${core_suites[@]}")
                notes+=("$file: no ${stem}*Tests.swift; running the top ${#ranked} of ${#usable} suite files that mention it most (--wide for all)")
            fi
        fi
    done
fi

selected=(${selected:#})

# Keep optional test cases out of automatic selections. Whole optional suites are removed from the
# filter; method-level opt-ins use SwiftPM's --skip so their containing deterministic suite remains
# useful. Explicit suite or method arguments are an intentional opt-in and bypass these exclusions.
optional_line="$(grep -E '^optional_filter=' scripts/ci-tests.sh || true)"
optional_filter=""
if [[ -n "$optional_line" ]]; then
    optional_filter="${optional_line#*=}"
    optional_filter="${optional_filter[2,-2]}"
fi
typeset -a kept
skip_filter=""
if (( ! ${#explicit_suites} )); then
    for suite in "${selected[@]}"; do
        if [[ "$suite" != */* ]] && print -r -- "$optional_filter" | grep -qE "(^|[(|])${suite}([|)]|$)"; then
            notes+=("$suite is an optional-lane suite; skipped")
        else
            kept+=("$suite")
        fi
    done
    selected=("${kept[@]}")
    skip_filter="$optional_filter"
fi

# --- Mobile planning ---------------------------------------------------------------------------
typeset -a mobile_suites mobile_args
mobile_audit=0
mobile_smoke=0
mobile_command=""
if (( want_mobile )); then
    # Test files left out of the portable bundle (the KromoraPortableTests exception set in the
    # project) and suites the default portable plan skips whole.
    typeset -a portable_excluded portable_skipped
    portable_excluded=("${(@f)$(awk '
        /PBXFileSystemSynchronizedBuildFileExceptionSet \*\/ = \{/ { blk = 1; n = 0; delete e }
        blk && /membershipExceptions = \(/ { inlist = 1; next }
        blk && inlist && /^[ \t]*\);/ { inlist = 0; next }
        blk && inlist { gsub(/^[ \t]+|,$/, ""); e[n++] = $0 }
        blk && /target = .*KromoraPortableTests/ { for (i = 0; i < n; i++) print e[i]; blk = 0 }
    ' Kromora.xcodeproj/project.pbxproj)}")
    portable_skipped=("${(@f)$(python3 -I -c '
import json
plan = json.load(open("Config/KromoraPortableTests.xctestplan"))
for entry in plan["testTargets"][0].get("skippedTests", []):
    if "/" not in entry:
        print(entry)
')}")
    if (( ${#portable_excluded} < 50 )); then
        print -u2 "--mobile: could not read the portable exclusion list from Kromora.xcodeproj; refusing to guess"
        exit 3
    fi
    for entry in "${selected[@]}"; do
        suite_name="${entry%%/*}"
        typeset -a declaring
        declaring=("${(@f)$(grep -lE "class[[:space:]]+${suite_name}[[:space:]]*:" $tests_dir/*.swift 2>/dev/null || true)}")
        declaring=(${declaring:#})
        if (( ${#declaring} == 0 )); then
            notes+=("mobile: no test file declares $suite_name; not sent to the simulator")
        elif (( ${portable_excluded[(Ie)${declaring[1]:t}]} )); then
            notes+=("mobile: $suite_name is host-only (${declaring[1]:t} is outside the portable bundle)")
        elif (( ${portable_skipped[(Ie)$suite_name]} )); then
            notes+=("mobile: $suite_name is skipped by the portable plan")
        else
            mobile_suites+=("$entry")
        fi
    done

    # What else the change warrants. Added or removed test files and plan/project edits can break
    # the plan audit; iOS platform files, the mobile app and UI-test folders and the project can
    # break the UI smoke and the transfer round trip.
    typeset -a structural touched
    structural=("${(@f)$( { git diff --name-status --no-renames "$base_ref" -- $tests_dir | awk '$1=="A"||$1=="D"{print $2}'; git ls-files -o --exclude-standard -- $tests_dir; } )}")
    structural=(${structural:#})
    touched=("${(@f)$( { git diff --name-only "$base_ref" -- "${diff_paths[@]}"; git ls-files -o --exclude-standard -- "${diff_paths[@]}"; } | sort -u )}")
    touched=(${touched:#})
    for file in "${touched[@]}"; do
        case "$file" in
            Config/*.xctestplan|Kromora.xcodeproj/*|scripts/ci-tests.sh|scripts/ci-mobile.sh) mobile_audit=1 ;;
        esac
        case "$file" in
            Sources/KromoraKit/Platform/iOS/*|Sources/KromoraKit/*+UIKit.swift|Sources/KromoraKit/*Mobile*|KromoraMobile/*|KromoraMobileUITests/*|Config/Mobile*|Kromora.xcodeproj/*|scripts/ci-mobile.sh) mobile_smoke=1 ;;
        esac
    done
    (( ${#structural} )) && mobile_audit=1

    mobile_args=(affected)
    (( mobile_audit )) && mobile_args+=(--audit)
    (( mobile_smoke )) && mobile_args+=(--smoke)
    (( mobile_pad )) && mobile_args+=(--pad)
    mobile_args+=("${mobile_suites[@]}")
    if (( ${#mobile_suites} == 0 && ! mobile_audit && ! mobile_smoke )); then
        notes+=("mobile: nothing in this change needs the simulator; the hosted mobile job covers the rest")
    else
        mobile_command="scripts/ci-mobile.sh ${(j: :)${(q-)mobile_args[@]}}"
    fi
fi

for note in "${notes[@]}"; do print -u2 "note: $note"; done

if (( ${#selected} == 0 )) && [[ -z "$mobile_command" ]]; then
    print -u2 "No covering suites found. Pass suite names explicitly, e.g. $0 CropTests"
    exit 3
fi

if (( ${#selected} )); then
    filter="(${(j:|:)selected})"
    run_command="swift test --filter '$filter'"
    [[ -n "$skip_filter" ]] && run_command+=" --skip '$skip_filter'"
    print "Suites (${#selected}): ${(j:, :)selected}"
    print "Rerun: $run_command"
fi
[[ -n "$mobile_command" ]] && print "Mobile: $mobile_command"
(( list_only )) && exit 0

host_rc=0
if (( ${#selected} )); then
    if [[ -n "$skip_filter" ]]; then
        swift test --filter "$filter" --skip "$skip_filter" || host_rc=$?
    else
        swift test --filter "$filter" || host_rc=$?
    fi
fi
if (( host_rc != 0 )); then
    [[ -n "$mobile_command" ]] && print -u2 "Host run failed; skipping the mobile run until it passes."
    exit "$host_rc"
fi
if [[ -n "$mobile_command" ]]; then
    exec scripts/ci-mobile.sh "${mobile_args[@]}"
fi
