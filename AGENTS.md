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
