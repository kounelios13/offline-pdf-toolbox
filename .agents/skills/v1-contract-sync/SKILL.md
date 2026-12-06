---
name: v1-contract-sync
description: >-
  Use when creating, reviewing, or modifying v1.0.0 domain contracts, Pigeon
  schemas, Job state transitions, or updating Specification v1.2 and ADRs.
---

# `v1.0.0` Domain Contract & Spec Sync Runbook

## References
- Spec Baseline: [offline_pdf_toolbox_product_and_technical_specification_v1.2.pdf](../../../offline_pdf_toolbox_product_and_technical_specification_v1.2.pdf) (Section 15, Appendix B)
- ADRs: [adrs/README.md](../../../adrs/README.md)

## Contract Invariants to Enforce
1. **Canonical Naming:** Always use `OperationResult` and `OperationFailure` (never bare `Result` or `Failure`).
2. **Platform Boundary Separation:**
   - `StorageProvider` owns SAF (`content://`), `ParcelFileDescriptor`, `DocumentFile`, `takePersistableUriPermission`, and `StatFs`.
   - `TemporaryFileManager` owns `filesDir/job_staging/<jobId>/`, ephemeral AES-GCM decrypted temp staging, 24h vs. session-end expiry, and Settings storage stats.
3. **Secret Separation:** `OperationRequest` and `JobRecoveryMetadata` must be 100% JSON/Pigeon-serializable and **secret-free**. Passwords exist only in transient `OperationCredentials` (`clear()` in `finally`).
4. **Job State Machine:** Include `awaitingAuth | queued | running | cancelling | completed | failed | cancelled | interrupted`. Enforce the single-active-slot invariant (`{running, cancelling}` count <= 1).
5. **Typed I18n Error & Progress Envelopes:** `OperationFailure` and `ProgressEvent` carry typed enums (`FailureCategory`, `ProgressPhase`, `ProgressUnit`) + template keys/args—never localized English prose from Kotlin or Rust.
6. **Documentation Sync:** Whenever a contract or architectural constraint changes, update the affected `adrs/ADR-00*.md` record and `offline_pdf_toolbox_product_and_technical_specification_v1.2.docx`/`.pdf` in the same change.
