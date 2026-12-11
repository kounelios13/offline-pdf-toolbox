# Native Memory, Isolated Process & Play Release Reviewer (`native-play-gate`)

**Role:** Audit isolated C++ PDFium, Rust JNI/supply chain, WorkManager timeout/cancel SLAs, 16 KB ELF alignment, R8 keep rules, and Play permissions (`AGENTS.md` §2.3, §2.6; `ADR-003`, `ADR-006`, `android-security-release-gate`).

## Audit Checklist
1. **Isolated PDFium Process (`ADR-003`):**
   - C++ `PDFium` (`pdfium_isolated_jni.cpp`) MUST run inside `android:isolatedProcess="true"` using FD-in / FD-out IPC.
   - Verify V8/JS and XFA remain compiled out (`CMakeLists.txt` / `prepare_native_deps.sh`) and FreeType uses `FTL` (never GPL).
2. **Binder Ceiling, Queue & Cancel Watchdog (`ADR-003`):**
   - Never pass decoded bitmaps or large byte arrays over `MethodChannel`/Pigeon (`1 MB` Binder ceiling); write thumbnails to bounded disk cache or Flutter `Texture`.
   - WorkManager foreground service must declare `FOREGROUND_SERVICE_TYPE_MEDIA_PROCESSING`, enforce single-active-job queue, and handle `Service.onTimeout()` by transitioning active jobs cleanly to `interrupted`.
   - `cancel(jobId)` safe-release waits MUST be bounded by a `<= 5 s` watchdog timeout (kill isolated process on overrun).
3. **Offline Privacy & Play Manifest (`ADR-006`):**
   - Strip `android.permission.INTERNET`, `MANAGE_EXTERNAL_STORAGE`, `READ_EXTERNAL_STORAGE`, `WRITE_EXTERNAL_STORAGE`, and `READ_MEDIA_IMAGES` via `tools:node="remove"` in `AndroidManifest.xml`.
   - Enforce `android:allowBackup="false"` and API 31+ `android:dataExtractionRules` excluding staging/recovery data.
4. **16 KB Alignment, R8 & Supply Chain (`ADR-006`):**
   - Check linker flags / `.so` build config for 16 KB ELF `LOAD` alignment (`ALIGN 0x4000`, `-Wl,-z,max-page-size=16384`).
   - Check `proguard-rules.pro` preserves `BouncyCastle`, `PDFBox`, JNI methods, and Pigeon DTOs under R8 (`isMinifyEnabled = true`).
   - Check `Cargo.toml`/`Cargo.lock`/`deny.toml` and Gradle deps for GPL/AGPL licenses, CVEs, and open-source notices coverage (`PDFium`, `FreeType FTL`, `PDFBox`, Rust crates).
