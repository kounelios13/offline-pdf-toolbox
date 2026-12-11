# Code Review Findings — Offline PDF Toolbox (Phase 2 Working Tree)

**Date:** 2026-12-07  
**Tool:** `multi-reviewer` (`review_workflow.py`, `mode: working_tree`, `run_phase0: true`)  
**Scope:** 69 working-tree files audited across all 8 reviewers (`clean-code`, `appsec-general`, `contract-arch`, `pdf-security`, `storage-saf`, `native-play-gate`, `ui-a11y-l10n`, `media-qa-bench`)  
**Overall Verdict:** `CHANGES_REQUESTED` (**0 BLOCKER**, **2 HIGH**, **6 MED**, **8 LOW**)

---

## Phase 0 Automated Checks (`exit=2`, 2 failures)
- **`flutter analyze`:** 24 `info` findings (`deprecated_member_use` for `package:flutter/material.dart` / `GlobalMaterialLocalizations` / `GlobalCupertinoLocalizations` after Flutter `v3.47.0-0.0.pre`).
- **`dart format` check:** `[FAIL]` — 28 of 39 Dart files need formatting.
- **`cargo clippy`:** `[PASS]` (3 `dead_code` warnings in `app/third_party/pdf_oxide`).
- **`cargo deny` licenses:** `[PASS]` (1 warning: `allo-isolate v0.1.27` missing `license` field).
- **Manifest offline/backup guard:** `[PASS]`
- **16 KB ELF alignment check (`arm64-v8a`, `x86_64`):** `[PASS]` (4 `.so` files).

---

## Per-Reviewer Verdicts

| Reviewer | Verdict | Findings |
|---|---|---|
| `contract-arch` | `CHANGES_REQUESTED` | 1 HIGH, 1 MED, 2 LOW |
| `native-play-gate` | `CHANGES_REQUESTED` | 1 HIGH |
| `ui-a11y-l10n` | `CHANGES_REQUESTED` | 3 MED, 1 LOW |
| `clean-code` | `PASS` | 1 MED, 2 LOW |
| `storage-saf` | `PASS` | 1 MED, 3 LOW |
| `appsec-general` | `PASS` | 0 |
| `pdf-security` | `PASS` | 0 |
| `media-qa-bench` | `PASS` | 0 |

---

## Actionable Findings (Ordered by Severity)

### HIGH (Spot-Checked & Verified)

1. **Composite Gatekeeper Bypass in `openSession` / `renderThumbnail`** (`ADR-001` / `ADR-002`)
   - **Location:** `app/lib/src/domain/engine/pdf_engine.dart:494` (and `:277`)
   - **Issue:** `CompositePdfEngine.openSession` and `CompositePdfEngine.renderThumbnail` delegate directly to `renderer` without running `gatekeeper.authenticate` / `inspect` first.
   - **Fix:** Run `gatekeeper.authenticate` (or `inspect`) and evaluate encryption/unsupported-scheme checks before delegating to `renderer`.

2. **Cancel Watchdog Deferral Stalls Active Queue Slot** (`ADR-003`)
   - **Location:** `app/android/app/src/main/kotlin/com/offlinepdftoolbox/worker/PdfJobQueueWorker.kt:286` (and `:308-318`)
   - **Issue:** When the `<= 5 s` cancel watchdog expires while `!task.isCompleted`, `QueueDrainer` defers `cleanupCancelledJob` (which marks `CANCELLED` and clears `activeJobId`) to `task.invokeOnCompletion`. `JobQueueRepository.pollNextQueued()` sees `activeStatus == CANCELLING` and returns `null`, exiting `doWork()` and stranding remaining queued jobs.
   - **Fix:** Transition the job to `JobStatusDto.CANCELLED` immediately when the watchdog expires (preserving attempt-isolated staging via `markAttemptWindingDown`) and defer only `deleteJobStaging(request.jobId)` to `task.invokeOnCompletion`.

---

### MED

3. **Duplicated UTF-8 Password Decode & Zeroization**
   - **Location:** `app/android/app/src/main/kotlin/com/offlinepdftoolbox/security/PdfBoxGatekeeper.kt:46`
   - **Fix:** Extract a shared `withDecodedPassword` helper with `finally` `Arrays.fill` zeroization across `PdfBoxGatekeeper` and `PlatformHostBridge`.

4. **Unvalidated State Transitions in `JobQueueRepository.markStatus`** (`ADR-003`)
   - **Location:** `app/android/app/src/main/kotlin/com/offlinepdftoolbox/worker/JobQueueRepository.kt:187`
   - **Fix:** Enforce `canTransition(from, to)` and single-active-slot (`{RUNNING, CANCELLING} <= 1`) guards.

5. **Split Custom Pattern Validation Gap** (`ADR-004`)
   - **Location:** `app/lib/src/domain/rules/naming_and_path_rules.dart:50`
   - **Fix:** Require `{page}` or `{part}` when `operationType == OperationType.split` and `splitMethod == null`.

6. **Greek Results Title Concatenation** (`ADR-007`)
   - **Location:** `app/lib/src/ui/shell/job_results_screen.dart:230`
   - **Fix:** Replace space concatenation with a parameterized `resultsScreenTitle` key in `AppLocalizations`.

7. **Missing Singular/Plural Forms for Page Counts** (`ADR-007`)
   - **Location:** `app/lib/src/ui/shell/app_localizations.dart:95`
   - **Fix:** Add `count == 1` singular branches to `pageCountLabel` and `organizeOutputPagesCount`.

8. **200% Font Scaling Overflow Risk in `_SessionJobRow`** (`ADR-007`)
   - **Location:** `app/lib/src/ui/shell/home_screen.dart:415`
   - **Fix:** Use `Wrap` or stack the action button below the title/status at high text scale or narrow widths.

---

### LOW

9. **Monolithic Kotlin Files**
   - **Location:** `app/android/app/src/main/kotlin/com/offlinepdftoolbox/worker/JobExecutionEngine.kt:372`
   - **Fix:** Split `JobExecutionEngine.kt` (2,185 lines) and `PdfBoxProcessor.kt` (1,660 lines) into focused classes.

10. **Uncancelled `cleanupScope` in `onDestroy()`**
    - **Location:** `app/android/app/src/main/kotlin/com/offlinepdftoolbox/MainActivity.kt:88`
    - **Fix:** Cancel `cleanupScope` in `onDestroy()` or move cold-start cleanup to application scope.

11. **Custom Naming Token Drift in Kotlin Engine** (`v1-contract-sync` / `ADR-005`)
    - **Location:** `app/android/app/src/main/kotlin/com/offlinepdftoolbox/worker/JobExecutionEngine.kt:1036`
    - **Fix:** Require `{page}` for `PDF_TO_IMAGES` and `{part}` for `BY_PAGE_RANGES` / `EVERY_N_PAGES`, matching `NamingPolicy.validateCustomPattern`.

12. **Native ETA Threshold Drift** (`ADR-007`)
    - **Location:** `app/android/app/src/main/kotlin/com/offlinepdftoolbox/worker/JobExecutionEngine.kt:2171`
    - **Fix:** Align `ThrottledProgressEmitter` with `ProgressEvent.sanitizedForUi()` (`>= 2,000 ms` and `>= 5%` progress).

13. **Case-Sensitive Collision Check in `NamingPolicy.renderUniqueFilename`** (`ADR-004`)
    - **Location:** `app/lib/src/domain/rules/naming_and_path_rules.dart:95`
    - **Fix:** Compare lowercased filenames for FAT32/SAF compatibility.

14. **Empty Extension / Empty Stem Edge Cases in `renderUniqueFilename`** (`ADR-004`)
    - **Location:** `app/lib/src/domain/rules/naming_and_path_rules.dart:86`
    - **Fix:** Avoid trailing `.` on empty extension and fall back to `safeBase` when stem is empty.

15. **Transient Staging Artifacts Not Blocked by `isForbiddenStagingArtifact`** (`ADR-004`)
    - **Location:** `app/android/app/src/main/kotlin/com/offlinepdftoolbox/storage/StorageProvider.kt:347`
    - **Fix:** Also reject `.active_attempt`, `.pre_staged`, and `ephemeral_work_*` in `StorageProvider` and `ShareProvider`.

16. **Password Field `autofillHints` & Fixed Width** (`ADR-002` / `ADR-007`)
    - **Location:** `app/lib/src/ui/widgets/tool_scaffolding.dart:160`
    - **Fix:** Use `autofillHints: null` and responsive width constraints in `ToolPasswordPrompt`.
