# Phase 3 Release & Hardening Report — Offline PDF Toolbox

**Branch:** `phase3`  
**Scope:** Batches 3.1 – 3.4 (Code Review Resolution, Native Cancel JNI & 16 KB Rebuild, Android/R8 Release Gate, Final Verification)

---

## 1. Summary of Changes by Batch

### Batch 3.1 — Resolution of `CODE_FINDINGS.md`
- **Engine Gatekeeper (`app/lib/src/domain/engine/pdf_engine.dart`):** `CompositePdfEngine.openSession` and `CompositePdfEngine.renderThumbnail` now run `gatekeeper.inspect` / `gatekeeper.authenticate` + `unsupported` + `PdfSecurityPolicy.evaluate` before invoking `renderer`, with `app/test/domain/composite_gatekeeper_test.dart` updated cleanly.
- **Cancel Watchdog & Slot Invariant (`app/android/app/src/main/kotlin/com/offlinepdftoolbox/worker/PdfJobQueueWorker.kt`, `JobQueueRepository.kt`):**
  - Preserved the ADR-003 single-active-slot invariant while a cancelled native task is winding down (`cleanupCancelledJob` runs in `task.invokeOnCompletion`), and added `onDeferredSlotFreed` to re-trigger `WorkManager` (`UNIQUE_WORK_NAME`) if queued jobs remain.
  - Enforced `JobQueueRepository.canTransition(from, to)` (including `QUEUED -> INTERRUPTED`) and single-active-slot `{RUNNING, CANCELLING}` guards.
- **Secret Hygiene & Staging Filters (`PdfBoxGatekeeper.kt`, `PlatformHostBridge.kt`, `StorageProvider.kt`, `MainActivity.kt`):**
  - Extracted `PdfBoxGatekeeper.withDecodedPassword` with `finally` `Arrays.fill` zeroization and reused it in `PlatformHostBridge.decryptPdfToEncryptedTempFile`.
  - Extended `StorageProvider.isForbiddenStagingArtifact` to reject `.active_attempt`, `.pre_staged`, and `ephemeral_work_*`.
  - Cancelled `cleanupScope` in `MainActivity.onDestroy()`.
- **Naming, Progress & Accessibility/L10n (`naming_and_path_rules.dart`, `JobExecutionEngine.kt`, `app_localizations.dart`, `job_results_screen.dart`, `organize_screen.dart`, `home_screen.dart`, `tool_scaffolding.dart`):**
  - Fixed `validateCustomPattern` when `splitMethod == null`, case-insensitive collision checks, and empty extension/stem handling in `renderUniqueFilename`.
  - Aligned `JobExecutionEngine` custom naming token checks and `ThrottledProgressEmitter` (`MIN_ETA_ELAPSED_MS = 2_000L`, `MIN_ETA_FRACTION = 0.05`).
  - Parameterized `resultsScreenTitle`, singular/plural `pageCountLabel` (`pageCountLabelOne`) and `organizeOutputPagesLabel` (`organizeOutputPagesCountOne`) in EN & EL.
  - Made `_SessionJobRow` stack vertically at `textScale >= 1.5` or `maxWidth < 340`, and set `ToolPasswordPrompt` `autofillHints: null` with `ConstrainedBox(maxWidth: 420)`.

### Batch 3.2 — Native Cancel JNI & 16 KB ELF Rebuild
- Rebuilt `libpdf_poc_rust.so` for `arm64-v8a`, `x86_64`, and `armeabi-v7a` via `cargo ndk` (`NDK 28.2.13676358`, `--release --features android-jni --offline`).
- Verified via `nm -D` that `libpdf_poc_rust.so` exports `nativeCreateCancelToken`, `nativeCancelToken`, `nativeDestroyCancelToken`, `nativeCompressPdf`, `nativeCompressPdfEx`, `nativeCompressPdfWithCancel`, `nativeImagesToPdf`, and `nativeImagesToPdfWithCancel`.
- Verified `readelf -W -l` reports `0x4000` (16 KB) `LOAD` alignment on all 3 ABIs.

### Batch 3.3 — Android Hardening & R8 Release Gate
- Added debug-only `StrictMode` (`ThreadPolicy.detectNetwork()` and `VmPolicy` closable/URI/activity leak detection) in `MainActivity.onCreate()`.
- Audited `AndroidManifest.xml` (`allowBackup="false"`, `isolatedProcess="true"` on `PdfiumIsolatedRenderService`, `tools:node="remove"` on `INTERNET` and broad storage permissions) and `res/xml/data_extraction_rules.xml` (excludes `job_staging` and `job_recovery.xml`).
- Built R8-minified release artifacts (`isMinifyEnabled = true`, `isShrinkResources = true`).

### Batch 3.4 — Final Multi-Reviewer Re-Audit & High-Severity Fixes
- Re-ran the 8-reviewer `multi-reviewer` workflow (`review_workflow.py`). `pdf-security`, `native-play-gate`, `ui-a11y-l10n`, and `media-qa-bench` all returned `PASS (0 findings)`.
- Resolved the remaining 2 `HIGH` and 2 security/storage `MED` findings before rebuilding the final `.aab`:
  1. **Bounded streaming JPEG APP1 stripper (`PdfBoxProcessor.kt`):** Replaced unbounded `input.readBytes()` + in-memory `ByteArrayOutputStream` duplication with O(1)-heap streaming `stripJpegApp1Stream` backed by a temp file with a `128 MB` stream ceiling (`finally { tempFile.delete() }`).
  2. **Cancel-vs-completion race (`job_models.dart`, `PlatformHostBridge.kt`):** Allowed `(JobStatus.cancelling, JobStatus.completed)` in `JobQueueValidator.canTransition` and guarded `PlatformHostBridge.cancelJob` so `COMPLETED` job staging is never deleted on late cancel.
  3. **Security policy parity (`pdf_security_policy.dart`):** Added `outputEncryptionPolicy` to `PdfSecurityContext` so `AuthRole.user` + `OutputEncryptionPolicy.preserveSource` fails closed (`ownerPasswordRequired`) for PDF-emitting operations, matching `JobExecutionEngine`.
  4. **ShareProvider staging filter (`ShareProvider.kt`):** Matched `StorageProvider.isForbiddenStagingArtifact` by rejecting `.active_attempt`, `.pre_staged`, and `ephemeral_work_*`.

---

## 2. Verification Results

| Check | Command | Result |
|---|---|---|
| Rust unit tests | `cargo test --offline` (`app/rust_poc`) | **PASS** (19/19 passed) |
| Rust license gate | `cargo deny --offline check licenses` | **PASS** (`licenses ok`, 1 `no-license-field` warning for `allo-isolate v0.1.27`) |
| Dart format & analyze | `dart format lib test` + `flutter analyze --no-fatal-infos` | **PASS** (39 files formatted, 0 errors/warnings; 24 SDK `deprecated_member_use` infos for `material.dart`) |
| Flutter test suite | `flutter test` (`app/`) | **PASS** (57/57 passed) |
| Android JVM unit tests | `./gradlew testDebugUnitTest` (`app/android/`) | **PASS** (`BUILD SUCCESSFUL`) |
| Release R8 AAB | `flutter build appbundle --release` | **PASS** (`app/build/app/outputs/bundle/release/app-release.aab`, 145.6 MB) |
| Release R8 APK | `flutter build apk --release` | **PASS** (`app/build/app/outputs/flutter-apk/app-release.apk`, 158.1 MB, built prior to the final 4 Batch 3.4 fixes) |
| Merged permissions | `aapt2 dump permissions app-release.apk` | **PASS** (0 `INTERNET`, 0 `MANAGE_EXTERNAL_STORAGE`, 0 `READ/WRITE_EXTERNAL_STORAGE`, 0 `READ_MEDIA_IMAGES`) |
| 16 KB zipalign | `zipalign -c -P 16 4 app-release.apk` | **PASS** (`ZIPALIGN_16KB_OK`) |
| 16 KB ELF alignment | `readelf -W -l` across APK `.so`s | **PASS** for all 12 64-bit `.so` files (`arm64-v8a`, `x86_64` at `0x4000` / `0x10000`; 32-bit `armeabi-v7a/libpdfium.so` is `0x1000`) |

---

## 3. Notes & Optional Follow-Ups
- **Rust `cargo audit`:** Not run offline because `/home/mkcodergr/.cargo/advisory-db/crates` is not cached locally.
- **On-device instrumentation (`connectedDebugAndroidTest`):** Pending USB install confirmation on the connected Android 16 device (`2505DRP06E`).
- **Remaining non-blocking `multi-reviewer` items:** Architectural refactor of `JobExecutionEngine.kt` (god-file split) and helper extraction in `home_screen.dart` / `PdfBoxGatekeeper.kt` plus 5 `LOW` code-hygiene items remain deferred as non-blocking cleanup.
