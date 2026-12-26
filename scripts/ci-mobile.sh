#!/bin/zsh
# Unsigned mobile CI entry point (KRMA-1312 / P1-12): generic iOS device and simulator builds,
# portable simulator tests, the native shell smoke, bundle/platform verification and the portable
# plan lane audit. This is the local equivalent of the hosted `mobile` job in
# .github/workflows/ci.yml; the Mac gates (scripts/ci-tests.sh, scripts/app-store-build.sh,
# scripts/test-affected.sh) are unchanged.
#
#   scripts/ci-mobile.sh build    Release generic builds, signing disabled, warnings as errors,
#                                 then verify each built bundle
#   scripts/ci-mobile.sh verify   re-verify built bundles, Swift 6/deployment settings, package
#                                 dependencies, and the host invariant suites
#   scripts/ci-mobile.sh audit    enumerate both portable plans; fail on stale skip entries or
#                                 serial/optional-lane tests enabled in the wrong plan
#   scripts/ci-mobile.sh test     portable default-plan tests on phone and iPad destinations
#                                 (audits first unless KROMORA_MOBILE_SKIP_AUDIT=1)
#   scripts/ci-mobile.sh smoke    KromoraMobileUITests (shell smoke and the import/cull/relaunch
#                                 workflow) plus the Mac <-> simulator transfer round trip, on
#                                 both destinations
#   scripts/ci-mobile.sh all      build, verify, audit, test, smoke in one run directory
#   scripts/ci-mobile.sh affected [--audit] [--smoke | --ui Class[/testMethod] ...] [--pad] Suite ...
#                                 inner loop (scripts/test-affected.sh --mobile calls it): the named
#                                 portable suites on the phone only, in a persistent incremental
#                                 build. --audit adds the plan audit, --smoke the UI smoke and transfer
#                                 round trip, --ui reruns named KromoraMobileUITests without transfer,
#                                 and --pad also runs requested tests on iPad. --ui and --smoke conflict.
#
# Builds: audit, test, smoke and the transfer stages share one build-for-testing per scheme
# (derived-<scheme> under the run directory, or KROMORA_MOBILE_DERIVED_DIR when set) and run with
# test-without-building, so one run compiles each bundle once rather than once per step. A reused
# build is only trusted while nothing under Sources/, Tests/, the app and UI-test folders, the
# project or Config/ is newer than it; otherwise the next step rebuilds incrementally.
#
# Form factors: the portable plan is device-form independent (hostless value, codec and model
# tests), so `test` runs it on KROMORA_MOBILE_PORTABLE_FORMS (default "phone"; hosted `main` pushes
# set "phone pad"). The smoke checks layout and rotation, so KROMORA_MOBILE_SMOKE_FORMS defaults to
# "phone pad".
#
# Artifacts: KROMORA_MOBILE_RUN_DIR, by default a fresh artifacts/mobile-ci/<short-sha>-<utc>
# directory. A provided directory must be fresh (or already owned by this script via its marker)
# so result bundles are never overwritten. Every command logs to the run directory, records a
# step in steps.jsonl, and leaves verification.json beside the logs and .xcresult bundles.
#
# Destinations: KROMORA_PHONE_SIM_ID / KROMORA_PAD_SIM_ID select existing simulators (validated,
# booted, never erased). Without them the script provisions disposable simulators named
# KromoraCI-<form>-<pid> from KROMORA_PHONE_MODEL / KROMORA_PAD_MODEL (defaults below) on
# KROMORA_MOBILE_RUNTIME_ID when set, otherwise the newest runtime >= 26.0 that offers both
# models; the chosen pair is recorded in environment.txt and verification.json. Only simulators
# this run created are deleted, at exit.
#
# Local housekeeping: one heavy job runs at a time (scripts/heavy-job-lock.sh; expiry is exit 3).
# Simulators left by a killed run are deleted once the pid in their name is gone. A run directory
# this script named itself loses its build products at exit and keeps logs, summaries and .xcresult
# bundles; a KROMORA_MOBILE_RUN_DIR directory is left whole. KROMORA_MOBILE_KEEP_BUILDS=1 keeps all.
#
# Exit codes: 0 passed; 1 a required build/test/check failed; 2 usage; 3 incomplete gate
# (missing or ineligible destination/runtime/model, wall-clock timeout, zero executed tests, or a
# missing result bundle). An incomplete gate is not a pass and is reported distinctly.
#
# Wall-clock limits (seconds, per xcodebuild invocation): KROMORA_MOBILE_BUILD_TIMEOUT (1800),
# KROMORA_MOBILE_TEST_TIMEOUT (2400), KROMORA_MOBILE_SMOKE_TIMEOUT (1200),
# KROMORA_MOBILE_AUDIT_TIMEOUT (1800). A simulator test can stall synchronously past the test
# plan's own timeouts (KRMA-1311), so the limit is enforced around xcodebuild itself and expiry
# is exit 3, never a silent retry.
set -euo pipefail

project_root="${0:A:h:h}"
cd "$project_root"

command_name="${1:-}"
case "$command_name" in
    build|verify|audit|test|smoke|all|affected) ;;
    *) print -u2 "usage: $0 {build|verify|audit|test|smoke|all|affected [--audit] [--smoke | --ui Class[/testMethod] ...] [--pad] Suite ...}"; exit 2 ;;
esac

# `affected` arguments.
affected_audit=0
affected_smoke=0
affected_pad=0
typeset -a affected_ui
affected_ui=()
typeset -a affected_suites
affected_suites=()
if [[ "$command_name" == affected ]]; then
    shift
    while (( $# )); do
        case "$1" in
            --audit) affected_audit=1 ;;
            --smoke) affected_smoke=1 ;;
            --pad) affected_pad=1 ;;
            --ui)
                shift
                if (( $# == 0 )) || [[ -z "$1" || "$1" == -* ]]; then
                    print -u2 -- "--ui needs a Class[/testMethod]"
                    exit 2
                fi
                affected_ui+=("$1")
                ;;
            -*) print -u2 "unknown affected option: $1"; exit 2 ;;
            *) affected_suites+=("$1") ;;
        esac
        shift
    done
    if (( affected_smoke && ${#affected_ui} )); then
        print -u2 -- "--ui cannot be combined with --smoke"
        exit 2
    fi
    if (( ${#affected_suites} == 0 && ! affected_audit && ! affected_smoke && ! ${#affected_ui} )); then
        print -u2 "affected needs at least one suite, --audit, --smoke or --ui"
        exit 2
    fi
fi

# Form factors each lane runs on (see the header). `affected` is phone-only unless --pad.
typeset -a portable_forms smoke_forms
portable_forms=(${=KROMORA_MOBILE_PORTABLE_FORMS:-phone})
smoke_forms=(${=KROMORA_MOBILE_SMOKE_FORMS:-phone pad})
if [[ "$command_name" == affected ]]; then
    portable_forms=(phone)
    smoke_forms=(phone)
    if (( affected_pad )); then portable_forms=(phone pad); smoke_forms=(phone pad); fi
fi
for form in "${portable_forms[@]}" "${smoke_forms[@]}"; do
    case "$form" in
        phone|pad) ;;
        *) print -u2 "form factors must be 'phone' or 'pad', not '$form'"; exit 2 ;;
    esac
done

phone_model="${KROMORA_PHONE_MODEL:-iPhone 17 Pro}"
pad_model="${KROMORA_PAD_MODEL:-iPad Pro 13-inch (M5)}"
build_timeout="${KROMORA_MOBILE_BUILD_TIMEOUT:-1800}"
test_timeout="${KROMORA_MOBILE_TEST_TIMEOUT:-2400}"
smoke_timeout="${KROMORA_MOBILE_SMOKE_TIMEOUT:-1200}"
audit_timeout="${KROMORA_MOBILE_AUDIT_TIMEOUT:-1800}"
boot_timeout=300

source scripts/heavy-job-lock.sh
if ! acquire_heavy_job_lock "ci-mobile $command_name"; then
    print -u2 "incomplete gate: could not get the heavy job lock; nothing ran"
    exit 3
fi

# --- Run directory ---------------------------------------------------------------------------
run_dir_is_default=0
if [[ -n "${KROMORA_MOBILE_RUN_DIR:-}" ]]; then
    run_dir="$KROMORA_MOBILE_RUN_DIR"
    [[ "$run_dir" == /* ]] || run_dir="$project_root/$run_dir"
else
    run_dir="$project_root/artifacts/mobile-ci/$(git rev-parse --short HEAD)-$(date -u +%Y%m%dT%H%M%SZ)"
    run_dir_is_default=1
    attempt=1
    while [[ -e "$run_dir" ]]; do
        attempt=$((attempt + 1))
        run_dir="$project_root/artifacts/mobile-ci/$(git rev-parse --short HEAD)-$(date -u +%Y%m%dT%H%M%SZ)-$attempt"
    done
fi
case "$run_dir" in
    "$project_root"/artifacts/mobile-ci/*) ;;
    *) print -u2 "run directory must be below artifacts/mobile-ci/: $run_dir"; exit 2 ;;
esac
if [[ -e "$run_dir" && ! -f "$run_dir/.ci-mobile-owned" && -n "$(ls -A "$run_dir" 2>/dev/null)" ]]; then
    print -u2 "run directory already holds another run's artifacts; choose a fresh KROMORA_MOBILE_RUN_DIR: $run_dir"
    exit 2
fi
mkdir -p "$run_dir"
: > "$run_dir/.ci-mobile-owned"

# Where build-for-testing products live. Gate runs keep them in the run directory so the evidence is
# a clean build of exactly that revision; `affected` keeps one incremental cache across runs.
if [[ -n "${KROMORA_MOBILE_DERIVED_DIR:-}" ]]; then
    derived_root="$KROMORA_MOBILE_DERIVED_DIR"
    [[ "$derived_root" == /* ]] || derived_root="$project_root/$derived_root"
elif [[ "$command_name" == affected ]]; then
    derived_root="$project_root/artifacts/mobile-ci/derived-cache"
else
    derived_root="$run_dir"
fi
case "$derived_root" in
    "$project_root"/artifacts/mobile-ci/*) ;;
    *) print -u2 "derived-data directory must be below artifacts/mobile-ci/: $derived_root"; exit 2 ;;
esac
mkdir -p "$derived_root"
print "$command_name"
print "run_dir=${run_dir#$project_root/}"

relpath() {
    [[ -n "$1" ]] || { print ""; return 0; }
    case "$1" in
        "$project_root"/*) print "${1#$project_root/}" ;;
        *) print "${1:t}" ;;
    esac
}

# --- Recording -------------------------------------------------------------------------------
typeset -a created_sims
created_sims=()
transfer_exchange=""
phone_sim_id=""
pad_sim_id=""

record_step() {
    local name="$1" step_status="$2" log="$3" result="$4" total="${5:-}" failed="${6:-}" skipped="${7:-}"
    local total_json="null" failed_json="null" skipped_json="null"
    [[ "$total" == <-> ]] && total_json="$total"
    [[ "$failed" == <-> ]] && failed_json="$failed"
    [[ "$skipped" == <-> ]] && skipped_json="$skipped"
    print -r -- "{\"step\":\"$name\",\"status\":\"$step_status\",\"log\":\"$(relpath "$log")\",\"resultBundle\":\"$(relpath "$result")\",\"total\":$total_json,\"failed\":$failed_json,\"skipped\":$skipped_json}" >> "$run_dir/steps.jsonl"
}

finalize_verification() {
    local final_status="$1"
    KROMORA_CI_STATUS="$final_status" KROMORA_CI_COMMAND="$command_name" python3 - "$run_dir" "$project_root" <<'PY'
import json, os, pathlib, subprocess, sys
run = pathlib.Path(sys.argv[1]); root = pathlib.Path(sys.argv[2])
steps = []
steps_path = run / "steps.jsonl"
if steps_path.is_file():
    for line in steps_path.read_text().splitlines():
        if line.strip():
            steps.append(json.loads(line))
sims = []
selected = run / "selected-simulators.txt"
if selected.is_file():
    for line in selected.read_text().splitlines():
        parts = line.split("\t")
        if len(parts) == 5:
            sims.append({"form": parts[0], "runtime": parts[1], "model": parts[2], "origin": parts[3], "destinationId": parts[4]})
try:
    revision = subprocess.run(["git", "rev-parse", "HEAD"], cwd=root, capture_output=True, text=True, check=True).stdout.strip()
except Exception:
    revision = None
doc = {"status": os.environ.get("KROMORA_CI_STATUS", "failed"), "command": os.environ.get("KROMORA_CI_COMMAND", ""), "revision": revision, "simulators": sims, "steps": steps}
tmp = run / "verification.json.tmp"
tmp.write_text(json.dumps(doc, indent=2) + "\n")
tmp.replace(run / "verification.json")
PY
}

cleanup_and_exit() {
    local exit_status=$?
    trap - EXIT
    if [[ -n "$transfer_exchange" && -d "$transfer_exchange" ]]; then
        rm -rf "$transfer_exchange"
    fi
    if (( ${#created_sims} )); then
        local sim_id
        for sim_id in "${created_sims[@]}"; do
            xcrun simctl shutdown "$sim_id" >/dev/null 2>&1 || true
            xcrun simctl delete "$sim_id" >/dev/null 2>&1 || true
            print "deleted disposable simulator $sim_id (created by this run)"
        done
    fi
    if (( run_dir_is_default )) && [[ "${KROMORA_MOBILE_KEEP_BUILDS:-}" != 1 ]]; then
        rm -rf "$run_dir"/derived-*(N) "$run_dir/device" "$run_dir/simulator"
    fi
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

# Deletes simulators whose creating run is gone (killed before its EXIT trap). The name carries the
# creator's pid; a live pid, even a recycled one, keeps the simulator.
delete_orphaned_simulators() {
    local line
    xcrun simctl list devices 2>/dev/null | grep -E 'KromoraCI-(phone|pad)-[0-9]+-[0-9]+ ' | while read -r line; do
        [[ "$line" =~ 'KromoraCI-(phone|pad)-([0-9]+)-[0-9]+ \(([0-9A-F-]{36})\)' ]] || continue
        local owner_pid="$match[2]" orphan_id="$match[3]"
        kill -0 "$owner_pid" 2>/dev/null && continue
        xcrun simctl shutdown "$orphan_id" >/dev/null 2>&1 || true
        xcrun simctl delete "$orphan_id" >/dev/null 2>&1 || true
        print "deleted orphaned simulator $orphan_id (creator pid $owner_pid is gone)"
    done || true
}

# --- Timed command runner --------------------------------------------------------------------
# Streams output to stdout and a log file, kills the whole process group on wall-clock expiry,
# and returns 124 then; otherwise the command's own exit status. No retry: a timeout is an
# incomplete gate (exit 3 at the call site), never a hidden rerun.
run_timed() {
    local timeout_seconds="$1" log_file="$2"
    shift 2
    python3 - "$timeout_seconds" "$log_file" "$@" <<'PY'
import os, signal, subprocess, sys, threading
timeout = float(sys.argv[1]); log_path = sys.argv[2]; cmd = sys.argv[3:]
timed_out = []
proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                        start_new_session=True, text=True, errors="replace", bufsize=1)
def kill_group():
    timed_out.append(True)
    try: os.killpg(proc.pid, signal.SIGTERM)
    except ProcessLookupError: pass
    def kill_hard():
        try: os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError: pass
    threading.Timer(15, kill_hard).start()
timer = threading.Timer(timeout, kill_group)
timer.start()
with open(log_path, "w", encoding="utf-8", errors="replace") as log:
    assert proc.stdout is not None
    for line in proc.stdout:
        log.write(line); sys.stdout.write(line); sys.stdout.flush()
status = proc.wait()
timer.cancel()
if timed_out:
    print(f"ci-mobile: wall-clock timeout after {timeout:.0f}s; killed: {' '.join(cmd)}", file=sys.stderr)
    sys.exit(124)
sys.exit(status)
PY
}

# Backstop for the Host warning gate (scripts/ci-tests.sh): SWIFT_TREAT_WARNINGS_AS_ERRORS=YES
# promotes ordinary warnings, but the compiler can downgrade others and still exit 0. Fail if a
# log carries a Swift source diagnostic.
scan_swift_warnings() {
    local log_file="$1" warnings
    warnings="$(python3 - "$log_file" <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8", errors="replace").read()
text = re.sub(r"\x1b\[[0-9;]*m", "", text)
hits = [l for l in text.splitlines() if re.match(r"^\S.*:\d+:\d+: warning:", l)]
print("\n".join(hits))
PY
)"
    if [[ -n "$warnings" ]]; then
        print -u2 "Swift warning gate failed for $log_file:"
        print -u2 "$warnings"
        return 1
    fi
}

# Run one xcodebuild step; maps its status onto 0 / 1 (failed) / 3 (incomplete).
run_xcodebuild() {
    local step="$1" timeout_seconds="$2" log_file="$3"
    shift 3
    local step_rc=0
    run_timed "$timeout_seconds" "$log_file" "$@" || step_rc=$?
    if (( step_rc == 124 )); then
        record_step "$step" incomplete "$log_file" ""
        print -u2 "incomplete gate: $step hit the ${timeout_seconds}s wall clock; see $log_file"
        return 3
    elif (( step_rc != 0 )); then
        record_step "$step" failed "$log_file" ""
        return 1
    fi
    if ! scan_swift_warnings "$log_file"; then
        record_step "$step" failed "$log_file" ""
        return 1
    fi
    return 0
}

# --- Environment record ----------------------------------------------------------------------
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
        print "phone_model=$phone_model"
        print "pad_model=$pad_model"
        print "requested_runtime=${KROMORA_MOBILE_RUNTIME_ID:-}"
    } > "$run_dir/environment.txt"
    xcrun simctl list runtimes > "$run_dir/runtimes.txt" 2>&1 || true
    xcrun simctl list -j devices available > "$run_dir/devices.json" 2>&1 || true
    xcrun simctl list -j devicetypes > "$run_dir/devicetypes.json" 2>&1 || true
    run_timed "$audit_timeout" "$run_dir/xcodebuild-list.txt" \
        xcodebuild -project Kromora.xcodeproj -list || true
    run_timed "$audit_timeout" "$run_dir/showdestinations-mobile.txt" \
        xcodebuild -project Kromora.xcodeproj -scheme KromoraMobile -showdestinations || true
    swift package dump-package > "$run_dir/package.json" 2>&1 || true
    cat "$run_dir/environment.txt"
}

# --- Simulator selection ---------------------------------------------------------------------
# sim_info <sim_id>: prints "<runtime_id>\t<name>\t<osVersion>" for an available device.
sim_info() {
    python3 - "$run_dir/devices.json" "$1" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
for runtime, devices in data.get("devices", {}).items():
    for device in devices:
        if device.get("udid") == sys.argv[2]:
            if device.get("isAvailable") is False or device.get("availabilityError"):
                print(f"device {sys.argv[2]} is not available: {device.get('availabilityError')}", file=sys.stderr); sys.exit(3)
            print(f"{runtime}\t{device.get('name','')}\t{device.get('osVersion','')}")
            sys.exit(0)
print(f"no available simulator with id {sys.argv[2]}", file=sys.stderr); sys.exit(3)
PY
}

# select_runtime: prints the runtime to provision on. A pinned KROMORA_MOBILE_RUNTIME_ID must
# offer both models; otherwise the newest runtime >= 26.0 offering both models wins.
select_runtime() {
    python3 - "$run_dir/devices.json" "$phone_model" "$pad_model" "${KROMORA_MOBILE_RUNTIME_ID:-}" <<'PY'
import re, sys
import json
data = json.load(open(sys.argv[1]))
phone, pad, pinned = sys.argv[2], sys.argv[3], sys.argv[4]
devices = data.get("devices", {})
def offers(runtime):
    names = {d.get("name") for d in devices.get(runtime, [])}
    return phone in names and pad in names
if pinned:
    if pinned in devices and offers(pinned):
        print(pinned); sys.exit(0)
    print(f"pinned runtime {pinned} is unavailable or does not offer both {phone!r} and {pad!r}", file=sys.stderr); sys.exit(3)
def version(runtime):
    # Xcode 27 simctl JSON carries no osVersion per device; the runtime identifier does
    # (com.apple.CoreSimulator.SimRuntime.iOS-26-5). Fall back to a device osVersion if present.
    m = re.search(r"iOS-(\d+)-(\d+)", runtime)
    if m: return (int(m.group(1)), int(m.group(2)))
    for d in devices.get(runtime, []):
        parts = (d.get("osVersion") or "").split(".")
        try: return tuple(int(p) for p in parts[:3])
        except ValueError: return (0,)
    return (0,)
candidates = [r for r in devices if version(r) >= (26, 0) and offers(r)]
if not candidates:
    print(f"no runtime >= 26.0 offers both {phone!r} and {pad!r}; see runtimes.txt/devices.json", file=sys.stderr); sys.exit(3)
print(max(candidates, key=version))
PY
}

devicetype_id() {
    python3 - "$run_dir/devicetypes.json" "$1" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
for entry in data.get("devicetypes", []):
    if entry.get("name") == sys.argv[2]:
        print(entry["identifier"]); sys.exit(0)
print(f"no device type named {sys.argv[2]!r}", file=sys.stderr); sys.exit(3)
PY
}

# ensure_destination <form> <scheme>: resolves (or provisions) the simulator for a form factor,
# validates it is an eligible Xcode destination for the scheme, boots it, and appends a row to
# selected-simulators.txt. Provided simulators are never deleted; created ones are (EXIT trap).
ensure_destination() {
    local form="$1" scheme="$2" model sim_id runtime origin reuse
    if [[ "$form" == phone ]]; then model="$phone_model"; sim_id="${KROMORA_PHONE_SIM_ID:-}"; reuse="$phone_sim_id"
    else model="$pad_model"; sim_id="${KROMORA_PAD_SIM_ID:-}"; reuse="$pad_sim_id"; fi

    if [[ -n "$reuse" ]]; then
        # Already provisioned and booted by an earlier step of this invocation: only the
        # destination eligibility for this scheme is checked again, below.
        sim_id="$reuse"
        origin=reused
    elif [[ -n "$sim_id" ]]; then
        origin=provided
        local info
        if ! info="$(sim_info "$sim_id")"; then
            print -u2 "incomplete gate: provided $form simulator $sim_id is not an available device"
            return 3
        fi
        runtime="${info%%$'\t'*}"
    else
        origin=created
        if ! runtime="$(select_runtime)"; then
            print -u2 "incomplete gate: cannot select a runtime for $form ($model)"
            return 3
        fi
        local type_id sim_name
        if ! type_id="$(devicetype_id "$model")"; then
            print -u2 "incomplete gate: no device type for $model"
            return 3
        fi
        sim_name="KromoraCI-$form-$$-$RANDOM"
        if ! sim_id="$(xcrun simctl create "$sim_name" "$type_id" "$runtime" 2>"$run_dir/create-$form.err")"; then
            print -u2 "incomplete gate: simctl create failed for $form; see create-$form.err"
            cat "$run_dir/create-$form.err" >&2 || true
            return 3
        fi
        sim_id="${sim_id##*$'\n'}"
        created_sims+=("$sim_id")
        print "created disposable $form simulator $sim_id ($model, $runtime)"
    fi

    # Queried fresh every time, never cached across simulators: a simulator created moments ago
    # (by the audit, then again by the test run) is eligible but absent from any earlier listing.
    local destinations_file="$run_dir/showdestinations-$scheme.txt"
    local destinations_status=0
    run_timed "$audit_timeout" "$destinations_file" \
        xcodebuild -project Kromora.xcodeproj -scheme "$scheme" -showdestinations \
        || destinations_status=$?
    if (( destinations_status != 0 )) || ! grep -q "$sim_id" "$destinations_file"; then
        print -u2 "incomplete gate: $sim_id is not an eligible destination for $scheme; see $(relpath "$destinations_file")"
        return 3
    fi

    [[ "$origin" == reused ]] && return 0
    local boot_log="$run_dir/boot-$form.log" boot_status=0
    run_timed "$boot_timeout" "$boot_log" xcrun simctl bootstatus "$sim_id" -b || boot_status=$?
    if (( boot_status != 0 )); then
        print -u2 "incomplete gate: simulator $sim_id did not finish booting; see boot-$form.log"
        return 3
    fi
    printf '%s\t%s\t%s\t%s\t%s\n' "$form" "$runtime" "$model" "$origin" "$sim_id" >> "$run_dir/selected-simulators.txt"
    if [[ "$form" == phone ]]; then phone_sim_id="$sim_id"; else pad_sim_id="$sim_id"; fi
}


# --- Generic unsigned builds -----------------------------------------------------------------
build_kind() {
    local kind="$1" destination
    if [[ "$kind" == device ]]; then destination='generic/platform=iOS'; else destination='generic/platform=iOS Simulator'; fi
    local derived="$run_dir/$kind" result="$run_dir/$kind.xcresult" log="$run_dir/build-$kind.log"
    local step_rc=0
    run_xcodebuild "build-$kind" "$build_timeout" "$log" \
        xcodebuild -project Kromora.xcodeproj -scheme KromoraMobile -configuration Release \
        -destination "$destination" -derivedDataPath "$derived" -resultBundlePath "$result" \
        CODE_SIGNING_ALLOWED=NO SWIFT_TREAT_WARNINGS_AS_ERRORS=YES build || step_rc=$?
    (( step_rc == 0 )) || return "$step_rc"
    [[ -d "$result" ]] || { print -u2 "incomplete gate: missing result bundle $result"; return 3; }

    xcodebuild -project Kromora.xcodeproj -scheme KromoraMobile -configuration Release \
        -destination "$destination" -derivedDataPath "$derived" \
        -showBuildSettings > "$run_dir/build-settings-$kind.txt" 2>&1 || { print -u2 "incomplete gate: -showBuildSettings failed for $kind"; return 3; }
    local target_build_dir full_product_name swift_version deployment_target
    swift_version="$(awk -F' = ' '$1 ~ /^[[:space:]]*SWIFT_VERSION$/ {print $2}' "$run_dir/build-settings-$kind.txt" | tail -1)"
    deployment_target="$(awk -F' = ' '$1 ~ /^[[:space:]]*IPHONEOS_DEPLOYMENT_TARGET$/ {print $2}' "$run_dir/build-settings-$kind.txt" | tail -1)"
    target_build_dir="$(awk -F' = ' '$1 ~ /^[[:space:]]*TARGET_BUILD_DIR$/ {print $2}' "$run_dir/build-settings-$kind.txt" | tail -1)"
    full_product_name="$(awk -F' = ' '$1 ~ /^[[:space:]]*FULL_PRODUCT_NAME$/ {print $2}' "$run_dir/build-settings-$kind.txt" | tail -1)"
    if [[ "$swift_version" != 6.0 || "$deployment_target" != 26.0 ]]; then
        print -u2 "build settings drift for $kind: SWIFT_VERSION=$swift_version IPHONEOS_DEPLOYMENT_TARGET=$deployment_target (want 6.0 / 26.0)"
        return 1
    fi
    local app_bundle="$target_build_dir/$full_product_name"
    [[ -d "$app_bundle" ]] || { print -u2 "incomplete gate: built product not found: $(relpath "$app_bundle")"; return 3; }
    local verify_log="$run_dir/verify-bundle-$kind.log"
    if ! scripts/verify-mobile-app.sh "$app_bundle" > "$verify_log" 2>&1; then
        cat "$verify_log" >&2
        record_step "verify-bundle-$kind" failed "$verify_log" "$result" || true
        return 1
    fi
    cat "$verify_log"
    record_step "build-$kind" passed "$log" "$result"
}

do_build() {
    write_environment
    build_kind device || return $?
    build_kind simulator || return $?
}

# --- Bundle / platform verification ----------------------------------------------------------
app_for_kind() {
    local kind="$1"
    if [[ -f "$run_dir/build-settings-$kind.txt" ]]; then
        local settings="$run_dir/build-settings-$kind.txt" target_build_dir full_product_name
        target_build_dir="$(awk -F' = ' '$1 ~ /^[[:space:]]*TARGET_BUILD_DIR$/ {print $2}' "$settings" | tail -1)"
        full_product_name="$(awk -F' = ' '$1 ~ /^[[:space:]]*FULL_PRODUCT_NAME$/ {print $2}' "$settings" | tail -1)"
        if [[ -n "$target_build_dir" && -n "$full_product_name" && -d "$target_build_dir/$full_product_name" ]]; then
            print "$target_build_dir/$full_product_name"
            return 0
        fi
    fi
    if [[ "$kind" == device ]]; then
        print "$run_dir/device/Build/Products/Release-iphoneos/Kromora.app"
    else
        print "$run_dir/simulator/Build/Products/Release-iphonesimulator/Kromora.app"
    fi
}

do_verify() {
    write_environment
    local kind app_bundle verify_log
    for kind in device simulator; do
        app_bundle="$(app_for_kind "$kind")"
        if [[ ! -d "$app_bundle" ]]; then
            print -u2 "incomplete gate: no built $kind bundle in this run directory; run build first"
            return 3
        fi
        verify_log="$run_dir/verify-bundle-$kind.log"
        if ! scripts/verify-mobile-app.sh "$app_bundle" > "$verify_log" 2>&1; then
            cat "$verify_log" >&2
            return 1
        fi
        cat "$verify_log"
        # Allowed platform dependencies: the executable's linked libraries, with no AppKit/Cocoa.
        otool -L "$app_bundle/Kromora" > "$run_dir/linked-$kind.txt" 2>&1 || { print -u2 "incomplete gate: otool failed for $kind bundle"; return 3; }
        if grep -qE 'AppKit\.framework|Cocoa\.framework' "$run_dir/linked-$kind.txt"; then
            print -u2 "the $kind executable links a Mac-only framework:"
            cat "$run_dir/linked-$kind.txt" >&2
            return 1
        fi
        record_step "verify-$kind" passed "$verify_log" ""
    done

    # Zero third-party dependencies: the package manifest must declare none.
    if ! python3 - "$run_dir/package.json" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
if doc.get("dependencies"):
    print(f"package dependencies must be empty, not {doc['dependencies']}", file=sys.stderr); sys.exit(1)
platforms = {(p.get("platformName"), p.get("version")) for p in doc.get("platforms", [])}
if ("ios", "26.0") not in platforms:
    print(f"package must declare ios 26.0, not {sorted(platforms)}", file=sys.stderr); sys.exit(1)
print("package: no dependencies, ios 26.0 declared")
PY
    then
        return 1
    fi

    # Resource/launcher/Swift 6 invariants live in the host suites (they read the source tree).
    local invariant_log="$run_dir/verify-invariants.log" invariant_status=0
    run_xcodebuild verify-invariants 1200 "$invariant_log" \
        swift test --filter 'MobileTestPartitionTests|XcodeProjectInvariantTests|PackageSettingsTests' || invariant_status=$?
    (( invariant_status == 0 )) || return "$invariant_status"
    record_step verify-invariants passed "$invariant_log" ""
}

# --- Portable plan lane audit ----------------------------------------------------------------
# Enumerates the full portable bundle inventory and the tests each plan enables, then compares
# both against scripts/ci-tests.sh's lane filters and the plans' skippedTests. This is the P1-12
# upkeep KRMA-1311 deferred: a new serial/optional suite, or a renamed test, must fail here
# instead of silently changing what the simulator lanes run.
do_audit() {
    write_environment
    ensure_destination phone KromoraPortableTests || return $?
    local derived step_rc=0
    ensure_built KromoraPortableTests "$phone_sim_id" || step_rc=$?
    (( step_rc == 0 )) || return "$step_rc"
    derived="$(derived_path KromoraPortableTests)"

    local plan inventory
    for plan in full KromoraPortableTests KromoraPortableRender; do
        inventory="$run_dir/inventory-$plan.json"
        local enum_log="$run_dir/enumerate-$plan.log" enum_status=0
        local -a enum_cmd=(xcodebuild -project Kromora.xcodeproj -scheme KromoraPortableTests
            -configuration Debug -destination "platform=iOS Simulator,id=$phone_sim_id"
            -derivedDataPath "$derived" test-without-building -enumerate-tests
            -test-enumeration-style flat -test-enumeration-format json
            -test-enumeration-output-path "$inventory")
        [[ "$plan" == full ]] || enum_cmd+=(-testPlan "$plan")
        run_timed 600 "$enum_log" "${enum_cmd[@]}" || enum_status=$?
        if (( enum_status != 0 )) || [[ ! -s "$inventory" ]]; then
            print -u2 "incomplete gate: test enumeration for plan $plan failed; see enumerate-$plan.log"
            return 3
        fi
    done

    local audit_status=0
    python3 - "$run_dir" "$project_root" <<'PY' || audit_status=$?
import json, pathlib, re, sys
run = pathlib.Path(sys.argv[1]); root = pathlib.Path(sys.argv[2])

def identifiers(path):
    """Enabled/disabled normalized Suite/method sets from an enumeration file."""
    doc = json.loads(path.read_text())
    enabled, disabled = set(), set()
    for value in doc.get("values", []):
        for key, target in (("enabledTests", enabled), ("disabledTests", disabled)):
            for entry in value.get(key, []):
                if not isinstance(entry, dict): continue
                ident = entry.get("identifier", "")
                if ident.startswith("KromoraPortableTests/"): ident = ident[len("KromoraPortableTests/"):]
                target.add(ident[:-2] if ident.endswith("()") else ident)
    return enabled, disabled

full_enabled, full_disabled = identifiers(run / "inventory-full.json")
full = full_enabled | full_disabled
if not full:
    print("incomplete gate: enumeration produced no tests", file=sys.stderr); sys.exit(3)

ci = (root / "scripts/ci-tests.sh").read_text()
def lane_filter(var):
    m = re.search(rf"^{var}='(.*)'$", ci, re.MULTILINE); return re.compile(m.group(1))
serial_re, optional_re = lane_filter("serial_filter"), lane_filter("optional_filter")

def swiftpm_id(ident): return "KromoraKitTests." + ident
def identifier(entry): return entry[:-2] if entry.endswith("()") else entry
def resolves(entry):
    entry = identifier(entry)
    if "/" in entry: return entry in full
    return any(i == entry or i.startswith(entry + "/") for i in full)
def covered_by(entry, skips):
    return any(entry == s or entry.startswith(s + "/") for s in skips)
def skipped(plan_name):
    plan = json.loads((root / f"Config/{plan_name}.xctestplan").read_text())
    return {identifier(e) for e in plan["testTargets"][0].get("skippedTests", [])}

problems = []
enabled = {}
for plan_name in ("KromoraPortableTests", "KromoraPortableRender"):
    skips = skipped(plan_name)
    for entry in sorted(skips):
        if not resolves(entry):
            problems.append(f"{plan_name} skips {entry}, which no longer exists in the bundle")
    plan_enabled, plan_disabled = identifiers(run / f"inventory-{plan_name}.json")
    if not plan_enabled:
        print(f"incomplete gate: plan {plan_name} enumerated no tests", file=sys.stderr); sys.exit(3)
    enabled[plan_name] = plan_enabled
    if plan_enabled | plan_disabled != full:
        problems.append(f"{plan_name} enumerates a different test universe than the full inventory")
    for ident in sorted(plan_disabled):
        if not covered_by(ident, skips):
            problems.append(f"{plan_name} disables {ident} with no skippedTests entry covering it")
    for entry in sorted(skips):
        if not any(covered_by(d, {entry}) for d in plan_disabled):
            problems.append(f"{plan_name} skippedTests entry {entry} disables nothing; it is stale or misnamed")
    for ident in sorted(plan_enabled):
        if optional_re.search(swiftpm_id(ident)):
            problems.append(f"{plan_name} enables optional-lane test {ident}")
    if plan_name == "KromoraPortableTests":
        for ident in sorted(plan_enabled):
            if serial_re.search(swiftpm_id(ident)):
                problems.append(f"KromoraPortableTests enables serial-lane test {ident}; it belongs in KromoraPortableRender or a recorded method skip")

render_skips = skipped("KromoraPortableRender")
default_skips = skipped("KromoraPortableTests")
for entry in sorted(render_skips):
    if not covered_by(entry, default_skips):
        problems.append(f"KromoraPortableRender skips {entry} but the default plan does not cover it")

for suite in ("EditDocumentTests", "EditDocumentIdentityTests", "PackagePathTests", "RAWDevelopSettingsTests", "LibraryShellStateTests"):
    if not any(i == suite or i.startswith(suite + "/") for i in enabled["KromoraPortableTests"]):
        problems.append(f"default plan no longer runs roadmap common suite {suite}")

if problems:
    print("portable plan lane audit failed:", file=sys.stderr)
    for problem in problems: print(f"  - {problem}", file=sys.stderr)
    sys.exit(1)
print(f"portable plan lane audit: {len(full)} portable tests; default plan enables {len(enabled['KromoraPortableTests'])}, render plan enables {len(enabled['KromoraPortableRender'])}; no stale skips, no optional-lane tests enabled")
PY
    (( audit_status == 0 )) || return "$audit_status"
    record_step audit passed "$run_dir/enumerate-KromoraPortableRender.log" "$run_dir/build-KromoraPortableTests.xcresult"
}

# --- Simulator test runs ---------------------------------------------------------------------
# summarize_result <result-bundle> <summary-json>: writes the xcresulttool summary and prints
# "<total> <failed> <skipped>" (empty counts become 0 for a bundle with no test totals).
summarize_result() {
    local result="$1" summary="$2"
    [[ -d "$result" ]] || return 3
    xcrun xcresulttool get test-results summary --path "$result" > "$summary" 2>"$summary.err" || return 3
    python3 - "$summary" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
def count(*names):
    for name in names:
        value = doc.get(name)
        if isinstance(value, int): return value
    return 0
print(count("totalTestCount", "totalTests"), count("failedTests", "failedTestCount"), count("skippedTests", "skippedTestCount"))
PY
}

derived_path() { print -r -- "$derived_root/derived-$1"; }

# ensure_built <scheme> <sim-id>: one Debug build-for-testing per scheme, shared by the audit, the
# portable test run, the transfer stages and the smoke. The products are for the iOS Simulator
# platform, not one device, so a phone build also serves the iPad. A reused build is trusted only
# while no tracked input is newer than its marker; otherwise this rebuilds incrementally in the same
# derived-data directory.
ensure_built() {
    local scheme="$1" sim_id="$2"
    local derived marker newer
    derived="$(derived_path "$scheme")"
    marker="$derived_root/derived-$scheme.built"
    if [[ -f "$marker" ]]; then
        newer="$(find Sources Tests Kromora KromoraMobile KromoraMobileUITests Kromora.xcodeproj Config Package.swift \
            -type f -not -path '*/xcuserdata/*' -newer "$marker" -print -quit 2>/dev/null || true)"
        if [[ -z "$newer" ]]; then
            print "reusing the $scheme build in $(relpath "$derived")"
            return 0
        fi
        print "rebuilding $scheme: $newer is newer than its last build"
    fi
    rm -f "$marker"
    local log="$run_dir/build-$scheme.log" result="$run_dir/build-$scheme.xcresult" step_rc=0
    rm -rf "$result"
    run_xcodebuild "build-$scheme" "$build_timeout" "$log" \
        xcodebuild -project Kromora.xcodeproj -scheme "$scheme" -configuration Debug \
        -destination "platform=iOS Simulator,id=$sim_id" -derivedDataPath "$derived" \
        -resultBundlePath "$result" \
        CODE_SIGNING_ALLOWED=NO SWIFT_TREAT_WARNINGS_AS_ERRORS=YES build-for-testing || step_rc=$?
    (( step_rc == 0 )) || return "$step_rc"
    : > "$marker"
}

# run_simulator_tests <prefix> <scheme> <timeout> <form> [-only-testing:... ...]
# Builds the scheme once (ensure_built), then runs it with test-without-building. Extra arguments
# narrow a `common` or `affected` run to named suites.
run_simulator_tests() {
    local step_prefix="$1" scheme="$2" timeout_seconds="$3" form="$4"
    shift 4
    local sim_id log result summary derived step_rc=0 counts total failed skipped
    if [[ "$form" == phone ]]; then sim_id="$phone_sim_id"; else sim_id="$pad_sim_id"; fi
    log="$run_dir/$step_prefix-$form.log"
    result="$run_dir/$step_prefix-$form.xcresult"
    summary="$run_dir/$step_prefix-$form-summary.json"
    ensure_built "$scheme" "$sim_id" || return $?
    derived="$(derived_path "$scheme")"
    rm -rf "$result"
    local -a extra=()
    local target
    if [[ "$step_prefix" == common || "$step_prefix" == affected ]]; then
        extra=(-testPlan KromoraPortableTests "$@")
    elif [[ "$step_prefix" == transfer ]]; then
        extra=(-testPlan KromoraPortableTests
            -only-testing:KromoraPortableTests/PortableLibraryTransferArchiveTests/testCrossPlatformTransferRoundTripWhenConfigured)
        # xcodebuild strips the TEST_RUNNER_ prefix and hands the rest to the test process.
        local -x TEST_RUNNER_KROMORA_TRANSFER_EXCHANGE="$transfer_exchange"
        local -x TEST_RUNNER_KROMORA_TRANSFER_STAGE=simulator
    elif [[ "$step_prefix" == ui ]]; then
        for target in "$@"; do extra+=("-only-testing:KromoraMobileUITests/$target"); done
    else
        extra=(-only-testing:KromoraMobileUITests)
    fi
    run_xcodebuild "$step_prefix-$form" "$timeout_seconds" "$log" \
        xcodebuild -project Kromora.xcodeproj -scheme "$scheme" -configuration Debug \
        -destination "platform=iOS Simulator,id=$sim_id" -derivedDataPath "$derived" \
        -resultBundlePath "$result" -parallel-testing-enabled NO "${extra[@]}" \
        CODE_SIGNING_ALLOWED=NO SWIFT_TREAT_WARNINGS_AS_ERRORS=YES test-without-building || step_rc=$?
    if (( step_rc == 3 )); then return 3; fi
    if [[ ! -d "$result" ]]; then
        print -u2 "incomplete gate: missing result bundle $result"
        return 3
    fi
    if ! counts="$(summarize_result "$result" "$summary")"; then
        print -u2 "incomplete gate: could not read test summary from $result; see $summary.err"
        return 3
    fi
    read -r total failed skipped <<< "$counts"
    cat "$summary"
    if (( total == 0 )); then
        print -u2 "incomplete gate: $step_prefix-$form executed zero tests"
        record_step "$step_prefix-$form" incomplete "$log" "$result" "$total" "$failed" "$skipped"
        return 3
    fi
    # The transfer stage is environment gated: a skip means it never received the exchange.
    if [[ "$step_prefix" == transfer ]] && (( skipped != 0 )); then
        record_step "$step_prefix-$form" incomplete "$log" "$result" "$total" "$failed" "$skipped"
        return 3
    fi
    if (( step_rc != 0 || failed != 0 )); then
        record_step "$step_prefix-$form" failed "$log" "$result" "$total" "$failed" "$skipped"
        return 1
    fi
    print "$step_prefix-$form: total=$total failed=$failed skipped=$skipped"
    record_step "$step_prefix-$form" passed "$log" "$result" "$total" "$failed" "$skipped"
}

do_test() {
    write_environment
    if [[ "${KROMORA_MOBILE_SKIP_AUDIT:-}" != 1 ]]; then
        do_audit || return $?
    fi
    local form
    for form in "${portable_forms[@]}"; do
        ensure_destination "$form" KromoraPortableTests || return $?
        run_simulator_tests common KromoraPortableTests "$test_timeout" "$form" || return $?
    done
}

# One Mac leg of the transfer round trip. The test is environment gated, so a skipped or
# unmatched run is an incomplete gate, never coverage.
run_host_transfer_stage() {
    local stage="$1" form="$2" rc=0
    local log="$run_dir/transfer-$stage-$form.log"
    KROMORA_TRANSFER_EXCHANGE="$transfer_exchange" KROMORA_TRANSFER_STAGE="$stage" \
        run_timed "$test_timeout" "$log" swift test \
        --filter PortableLibraryTransferArchiveTests/testCrossPlatformTransferRoundTripWhenConfigured || rc=$?
    if (( rc == 124 )); then
        record_step "transfer-$stage-$form" incomplete "$log" ""
        return 3
    fi
    if (( rc != 0 )); then
        record_step "transfer-$stage-$form" failed "$log" ""
        return 1
    fi
    if ! grep -q "Executed 1 test," "$log" || grep -qE "with [0-9]+ tests? skipped" "$log"; then
        print -u2 "transfer-$stage-$form did not run one unskipped test; see $(relpath "$log")"
        record_step "transfer-$stage-$form" incomplete "$log" ""
        return 3
    fi
    record_step "transfer-$stage-$form" passed "$log" "" 1 0 0
}

# Mac export, simulator import/cull/reopen/export, Mac verification, in an exchange directory
# owned by this form. A failure leaves it for cleanup_and_exit to remove.
run_transfer_round_trip() {
    local form="$1"
    transfer_exchange="$(mktemp -d "${TMPDIR:-/tmp}/kromora-transfer-$form.XXXXXX")" || return 3
    run_host_transfer_stage prepare "$form" || return $?
    run_simulator_tests transfer KromoraPortableTests "$test_timeout" "$form" || return $?
    run_host_transfer_stage verify "$form" || return $?
    rm -rf "$transfer_exchange"
    transfer_exchange=""
}

do_smoke() {
    write_environment
    local form
    for form in "${smoke_forms[@]}"; do
        ensure_destination "$form" KromoraMobile || return $?
        run_simulator_tests smoke KromoraMobile "$smoke_timeout" "$form" || return $?
        run_transfer_round_trip "$form" || return $?
    done
}

# Rerun selected UI tests using the persistent KromoraMobile build. Enumerate first so a valid
# selector cannot hide a misspelled selector in the same request.
do_affected_ui() {
    write_environment
    local form sim_id derived inventory enum_log enum_rc missing_file
    for form in "${smoke_forms[@]}"; do
        ensure_destination "$form" KromoraMobile || return $?
        if [[ "$form" == phone ]]; then sim_id="$phone_sim_id"; else sim_id="$pad_sim_id"; fi
        ensure_built KromoraMobile "$sim_id" || return $?
        derived="$(derived_path KromoraMobile)"
        inventory="$run_dir/ui-inventory-$form.json"
        enum_log="$run_dir/ui-enumerate-$form.log"
        rm -f "$inventory"
        enum_rc=0
        run_timed "$audit_timeout" "$enum_log" \
            xcodebuild -project Kromora.xcodeproj -scheme KromoraMobile -configuration Debug \
            -destination "platform=iOS Simulator,id=$sim_id" -derivedDataPath "$derived" \
            test-without-building -enumerate-tests -test-enumeration-style flat \
            -test-enumeration-format json -test-enumeration-output-path "$inventory" || enum_rc=$?
        if (( enum_rc != 0 )) || [[ ! -s "$inventory" ]]; then
            print -u2 "incomplete gate: UI test enumeration failed; see $(relpath "$enum_log")"
            return 3
        fi
        missing_file="$run_dir/ui-missing-$form.txt"
        python3 - "$inventory" "$missing_file" "${affected_ui[@]}" <<'PY' || return 3
import json, pathlib, sys
inventory = json.loads(pathlib.Path(sys.argv[1]).read_text())
tests = set()
for value in inventory.get("values", []):
    for test in value.get("enabledTests", []) + value.get("disabledTests", []):
        ident = test.get("identifier", "")
        if ident.startswith("KromoraMobileUITests/"):
            ident = ident.removeprefix("KromoraMobileUITests/")
        tests.add(ident.removesuffix("()"))
missing = []
for selector in sys.argv[3:]:
    if not any(test == selector or test.startswith(selector + "/") for test in tests):
        missing.append(selector)
pathlib.Path(sys.argv[2]).write_text("".join(item + "\n" for item in missing))
PY
        # Recorded before the run: the valid selectors' ui-<form> step can pass, and steps.jsonl
        # must still not read as all passed.
        if [[ -s "$missing_file" ]]; then
            record_step "ui-selectors-$form" incomplete "$enum_log" ""
        fi
        run_simulator_tests ui KromoraMobile "$smoke_timeout" "$form" "${affected_ui[@]}" || return $?
        if [[ -s "$missing_file" ]]; then
            print -u2 "incomplete gate: requested UI selector(s) matched no tests: $(<"$missing_file")"
            return 3
        fi
    done
}

# Inner-loop entry point (scripts/test-affected.sh --mobile). Phone-only unless --pad, a persistent
# incremental build, and only the named suites. The suites are expected to be in the portable
# bundle; one that is not ends as an incomplete gate (zero tests), never a silent pass.
do_affected() {
    write_environment
    local suite form
    local -a only=()
    for suite in "${affected_suites[@]}"; do only+=("-only-testing:KromoraPortableTests/$suite"); done
    if (( affected_audit )); then
        do_audit || return $?
    fi
    if (( ${#only} )); then
        for form in "${portable_forms[@]}"; do
            ensure_destination "$form" KromoraPortableTests || return $?
            run_simulator_tests affected KromoraPortableTests "$test_timeout" "$form" "${only[@]}" || return $?
        done
    fi
    if (( affected_smoke )); then
        do_smoke || return $?
    fi
    if (( ${#affected_ui} )); then
        do_affected_ui || return $?
    fi
}

# --- Dispatch --------------------------------------------------------------------------------
# The EXIT trap (simulator cleanup, verification.json) runs on an explicit exit, so the dispatch
# captures each subcommand's status and exits with it rather than falling off the end of the file.
final_rc=0
[[ "$command_name" == build || "$command_name" == verify ]] || delete_orphaned_simulators
case "$command_name" in
    build) do_build || final_rc=$? ;;
    verify) do_verify || final_rc=$? ;;
    audit) do_audit || final_rc=$? ;;
    test) do_test || final_rc=$? ;;
    smoke) do_smoke || final_rc=$? ;;
    affected) do_affected || final_rc=$? ;;
    all)
        export KROMORA_MOBILE_SKIP_AUDIT=1
        { do_build && do_verify && do_audit && do_test && do_smoke; } || final_rc=$?
        ;;
esac
exit "$final_rc"
