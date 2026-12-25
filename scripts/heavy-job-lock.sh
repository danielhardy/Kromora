# Sourced, not run. One heavy job (simulator run, full test lane, packaged app build) at a time per
# user on this Mac. Two at once push a 16 GB machine into swap, which slows both and makes
# lease/heartbeat tests time out. Focused `swift test --filter` runs do not take this lock.
#
#   source scripts/heavy-job-lock.sh
#   acquire_heavy_job_lock "ci-mobile smoke" || exit ...
#
# The kernel drops the lock when the owning shell exits, however it exits, so there is no stale lock
# to clean up. Child scripts inherit KROMORA_HEAVY_JOB_LOCK=held and do not wait for their parent.
# KROMORA_HEAVY_JOB_WAIT (seconds, default 7200) bounds the wait; expiry returns 75 and the job has
# NOT run. KROMORA_HEAVY_JOB_LOCK_FILE moves the lock, for tests.
acquire_heavy_job_lock() {
    [[ "${KROMORA_HEAVY_JOB_LOCK:-}" == held ]] && return 0
    local label="$1" lock_file="${KROMORA_HEAVY_JOB_LOCK_FILE:-/private/tmp/kromora-heavy-job-$UID.lock}"
    # The owner note is a separate file: closing any descriptor on the lock file would release it.
    local owner_file="$lock_file.owner" wait_limit="${KROMORA_HEAVY_JOB_WAIT:-7200}" waited=0 slice lock_status
    zmodload zsh/system || return 1
    : >> "$lock_file" || return 1
    while true; do
        slice=$(( wait_limit - waited < 60 ? wait_limit - waited : 60 ))
        lock_status=0
        zsystem flock -t "$slice" -f heavy_job_lock_fd "$lock_file" || lock_status=$?
        (( lock_status == 0 )) && break
        (( lock_status == 2 )) || return 1
        waited=$(( waited + slice ))
        if (( waited >= wait_limit )); then
            print -u2 "heavy job lock: gave up after ${waited}s; '$label' did NOT run. Holder: $(cat "$owner_file" 2>/dev/null)"
            return 75
        fi
        print -u2 "heavy job lock: '$label' waiting ${waited}s for: $(cat "$owner_file" 2>/dev/null)"
    done
    print -r -- "pid $$, $label, $PWD, since $(date '+%H:%M:%S')" > "$owner_file"
    export KROMORA_HEAVY_JOB_LOCK=held
}
