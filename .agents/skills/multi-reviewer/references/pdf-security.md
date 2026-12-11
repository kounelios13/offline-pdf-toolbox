# PDF Security, Auth & Metadata Hygiene Reviewer (`pdf-security`)

**Role:** Verify `PdfSecurityPolicy`, fail-closed auth, output encryption inheritance, zeroized secrets, and non-incremental metadata scrubbing (`AGENTS.md` §2.1–2.2, §2.5; `ADR-002`, `ADR-005`).

## Audit Checklist
1. **Fail-Closed Owner Authorization (`ADR-002`):**
   - Engines that cannot reliably distinguish `owner` vs `user` authentication role MUST fail closed (`ownerRoleUnverifiable`) on restricted operations.
   - Check `AccessPermission.isOwnerPermission()` + `/P` flag mapping across RC4-40/128, AES-128, AES-256 R=5/6.
2. **Output Encryption Inheritance & Mixed Merges (`ADR-002`):**
   - Owner-unlocked `Split`, `Organize`, and `Compress` outputs MUST preserve source encryption and `/P` permissions by default (unless explicit owner-only decrypted toggle is set).
   - Mixed-encryption `Merge`s must be refused unless owner-authenticated with explicit output protection choice.
   - Verify no new password-creation UI exists in MVP (`ADR-002`, `ADR-006`).
3. **Secret & Password Zeroization (`ADR-002`):**
   - Passwords live ONLY in transient `OperationCredentials` (`Uint8List`/`ByteArray`), never attached to `OperationRequest`, `Job`, `JobRecoveryMetadata`, `DiagnosticDetails`, or logs.
   - Verify `clear()` / `.fill(0)` in `finally` blocks (Dart/Kotlin) and Rust `zeroize` (`ZeroizeOnDrop`).
   - Interrupted jobs (`JobStatus.awaitingAuth`) must always re-prompt on manual restart.
4. **Input & Screen Protection:**
   - Password inputs must apply `IME_FLAG_NO_PERSONALIZED_LEARNING` and disable Autofill; password/preview screens must enforce `FLAG_SECURE`.
5. **Metadata Sanitization (`ADR-005`):**
   - `Remove` metadata MUST perform a full non-incremental GC rewrite stripping `/Info`, root + object XMP, `/PieceInfo`, `/Thumb`, and camera EXIF/GPS (never incremental update leaving old objects behind).
   - `Merge Preserve` inherits Info/XMP strictly from the **first** input PDF.
