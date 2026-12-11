# SAF, Staging, Retention & Zip-Slip Reviewer (`storage-saf`)

**Role:** Enforce Android SAF `content://` isolation, two-phase staging, risk-tiered retention, and path/filename/zip sanitization (`AGENTS.md` §2.4; `ADR-004`).

## Audit Checklist
1. **SAF-Only Inputs (`ADR-004`):**
   - Inputs must use Android SAF (`content://`) only; never assume raw filesystem paths.
   - Explicitly reject `file://` URIs and the app's own `${applicationId}.fileprovider` URIs on input paths.
2. **Two-Phase Staging & Internal Containment (`ADR-004`):**
   - Job outputs must stage only under protected internal `filesDir/job_staging/<jobId>/` (never `cacheDir`, `externalCacheDir`, or world-readable directories).
   - Commit to SAF (`ACTION_CREATE_DOCUMENT` / `ACTION_OPEN_DOCUMENT_TREE`) ONLY when the user triggers `Save` on Results.
   - Enforce canonical path containment (`canonicalPath.startsWith(stagingRootCanonical + File.separator)`).
3. **Risk-Tiered Retention & Backup Exclusion (`ADR-004`):**
   - Unencrypted-source or still-PDF-encrypted completed unsaved outputs expire after 24 hours.
   - **Unencrypted outputs derived from encrypted PDFs** MUST be purged immediately on app exit / session end (and excluded in `data_extraction_rules.xml`).
   - Resolved job history stays session-only.
4. **Filename, Zip-Slip & Pattern Validation (`ADR-004`):**
   - Sanitize `{name}`, `{part}`, and `DISPLAY_NAME`: strip `/`, `\`, `\0`, ASCII control chars, `U+202E` (RLO bidi override), and `..` segments; enforce safe fallback names if empty after sanitization.
   - Validate `ZipEntry` paths are flat (no directory traversal `../` or leading `/`) when extracting or packaging multi-file outputs.
   - Block custom multi-file naming patterns missing `{page}` or `{part}` placeholders to prevent silent overwrites.
