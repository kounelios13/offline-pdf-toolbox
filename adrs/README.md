# Architecture Decision Records (ADRs) — Offline PDF Toolbox

**Baseline Specification:** [offline_pdf_toolbox_product_and_technical_specification_v1.2.pdf](../offline_pdf_toolbox_product_and_technical_specification_v1.2.pdf)  
**Date:** 5 December 2026  
**Format:** Detailed MADR-style decision records capturing context, drivers, considered options, architectural contracts, consequences, and verification gates.

---

## ADR Index

| ID | Title | Status | Spec Sections |
|---|---|---|---|
| [ADR-001](./ADR-001-composite-pdf-engine-and-adapter-boundary.md) | Replaceable `PdfEngine`, `DocumentSession`, and `CompositePdfEngine` Architecture | Accepted (Pending Wave-1 POC Benchmark) | Sec 2, 14, 15, 16, 18, App B |
| [ADR-002](./ADR-002-pdf-security-policy-and-output-encryption.md) | Fail-Closed `PdfSecurityPolicy`, Output Encryption Inheritance, and Credential Lifecycle | Accepted | Sec 2, 3, 7, 15, 16, 17, App B |
| [ADR-003](./ADR-003-android-background-queue-and-isolated-native-process.md) | Kotlin `WorkManager` Queue Drainer, `targetSdk 36`, and `isolatedProcess` Native PDFium | Accepted (`WorkManager`-to-Rust bridge benchmarked in POC) | Sec 1, 8, 13, 14, 15, 16 |
| [ADR-004](./ADR-004-saf-two-phase-commit-and-retention-policy.md) | Two-Phase Post-Save SAF Commit, 24h vs. Session-End Retention, and Path/Zip-Slip Safety | Accepted | Sec 4, 8, 9, 10, 17, App B |
| [ADR-005](./ADR-005-image-pipeline-compression-and-metadata-sanitization.md) | `Fit Image` 150 DPI Scaling, Custom Bounds, Merge Metadata, Naming Validation, and Sanitization | Accepted | Sec 3, 4, 5, 6, 10, 16 |
| [ADR-006](./ADR-006-offline-privacy-google-play-and-supply-chain-gates.md) | Strict Offline Guarantee, Google Play Compliance, 16 KB ELF Alignment, Licensing, and KSafe Deferral | Accepted (Remote telemetry deferred past POC) | Sec 1, 2, 12, 13, 14, 16, 17, 19 |
| [ADR-007](./ADR-007-accessibility-greek-l10n-and-qa-benchmark-gates.md) | TalkBack Semantics, Greek (`el`) Localization Infrastructure, and `BM-01..BM-07` QA/Performance Gates | Accepted | Sec 5, 8, 10, 11, 16, 17 |

---

## Status Convention
- **Accepted:** Finalized during Principal Architect audit and `/grill-me` design lock; governs Wave-1 POC and Wave-2 production implementation.
- **Proposed / Empirical:** Concrete implementation mechanism selected for Wave-1 POC measurement (e.g., headless `FlutterEngineGroup` vs. direct Rust JNI in ADR-003).
- **Deferred:** Explicitly excluded from MVP/POC and queued only for post-MVP phases if requirements change (e.g., `KSafe` in ADR-006, remote crash reporting opt-in review).
