# ADR-001: Replaceable `PdfEngine`, `DocumentSession`, and `CompositePdfEngine` Architecture

- **Status:** Accepted (Wave-1 POC selects winning single or composite configuration via quantitative gates)
- **Date:** 2026-12-05
- **Spec References:** Sections 2, 14, 15, 16, 18; Appendix B (`v1.0.0` contracts)

---

## 1. Context and Problem Statement
Offline PDF Toolbox is a Flutter/Dart Android application (`minSdk 31`, `targetSdk 36`) delivering six MVP tools: Merge PDF, Split PDF, Organize PDF, Images to PDF, PDF to Images, and Compress PDF. No single candidate engine satisfies every security, rendering, memory, and compression requirement out of the box without trade-offs:

1. **`pdf_manipulator` (Dart / Rust FFI, MIT):** Provides turnkey `compress()`, `PdfImagePolicy`, `PdfEditor.reduceImages()`, and `PdfDeflate` on top of Rust `FileSource`/`FileSink` streaming (avoiding ART JVM heap ceilings). However, Section 14 warns that its permission handling may treat `/P` flags as viewer hints and open restricted PDFs identically with user or owner passwords—putting it at high risk of failing the Section 7 owner-password release gate.
2. **`PDFBox-Android` (Kotlin / JVM, Apache-2.0):** Provides trustworthy `AccessPermission.isOwnerPermission()` owner-vs-user authentication and `/P` flag inspection plus solid structural editing, **but** lacks rendering (`renderThumbnail`, `pdfToImages`), lacks Android-compatible JBIG2/JPX out of the box, runs inside the tight ART JVM heap (~192–256 MB on 3 GB phones), and has no turnkey Lossy XObject downsampling API.
3. **`pdfrx_engine` / `PDFium` (C++ / Dart FFI, MIT wrapper + BSD-3-Clause core):** Provides fast, accurate page/thumbnail rendering, **but** lacks text/vector-preserving Lossy recompression, exposes C++ parser CVEs, and is not thread-safe (causing global mutex contention between background jobs and UI scrolling).
4. **`Android PdfRenderer` (Android SDK):** Lacks password-protected PDF support on Android 12–14 (API 31–34; password support was added only in API 35) and relies on unpatched OEM PDFium binaries.

Additionally, the v1.0 specification omitted `DocumentSession` (`open`/`close`), causing repeated KDF/xref parsing per thumbnail and leaving `PdfEngine.cancel()` parameterless and ambiguous.

---

## 2. Decision Drivers
- **Zero Vendor Coupling (Sec 2, 15):** Flutter UI, use cases, and domain orchestration must never import third-party PDF types or leak native objects/exceptions.
- **Security Gate Non-Negotiability (Sec 7, 16):** Never entrust restricted-operation authorization to a library that cannot distinguish owner vs. user password authentication.
- **Memory Survival on 3 GB Devices (Sec 9, 16):** Avoid ART JVM heap OOMs during Lossy compression of `250–500 MB` image-heavy PDFs.
- **Interactive UI Responsiveness (Sec 5, 8):** Thumbnail previews in Organize PDF / Advanced Merge must never deadlock behind a long-running background compression job.
- **Binder IPC Safety (Sec 4, 15):** Never pass raw decoded bitmaps or large streams over `MethodChannel` (1 MB `TransactionTooLargeException` ceiling) or expose raw `ParcelFileDescriptor`s to UI/domain layers.

---

## 3. Considered Options
1. **Option A — Single-Engine Mandate (Force one library across all 6 tools):**
   - *Pros:* Simplest dependency graph.
   - *Cons:* Likely forces either compromising Sec 7 security (`pdf_manipulator` alone if Gate 1 fails) or writing weeks of custom CMYK/`/SMask` Lossy XObject recompression in Kotlin inside `PDFBox-Android` + still needing a separate renderer (`PDFium`).
2. **Option B — `PDFBox-Android` + `Android PdfRenderer`:**
   - *Pros:* Zero extra native `.so` files.
   - *Cons:* Fails MVP password requirements on Android 12–14 (API 31–34). **Rejected.**
3. **Option C — Gated POC Evaluating Single Engines + 4-Wrapper `CompositePdfEngine` (Selected):**
   - Run a 2-day Gate-1 spike on `pdf_manipulator`, plus `PDFBox-Android` and isolated `PDFium`.
   - Allow `CompositePdfEngine` (`PDFBox-Android` security gatekeeper + `pdf_manipulator` Rust heavy/Lossy ops + `isolatedProcess` `PDFium` rendering) if POC benchmarks confirm concrete advantage.

---

## 4. Decision Outcome
We adopt **Option C** with mandatory `v1.0.0` contract boundaries:

### 4.1 Mandatory Domain Boundaries
1. **`PdfEngine` (Domain Interface):** Exposes typed async operations (`merge`, `split`, `organize`, `imagesToPdf`, `pdfToImages`, `compress`) plus `inspect`, `authenticate`, `queryPermissions`, `renderThumbnail`, and per-job `cancel(String jobId)`. Accepts `PdfDataSource` / `PdfDataSink` (`FileDescriptorSource` or `StagedFileSource`), returning `Future<EngineOutcome<OperationResult>>` and progress callbacks.
2. **`DocumentSession` (Interactive Inspection/Thumbnail Handle):** Explicit `open`, `authenticate`, `queryPermissions`, `renderThumbnail`, `close` lifecycle bound to an immutable staged snapshot/digest, ensuring `close()` zeroes handles/secrets and preventing TOCTOU swaps across SAF providers.
3. **`PdfEngineCapabilities`:** Every `PdfEngineAdapter` publishes an explicit capability matrix (`canDistinguishUserVsOwnerAuth`, `preservesEncryptionOnOutput`, `ioMode`, `memoryProfile`, `cancellationGranularity`, `minAndroidApiLevel`, `supportedAbis`).

### 4.2 The 4-Wrapper `CompositePdfEngine` Topology
When `CompositePdfEngine` is used:
1. **`CompositePdfEngine` (Dart/Domain Router):** Always routes `inspect`, `authenticate`, and `queryPermissions` to **`PdfBoxAdapter`** first. Only after `PdfSecurityPolicy` returns `SecurityAllow` does it dispatch heavy execution to `PdfManipulatorAdapter` or rendering to `PdfrxAdapter`.
2. **`PdfBoxAdapter` (Kotlin + Pigeon `@HostApi`):** Wraps `PDFBox-Android` (`MemoryUsageSetting.setupTempFileOnly()`) for authoritative `/U` vs. `/O` role detection, `/P` flags, structural edits, and re-encryption post-pass when encryption preservation is required.
3. **`PdfManipulatorAdapter` (Dart FFI / Native Rust Wrapper):** Maps `StagedFileSource`/`StagedFileSink` to `pdf_manipulator`'s `FileSource`/`FileSink` and translates presets to `PdfImagePolicy` / `PdfEditor.reduceImages()` / `PdfDeflate`.
4. **`PdfrxAdapter` (Isolated `PDFium` Renderer):** Handles high-accuracy thumbnails and `pdfToImages` rendering inside an `android:isolatedProcess="true"` service (see ADR-003), writing compressed thumbnails to a bounded disk cache or Flutter `Texture` rather than returning raw RGBA bytes across Binder.

### 4.3 Excluded Candidates
- **Syncfusion**, **ComPDFKit** (commercial licensing conflicts with Sec 13).
- **MuPDF** (AGPL/commercial licensing conflicts with Sec 13).
- **Dart `pdf`** (creation-only; cannot manipulate existing PDFs).
- **Android `PdfRenderer`** (no password API on API 31–34; unpatched OEM PDFium).

---

## 5. Consequences
- **Positive:** Eliminates vendor lock-in; pairs `PDFBox-Android`'s strict security correctness with Rust's non-JVM-heap Lossy compression and `PDFium`'s rendering quality; eliminates UI thumbnail deadlocks.
- **Negative / Risks & Mitigations:**
  - *AAB Binary Size:* Combining `PDFBox-Android` + `BouncyCastle` + Rust `.so` + `libpdfium.so` increases size; mitigated via Google Play `.aab` ABI splits (`arm64-v8a`, `armeabi-v7a`, `x86_64`) and R8 minification.
  - *Double Staging on Composite:* `PDFBox` must close `PDDocument` before `pdf_manipulator` or `PDFium` opens the staged file so RAM/disk do not peak at `2x`.

---

## 6. Verification Gates (Wave-1 POC)
- Run identical shared contract tests (`CT-01..CT-12`, `ADV-01..ADV-09`) against every adapter and `CompositePdfEngine`.
- Verify `pdf_manipulator` 2-day Gate-1 owner-auth result; enforce `PDFBox` gatekeeper ordering in `CompositePdfEngine` via integration tests that fail if `pdf_manipulator` is ever invoked before `PdfSecurityPolicy` approval.

### Wave-1 POC Gate Outcome (2026-12-06)
- **Standalone Auth Gate:** `pdf_manipulator` (`pdf_oxide`) failed standalone Sec 7 owner-vs-user authorization fidelity, confirming `CompositePdfEngine` (`PdfBoxAdapter` gatekeeper before Rust/`PDFium`) as mandatory.
- **Rust Memory Streaming Patch:** Upstream `pdf_oxide` `DocumentEditor::open(path)` calls `std::fs::read(path)`, spiking Native Heap to `485,690 KB` (`BM-03`) and `898,184 KB` (`BM-05`) on Android 13. `scripts/prepare_native_deps.sh` dynamically applies [`scripts/patches/pdf_oxide_streaming.patch`](../scripts/patches/pdf_oxide_streaming.patch) (`open_streaming_bounded(path, 8 MiB)`), cutting Android 13 Peak PSS to `199,379 KB` (`BM-03`, `-58.9%`) and `349,152 KB` (`BM-05`, `-61.1%`). See [`docs/NATIVE_DEPS_AND_PATCHES.md`](../docs/NATIVE_DEPS_AND_PATCHES.md) and [`tools/spikes/WAVE1_GATE_REPORT.md`](../tools/spikes/WAVE1_GATE_REPORT.md).
