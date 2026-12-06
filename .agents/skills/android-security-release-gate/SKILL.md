---
name: android-security-release-gate
description: >-
  Use when verifying Android manifest permissions, 16 KB ELF native alignment,
  R8 release builds, metadata sanitization, password/temp hygiene, or Google Play
  compliance for Offline PDF Toolbox.
---

# Android Security, Privacy & Play Release Gate

## References
- Decisions: [ADR-002](../../../adrs/ADR-002-pdf-security-policy-and-output-encryption.md), [ADR-004](../../../adrs/ADR-004-saf-two-phase-commit-and-retention-policy.md), [ADR-006](../../../adrs/ADR-006-offline-privacy-google-play-and-supply-chain-gates.md)

## Verification Checks
1. **Merged Release Manifest Audit:**
   - Run `aapt2 dump permissions <release.aab|apk>` and confirm **zero** `android.permission.INTERNET`, `MANAGE_EXTERNAL_STORAGE`, `READ_EXTERNAL_STORAGE`, `WRITE_EXTERNAL_STORAGE`, or `READ_MEDIA_IMAGES`.
   - Confirm `android:allowBackup="false"` and API 31+ `android:dataExtractionRules` exclude `job_staging` and recovery metadata.
   - Confirm `FOREGROUND_SERVICE_MEDIA_PROCESSING` is declared and `Service.onTimeout()` transitions cleanly to `interrupted`.
2. **Native 16 KB Alignment & Hardening:**
   - Run `readelf -l <lib>.so` for every ABI (`arm64-v8a`, `x86_64`) and verify `LOAD` segments have `ALIGN 0x4000` (16 KB). Run `zipalign -c -P 16` on the APK/bundle outputs.
   - Verify V8/XFA disabled in `libpdfium.so` and run `cargo audit` / `cargo deny` / Gradle `licensee` to verify 0 GPL/AGPL/critical CVEs and valid SPDX/CycloneDX SBOMs.
3. **R8 Release-Mode Contract Execution:**
   - Run the adapter contract suite (`CT-01..CT-12`, `ADV-01..ADV-09`) with `isMinifyEnabled = true` to catch stripped `BouncyCastle` / `PDFBox` reflection classes or Pigeon DTOs.
4. **Metadata, Secret & Leak Audits:**
   - Inspect `Remove metadata` PDF/image outputs with `qpdf --show-all-pages` + `exiftool`: verify zero `/Info`, catalog/page XMP, `/PieceInfo`, `/Thumb`, incremental history, or EXIF/GPS tags.
   - Inspect `logcat`, `SharedPreferences`, SQLite/DataStore, and `filesDir/job_staging/` after passworded runs and `kill -9`: verify zero plaintext passwords and immediate purge of unencrypted derivatives of encrypted PDFs on session end.
   - Confirm `StrictMode` (0 UI/FD/URI violations), `LeakCanary` (0 leaks), `FLAG_SECURE` on password/preview screens, and `VISIBILITY_PRIVATE` notifications.
