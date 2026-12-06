# ADR-007: TalkBack Semantics, Greek (`el`) Localization Infrastructure, and `BM-01..BM-07` QA/Performance Gates

- **Status:** Accepted
- **Date:** 2026-12-05
- **Spec References:** Sections 5, 8, 10, 11, 16, 17

---

## 1. Context and Problem Statement
Sections 11, 16, and 17 establish full MVP accessibility, future Greek (`el`) localization readiness, and large-file/performance validation—but the v1.0 baseline left several implementation hazards (`A11y/UX`, `QA-Perf` audits):
1. Naive `Semantics(liveRegion: true)` on per-second `ProgressEvent` elapsed timers/speeds floods Android TalkBack speech queues, making the Cancel button unreachable.
2. `Move Up`/`Move Down` terminology breaks in 2D thumbnail grids and omitted Merge file ordering; crowded thumbnail cards violate `>= 48dp` touch targets; white PDF thumbnails wash out Dark Mode badges.
3. Embedding English explanation prose inside `OperationFailure` / `ProgressEvent` blocks future Greek (`el`) localization, and Greek's `+35% to +120%` string expansion + comma decimal separator (`,`) breaks narrow controls and numeric parsers.
4. Section 16 lacked quantitative memory, cancellation latency, visual SSIM, and OS-matrix pass/fail thresholds.

---

## 2. Decision Drivers
- **WCAG 2.1 AA & Android Accessibility Scanner Compliance (Sec 11, 17):** Smooth TalkBack, Keyboard, and Switch Access operation across 100+ page documents and `1.0x–2.0x` Android font scaling.
- **Clean Greek (`el`) Extensibility (Sec 11):** Zero code-level refactoring needed when Greek ARB/Android resources are added post-v1.0.
- **Objective POC Engine Selection (Sec 16):** Replace subjective *"acceptable performance/memory"* with deterministic device-tier SLAs across the user's **Android 13** and **Android 16** test devices plus a **Tier-1 3 GB RAM** baseline.

---

## 3. Decision Outcome

### 3.1 Accessibility (`TalkBack`, Switch Access, Contrast, Scaling)
- **Throttled Progress Announcements:** Never mark ticking `elapsedTime`, `estimatedRemaining`, or `speed` widgets `liveRegion: true`. Throttle `ProgressEvent` emissions to `<= 5 Hz`, suppress `ETA`/`speed` (`null`) when `< 2 s` or `< 5%` complete, and fire polite `SemanticsService.announce` only on job start, phase shifts, and major milestones (`>= 10–15 s` cooldown).
- **Non-Drag Reordering:** Replace `Move Up`/`Move Down` with unambiguous **`Move Earlier` / `Move Later`** across **Organize PDF**, **Images to PDF**, and **Merge PDF**, expose via Flutter `Semantics(customSemanticsActions: ...)`, preserve focus using stable `ValueKey(itemId)`, and announce new positions.
- **Touch Targets, Scaling & Privacy UI:** Use selection mode + sticky action bar or `48x48dp` overflow menu (`>= 8dp` spacing) instead of 5 inline icons per thumbnail; use `Wrap`/intrinsic sizing for `200%` Android font scaling; place thumbnail badges on dark scrims (`>= 4.5:1` text, `>= 3:1` focus rings); apply `FLAG_SECURE` / `setRecentsScreenshotEnabled(false)` on password/preview screens and `VISIBILITY_PRIVATE` on notifications.

### 3.2 Greek (`el`) & Multi-Language Localization Architecture
- **No Prose in Engines/Platform:** `OperationFailure` and `ProgressEvent` emit typed enum codes (`FailureCategory`, `ProgressPhase`) + placeholder arguments, localized in Flutter `.arb` files and Android `res/values-el/strings.xml` (for background notifications).
- **Layout & Input Resilience:** Avoid cramming 3+ long Greek words into narrow single-line `SegmentedButton`s (`Χωρίς απώλειες`, `Διατήρηση μεταδεδομένων`); enforce ICU MessageFormat plurals; accept both `,` and `.` decimal separators in Compress target-size input; use `EdgeInsetsDirectional` / `AlignmentDirectional` (while keeping page-rotation icons non-mirrored).

### 3.3 Standardized Benchmark Corpus & Quantitative SLAs (`Sec 16`)
Evaluate every POC candidate and `CompositePdfEngine` across **Tier 1** (3 GB RAM, API 31/33 emulator/floor), **Tier 2** (6 GB, API 33/34 — Android 13 test device), and **Tier 3** (8–12 GB, API 34/35/36 — Android 16 test device):

- **Benchmark Fixtures (`BM-01..BM-07`):**
  - `BM-01` (1.5 MB / 10 pp baseline), `BM-02` (25 MB / 1,000 pp text/vector), `BM-03` (250 MB / 120 pp 300-DPI scans), `BM-04` (80 MB / 5 pp ultra-high-res poster), `BM-05` (500 MB / 500 pp streaming stress), `BM-06` (50 photos, 12–48 MP EXIF 1–8 + PNG alpha + WebP), `BM-07` (AES-256 R=5/6, AES-128, RC4-128 user/owner matrix).
- **Mandatory Pass Thresholds:**
  - **Tier-1 Memory & Disk:** JVM/Dart heap `<= 128 MB`; Peak Total PSS `<= 320 MB` (`<= 380 MB` on `BM-05`); **0** OOM/LMK crashes; temp disk amplification `<= 2.2x` input size; **0** leaked FDs across 20 cancel cycles.
  - **Cancellation SLA:** Queued cancel `<= 100 ms`; active safe-boundary cancel `<= 3,000 ms` p95 (`<= 5,000 ms` hard watchdog limit).
  - **Visual & Structural Integrity:** `Lossy` SSIM `>= 0.92` (High), `>= 0.85` (Medium), `>= 0.75` (Low); `Lossless` SSIM `= 1.00` (zero image recompression); `qpdf --check` / `verapdf` structural pass + `exiftool` metadata-strip audit.
  - **Tooling Gates:** `StrictMode` (0 UI/FD/URI violations), `LeakCanary` (0 retained objects), ASan/HWASan (0 native memory errors), Jetpack Macrobenchmark (`< 2%` frame jank during background progress).

---

## 4. Consequences
- **Positive:** Eliminates subjective POC sign-off, prevents TalkBack regressions and Greek layout clipping before UI coding begins, and enforces deterministic Android 13 & Android 16 verification.
- **Negative / Mitigations:** Building the `BM-01..BM-07` corpus and `StrictMode`/`qpdf`/`exiftool` CI harness takes upfront Wave-1 effort (assigned to Agent 5 before Wave 2 opens).

---

## 5. Verification Gates
- Android Accessibility Scanner + manual TalkBack & Switch Access pass at `200%` font scale and `+40%` pseudo-Greek expansion.
- Automated execution of `CT-01..CT-12` and `ADV-01..ADV-09` on Android 13, Android 16, and Tier-1 3 GB emulator with full PSS/FD/SSIM telemetry captured in POC decision report.
