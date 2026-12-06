# ADR-003: Kotlin `WorkManager` Queue Drainer, `targetSdk 36`, and `isolatedProcess` Native PDFium

- **Status:** Accepted (`WorkManager`-to-Rust bridge benchmarked in Wave-1 POC)
- **Date:** 2026-12-05
- **Spec References:** Sections 1, 8, 13, 14, 15, 16; Appendix B (`BackgroundJobRunner`, `NotificationProvider`)

---

## 1. Context and Problem Statement
Section 8 requires single-active-job queuing, background execution when minimized or screen-off, ongoing/completion notifications, and safe manual recovery after process death. Meanwhile:
1. Defining `PdfEngine` and `BackgroundJobRunner` purely in Dart creates a runtime split-brain when Android destroys the UI `Activity` / `FlutterEngine`, and conflicts with `PDFBox-Android` running in Kotlin.
2. Google Play 2026/2027 compliance requires `targetSdk 36` (and Edge-to-Edge UI on API 35+), explicit Android 14+ `foregroundServiceType`, Android 15+ 6-hour timeout handling (`Service.onTimeout()`), Android 13+ `POST_NOTIFICATIONS` permission handling, and Android 12+ background FGS launch compliance (`ForegroundServiceStartNotAllowedException`).
3. Running C++ `PDFium` (`pdfrx_engine`) in the main app process exposes in-memory passwords and SAF grants to native parser CVEs (`SIGSEGV`/heap exploits) and blocks UI thumbnail scrolling behind PDFium's non-thread-safe global lock.

---

## 2. Decision Drivers
- **Android 12–16 Reliability (Sec 1, 8, 16):** Must run reliably across the user's **Android 13 (API 33)** and **Android 16 (API 36)** hardware plus `minSdk 31` (Android 12).
- **Play Console Compliance:** Avoid `SPECIAL_USE` FGS rejection and avoid `DATA_SYNC` semantic mismatch with strictly offline processing.
- **Parser Fault Isolation:** Prevent malformed PDFs in C++ `PDFium` from corrupting the main app process or deadlocking UI thumbnails.
- **Single-Active-Job Guarantee (Sec 8):** Drain queued jobs continuously without hitting Android 12+ background FGS start prohibitions between Job 1 and Job 2.

---

## 3. Considered Options
1. **Option A — Dart-Owned Background Isolate (`FlutterEngineGroup` + FGS) Only:**
   - *Pros:* Pure Dart orchestration.
   - *Cons:* Forces Kotlin `PDFBox-Android` calls back across platform channels from a headless Dart VM and increases idle RAM footprint (~40–60 MB extra).
2. **Option B — In-Process `PDFium` inside Kotlin `WorkManager`:**
   - *Pros:* Simplest native call path.
   - *Cons:* Exposes main process memory/credentials to C++ PDFium CVEs and cannot hard-kill a wedged native C++ parse loop on cancel without killing the whole app/queue.
3. **Option C — Kotlin `WorkManager` Queue Drainer + `mediaProcessing` FGS + `android:isolatedProcess="true"` PDFium Service (Selected):**
   - Kotlin `WorkManager` foreground worker owns queue draining, SAF/staging I/O, and notifications.
   - C++ `PDFium` runs inside an `android:isolatedProcess="true"` FD-in/FD-out Binder service.
   - Wave-1 POC benchmarks headless `FlutterEngineGroup` vs. direct Rust JNI (`uniffi`/`jni-rs`) for invoking `pdf_manipulator`'s Rust engine from Kotlin `WorkManager`.

---

## 4. Decision Outcome

### 4.1 SDK & Background Execution Architecture
- **SDK Pins:** `minSdk = 31` (Android 12), `compileSdk = 36`, `targetSdk = 36` (Android 16).
- **Continuous Queue-Draining Worker:** A single `WorkManager` `CoroutineWorker` promoted via `setForeground(ForegroundInfo(..., FOREGROUND_SERVICE_TYPE_MEDIA_PROCESSING))` drains all `queued` jobs sequentially until the queue is empty—preventing Android 12+ `ForegroundServiceStartNotAllowedException` when transitioning from Job 1 to Job 2 while screen-off.
- **API 35+ 6-Hour Timeout Handling:** Implement `Service.onTimeout()` / worker cancellation hooks to cleanly stop work within the OS grace window, flush minimal recovery state, mark the active job `interrupted`, and call `stopSelf()`—never crashing with `ForegroundServiceDidNotStopWithinTimeoutException`.
- **Android 13+ Notifications (`NotificationProvider`):** Request `POST_NOTIFICATIONS` contextually when launching the first background-capable job. If denied, continue job execution cleanly without crashing (surface in-app progress/cancel UI). Use `.setOnlyAlertOnce(true)`, `.setSilent(true)` on progress updates, and `VISIBILITY_PRIVATE` with a filename-free `publicVersion`.

### 4.2 `android:isolatedProcess="true"` Native PDFium Sandbox
- Declare a dedicated service (`PdfiumIsolatedRenderService`) with `android:isolatedProcess="true"` and `android:exported="false"`.
- **Zero Filesystem/Network/SAF Access:** Android enforces process-level isolation; the service receives only duplicated read-only input `ParcelFileDescriptor`s and an output temp/pipe FD over Binder AIDL, renders pages/thumbnails with **V8/JS and XFA compiled out**, and returns completion status.
- **Watchdog & Cancellation:** If `cancel(jobId)` exceeds the safe-release deadline (`<= 5 s` hard timeout) or a malformed PDF hangs C++ `PDFium`, the parent worker unbinds/terminates the isolated process cleanly, deletes temp buffers, marks the job `cancelled`, and advances the queue without crashing the main UI or losing `WorkManager` state.
- **UI vs. Job Separation:** UI thumbnails use a dedicated short-lived `DocumentSession` pool/service priority so background batch jobs never starve interactive page scrolling.

### 4.3 `WorkManager` &harr; Rust Bridge (Wave-1 POC Decision Criterion)
Wave-1 POC will benchmark both approaches for calling `pdf_manipulator`'s Rust engine from Kotlin `WorkManager`:
1. **Headless `FlutterEngineGroup` + Pigeon `@FlutterApi`:** Fastest POC wiring using existing Dart `pdf_manipulator` package APIs.
2. **Direct Kotlin JNI (`jni-rs` / `uniffi`) to the MIT Rust Core:** Preferred for production if the Rust crate is directly accessible and saves >= 30–50 MB peak PSS on Tier-1 (`3 GB`) devices.

**Wave-1 POC Selection Outcome (2026-12-06): Direct Kotlin JNI Selected.**
- On Android 16 (`2505DRP06E`), Direct Rust JNI measured `68,067 KB` Total PSS vs. a `+135,363 KB` PSS delta for `FlutterEngineGroup`, clearing the `>= 30–50 MB` savings threshold.
- Isolated `PDFium` (`android:isolatedProcess="true"`) achieved `107 ms` cancel-watchdog recovery (`<= 5 s` gate) and `0` FD drift across cancel cycles.
- Rust `libpdf_poc_rust.so` links `pdf_oxide` statically with [`scripts/patches/pdf_oxide_streaming.patch`](../scripts/patches/pdf_oxide_streaming.patch) (`open_streaming_bounded`, 8 MiB object cache), built dynamically via [`scripts/prepare_native_deps.sh`](../scripts/prepare_native_deps.sh). See [`docs/NATIVE_DEPS_AND_PATCHES.md`](../docs/NATIVE_DEPS_AND_PATCHES.md).

---

## 5. Consequences
- **Positive:** Eliminates `ForegroundServiceStartNotAllowedException` across queued jobs; isolates C++ PDFium parser vulnerabilities from passwords and SAF URIs; guarantees bounded cancellation recovery (`<= 5 s`) even on malformed infinite-loop PDFs; compliant with Android 13 and Android 16 targets.
- **Negative / Risks & Mitigations:**
  - *Binder AIDL Complexity:* Passing FDs into `isolatedProcess` requires strict `ParcelFileDescriptor` close/ownership discipline (`use {}` blocks) to prevent FD leaks.
  - *Play Console FGS Review:* `FOREGROUND_SERVICE_TYPE_MEDIA_PROCESSING` requires an accurate Play Console declaration and video walkthrough showing user-initiated conversion/compression + persistent notification.

---

## 6. Verification Gates
- Test multi-job background queue transition (`Job 1 -> Job 2`) with screen off on both **Android 13** and **Android 16** hardware.
- Test `POST_NOTIFICATIONS` granted and denied states on Android 13+.
- Simulate `Service.onTimeout()` on API 35/36 and verify clean transition to `interrupted` state (0 crashes).
- Run `ADV-01..ADV-02` (malformed PDFs, stream bombs) against `PdfiumIsolatedRenderService`: assert main process survives with 0 `SIGSEGV`, `<= 5 s` recovery, and `<= +2 FDs` drift after 20 cancel cycles.
