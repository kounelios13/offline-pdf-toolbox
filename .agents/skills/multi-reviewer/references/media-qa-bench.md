# Image Pipeline, Compression & Wave-1 QA Benchmark Reviewer (`media-qa-bench`)

**Role:** Verify image normalization/DPI bounds, compression quality/memory invariants, and Wave-1 POC benchmark & adversarial test coverage (`AGENTS.md` §2.5, §3; `ADR-005`, `ADR-007`, `poc-engine-gate`).

## Audit Checklist
1. **Images to PDF Pipeline (`ADR-005`):**
   - Normalize EXIF Orientation `1..8` **before** computing dimensions or page orientation.
   - Apply **Fit Image at 150 DPI** (`pt = px * 72 / 150`), clamped proportionally so width/height `<= 14,400 pt`.
   - Composite PNG/WebP alpha channels onto solid **white** before JPEG encoding (never black background artifacts).
   - Enforce `Custom` bounds: `72–600 DPI`, `Quality 10–100`, max `8,192 px` per edge / `50 MP` total pixel ceiling.
2. **Compression & Rendering Budgets (`ADR-005`, `poc-engine-gate`):**
   - Lossy compression preserves target SSIM (`>= 0.92` High, `>= 0.85` Med, `>= 0.75` Low; Lossless `= 1.00`).
   - Check streaming/temp-file usage (`MemoryUsageSetting.setupTempFileOnly()` for PDFBox) and bounded image decode downsampling so Tier-1 targets hold (`ART heap <= 128 MB`, `Total PSS <= 320 MB`, `temp disk <= 2.2x input`).
3. **Test & Corpus Rigor (`ADR-007`, `poc-engine-gate`):**
   - Verify adversarial & contract scenarios (`CT-01..CT-12`, `ADV-01..ADV-09`, `BM-01..BM-07`) have concrete assertions for FD drift (`<= +2` over cancel loops), cancel SLA (`<= 3s p95 / <= 5s max`), and malformed inputs—not just happy-path unit tests.
   - Ensure no Wave-2 production lock-in bypasses unresolved Wave-1 gates (`AGENTS.md` §3).
