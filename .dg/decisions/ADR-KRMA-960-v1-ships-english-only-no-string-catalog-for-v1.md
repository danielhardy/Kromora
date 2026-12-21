---
id: ADR-KRMA-960
title: v1 ships English-only; no String Catalog for v1
date: 2026-12-19T17:07:51.830Z
status: accepted
---

**Decision (owner, 2026-12-19):** Kromora v1 is English-only. v1 has already been submitted to Apple, so a String Catalog migration is out of scope for it.

**Consequences:**
- No `.xcstrings` catalog and no migration child tickets for v1 (KRMA-960).
- Future user-facing copy should live in views, not sentences assembled in coordinators or view models, so a later catalog migration stays cheap.
- Revisit localization as a post-v1 decision.
