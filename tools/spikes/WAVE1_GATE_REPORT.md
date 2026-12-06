# Wave-1 POC & Gate-1 Verification Report

**Date:** 2026-12-06  
**Baseline:** `offline_pdf_toolbox_product_and_technical_specification_v1.2.pdf` & `adrs/ADR-001..ADR-007`

---

## 1. Completed Wave-1 Gates (Verified by Execution)

| Gate / Artifact | Outcome | Observed Evidence |
|---|---|---|
| **Corpus Generation** (`tools/corpus/generate_corpus.py --include-large`) | **PASS** | Generated 25 fixtures in `tools/corpus/out/`: `BM-01`, `BM-02`, `BM-03` (`305.6 MB / 120 pp`), `BM-04` (`71.4 MB / 5 pp`), `BM-05` (`569.0 MB / 500 pp`), `BM-06` (EXIF `1..8`, alpha PNG, WebP, spoofed TIFF/BMP), `ADV-01..ADV-03`, and 5 `BM-07` encrypted PDFs (`RC4-40`, `RC4-128`, `AES-128`, `AES-256`) via `qpdf 11.9.0`. |
| **v1.0.0 Dart Contracts & Pigeon** (`app/lib/src/domain/`, `app/pigeons/`) | **PASS** | `dart run pigeon` generated Dart + Kotlin DTOs (`PdfEngineApi.g.kt`, `pdf_engine_api.g.dart`). `flutter analyze`: **0 issues**. `flutter test`: **15/15 passed**. |
| **`PDFBox-Android 2.0.27.0` Gatekeeper (`BM-07`)** (`PdfBoxGatekeeperTest`) | **PASS** | `:app:testDebugUnitTest`: **2/2 tests passed, 0 skipped**. Correctly distinguished `USER` vs `OWNER` vs `NONE` across `RC4_40`, `RC4_128`, `AES128`, and `AES256R6`, verified `/P` restrictions, and verified `ByteArray` zeroization. |
| **Gate-1 `pdf_manipulator 6.0.9` (`pdf_oxide 0.3.78`) Spike** (`tools/spikes/pdf_manipulator_gate1/`) | **GATE-1 INELIGIBLE STANDALONE** | Empirical run on `BM-07`: `userHandle.encryption == ownerHandle.encryption` and `Pdf().compress()` succeeded (`userCompressSucceeded=true`) with `UserPass123!` even though `canModify == false` across `RC4-40/128`, `AES-128`, and `AES-256`. Confirms `pdf_manipulator` **must only run behind `PdfBoxAdapter`** in `CompositePdfEngine`. |
| **Lossy & Lossless SSIM Benchmark** (`tools/spikes/run_ssim_benchmark.py`) | **PASS** | Measured mean Y-channel SSIM (`2400x1800` @ 450 DPI source rendered via PDFium): **Lossless `1.0000`** (`>= 1.00`, `99.99%` size), **High (300/92) `1.0000`** (`>= 0.92`, `99.99%` size), **Medium (150/80) `0.9564`** (`>= 0.85`, `19.97%` size, `104 ms`), **Low (96/60) `0.9077`** (`>= 0.75`, `8.52%` size, `55 ms`). |
| **`pdfrx_engine 0.10.0` / `chromium/8125` PDFium Audit** (`tools/spikes/pdfrx_gate1/`) | **CRITICAL BITMASK BUG FOUND** | Rendered `BM-01` page 1 (`1275x1650`) in `34 ms` and rejected `ADV-01` cleanly. **Critical finding:** `pdfrx_engine`'s `PdfPermissions` checks bit `4`/Print for `allowsCopying` and bit `16`/Extract for `allowsPrinting`, falsely reporting `allowsCopying=true` on `BM-07_aes256_restricted.pdf`. `libpdfium.so` has zero `v8::internal` / `CXFA_` strings and `0x4000` (16 KB) ELF alignment. |
| **Reproducible Rust `pdf_poc_rust` + Streaming `pdf_oxide` Patch & 16 KB ELF** (`app/rust_poc/`, `scripts/prepare_native_deps.sh`) | **PASS** | Dynamically hydrated `pdf_oxide` + `tiny_skia` into gitignored `app/third_party/`, applied `scripts/patches/pdf_oxide_streaming.patch` (`PdfDocument::open_streaming_bounded(..., 8 MB)` + streaming `edit_save_with_options`), verified SHA-256 `chromium/8125` `libpdfium.so`, and enforced via Gradle `:app:verifyNativeDeps`. `cargo test`: **2/2 passed**. `cargo ndk -t arm64-v8a -t x86_64 -t armeabi-v7a -P 31 build --release --features android-jni`: `readelf -l` confirmed **`0x4000` (16 KB) `LOAD` alignment**. See [NATIVE_DEPS_AND_PATCHES.md](../../docs/NATIVE_DEPS_AND_PATCHES.md). |
| **R8 Release APK + Offline Permissions + 16 KB Alignment** (`app/`) | **PASS** | `flutter build apk --release` (`isMinifyEnabled = true`, Room `WorkDatabase_Impl` + `jp2` rules) built `app-release.apk` (`70.2 MB` with 3-ABI `libpdfium.so`). `aapt2 dump permissions`: **0** `INTERNET`/storage perms. `zipalign -c -P 16 4`: **PASS**. Cold-launched on `emulator-5554`: `66,213 KB` Total PSS, `1,964 KB` Java Heap. |

---

## 2. Three-Target Device Matrix (`Wave1OnDeviceGateTest`, 6/6 Passed on All 3)

| Target | Suite Result | Isolated PDFium (20 cycles) | Direct Rust JNI (`PdfOxideJniBridge`) | `FlutterEngineGroup` Spawn |
|---|---|---|---|---|
| **Tier-1 3 GB Emulator** (`tier1_3gb_api36`, API 36.1 `x86_64`) | **6/6 PASS** | `524 ms` total (`26.2 ms/page`), `fdDrift = 0` | `339 ms`, **Total PSS `64,477 KB` (~63.0 MB)** (`+10,820 KB` delta) | `1,153 ms`, **`+126,586 KB` (+123.6 MB) delta** |
| **Android 13 Physical** (`2209116AG`, `arm64-v8a`, `7.75 GB`) | **6/6 PASS (`1.96 s`)** | `105 ms` total (`5.25 ms/page`), `fdDrift = 0` | `184 ms`, **Total PSS `74,872 KB` (~73.1 MB)** (`+7,348 KB` delta) | `693 ms`, **`+123,328 KB` (+120.4 MB) delta** |
| **Android 16 Physical** (`2505DRP06E`, `arm64-v8a`, `7.88 GB`) | **6/6 PASS (`2.54 s`)** | `365 ms` total (`18.25 ms/page`), `fdDrift = 0` | `212 ms`, **Total PSS `68,067 KB` (~66.5 MB)** (`+9,479 KB` delta) | `778 ms`, **`+135,363 KB` (+132.2 MB) delta** |

**ADR-003 Bridge Decision (#9):** **Direct Rust JNI (`PdfOxideJniBridge`) is selected** for Wave 2 across all targets—saving **`116–124 MB` of Total PSS** and eliminating `0.69–1.15 s` of cold engine spawn overhead compared to spawning a headless `FlutterEngineGroup`.

---

## 3. Three-Target Heavy Scale & Lifecycle Benchmarks (`Wave1HeavyScaleTest`)

| Target | `BM-04` (`71.4 MB`, 5 pp) | `BM-03` (`305.6 MB`, 120 pp) | `BM-05` (`569.0 MB`, 500 pp) | Watchdog & `POST_NOTIFICATIONS` |
|---|---|---|---|---|
| **Tier-1 3 GB Emulator** (`tier1_3gb_api36`) | **PASS** — `9.87 s`, out `15.2 MB` (`0.21x`), `PDFium` `1,459 ms` (`fdDrift=0`), Peak PSS `58,594 KB` (~`57.2 MB`) | **PASS** — `36.36 s`, out `97.4 MB` (`0.32x`), `PDFium` `810 ms` (`fdDrift=0`), Peak PSS `91,861 KB` (~`89.7 MB`) | **PASS** — `61.60 s`, out `200.4 MB` (`0.35x`), `PDFium` `371 ms` (`fdDrift=0`), Peak PSS `87,358 KB` (~`85.3 MB`) | **PASS** (`110 ms`) |
| **Android 13 Physical** (`2209116AG`, **Before Streaming Fix**) | **PASS** — `5.01 s`, `212,873 KB` Peak PSS (`jniNativeKb 164,706 KB`) | **PSS FAIL** — `485,690 KB` Peak PSS (`jniNativeKb 429,048 KB`) via `std::fs::read` | **PSS FAIL** — `898,184 KB` Peak PSS (`jniNativeKb 824,641 KB`) via `std::fs::read` | **PASS** (`107 ms`) |
| **Android 13 Physical** (`2209116AG`, **After Streaming Fix**) | **PASS** — `5.09 s`, out `15.2 MB` (`0.21x`), `PDFium` `796 ms` (`fdDrift=0`), **Peak PSS `132,298 KB` (~`129.2 MB` <= 320 MB)** (`jniTotalPss 119,218 KB`, `jniNative 71,559 KB`) | **PASS** — `19.73 s`, out `97.3 MB` (`0.32x`), `PDFium` `316 ms` (`fdDrift=0`), **Peak PSS `199,379 KB` (~`194.7 MB` <= 320 MB)** (`jniNative 130,388 KB`, **`-58.9%` PSS**) | **PASS** — `41.23 s`, out `200.4 MB` (`0.35x`), `PDFium` `181 ms` (`fdDrift=0`), **Peak PSS `349,152 KB` (~`340.9 MB` <= 380 MB)** (`jniNative 268,432 KB`, **`-61.1%` PSS**) | **PASS** (`107 ms`) |
| **Android 16 Physical** (`2505DRP06E`, **After Streaming Fix**) | **PASS** — `5.69 s`, out `15.2 MB` (`0.21x`), `PDFium` `882 ms` (`fdDrift=-1`), **Peak PSS `131,768 KB` (~`128.7 MB` <= 320 MB)** (`jniTotalPss 55,820 KB`, `jniNative 6,901 KB`) | **PASS** — `22.97 s`, out `97.3 MB` (`0.32x`), `PDFium` `331 ms` (`fdDrift=0`), **Peak PSS `94,973 KB` (~`92.7 MB` <= 320 MB)** (`jniNative 38,559 KB`) | **PASS** — `48.22 s`, out `200.4 MB` (`0.35x`), `PDFium` `206 ms` (`fdDrift=0`), **Peak PSS `90,770 KB` (~`88.6 MB` <= 380 MB)** (`jniNative 28,119 KB`) | **PASS** (`107 ms`) |

Post-streaming verification (`Wave1OnDeviceGateTest` + `Wave1HeavyScaleTest`): **`100% PASS`** across Android 13 USB (`2209116AG`), Android 16 USB (`2505DRP06E`), and Tier-1 3 GB emulator (`tier1_3gb_api36`).

---

## 4. Wave-1 Sign-Off Verdict
All quantitative Wave-1 POC gates are now **100% PASS** across emulator and real hardware:
1. **`PdfBoxAdapter`** (`PDFBox-Android 2.0.27.0` + `MemoryUsageSetting.setupTempFileOnly()`) as mandatory `BM-07` security gatekeeper, structural editor, and encryption preservation writer.
2. **`PdfOxideJniBridge`** (dynamically hydrated/patched & reproducibly compiled streaming Rust `pdf_oxide` via [`scripts/prepare_native_deps.sh`](../../scripts/prepare_native_deps.sh) with `open_streaming_bounded(..., 8 MB)` + `edit_save_with_options`, `16 KB` aligned, direct JNI inside Kotlin `WorkManager` `mediaProcessing` FGS) for heavy/Lossy PDF operations.
3. **`PdfiumIsolatedRenderService`** (`android:isolatedProcess="true"` + `chromium/8125` `libpdfium.so`, V8/XFA disabled, `16 KB` aligned) for rendering and thumbnails.
