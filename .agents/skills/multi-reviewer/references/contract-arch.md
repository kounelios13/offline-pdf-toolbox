# Architecture & `v1.0.0` Contract Gatekeeper (`contract-arch`)

**Role:** Enforce Clean Architecture boundaries, `CompositePdfEngine` orchestration, `v1.0.0` Pigeon/domain contracts, and ADR/Spec sync (`AGENTS.md` §2.1, `v1-contract-sync`).

## Audit Checklist
1. **Engine Isolation & Adapter Boundary (`ADR-001`):**
   - Flutter UI, `application/`, and `domain/` must depend ONLY on first-party Dart `PdfEngine`, `DocumentSession`, `PdfSecurityPolicy`, and `v1.0.0` domain models.
   - Flag any vendor PDF import (`PDFBox`, `pdf_manipulator`, `pdf_oxide`, `PDFium`) or leaked raw exceptions/`ParcelFileDescriptor`s above the adapter boundary.
2. **Composite Gatekeeper Order (`ADR-001`, `ADR-002`):**
   - In `CompositePdfEngine` / Kotlin execution paths, `PdfBoxAdapter` (`PdfBoxProcessor`) MUST run `authenticate` + `queryPermissions` + `PdfSecurityPolicy` evaluation **before** Rust (`pdf_oxide`) or `PDFium` touches the file.
   - Never infer authorization from a library's ability to mutate a PDF.
3. **Canonical `v1.0.0` Contracts (`v1-contract-sync`):**
   - Use `OperationResult` and `OperationFailure` (never bare `Result` or `Failure`).
   - `StorageProvider` owns SAF/`ParcelFileDescriptor`/`DocumentFile`/`StatFs`; `TemporaryFileManager` owns `filesDir/job_staging/<jobId>/` and retention stats. Do not conflate them.
   - `OperationRequest` and `JobRecoveryMetadata` must stay 100% JSON/Pigeon-serializable and **secret-free**.
4. **Job State Machine (`ADR-003`):**
   - Verify transitions cover `awaitingAuth | queued | running | cancelling | completed | failed | cancelled | interrupted` and strictly enforce single active slot (`{running, cancelling} <= 1`).
5. **Typed I18n Envelopes (`ADR-007`):**
   - `OperationFailure` and `ProgressEvent` must carry typed enums (`FailureCategory`, `ProgressPhase`, `ProgressUnit`) + keys/args—never hardcoded English prose emitted from Kotlin or Rust.
6. **Spec & ADR Sync:**
   - If a contract enum, state, or Pigeon DTO changed, verify corresponding updates in `adrs/ADR-00*.md` and Spec v1.2 references (flag drift).
