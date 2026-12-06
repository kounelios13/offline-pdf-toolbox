# ADR-002: Fail-Closed `PdfSecurityPolicy`, Output Encryption Inheritance, and Credential Lifecycle

- **Status:** Accepted
- **Date:** 2026-12-05
- **Spec References:** Sections 2, 3, 7, 15, 16, 17; Appendix B (`PdfSecurityPolicy`, `OperationCredentials`, `Job`)

---

## 1. Context and Problem Statement
Section 7 mandates strict adherence to PDF encryption and permission flags: never crack passwords, never bypass restrictions, and require the **owner password** (not merely the user/open password) for operations prohibited by PDF `/P` permissions. Audit findings (`UA-02`, `UA-06`) identified three dangerous gaps in the v1.0 baseline:
1. No normative mapping from ISO 32000 `/P` permission bits to the 6 MVP operations.
2. No rule governing whether owner-unlocked outputs (`Split`, `Organize`, `Compress`, `Merge`) preserve source encryption/restrictions—risking silent DRM stripping when an owner unlocks and re-saves a document.
3. Embedding `authorization context` inside `OperationRequest` (Appendix B) risked leaking raw passwords across queues, `MethodChannel` `String`s, and persisted `Job` recovery records.

---

## 2. Decision Drivers
- **Fail-Closed Authorization (Sec 7, 16):** Never infer permission from a library's ability to mutate a file; reject engines that cannot verify `owner` vs. `user` authentication role.
- **No Silent Encryption Stripping (Sec 2, 7):** Editing or splitting an encrypted PDF must not silently output an unrestricted plaintext PDF by default.
- **Zero Password Persistence (Sec 7, 17):** Passwords remain strictly in volatile memory for the active authentication/execution step and are never persisted, logged, or reused across jobs.
- **Composite Gatekeeper Invariant (ADR-001):** Under `CompositePdfEngine`, `PDFBox-Android` must verify credentials and permissions before any secondary engine (`pdf_manipulator` or `PDFium`) accesses the document.

---

## 3. Considered Options
1. **Option A — Emit Unencrypted Outputs Once Owner-Unlocked:**
   - *Pros:* Simpler; avoids re-encryption implementation in Rust/composite pipelines.
   - *Cons:* Silently strips all encryption and `/P` permissions from derived files by default, surprising users and conflicting with strict restriction preservation.
2. **Option B — Strict Preserve-Always (No Decryption Option) + New Password UI:**
   - *Pros:* Maximum restriction retention.
   - *Cons:* Adds out-of-scope password-management UX in MVP and prevents legitimate document owners from producing an unlocked copy when explicitly desired.
3. **Option C — Preserve by Default + Optional Owner-Only Decrypt Toggle + No Password-Creation UI (Selected):**
   - Single-source derived outputs (`Split`, `Organize`, `Compress`) preserve source encryption and `/P` flags by default, with an optional explicit toggle (available **only** when authenticated as `owner`) to emit decrypted output.
   - Mixed-encryption `Merge`s are refused unless all encrypted inputs are owner-authenticated and the user explicitly chooses the output protection policy.
   - MVP adds **no** new "Set Password" UI on unencrypted PDFs or `Images-to-PDF`.

---

## 4. Decision Outcome

### 4.1 Normative `PdfSecurityPolicy` Truth Table
`PdfSecurityPolicy` lives outside all engine adapters in the shared domain security layer. Unknown or unsupported encryption handlers fail closed (`unsupportedFeature`).

| Operation | Required `/P` Flags (User Auth) | User Auth (`Flag=False`) | Owner Auth (`Verified`) | Unverified Role (`AuthRole.unknown`) |
|---|---|---|---|---|
| `imagesToPdf` | N/A (image inputs) | N/A | N/A | N/A |
| `inspect` / `renderThumbnail` | Valid open access | `ALLOW` (view/pick only) | `ALLOW` | `ALLOW` (inspect only) |
| `merge` (all `inputs[]`) | `canAssembleDocument` | `DENY -> ownerPasswordRequired` | `ALLOW` | `DENY -> ownerRoleUnverifiable` |
| `split` | `canAssembleDocument && canCopyOrExtract` | `DENY -> ownerPasswordRequired` | `ALLOW` | `DENY -> ownerRoleUnverifiable` |
| `organize` (`reorder/rotate/del/dup`) | `canAssembleDocument` | `DENY -> ownerPasswordRequired` | `ALLOW` | `DENY -> ownerRoleUnverifiable` |
| `organize` (`extract`) | `canAssembleDocument && canCopyOrExtract` | `DENY -> ownerPasswordRequired` | `ALLOW` | `DENY -> ownerRoleUnverifiable` |
| `pdfToImages` | `canCopyOrExtract` | `DENY -> ownerPasswordRequired` | `ALLOW` | `DENY -> ownerRoleUnverifiable` |
| `compress` | `canModifyContents` | `DENY -> ownerPasswordRequired` | `ALLOW` | `DENY -> ownerRoleUnverifiable` |

### 4.2 Output Encryption & Composite Gatekeeper Flow
1. **Gatekeeper First:** `PdfBoxAdapter` opens the staged snapshot, runs `authenticate()`, and reads `AccessPermission.isOwnerPermission()` + `/P` bits across RC4-40/128, AES-128, and AES-256 (R=5/6).
2. **Derived PDF Encryption Preservation:** If an owner-unlocked PDF is processed by `pdf_manipulator` (e.g., Lossy `compress`), `PDFBoxAdapter` writes a temporary decrypted copy into protected `filesDir/job_staging/<jobId>/`, `PdfManipulatorAdapter` processes it, and `PDFBoxAdapter` (or POC-verified Rust re-encryption) re-applies the original encryption scheme, passwords, and `/P` flags before immediately deleting the decrypted intermediate.
3. **MVP Boundary:** No UI exists in MVP to create *new* passwords on unencrypted PDFs or `Images-to-PDF` (deferred post-MVP).

### 4.3 Transient `OperationCredentials` & Secret Hygiene
1. Split non-secret `OperationRequest` (`requiredAuthRole`, non-secret `InputReference`s) from transient **`OperationCredentials`** (`Map<String, Uint8List>` / Kotlin `ByteArray`, never immutable `String`s across channels where avoidable).
2. Zeroize byte arrays in `finally` blocks (Dart `fillRange(0, len, 0)`, Kotlin `Arrays.fill`, Rust `zeroize`) immediately after opening/re-encrypting.
3. Apply `IME_FLAG_NO_PERSONALIZED_LEARNING` and disable Android Autofill on all password input fields.
4. Persisted `JobRecoveryMetadata` stores **zero** secrets; `JobStatus.awaitingAuth` triggers a fresh password prompt on queued execution (if not pre-authenticated) and always re-prompts on manual restart of an `interrupted` job.

---

## 5. Consequences
- **Positive:** Prevents silent restriction stripping across `CompositePdfEngine`; eliminates password persistence bugs in WorkManager/SQLite/logs; creates uniform behavior across all engines.
- **Negative / Trade-offs:**
  - *Re-encryption overhead:* Preserving AES-256 on a compressed output adds a short post-processing pass if `PDFBox` re-encrypts `pdf_manipulator`'s output; measured in Wave-1 POC (`BM-07`).
  - *Interrupted Encrypted Jobs:* Users must re-enter passwords after process death (`kill -9`), which is explicitly preferred over weakening Section 7.

---

## 6. Verification Gates
- `CT-02..CT-05` & `BM-07`: Test RC4-40/128, AES-128, AES-256 (R=5/6) with distinct user/owner passwords across every `/P` flag combination; verify encrypted outputs retain identical `/P` permissions when preservation is active.
- `ADV-09`: Heap/disk/`logcat` scan confirming 0 occurrences of test passwords (`"S3cr3tPass!"`) across success, failure, cancellation, queue wait, and `kill -9` recovery.
