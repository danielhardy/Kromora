#!/bin/zsh
# Portable foundation integration gate (KRMA-1313 / P1-08): the one local entry point that runs
# the landed portable foundation end to end — Mac development/production verification plus the
# unsigned mobile gate from scripts/ci-mobile.sh — and records a single evidence directory.
# Phase 2 and later gates reuse this script instead of re-deriving the command sequence.
#
#   scripts/ci-foundation.sh mac      Mac gates only
#   scripts/ci-foundation.sh mobile   mobile gate only (delegates to `ci-mobile.sh all`)
#   scripts/ci-foundation.sh all      mac, then mobile
#
# This script only orchestrates the existing entry points; it duplicates none of their logic:
#   mac     scripts/check-swift-format.sh (changed Swift files)
#           scripts/ci-tests.sh warning-gate        (zero-warning build of sources + tests,
#                                                    which covers `swift build`)
#           scripts/ci-tests.sh warning-gate-selftest
#           scripts/ci-tests.sh verify              (disjoint fast/serial/optional lane audit)
#           scripts/ci-tests.sh fast                (deterministic/model/fake-engine lane)
#           scripts/ci-tests.sh serial              (render/UI lane; includes the standing
#                                                    IdentityRegressionGateTests identity gate)
#           scripts/app-store-build.sh verify       (Release production build via Xcode;
#                                                    also verifies the Xcode app bundle)
#           scripts/verify-app-icon.sh and scripts/verify-app-signature.sh on that bundle
#   mobile  scripts/ci-mobile.sh all (generic unsigned Release device/simulator builds,
#           bundle/settings/dependency verification, portable plan lane audit, portable
#           default-plan tests and the shell smoke on iPhone + iPad destinations)
#
# Artifacts: KROMORA_FOUNDATION_RUN_DIR, by default a fresh
# artifacts/foundation-gate/<short-sha>-<utc> directory. It must be fresh (or already owned by
# this script via its marker) and holds environment.txt, one log per Mac step, steps.jsonl and
# verification.json beside them. The mobile evidence itself lives in
# artifacts/mobile-ci/<run>-mobile/ (scripts/ci-mobile.sh fixes that prefix).
# Destinations and timeouts for the mobile half pass through unchanged:
# KROMORA_PHONE_SIM_ID / KROMORA_PAD_SIM_ID, KROMORA_PHONE_MODEL / KROMORA_PAD_MODEL,
# KROMORA_MOBILE_RUNTIME_ID and the KROMORA_MOBILE_*_TIMEOUT wall clocks.
#
# Exit codes: 0 the requested gate passed; 1 a required step failed (the first failing step
# stops the gate); 2 usage; 3 the mobile half reported an incomplete gate. An incomplete gate
# is not a pass. No step retries.
set -uo pipefail

project_root="${0:A:h:h}"
cd "$project_root"

command_name="${1:-}"
case "$command_name" in
    mac|mobile|all) ;;
    *) print -u2 "usage: $0 {mac|mobile|all}"; exit 2 ;;
esac

# --- Run directory ---------------------------------------------------------------------------
if [[ -n "${KROMORA_FOUNDATION_RUN_DIR:-}" ]]; then
    run_dir="$KROMORA_FOUNDATION_RUN_DIR"
    [[ "$run_dir" == /* ]] || run_dir="$project_root/$run_dir"
else
    run_dir="$project_root/artifacts/foundation-gate/$(git rev-parse --short HEAD)-$(date -u +%Y%m%dT%H%M%SZ)"
    attempt=1
    while [[ -e "$run_dir" ]]; do
        attempt=$((attempt + 1))
        run_dir="$project_root/artifacts/foundation-gate/$(git rev-parse --short HEAD)-$(date -u +%Y%m%dT%H%M%SZ)-$attempt"
    done
fi
case "$run_dir" in
    "$project_root"/artifacts/foundation-gate/*) ;;
    *) print -u2 "run directory must be below artifacts/foundation-gate/: $run_dir"; exit 2 ;;
esac
if [[ -e "$run_dir" && ! -f "$run_dir/.ci-foundation-owned" && -n "$(ls -A "$run_dir" 2>/dev/null)" ]]; then
    print -u2 "run directory already holds another run's artifacts; choose a fresh KROMORA_FOUNDATION_RUN_DIR: $run_dir"
    exit 2
fi
mkdir -p "$run_dir"
: > "$run_dir/.ci-foundation-owned"
print "$command_name"
print "run_dir=${run_dir#$project_root/}"

mobile_run_dir="$project_root/artifacts/mobile-ci/${run_dir:t}-mobile"

relpath() {
    case "$1" in
        "$project_root"/*) print "${1#$project_root/}" ;;
        *) print "$1" ;;
    esac
}

# --- Recording -------------------------------------------------------------------------------
record_step() {
    local name="$1" step_status="$2" log="$3" step_exit="$4"
    print -r -- "{\"step\":\"$name\",\"status\":\"$step_status\",\"log\":\"$(relpath "$log")\",\"exitCode\":$step_exit}" >> "$run_dir/steps.jsonl"
}

finalize_verification() {
    local final_status="$1"
    KROMORA_GATE_STATUS="$final_status" KROMORA_GATE_COMMAND="$command_name" python3 - "$run_dir" "$project_root" "$mobile_run_dir" <<'PY'
import json, os, pathlib, subprocess, sys
run = pathlib.Path(sys.argv[1]); root = pathlib.Path(sys.argv[2]); mobile = pathlib.Path(sys.argv[3])
steps = []
steps_path = run / "steps.jsonl"
if steps_path.is_file():
    for line in steps_path.read_text().splitlines():
        if line.strip():
            steps.append(json.loads(line))
try:
    revision = subprocess.run(["git", "rev-parse", "HEAD"], cwd=root, capture_output=True, text=True, check=True).stdout.strip()
except Exception:
    revision = None
def rel(path):
    try:
        return str(path.relative_to(root))
    except ValueError:
        return path.name
doc = {
    "status": os.environ.get("KROMORA_GATE_STATUS", "failed"),
    "command": os.environ.get("KROMORA_GATE_COMMAND", ""),
    "revision": revision,
    "mobileRunDir": rel(mobile),
    "mobileVerification": rel(mobile / "verification.json"),
    "steps": steps,
}
tmp = run / "verification.json.tmp"
tmp.write_text(json.dumps(doc, indent=2) + "\n")
tmp.replace(run / "verification.json")
PY
}

cleanup_and_exit() {
    local exit_status=$?
    trap - EXIT
    if (( exit_status == 0 )); then
        finalize_verification passed || true
    elif (( exit_status == 3 )); then
        finalize_verification incomplete || true
    else
        finalize_verification failed || true
    fi
    exit "$exit_status"
}
trap cleanup_and_exit EXIT

write_environment() {
    {
        print "date_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        print "command=$command_name"
        print "revision=$(git rev-parse HEAD)"
        print "host=$(hostname)"
        print "uname=$(uname -a)"
        sw_vers | sed 's/^/sw_vers: /'
        xcodebuild -version | sed 's/^/xcodebuild: /'
        swift --version | sed 's/^/swift: /'
        print "mobile_run_dir=$(relpath "$mobile_run_dir")"
        print "requested_runtime=${KROMORA_MOBILE_RUNTIME_ID:-}"
    } > "$run_dir/environment.txt"
    cat "$run_dir/environment.txt"
}

# Run one Mac step, streaming to stdout and its log. Returns the step's own exit status
# (pipestatus[1] in zsh); the caller stops the gate on the first failure and records it.
run_step() {
    local name="$1" log="$run_dir/$1.log"
    shift
    print "=== $name: $* ==="
    local step_status=0
    "$@" 2>&1 | tee "$log" || step_status=$pipestatus[1]
    if (( step_status == 0 )); then
        record_step "$name" passed "$log" 0
    else
        record_step "$name" failed "$log" "$step_status"
        print -u2 "foundation gate step $name failed (exit $step_status); see $(relpath "$log")"
        return "$step_status"
    fi
}

app_bundle=".build/xcode/Build/Products/Release/Kromora.app"

do_mac() {
    run_step swift-format scripts/check-swift-format.sh || return $?
    run_step warning-gate scripts/ci-tests.sh warning-gate || return $?
    run_step warning-gate-selftest scripts/ci-tests.sh warning-gate-selftest || return $?
    run_step lane-audit scripts/ci-tests.sh verify || return $?
    run_step test-fast scripts/ci-tests.sh fast || return $?
    run_step test-serial scripts/ci-tests.sh serial || return $?
    run_step app-store-verify scripts/app-store-build.sh verify || return $?
    run_step verify-icon scripts/verify-app-icon.sh "$app_bundle" || return $?
    run_step verify-signature scripts/verify-app-signature.sh "$app_bundle" || return $?
    run_step diff-check git diff --check || return $?
}

do_mobile() {
    local log="$run_dir/mobile-all.log" step_status=0
    print "=== mobile-all: KROMORA_MOBILE_RUN_DIR=$(relpath "$mobile_run_dir") scripts/ci-mobile.sh all ==="
    KROMORA_MOBILE_RUN_DIR="$mobile_run_dir" scripts/ci-mobile.sh all 2>&1 | tee "$log" || step_status=$pipestatus[1]
    if (( step_status == 0 )); then
        record_step mobile-all passed "$log" 0
    elif (( step_status == 3 )); then
        record_step mobile-all incomplete "$log" 3
        return 3
    else
        record_step mobile-all failed "$log" "$step_status"
        return "$step_status"
    fi
}

write_environment
final_rc=0
case "$command_name" in
    mac) do_mac || final_rc=$? ;;
    mobile) do_mobile || final_rc=$? ;;
    all) { do_mac && do_mobile; } || final_rc=$? ;;
esac
exit "$final_rc"
