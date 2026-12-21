#!/bin/bash
# Owns a disposable simulator. Never operates on a user's existing simulator or library.
set -euo pipefail
cd "$(dirname "$0")/../.."
out=${1:?Usage: run.sh OUTPUT_DIRECTORY [RUNTIME_ID]}
runtime=${2:-com.apple.CoreSimulator.SimRuntime.iOS-26-0}
Prototypes/MobileDurability/build.sh "$out"
out=$(cd "$out" && pwd)
sim=$(xcrun simctl create KromoraDurabilityProbe \
    com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro "$runtime")
bundle=com.kromora.research.mobiledurability
stopped_pid=
cleanup() {
    local status=$?
    if [[ -n "$stopped_pid" ]]; then kill -CONT "$stopped_pid" || status=1; fi
    xcrun simctl shutdown "$sim" || status=1
    xcrun simctl delete "$sim" || status=1
    exit "$status"
}
trap cleanup EXIT
xcrun simctl boot "$sim"
xcrun simctl bootstatus "$sim" -b
xcrun simctl install "$sim" "$out/simulator/MobileDurability.app"
launch=$(xcrun simctl launch "$sim" "$bundle")
pid=${launch##*: }
container=$(xcrun simctl get_app_container "$sim" "$bundle" data)
package="$container/Documents/Durability/kill"

report() {
    local file="$container/Documents/Durability/$1.txt"
    for ((attempt=0; attempt<60; attempt++)); do
        if [[ -f "$file" ]]; then
            cat "$file"
            if grep -q '^FAIL ' "$file"; then return 1; fi
            grep -q "^PASS $2" "$file"
            return
        fi
        sleep 1
    done
    echo "Missing $1 report" >&2
    return 1
}
lock_probe() {
    python3 - "$package" "$1" <<'PY'
import fcntl
import os
import sys

path, expected = sys.argv[1:]
fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
try:
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        observed = "free"
    except BlockingIOError:
        observed = "busy"
    if expected != observed:
        raise SystemExit(f"FAIL expected lock {expected}; observed {observed}")
finally:
    os.close(fd)
PY
}

# The host process uses the same simulator container inode to independently test
# the advisory lock. SIGSTOP models a stopped process, not iOS app suspension.
{
    report hold "pending publish parked"
    lock_probe busy
    echo "PASS independent host process denied while simulator app alive"
    stopped_pid=$pid
    kill -STOP "$pid"
    for ((attempt=0; attempt<50; attempt++)); do
        state=$(ps -p "$pid" -o stat=)
        if [[ "$state" == T* ]]; then break; fi
        sleep 0.1
    done
    [[ "$state" == T* ]]
    lock_probe busy
    echo "PASS independent host process denied while simulator app SIGSTOP-ed"
    kill -CONT "$pid"
    stopped_pid=
    xcrun simctl terminate "$sim" "$bundle"
    lock_probe free
    echo "PASS lock reclaimed after simctl terminate"
    xcrun simctl launch "$sim" "$bundle" --recover >/dev/null
    report recover "relaunch after termination restored acknowledged revision"
} > "$out/results.txt"
cat "$out/results.txt"
