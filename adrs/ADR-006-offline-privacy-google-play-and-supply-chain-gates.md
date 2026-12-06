# ADR-006: Strict Offline Guarantee, Google Play Compliance, 16 KB ELF Alignment, Licensing, and KSafe Deferral

- **Status:** Accepted (Remote crash reporting & KSafe explicitly deferred past POC/MVP)
- **Date:** 2026-12-05
- **Spec References:** Sections 1, 2, 12, 13, 14, 16, 17, 19

---

## 1. Context and Problem Statement
Distribution is **Google Play only** (`Sec 1`), with a strict **no cloud dependency, no document upload, no telemetry/silent collection** guarantee (`Sec 2, 17`) and an **open-source permissive dependency** policy (`Sec 13`). The Play/License audit uncovered critical compliance traps:
1. Flutter templates and plugins silently merge `android.permission.INTERNET`, `READ_EXTERNAL_STORAGE`, or `READ_MEDIA_IMAGES`.
2. Android 12+ `android:allowBackup` defaults to `true`, backing up `filesDir` (including temp staging and job metadata) to Google Drive.
3. Native `.so` libraries (`pdf_manipulator` Rust, `libpdfium.so`, legacy `jp2-android`) fail Android 15/16 devices and Play Store checks unless **16 KB ELF page-aligned**.
4. Section 14 inaccurately described `pdfrx_engine / PDFium` as *"MIT-licensed"*, overlooking PDFium's BSD-3-Clause core and mandatory FreeType (`FTL`) / IJG / OpenJPEG / LCMS2 / AGG / ICU notice clauses, plus missing R8 keep rules for `PDFBox-Android` + `BouncyCastle`.
5. Evaluated whether **`ioannisa/KSafe`** (`eu.anifantakis:ksafe`, Apache-2.0) should be adopted for security/encryption operations.

---

## 2. Decision Drivers
- **Zero Off-Device Leakage (Sec 2, 17):** Enforce offline claims technically at manifest/CI level, not merely in policy prose.
- **Google Play 2026/2027 Readiness:** Satisfy `targetSdk 36`, 16 KB native `.so` alignment, Play Data Safety ("No data collected/shared"), and SAF-only storage policy (zero `MANAGE_EXTERNAL_STORAGE`).
- **License & Notice Hygiene (Sec 13, 16):** Eliminate GPL/AGPL/proprietary transitive exposure and satisfy permissive attribution clauses.
- **Minimal Dependency Footprint:** Avoid unnecessary Kotlin Multiplatform/serialization dependencies in MVP.

---

## 3. Decision Outcome

### 3.1 Hard Offline & Backup Manifest Controls
- **Zero `INTERNET` During POC & MVP Baseline:** Strip `android.permission.INTERNET` in `src/main/AndroidManifest.xml` via `<uses-permission android:name="android.permission.INTERNET" tools:node="remove" />` (allowed only in `debug` builds for Flutter DevTools). Verify via CI `aapt2 dump permissions` on the release `.aab`.
- **Disable Cloud Backup:** Set `android:allowBackup="false"` and configure API 31+ `android:dataExtractionRules` excluding all staging, workspace, and job metadata from cloud backup and device-to-device transfer.
- **No Broad Storage Permissions:** Strip `MANAGE_EXTERNAL_STORAGE`, `READ_EXTERNAL_STORAGE`, `WRITE_EXTERNAL_STORAGE`, and `READ_MEDIA_IMAGES` via `tools:node="remove"`—all input/output uses Android SAF.
- **Analytics / Crash Reporting (`Sec 19 #9`):** Deferred past POC. Build sanitized local-only `DiagnosticDetails` first; revisit opt-in crash reporting only at pre-launch review.

### 3.2 Release Binary, 16 KB Alignment & R8 Hygiene
- **16 KB ELF Alignment:** Build all Rust (`cargo-ndk`, NDK r28+) and PDFium binaries reproducibly from pinned source (ban unverified runtime/build-time prebuilt `.so` downloads). Gate CI on `readelf -l` (`ALIGN 0x4000`) and `zipalign -c -P 16`.
  - *Wave-1 Dynamic Hydration & Patch Pipeline (2026-12-06):* Vendored Rust crates (`app/third_party/`), extracted PDFium headers (`cpp/include/`), and compiled `.so` files (`jniLibs/**/*.so`) are excluded from git history via `.gitignore` and hydrated/patched/built on demand by [`scripts/prepare_native_deps.sh`](../scripts/prepare_native_deps.sh) (applying [`scripts/patches/pdf_oxide_streaming.patch`](../scripts/patches/pdf_oxide_streaming.patch), SHA-256-verifying pinned `chromium/8125` PDFium archives, removing redundant `libpdf_oxide.so`, and checking `readelf -l` `0x4000` alignment). Gradle `:app:verifyNativeDeps` blocks builds if artifacts are missing. Reproducing `libpdfium.so` from GN/C++ source rather than pinned `bblanchon/pdfium-binaries` releases remains a Wave-2 release-hardening step if required.
- **Play `.aab` Packaging:** Ship `.aab` with per-ABI splits (`arm64-v8a`, `armeabi-v7a`, `x86_64`) and `native-debug-symbols.zip` (`SYMBOL_TABLE`/`FULL`).
- **R8 Release-Mode Contract Testing:** Add explicit `-keep` rules for `BouncyCastle` JCA providers, `PDFBox-Android` filter classes, and `@Keep` Pigeon bridges, and **execute the shared contract suite against R8-minified release builds**.

### 3.3 License Compliance, SBOM & In-App Notices
- **Corrected Attribution (`Sec 14`):** `pdfrx_engine` Dart wrapper is MIT; `PDFium` is **BSD-3-Clause** bundling FreeType (**verify `FTL`, never GPL**), libjpeg-turbo (`IJG`), OpenJPEG (`BSD-2-Clause`), LCMS2 (`MIT`), AGG/Skia, and `ICU`. Compile PDFium with **V8 and XFA disabled**.
- **Automated SBOM & Audit:** Gate builds on `flutter pub deps`, `cargo audit` + `cargo deny check licenses advisories`, and Gradle `licensee` / `dependencyCheckAnalyze`, generating SPDX/CycloneDX SBOMs.
- **In-App Legal Screen (`Sec 12`):** Add **Legal / Open-Source Licenses & Third-Party Notices** in Settings rendering Flutter + Apache-2.0 `NOTICE` + PDFium/FTL/IJG/Rust attributions.

### 3.4 Deferral of `ioannisa/KSafe`
- **Decision:** Do **not** adopt `KSafe` (`eu.anifantakis:ksafe`, Apache-2.0) in MVP.
- **Rationale:**
  1. `KSafe` is an Android Keystore + Jetpack DataStore **key-value persistence** wrapper—it cannot perform PDF encryption, `/P` permission verification, or large-file streaming (`TemporaryFileManager` needs streaming `AES-GCM` with an ephemeral in-RAM key).
  2. Section 7 forbids persisting PDF passwords even in encrypted form.
  3. Adopting `KSafe` solely for non-secret `JobRecoveryMetadata` adds Kotlin Multiplatform + DataStore + `kotlinx-serialization-json` overhead prematurely. Revisit only if a future phase introduces an app-lock PIN/vault or sensitive user profile preferences.

---

## 4. Consequences
- **Positive:** Cryptographically verifiable zero-network release builds; Play Console compliance for 2026/2027 (`targetSdk 36`, 16 KB alignment, Data Safety); zero surprise R8 or GPL codec violations.
- **Negative / Trade-offs:** Requires maintaining reproducible native build scripts (NDK r28+ / GN flags for PDFium) rather than relying on arbitrary prebuilt plugin binaries.

---

## 5. Verification Gates
- CI fails if `aapt2 dump permissions` contains `INTERNET` or storage permissions, if any `.so` lacks `ALIGN 0x4000`, if `cargo-deny`/`licensee` detects GPL/AGPL/critical CVEs, or if R8-minified contract tests fail.
