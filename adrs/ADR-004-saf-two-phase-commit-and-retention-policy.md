# ADR-004: Two-Phase Post-Save SAF Commit, 24h vs. Session-End Retention, and Path/Zip-Slip Safety

- **Status:** Accepted
- **Date:** 2026-12-05
- **Spec References:** Sections 4, 8, 9, 10, 17; Appendix B (`StorageProvider`, `TemporaryFileManager`, `ShareProvider`)

---

## 1. Context and Problem Statement
Auditing Sections 4, 8, 9, and 10 alongside the restored `.docx` retention table uncovered four interlocking storage and lifecycle bugs:
1. **Pre-Save vs. Post-Save Contradiction:** Section 4 implies calling Android `Create Document / Save As` before running a job, whereas Section 10 offers `Open, Share and Save` on the completion results screen. Upfront `ACTION_CREATE_DOCUMENT` creates 0-byte or half-written corrupt `.pdf` files in user storage upon queueing, cancellation, failure, or `kill -9`, and creates slow/fragile multi-file cleanup hazards in `PDF to Images` direct SAF folder mode.
2. **24-Hour Retention vs. Session-Only History & OS Cache Eviction:** Restored Table 3 specifies *"Completed unsaved results -> Retain 24 hours, then delete"*, while Section 8 mandates *"Session-only history"* and `cacheDir` can be purged silently by Android at any time under low storage.
3. **Plaintext Leakage of Encrypted Derivatives:** Retaining unencrypted `PDF-to-Images` JPEGs or owner-decrypted PDFs for 24 hours across app restarts creates forensic plaintext exposure on flash storage.
4. **SAF Metadata Attacks & Non-Seekable Streams:** Hostile `DocumentsProvider` `DISPLAY_NAME` values or `{name}`/`{part}` custom patterns can inject `../`, `\`, NUL, or BiDi override (`U+202E`) sequences, causing internal overwrites or Zip Slip archives; pipe-backed SAF streams fail random-access PDF seeks (`lseek`).

---

## 2. Decision Drivers
- **Zero Orphaned SAF Files (Sec 4, 8, 17):** Cancelled, failed, or crashed jobs must never pollute the user's `Downloads/` or chosen SAF folder.
- **Strict Separation of Platform Responsibilities (Sec 15):** `StorageProvider` handles SAF/URIs/free-space checks; `TemporaryFileManager` handles app-private staging and retention policies.
- **Privacy Consistency for Encrypted Inputs (Sec 7, 9):** Never leave unencrypted derivatives of password-protected PDFs across restarts.
- **No `cacheDir` Data Loss Mid-Session:** Users inspecting Results metrics must not lose completed unsaved outputs to Android cache eviction.

---

## 3. Considered Options
1. **Option A — Pre-Save `ACTION_CREATE_DOCUMENT` Upfront:**
   - *Cons:* Creates 0-byte SAF orphans on cancel/crash/queue; impossible to clean reliably after `kill -9` or across `DocumentsProvider`s that disallow deletion; blocks showing compression ratio before user commits (`output >= input`).
2. **Option B — Strictly Session-Only Staging (Drop 24h Retention Completely):**
   - *Cons:* Violates confirmed Table 3 / Section 12 Settings (`24-hour retention` disclosure) and loses completed outputs if Android kills the backgrounded app before the user taps `Save`.
3. **Option C — Two-Phase Post-Save Commit + Risk-Tiered 24h vs. Session-End Retention (Selected):**
   - Jobs execute inside protected internal `filesDir/job_staging/<jobId>/` and commit to SAF only on `Save`.
   - Risk-tiered retention keeps 24h recovery for PDF-encrypted or unencrypted-source outputs while purging unencrypted derivatives of encrypted PDFs on session end.

---

## 4. Decision Outcome

### 4.1 Two-Phase Post-Save Pipeline (`StorageProvider` + `TemporaryFileManager`)
1. **Phase 1 — Staging & Verification:**
   - `StorageProvider` validates incoming URIs (accepting `content://` only; strictly rejecting `file://` and `${applicationId}.fileprovider`).
   - Non-seekable SAF pipe FDs are staged with bounded `64 KB` copy buffers, pre-flight `StatFs` headroom (`>= 2.5x` input size), and `maxInputBytes` stream guards against spoofed `OpenableColumns.SIZE`.
   - `PdfEngine` writes verified output artifacts into `context.filesDir/job_staging/<jobId>/` (never `getExternalCacheDir()`, never `cacheDir`). Intermediate decoded pages/temp files are deleted immediately after use; decrypted temp staging uses an ephemeral per-session in-RAM `AES-256-GCM` `SecretKey`.
   - `PDF to Images` (ZIP mode) streams each encoded page directly into `ZipOutputStream` to avoid `2x` temporary disk amplification.
2. **Phase 2 — Results & Atomic SAF Commit:**
   - Completed jobs display Results metrics (`Sec 10`) and offer `Open`, `Share`, and `Save`.
   - Pre-save `Open`/`Share` uses a strictly scoped `FileProvider` `<paths>` limited solely to `cacheDir/share_tmp/` with `FLAG_GRANT_READ_URI_PERMISSION` + `ClipData`.
   - Tapping `Save` invokes `ACTION_CREATE_DOCUMENT` (single PDF or ZIP) or `ACTION_OPEN_DOCUMENT_TREE` (folder output for `PDF to Images` or multi-file `Split`), streams from `job_staging` to SAF, verifies flush, marks `isSavedToUserDestination = true`, and releases staging.

### 4.2 Risk-Tiered Retention & Session-Only History
- **Retain 24 Hours (`filesDir/job_staging/`):** Completed unsaved outputs that **either** (a) originated from unencrypted inputs **or** (b) remain PDF-encrypted under ADR-002. Protected from manual Settings cleanup while active/queued/interrupted.
- **Purge on App Exit / Session End:** Unencrypted outputs derived from encrypted PDFs (`PDF to Images` JPEGs/ZIP from a passworded PDF, or owner-decrypted PDFs via the optional toggle) are **purged at session end / cold start**—never retained plaintext across restarts.
- **Session-Only History:** Resolved `completed`, `failed`, and `cancelled` job records remain in-memory only for the active session (`Sec 8`).
- **Interrupted Job Recovery (`takePersistableUriPermission`):** Attempt `takePersistableUriPermission` at input selection (and release on completion/discard). If a SAF provider refuses persistable grants, mark interrupted jobs `uriAccessExpired` on restart so the user cleanly re-selects inputs (`awaitingAuth`).

### 4.3 Path-Traversal & Zip-Slip Sanitization
- Sanitize `{name}`, `{part}`, and SAF `DISPLAY_NAME` inputs in `StorageProvider`: strip `/`, `\`, `\0`, control chars, Unicode BiDi (`U+202E`), and `..`; cap length (`<= 120` chars); verify `canonicalPath.startsWith(stagingRoot.canonicalPath + File.separator)`.
- Force flat, validated `ZipEntry` names; zero-pad `{page}`/`{part}` indices; apply deterministic `_1`/`_2` collision suffixes.

---

## 5. Consequences
- **Positive:** Zero 0-byte SAF orphans; atomic cancellation even for multi-file `PDF to Images` / `Split`; users see compression savings before saving; zero plaintext leakage of encrypted PDF derivatives across restarts.
- **Negative / Mitigations:**
  - *Disk space during Results view:* Output resides in `filesDir/job_staging/` until saved or expired (24h). Mitigated via pre-flight `StatFs` checks, Settings storage telemetry, and periodic/startup expiry sweeps.

---

## 6. Verification Gates
- `ADV-04..ADV-06`: Non-seekable SAF pipe test, `FLAG_VIRTUAL_DOCUMENT` test, `ENOSPC` mid-copy destination failure rollback, and non-persistable URI process-death recovery.
- Traversal/Zip-Slip unit tests with `../../shared_prefs/settings.xml`, `foo\bar`, `\u202Egpj.exe`, and duplicate filenames across staging, ZIP, and SAF folder outputs.
