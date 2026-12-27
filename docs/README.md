# Documentation

> Map of current contracts, how-tos, and dated evidence. When two sources disagree, current behavior
> is the source tree and the tests, then the contracts below. The [README](../README.md) is the
> product summary. [`CLAUDE.md`](../CLAUDE.md) owns build, toolchain, and contributor rules.

Historical DispatchGraph issues keep the paths they were written with. The old names are at the bottom.

## Documentation map

| Document | Role |
| --- | --- |
| [This map](README.md) | Index of the current documentation tree. |

## Architecture

| Guide | Role |
| --- | --- |
| [Application](architecture/application.md) | Coordinator ownership, launch, and the module boundary. |
| [Engineering](architecture/engineering.md) | Render, concurrency, persistence, masking, render identity, contributor invariants. |
| [Storage](architecture/storage.md) | Canonical package data, projections, caches, quit-and-copy. |
| [Package format](architecture/package-format.md) | On-disk record and compatibility. |
| [Editor sessions](architecture/editor-sessions.md) | Resident session budget (32 sessions, 192 MiB), pinning, eviction, undo. |

## Product behavior

| Guide | Role |
| --- | --- |
| [Looks](product/looks.md) | `.cube` Looks, render order, import, derive, save, licensing. |
| [Retouch](product/retouch.md) | Recipe, render order, synthetic shipping floors. |
| [Auto](product/auto.md) | Renderer-backed Auto decisions and guardrails. |
| [Comparison](product/comparison.md) | Single and side-by-side comparison. |
| [Onboarding](product/onboarding.md) | First-run choices, sample photos, tour. |
| [Interop](product/interop.md) | External editor, share, original-plus-settings bundle. |
| [Keyboard](product/keyboard.md) | Shortcut result per focus state. A test keeps it aligned with the catalog. |

## How to build, test, and ship

| Guide | Role |
| --- | --- |
| [Testing](operations/testing.md) | Release bar, `fast` / `serial` / `optional` lanes, manual checks. |
| [Packaging](operations/packaging.md) | App bundle, identity, sandbox, signing, release. |
| [App Store submission](operations/app-store-submission.md) | Connect checklist, privacy, review notes. |
| [App Store acceptance](operations/app-store-acceptance.md) | Sandboxed manual checklist. |

Also outside this folder: [`scripts/README.md`](../scripts/README.md), [`realworldtest/README.md`](../realworldtest/README.md), [`BRANDING.md`](../BRANDING.md).

## Research and dated evidence

These record a method and a result. They do not define current behavior.

| Note | Role |
| --- | --- |
| [Measured state](research/measurements.md) | Machine-specific captures, including last-known-frame and RAW routing. Cite these instead of re-measuring. |
| [RAW pipeline inspection](research/raw-pipeline.md) | 4 November 2026 inspection and the follow-up notes. |
| [RAW exposure experiments](research/raw-exposure.md) | Exposure and detail experiments that preceded decoder routing. Crops are not in the tree. |
| [Film-simulation Looks](research/film-simulation-looks.md) | Qualitative starting points for the film-look family. |
| [Retouch camera scale](research/retouch-camera-scale.md) | KRMA-1061 diagnostics and the KRMA-1063 run sheet. |
| [Library scale](research/library-scale.md) | Package-backed scale method and named-machine results. |
| [Library baseline](research/library-baseline.md) | Frozen pre-package measurements. The reproduction steps describe a library mode that is gone. |
| [Auto performance](research/auto-performance.md) | Dated Auto baseline, not a speed promise. |
| [CI job review](research/ci-job-review-2026-12.md) | December 2026 inventory of the hosted CI jobs, their failure evidence, and the recommendation. |
| [Mobile release preparation](research/mobile-release-preparation.md) | P0-01 audit and proposed native targets, universal purchase, versioning, signing and privacy gates. |
| [iOS API and build compatibility audit](research/ios-api-build-audit.md) | P0-02 source and SDK compatibility ledger, compile probes, and platform extraction ownership. |
| [Mobile package ownership and durability](research/mobile-package-durability.md) | P0-05 app-local lifetime lock, transaction and checkpoint evidence, recovery prerequisites and physical B5-03 procedure. |
| [Mobile library transfer and instance identity](research/mobile-library-transfer.md) | P0-06 verified snapshots, archive and restore design, deterministic package fixtures, storage policy and B5-04 provider qualification. |
| [Mobile format and release compatibility](research/mobile-format-compatibility.md) | P0-10 admission rules, unknown-field and unsupported-stage policy, version/fixture matrix and the compatibility gate for Mac changes. |
| [Mobile RAW, Metal, Vision and codec feasibility](research/mobile-render-feasibility.md) | P0-04 isolated simulator and Mac render spike, measured parity, capability gaps, and physical qualification procedure. |
| [Shared mobile architecture](research/shared-mobile-architecture.md) | P0-03 dependency contracts, composition, dual-platform build design, and P1 extraction briefs. |
| [Mobile original-fidelity import](research/mobile-original-import.md) | P0-07 Photos resource policy, file-backed import harness, staging and B5-04 qualification. |
| [Native mobile editor design](research/mobile-editor-design.md) | P0-08 runnable adaptive editor, simulator evidence, interaction policy and B5-05 hardware checklist. |
| [Mobile resource budgets and job execution](research/mobile-resource-budgets.md) | P0-09 admission policy, cache eviction, restartable job journal, background-task audit, provisional tier budgets and B5 validation. |
| [Mobile CI and qualification strategy](research/mobile-ci-qualification.md) | P0-11 dual-platform verification commands, test partition, artifact policy, device/fixture inventory and B5 run sheets. |
| [Mobile launch scope and CloudKit handoff](research/mobile-launch-scope.md) | P0-12 public 1.0 capability matrix, CloudKit identity and revision compatibility, and separate sync and additional-window gap tracks. |
| [KRMA-829 verification sample](research/evidence/library-scale-krma-829-verification.json) | Verification evidence for the library-scale note. |
| [KRMA-829 sample](research/evidence/library-scale-krma-829.json) | Library-scale measurement evidence. |
| [KRMA-831 sample](research/evidence/library-scale-krma-831.json) | Library-scale measurement evidence. |

## Documentation assets

| Asset | Role |
| --- | --- |
| [Hero image](images/kromora-hero.jpg) | Product image used by the root README. |

## Working notes in `.context/`

These are not product contracts. A **plan** is a roadmap whose work is filed as DispatchGraph tickets.
An **audit** is a code review; each finding is a ticket, or is explicitly owned by one that already exists.
An **idea** is a proposal or historical brief that has not been ticketed.

| Document | Role |
| --- | --- |
| [`.context/README.md`](../.context/README.md) | Index of plans, audits, and ideas. |
| [`.context/plans/README.md`](../.context/plans/README.md) | Index of ticketed roadmaps. |
| [Release-readiness review](../.context/audits/2026-10-19-release-readiness-review.md) | Findings are KRMA-1051 and its children. |
| [KRMA-1063 retouch qualification](../.context/audits/2026-10-20-KRMA-1063-retouch-qualification.md) | Execution record. Cited by the retouch camera-scale note. |
| [Code-quality audit](../.context/audits/2026-11-03-code-quality-audit.md) | Findings 01–15 are KRMA-1155–KRMA-1169. Finding 16 is KRMA-1016. S01–S14 are KRMA-1226–KRMA-1239, tracked by KRMA-1225. |
| [November 28 code quality, performance, and stability audit](../.context/audits/2026-11-28-code-quality-performance-stability-audit.md) | Findings 01–14 are KRMA-1244–KRMA-1257. Covers package integrity, browsing, caches, export, and verification. |
| [Rendering audit](../.context/audits/2026-11-12-rendering-audit.md) | Findings 01–20 are KRMA-1197–KRMA-1216. |
| [App Store sandbox audit](../.context/audits/2026-11-01-app-store-sandbox-audit.md) | 2026-10-04 source review. Re-verify line citations. Current entitlements are in packaging. |
| [Audit probe instructions](../.context/audits/evidence/2026-11-03/README.md) | How to rerun the November 3 probes and interpret their limits. |
| [Code-quality probes](../.context/audits/evidence/2026-11-03/code-quality-probes.swift) | Standalone probes for scheduler, undo, and persistence findings. |
| [Additional quality probes](../.context/audits/evidence/2026-11-03/additional-quality-probes.swift) | Standalone probes for analysis, retouch, and Look findings. |
| [Probe results](../.context/audits/evidence/2026-11-03/results.txt) | Recorded outputs, toolchain, and focused-test result. |
| [Initial concept](../.context/ideas/initial_concept.md) | Pre-fork brief. Not an open roadmap. |
| [iCloud sync](../.context/ideas/2026-10-03-icloud-sync-plan.md) | Unticketed proposal. Storage policy stays authoritative until a phase ships. |
| [iPhone and iPad universal app](../.context/plans/2026-12-17-ios-ipados-universal-app-plan.md) | v1.2 product, architecture, native UI, portability, and implementation roadmap; tracked by KRMA-1289. |
| [iPhone and iPad redesign](../.context/plans/2026-12-27-iphone-ipad-redesign-plan.md) | Approved v1.2 mobile layout and build order, with [design images](../.context/plans/mobile-redesign/README.md). |
| [Mac redesign](../.context/plans/2026-12-27-mac-redesign-plan.md) | The same design on the Mac, built after the iPhone and iPad review, with [design images](../.context/plans/mac-redesign/README.md). |
| [`.dg/decisions/`](../.dg/decisions/), [`.dg/issues/`](../.dg/issues/) | Decision records and issue history. |

## Not documentation

`artifacts/` is gitignored local output from scripts and review sessions: Auto reports, photo-intelligence reports, and the retouch review viewer. Photos stay there. A conclusion that should outlive the session belongs in `research/` or in an audit under `.context/audits/`.

## Retention

Superseded plans, one-off reviews, run records, and scratch output are deleted rather than archived. Git history preserves them. A document stays only if a current guide, test, or evidence file depends on it, or if it preserves a decision that may be reconsidered. Update this map when a document is added, removed, or changes role.

## Previous paths

| Old path | Now |
| --- | --- |
| `docs/APP_ARCHITECTURE.md` | `docs/architecture/application.md` |
| `docs/ENGINEERING_GUIDE.md` | `docs/architecture/engineering.md` |
| `docs/MODEL_ARCHITECTURE.md` | Folded into `docs/architecture/application.md` |
| `docs/STORAGE_POLICY.md` | `docs/architecture/storage.md` |
| `docs/LIBRARY_PACKAGE_FORMAT.md` | `docs/architecture/package-format.md` |
| `docs/LIBRARY_PACKAGE_PLAN.md` | Removed. Format and the remaining layout questions are in `docs/architecture/package-format.md`. |
| `docs/EDITOR_SESSION_RETENTION.md` | `docs/architecture/editor-sessions.md` |
| `docs/RENDER_KEY_PLAN.md` | Shipped. Contract is `docs/architecture/engineering.md` (Render identity). Numbers stayed in `docs/research/measurements.md`. |
| `docs/LOOKS.md` | `docs/product/looks.md` |
| `docs/RETOUCH.md` | `docs/product/retouch.md` and `docs/research/retouch-camera-scale.md` |
| `docs/AUTO_EXPOSURE_POLICY.md` | `docs/product/auto.md` |
| `docs/COMPARISON_MODE.md` | `docs/product/comparison.md` |
| `docs/ONBOARDING.md` | `docs/product/onboarding.md` |
| `docs/INTEROP_EXPORT.md` | `docs/product/interop.md` |
| `docs/KEYBOARD_QA_CHECKLIST.md` | `docs/product/keyboard.md` |
| `docs/TESTING.md` | `docs/operations/testing.md` and `docs/research/measurements.md` |
| `docs/PACKAGING.md` | `docs/operations/packaging.md` |
| `docs/APP_STORE_SUBMISSION.md` | `docs/operations/app-store-submission.md` |
| `docs/APP_STORE_ACCEPTANCE.md` | `docs/operations/app-store-acceptance.md` |
| `docs/APP_STORE_SANDBOX_AUDIT.md` | `.context/audits/2026-11-01-app-store-sandbox-audit.md` |
| `docs/EDIT_STORE_IDENTITY_DISPOSITION.md` | Removed. Storage policy states the rule. |
| `docs/DOCUMENTATION_AUDIT.md` | This file. |
| `docs/FILM_SIMULATION_LOOKS_RESEARCH.md` | `docs/research/film-simulation-looks.md` |
| `docs/RAW_PIPELINE_INSPECTION.md` | `docs/research/raw-pipeline.md` |
| `docs/rendering-experiments/` | Removed. Short record is `docs/research/raw-exposure.md`. |
| `docs/LIBRARY_SCALE_REGRESSION.md` | `docs/research/library-scale.md` |
| `docs/LIBRARY_PACKAGE_BASELINE.md` | `docs/research/library-baseline.md` |
| `docs/AUTO_PERFORMANCE.md` | `docs/research/auto-performance.md` |
| `docs/evidence/` | `docs/research/evidence/` |
