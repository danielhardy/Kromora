# CI job review (December 2026)

> Dated evidence for KRMA-1276, not a release promise. The current verification contract is in
> [Testing](../operations/testing.md).

## Evidence

- Source: GitHub Actions run and job records for `.github/workflows/ci.yml` on `origin`, 34 runs from
  14 October to 18 December 2026. Every run was a `push` or `workflow_dispatch`. `origin` has no pull
  requests, so the `pull_request` paths have never run there.
- Counts cover completed job records. Cancelled records are counted separately. Their causes
  (hosted-runner acquisition failures and supersession) are in the KRMA-1275 handoff.
- Durations are the mean and maximum of successful jobs.
- The repository is public, so GitHub does not bill these macOS minutes. The costs are queue
  contention on the preview `xcode-27` image, wall-clock time, and noise in the check list.
- `main` on `origin` has no branch protection and no repository rulesets. No check is required.

## Inventory

| Job | Runs on | What it detects | Mean / max duration | Completed: pass / fail | Cancelled | Assessment |
|---|---|---|---|---|---|---|
| Swift-format (changed files) | push, PR | Formatting drift in changed Swift files | 0.2 / 0.5 min | 28 / 4 | 2 | Keep. Cheap. Its four failures were real drift (22 October to 1 November). |
| Tests (deterministic/model, parallel) | push, PR | Warning budget, debug and release builds, deterministic lane | 14.9 / 21.3 min | 23 / 7 | 4 | Keep. The main regression detector. Failures were warning-budget and test-lane failures. |
| Tests (Core Image/render/AppKit/UI, serial) | push, PR | Render, Core Image, AppKit, and UI tests, run serially | 15.8 / 21.2 min | 18 / 13 | 3 | Keep for now and triage first. It fails in 42% of completed runs. Causes were not classified in this review. |
| Package, sign, and verify app | push, PR | Release Xcode build, icon, signature, bundle identity, no tracked-file changes | 6.9 / 10.3 min | 30 / 2 | 2 | Keep. The only per-PR check of the Xcode project and packaging. |
| Application smoke path | push, PR | Launch, import, Settings, File menu, and export through the packaged app | 6.2 / 10.3 min | 21 / 10 | 3 | Moved to a manual (`workflow_dispatch`) gate. Done here. |
| Build and verify Xcode app | push, dispatch only | The same build and tree check as Package, without the icon and signature checks | 6.4 / 10.1 min | 29 / 1 | 4 | Removed in this change. It was an exact duplicate on `main`. |

Per push to `main`, the macOS jobs took about 50 runner-minutes before this change and about 44 after.
Pull requests did not run `xcode-app`, so their cost is unchanged.

## Smoke job

- All 21 successful runs logged `Application smoke passed:`. The UI path ran in each of them.
- None of the 31 completed runs took the deferred path (exit 2, green check). The deferral is still
  possible: its green check would look the same as a pass.
- Of the 10 failures, 9 failed on a UI-driver lookup: `Open Image panel did not appear` (three runs),
  `Can't get text field 1 of sheet ...` (three), `Can't get window 1 ...` (one), and
  `Export setup sheet did not expose its example filename` (two). The tenth failed to build the app
  because the scheme name was wrong (14 October).
- The logs do not show whether any of the nine was a product regression. The 19 October
  release-readiness audit already noted that the script no longer matched the export workflow.
- Each failure was a lookup in the driver, not an app assertion.

## Options

| Option | Effect | Tradeoff |
|---|---|---|
| Retain all six jobs | None | Keeps a duplicate app build on `main`, and a smoke run can be green with nothing executed. |
| Remove `xcode-app` | One fewer macOS job per push and dispatch, and no check lost | None measurable, since Package runs the same script and tree check on every push. **Done here.** |
| Fold smoke into `package` | One app build and one runner instead of two | A serial job of about 13 to 17 minutes. A smoke failure would mark packaging red. Not done. |
| Move smoke to a manual or release gate | No per-push UI launch check. Removes the nine UI-lookup failures and the silent-deferral case from routine CI. | Launch, import, and export regressions reach `main` until the gate runs. The gate needs a logged-in, disposable profile. **Chosen by the owner; done here.** The gate fails when the UI path is deferred. |
| Keep smoke per push, fail on deferral | Makes a deferred run visible as a failure | Turns platform session loss into red checks. The script was written to avoid that. |
| Triage or remove the serial lane | Removal would take the render, Core Image, AppKit, and UI tests out of automation | The lane fails in 13 of 31 completed runs. Triage before anything depends on it. |
| Remove CI | Less queue load and check noise | Removes the only automatic test signal on `main`, which has no protection and whose tip has no completed CI result. Not recommended. |

## Recommendation

1. Keep `format`, `tests-fast`, `tests-resource`, and `package`. Triage the serial lane's failures before
   treating it as a gate.
2. Remove `xcode-app`. Done in this change.
3. Move `smoke` to a manual or release gate. The owner chose this on KRMA-1276. Done in this change; a
   deferred run now fails instead of showing green.
4. Do not remove CI. Reduce queue pressure by having fewer macOS jobs and keeping the cancellation policy
   from KRMA-1275.
5. Not evaluated: running `format` on a Linux runner. That would need the same `swift format` version
   pinned to the Xcode toolchain.

## Required checks

None are configured. Origin `main` returns 404 for branch protection, and the rulesets endpoint returns
an empty list. The job names above are the only names a future required check could use. A check named
`Build and verify Xcode app` would never report now that the job is gone.

## Changes in this review

- `.github/workflows/ci.yml`: removed the `xcode-app` job. The workflow has five jobs: `format`,
  `tests-fast`, `tests-resource`, and `package` run on every event; `smoke` runs only on
  `workflow_dispatch` and fails when its UI path is deferred.
- `docs/operations/testing.md` and `docs/operations/packaging.md`: CI descriptions now name `package`
  as the Xcode-app verification. The testing guide also documents the manual smoke gate.
- No Swift source changed, so no Swift test lane was run for this change.
