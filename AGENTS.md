---
description: Core product, architecture, security, Android/Flutter, and Wave-1 POC engineering rules for Offline PDF Toolbox (compatible with Antigravity CLI and Codex).
---

# AGENTS.md — Offline PDF Toolbox

## 1. Authoritative Baseline (Read Before Coding)
- **Canonical Specification:** `offline_pdf_toolbox_product_and_technical_specification_v1.2.pdf` (and `.docx`). Do **not** rely on the original v1.0 PDF, which dropped all 10 tables during export.
- **Architecture Decision Records:** `adrs/README.md` and `adrs/ADR-001` through `adrs/ADR-007`.
- **Target Scope:** Offline, free, ad-free Android utility (`minSdk 31`, `compileSdk`/`targetSdk 36`, Google Play only) built with Flutter/Dart + Kotlin/native Android. Six MVP tools only: **Merge PDF**, **Split PDF**, **Organize PDF**, **Images to PDF**, **PDF to Images**, and **Compress PDF**.
- **Explicit Non-Goals (MVP):** No cloud/network processing, no persistent document library or file scanning, no OCR, camera scanner, form filling, signatures, annotations, text/image editing, TIFF/BMP formats, or new password-creation UI (`ADR-002`, `ADR-006`). Do **not** add `ioannisa/KSafe` in MVP (`ADR-006`).

## 2. Non-Negotiable Architecture & Security Invariants

### 2.1 Engine Isolation & Composite Security Order (`ADR-001`, `ADR-002`)
- Flutter UI, use cases, and job orchestration must depend **only** on first-party Dart `PdfEngine`, `DocumentSession`, `PdfSecurityPolicy`, and `v1.0.0` domain models. Never import vendor PDF libraries (`PDFBox`, `pdf_manipulator`, `PDFium`) or leak raw exceptions/`ParcelFileDescriptor`s above the adapter boundary.
- **Composite Gatekeeper Rule:** Under `CompositePdfEngine`, `PdfBoxAdapter` must **always** run `authenticate` + `queryPermissions` + `PdfSecurityPolicy` evaluation **before** `pdf_manipulator` (Rust) or `PDFium` touches the file. Never infer authorization from a library's ability to mutate a PDF.
- **Fail-Closed Auth:** Engines that cannot distinguish `owner` vs. `user` authentication role must fail closed (`ownerRoleUnverifiable`) on restricted operations.
- **Output Encryption Inheritance:** Owner-unlocked `Split`/`Organize`/`Compress` outputs preserve source encryption and `/P` permissions by default (with an optional owner-only toggle to emit decrypted output). Mixed-encryption `Merge`s are refused unless owner-authenticated with explicit output protection choice.

### 2.2 Secret Hygiene (`ADR-002`)
- Never attach passwords to `OperationRequest`, `Job`, `JobRecoveryMetadata`, `DiagnosticDetails`, or logs.
- Passwords live solely in transient `OperationCredentials` (`Uint8List`/`ByteArray`), zeroized in `finally` blocks (Dart/Kotlin) and Rust `zeroize`.
- Always re-prompt for passwords on manual restart of `interrupted` jobs (`JobStatus.awaitingAuth`). Apply `IME_FLAG_NO_PERSONALIZED_LEARNING` and disable Autofill on password inputs.

### 2.3 Background Execution & Native Sandboxing (`ADR-003`)
- Kotlin `WorkManager` foreground worker (`FOREGROUND_SERVICE_TYPE_MEDIA_PROCESSING`) owns the single-active-job queue, SAF/staging I/O, and notifications. Handle `Service.onTimeout()` by transitioning active jobs cleanly to `interrupted`.
- Isolate C++ `PDFium` inside an `android:isolatedProcess="true"` FD-in/FD-out service with **V8/JS and XFA compiled out**.
- Never pass raw decoded bitmaps or large byte streams over `MethodChannel` (1 MB Binder ceiling); write thumbnails to bounded disk cache or Flutter `Texture`.
- Bound `cancel(jobId)` safe-release waits with a `<= 5 s` watchdog timeout.

### 2.4 SAF, Two-Phase Output & Retention (`ADR-004`, `ADR-005`)
- Use Android SAF (`content://`) only; never assume filesystem paths. Reject `file://` and own `${applicationId}.fileprovider` URIs on inputs.
- **Two-Phase Post-Save:** Write job outputs to protected internal `filesDir/job_staging/<jobId>/` (never `cacheDir` or `getExternalCacheDir()`). Commit to SAF (`ACTION_CREATE_DOCUMENT` / `ACTION_OPEN_DOCUMENT_TREE`) only on Results `Save`.
- **Risk-Tiered Retention:** Retain unencrypted-source or still-PDF-encrypted completed unsaved outputs for 24 hours; **purge unencrypted outputs derived from encrypted PDFs upon app exit / session end**. Resolved job history stays session-only.
- **Filename & Zip-Slip Safety:** Sanitize `{name}`, `{part}`, and `DISPLAY_NAME` (strip `/`, `\`, `\0`, control chars, `U+202E`, `..`), enforce canonical staging containment, validate flat `ZipEntry` paths, and block custom multi-file patterns missing `{page}`/`{part}`.

### 2.5 Image Pipeline, Compression & Metadata (`ADR-005`)
- **Images to PDF:** Normalize EXIF Orientation `1..8` first; apply **Fit Image at 150 DPI** (`pt = px * 72 / 150`, clamped proportionally to `<= 14,400 pt`); composite PNG/WebP alpha onto white for JPEG; enforce `Custom` bounds (`72–600 DPI`, `Q 10–100`, max `8,192 px / 50 MP`).
- **Metadata:** `Remove` performs a full non-incremental GC rewrite stripping `/Info`, root + object XMP, `/PieceInfo`, `/Thumb`, and camera EXIF/GPS. `Merge Preserve` inherits Info/XMP from the **first** input PDF.

### 2.6 Offline, Play Policy, A11y & Localization (`ADR-006`, `ADR-007`)
- Strip `android.permission.INTERNET`, `MANAGE_EXTERNAL_STORAGE`, `READ_EXTERNAL_STORAGE`, and `READ_MEDIA_IMAGES` via `tools:node="remove"` in main manifest; set `android:allowBackup="false"` + API 31+ `dataExtractionRules`.
- All native `.so` files must pass **16 KB ELF alignment** (`ALIGN 0x4000`). Include an in-app Open-Source Licenses & Third-Party Notices viewer (`PDFium` BSD-3-Clause + FreeType `FTL`/IJG/ICU, `PDFBox` Apache-2.0, Rust MIT).
- Never mark ticking timers `liveRegion: true` for TalkBack; use `Move Earlier` / `Move Later` + `customSemanticsActions`; enforce `>= 48dp` touch targets, `200%` font scaling, `FLAG_SECURE` on password/preview screens, and `VISIBILITY_PRIVATE` notifications.
- Adapters and platform services must emit typed enum keys + args—**never hardcoded English prose**—so `.arb` / `res/values-el/` Greek (`el`) localization works cleanly.

## 3. Two-Wave Work Protocol (Section 18)
1. **Wave 1 (Current Gate):** Freeze `v1.0.0` Dart/Pigeon contracts, assemble the `BM-01..BM-07` + adversarial corpus, and benchmark candidate engines (`pdf_manipulator` 2-day Gate-1 spike, `PDFBox-Android`, isolated `PDFium`, `CompositePdfEngine`, plus `FlutterEngineGroup` vs. direct Rust JNI) on Android 13, Android 16, and a 3 GB Tier-1 emulator.
2. **Wave 2 (Gated):** Do **not** lock production adapters or start full UI/platform feature builds until Wave-1 POC gates (`Sec 7` owner-auth, `Tier-1 <= 320 MB PSS`, `SSIM`, `16 KB ELF`, `R8`) pass.

## 4. On-Demand Workspace Skills
Load these skills in `.agents/skills/` when performing their specific workflows:
- `poc-engine-gate` — Running/evaluating Wave-1 PDF engine POC benchmarks and Gate-1 security checks.
- `android-security-release-gate` — Auditing manifests, 16 KB ELF alignment, R8 builds, metadata scrubbing, and FD/memory leaks.
- `v1-contract-sync` — Updating `v1.0.0` domain contracts, ADRs, and Spec v1.2 consistently.
- `multi-reviewer` — Running the layered 8-reviewer audit (`clean-code`, `appsec-general`, and 6 ADR/domain reviewers); see `docs/MULTI_REVIEWER_GUIDE.md`.

## 5. Engineering Lessons & Verified Workflows (Phase 2–3)

### 5.1 Rust JNI & Native Build Rules
- Whenever JNI signatures change in `app/rust_poc/src/lib.rs` (e.g., `*WithCancel` or `native*CancelToken`), **rebuild all 3 Android ABIs** (`arm64-v8a`, `x86_64`, `armeabi-v7a`) into `app/android/app/src/main/jniLibs` via `cargo ndk -t arm64-v8a -t x86_64 -t armeabi-v7a -P 31 -o ../android/app/src/main/jniLibs build --release --features android-jni --offline` with NDK `28.2.13676358`, and verify exported symbols (`nm -D`) + 16 KB ELF alignment (`readelf -W -l` showing `0x4000` / `0x10000` on `arm64-v8a` and `x86_64`).
- `DefaultNativeRustBridge` guards against missing `*WithCancel` symbols via `UnsatisfiedLinkError` fallback, but release builds must ship matching `.so` binaries.

### 5.2 Gatekeeper, Security & Metadata Hygiene
- **Session vs. Operation Gating (`CompositePdfEngine`):** `openSession` must fail closed on `EncryptionScheme.unsupported` and `AuthRole.unknown`, but allow `AuthRole.none` to open an unauthenticated `DocumentSession` so callers can invoke `DocumentSession.authenticate`. `renderThumbnail`, `queryPermissions`, and all mutation ops remain gated.
- **AuthRole.user + Preserve Source:** Both Dart `PdfSecurityPolicy` and Kotlin `JobExecutionEngine` must fail closed (`ownerPasswordRequired`) for PDF-emitting operations when `AuthRole.user` is paired with `OutputEncryptionPolicy.preserveSource`.
- **Bounded Streaming Metadata Scrubbing:** Never call `readBytes()` on untrusted PDF image/DCT streams (`PdfBoxProcessor.stripJpegApp1FromStream`). Stream through bounded chunks (`128 MB` ceiling) using `filesDir/job_staging/ephemeral_work` temp files cleaned in `finally`.
- **Layer Boundaries:** Keep `PDDocument` / `OpenableColumns` out of `PlatformHostBridge`; route PDF decryption through `PdfBoxGatekeeper` and SAF metadata queries through `StorageProvider`. Keep `StorageProvider.isForbiddenStagingArtifact` and `ShareProvider.isForbiddenStagingArtifact` in sync (reject `.job_manifest`, `.purge_on_session_end`, `.staged_inputs`, `.active_attempt`, `.pre_staged`, and `ephemeral_work_*`).

### 5.3 Queue Lifecycle, Cancellation & Attempt Isolation
- **Single-Active-Slot vs. Winding-Down Attempts:** While a cancelled native task is still running (`!task.isCompleted`), `QueueDrainer` must keep `activeJobId` held and defer `cleanupCancelledJob` to `task.invokeOnCompletion`, invoking `onDeferredSlotFreed()` so queued jobs are re-enqueued via `WorkManager`. On `Service.onTimeout()` (`INTERRUPTED`), `pollNextQueued()` must still allow restarting the job on a fresh `attemptToken` while `windingDownAttemptsByJobId` fences cleanup of the prior attempt.
- **Cancel-vs-Completion Parity:** Keep Dart `JobQueueValidator.canTransition` and Kotlin `JobQueueRepository.canTransition` aligned (`QUEUED -> FAILED`, `QUEUED -> INTERRUPTED`, `CANCELLING -> COMPLETED`). `markCompleted` / `markFailed` must never overwrite `INTERRUPTED` or terminal states, and `PlatformHostBridge.cancelJob` must never delete staging for `JobStatusDto.COMPLETED`.

### 5.4 Naming, Truncation & Verification Commands
- `NamingPolicy.sanitizeSegment` and `renderUniqueFilename` must trim whitespace/dots after stripping leading dots, reject underscore-only stems, and budget stem truncation so `stem + _<suffix> + extension` stays `<= 120` chars.
- **Standard Verification Commands:**
  - Rust: `cd app/rust_poc && cargo test --offline && cargo deny --offline check licenses`
  - Flutter: `cd app && dart format lib test && flutter analyze --no-fatal-infos && flutter test` *(note: `--no-fatal-infos` ignores Flutter 3.50+ SDK `material.dart` deprecation `info`s)*
  - Android unit tests: `cd app/android && ./gradlew testDebugUnitTest`
  - Release Play gate: `cd app && flutter build appbundle --release && flutter build apk --release`, then `aapt2 dump permissions`, `zipalign -c -P 16 4`, and `readelf -W -l`.
