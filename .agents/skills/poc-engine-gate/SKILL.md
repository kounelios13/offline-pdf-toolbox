---
name: poc-engine-gate
description: >-
  Use when designing, running, or evaluating the Wave-1 PDF engine POC spikes
  (pdf_manipulator, PDFBox-Android, isolated PDFium, and CompositePdfEngine)
  against BM-01..BM-07 benchmarks and Section 7 security gates.
---

# Wave-1 PDF Engine POC Gate Runbook

## References
- Spec Baseline: [offline_pdf_toolbox_product_and_technical_specification_v1.2.pdf](../../../offline_pdf_toolbox_product_and_technical_specification_v1.2.pdf) (Sections 7, 14–16, 18)
- Decisions: [ADR-001](../../../adrs/ADR-001-composite-pdf-engine-and-adapter-boundary.md), [ADR-002](../../../adrs/ADR-002-pdf-security-policy-and-output-encryption.md), [ADR-003](../../../adrs/ADR-003-android-background-queue-and-isolated-native-process.md), [ADR-007](../../../adrs/ADR-007-accessibility-greek-l10n-and-qa-benchmark-gates.md)

## Execution Order (Do Not Skip Gates)
1. **2-Day `pdf_manipulator` Gate-1 Security & Build Spike:**
   - Test `authenticate` + `PdfPermissions` / `PdfEncryptionInfo` against `BM-07` (RC4-40/128, AES-128, AES-256 R=5/6) with distinct user vs. owner passwords.
   - Verify whether it reliably distinguishes `owner` vs. `user` roles. If not, mark it **ineligible for standalone authorization** (eligible only behind `PDFBox-Android` in `CompositePdfEngine`).
   - Run `cargo audit` + `cargo deny check licenses advisories`, verify 16 KB ELF alignment (`ALIGN 0x4000`), and test `compress()` / `reduceImages()` memory & SSIM.
2. **`PDFBox-Android` Gatekeeper & Structural Spike:**
   - Verify `AccessPermission.isOwnerPermission()` + `/P` flags across `BM-07` and re-encryption write-back (`ADR-002`).
   - Test `MemoryUsageSetting.setupTempFileOnly()` on `BM-02` (1,000 pp) & `BM-03` (250 MB) and measure ART heap (`<= 128 MB` Tier-1 target).
   - Check BouncyCastle CVEs, R8 keep rules, and JBIG2/JPX behavior (avoid legacy 4 KB `jp2-android`).
3. **Isolated `PDFium` (`pdfrx_engine`) Rendering Spike:**
   - Verify V8/JS and XFA are compiled out and FreeType uses `FTL` (never GPL).
   - Wire inside `android:isolatedProcess="true"` FD-in/FD-out service and benchmark thumbnail latency (`<= 250 ms/page` Tier-1) + kill-on-cancel (`<= 5 s`).
4. **WorkManager-to-Rust Bridge Benchmark (`ADR-003`):**
   - Measure peak Total PSS and cold latency comparing headless `FlutterEngineGroup` vs. direct Rust JNI inside Kotlin `WorkManager`.

## Pass / Fail Acceptance Checklist
- [ ] `CT-01..CT-12` & `ADV-01..ADV-09` pass 100% across Android 13, Android 16, and Tier-1 (3 GB RAM) emulator.
- [ ] Tier-1 Peak JVM/Dart heap `<= 128 MB`, Peak Total PSS `<= 320 MB` (`<= 380 MB` on `BM-05`), 0 OOM/LMK kills, temp disk `<= 2.2x` input.
- [ ] Cancel SLA: `<= 100 ms` queued, `<= 3 s` p95 / `<= 5 s` max active, `<= +2` FD drift over 20 cancel loops.
- [ ] Lossy SSIM `>= 0.92` (High), `>= 0.85` (Med), `>= 0.75` (Low); Lossless SSIM `= 1.00`.
