# ADR-005: `Fit Image` 150 DPI Scaling, Custom Bounds, Merge Metadata, Naming Validation, and Sanitization

- **Status:** Accepted
- **Date:** 2026-12-05
- **Spec References:** Sections 3, 4, 5, 6, 10, 16

---

## 1. Context and Problem Statement
While the discovery specification defined high-level behavior for `Images to PDF`, `PDF to Images`, `Compress PDF`, `Merge PDF`, and `Split PDF`, concrete engineering ambiguities remained (`ARCH-12`, `GAP-06`, `GAP-07`):
1. `Images to PDF` `Fit Image` specifies matching source aspect ratio without forcing A4, but did not define pixel-to-PDF-point scaling (risking oversized pages exceeding the PDF 1.7 `14,400 pt` / 200-inch viewer ceiling on 48 MP photos) or EXIF Orientation normalization.
2. `Custom` quality/resolution presets lacked numeric bounds (`DPI`, `quality`, max decoded pixels against pixel bombs).
3. `Merge` with `Preserve metadata` had no conflict-resolution rule across multiple inputs; custom patterns lacked enforcement when `{page}`/`{part}` was omitted.
4. `Remove supported metadata` needed explicit non-incremental rewrite rules and image EXIF stripping to prevent false privacy assurances.

---

## 2. Decision Drivers
- **Viewer Compatibility & Aspect Fidelity (Sec 5):** Preserve exact visual proportions while preventing viewer failures above `14,400 pt`.
- **OOM & Pixel-Bomb Safety (Sec 5, 9):** Reject or bound malicious/extreme bitmaps before allocating unbounded `ARGB_8888` buffers.
- **Deterministic Multi-Engine Output (Sec 15, 16):** `PdfBoxAdapter`, `PdfManipulatorAdapter`, and `PdfrxAdapter` must produce identical page geometry, rotation, and metadata behavior.

---

## 3. Decision Outcome

### 3.1 `Images to PDF` (`Fit Image` & Format Guardrails)
- **Supported Inputs:** `JPEG/JPG`, `PNG`, `WebP` only. Reject `TIFF` and `BMP` (including spoofed extensions) via magic-byte sniffing (`unsupportedFeature`).
- **EXIF Orientation Normalization:** Apply EXIF Orientation tags (`1..8`)—swapping width/height for tags `5, 6, 7, 8`—*before* computing the PDF page `MediaBox` so thumbnails and generated pages agree 100%.
- **Pixel-to-Point (`px -> pt`) Rule:** Map visual pixels to PDF points at **150 DPI**:
  $$\text{pt} = \text{px} \times \frac{72}{150}$$
  If $\max(\text{widthPt}, \text{heightPt}) > 14,400\text{ pt}$, scale both dimensions proportionally so the longest edge equals `14,400 pt` (preserving exact aspect ratio).
- **Alpha Transparency & Sorting:** Composite `PNG`/`WebP` alpha channels onto a solid white background before embedding as JPEG-encoded streams (preventing black boxes). Sort default inputs using natural, case-insensitive collation (`img2.jpg` before `img10.jpg`).

### 3.2 Quality Presets & `Custom` Bounds (`Sec 5, Sec 6`)
| Preset | Rendering / Output Target | JPEG / WebP Quality | Bounds |
|---|---|---|---|
| **Low** | `96 DPI` | `60` | Fixed preset |
| **Medium** | `150 DPI` | `80` | Fixed preset |
| **High** | `300 DPI` | `92` | Fixed preset |
| **Custom** | `72 – 600 DPI` | `10 – 100` | Max decoded edge **8,192 px** (**50 MP** hard pixel-bomb cap) |

### 3.3 `Organize`, `Split`, `Compress`, and Naming Validation
- **Organize Rotation & Guard:** Accumulate rotation deltas modulo 360 over each page's existing `/Rotate` (`((base + delta) % 360 + 360) % 360`). Duplicated pages clone independently; block deleting the last remaining page (`>= 1` page invariant).
- **Split Methods & 1-Page Guard:** Support `byPageRanges`, `singlePages`, and `everyNPages`; multi-file splits support ZIP archive or SAF folder output; block multi-part split on 1-page PDFs with an accessible inline notice.
- **Compress UX Rules:** Disable or warn clearly on `Target file size` when `Lossless` is selected. If `outputSize >= inputSize`, display explicit non-reduction messaging and let the user keep the original rather than forcing a larger save.
- **Custom Pattern Validation:** Block job submission with inline validation if `{page}` (for `PDF to Images` / `singlePages` split) or `{part}` (for multi-part `Split`) is omitted from a custom multi-file naming pattern.

### 3.4 Metadata Sanitization & `Merge` `Preserve` Policy
- **Merge `Preserve`:** Inherit Document Info (`/Info`) and catalog XMP metadata from the **first** input document in the ordered merge list, clearing conflicting multi-document properties.
- **Remove Supported Metadata:** Require a **full non-incremental rewrite** (garbage-collecting unreferenced objects/revisions), stripping `/Info` (neutralizing `/Producer`/`/Creator`/timestamps), root + per-page/XObject XMP, `/PieceInfo`, `/Thumb`, and embedded camera EXIF/GPS tags in `Images to PDF`. Show clear UI disclosure noting non-redacted structural elements (e.g., annotations or visible content).

---

## 4. Consequences
- **Positive:** Eliminates oversized `> 14,400 pt` PDF viewer bugs, sideways EXIF-rotated pages, black transparent PNGs, and silent filename collisions.
- **Negative / Trade-offs:** Bounding decoded edges at `8,192 px` / `50 MP` caps extreme ultra-res single images, which is surfaced explicitly in `OperationFailure(unsupportedFeature)` / downsampling notes per Section 9.

---

## 5. Verification Gates
- `CT-08..CT-11`: Verify EXIF tags `1..8` Fit Image dimensions within `<= 0.5%` aspect tolerance, `<= 14,400 pt` clamping, PNG alpha white-compositing, additive `/Rotate` mod 360, `Lossless` pixel-exact SSIM `= 1.00`, and `exiftool` + `qpdf` verification on `Remove` outputs.
