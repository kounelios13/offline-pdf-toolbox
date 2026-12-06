# Native Dependencies, Streaming Patch, and Dynamic Build Pipeline

This document explains why `pdf_oxide` is locally patched during Wave-1 POC execution, why third-party native sources and prebuilt binaries are excluded from git history, and how [`scripts/prepare_native_deps.sh`](../scripts/prepare_native_deps.sh) dynamically hydrates, verifies, patches, and builds them.

---

## 1. Why `pdf_oxide` Is Patched (`open_streaming_bounded`)

### Root Cause Caught on Hardware
Upstream `pdf_oxide` (vendored inside `pdf_manipulator` `6.0.9`) implements `DocumentEditor::open(path)` and `PdfDocument::open(path)` using `std::fs::read(path)`, loading the entire input PDF into a contiguous heap buffer before parsing.

During Wave-1 physical-device benchmarking on Android 13 (`2209116AG`, `arm64-v8a`), full-file buffering caused unacceptable Native Heap spikes on large inputs:

| Benchmark | Input | Pre-Patch Peak PSS (Android 13) | Pre-Patch Native Heap | Outcome |
| --- | --- | --- | --- | --- |
| `BM-04` | `71.4 MB`, 5 pp | `212,873 KB` | — | Exceeded target headroom |
| `BM-03` | `305.6 MB`, 120 pp | `485,690 KB` | `429,048 KB` (`jniNative`) | **FAIL** (`> 320 MB` Tier-1 cap) |
| `BM-05` | `569.0 MB`, 500 pp | `898,184 KB` | `824,641 KB` (`jniNative`) | **FAIL** (`> 320 MB` Tier-1 cap) |

### Minimal Patch (`scripts/patches/pdf_oxide_streaming.patch`)
Inspection of `pdf_oxide/src/document.rs` showed that a bounded streaming constructor `from_external_reader_bounded(reader, cache_bytes)` already existed as `pub(crate)`, but was not exposed publicly for `File` inputs.

[`scripts/patches/pdf_oxide_streaming.patch`](../scripts/patches/pdf_oxide_streaming.patch) makes only two minimal changes:
1. **`Cargo.toml`**: Sets `members = ["."]` (omitting the unused `office_oxide` workspace member) and `office = [ "extract"]` so `pdf_oxide` builds standalone without missing sibling crates.
2. **`src/document.rs`**: Exposes:
   ```rust
   /// Opens a PDF file using O(1)-memory streaming `Read + Seek` I/O with a
   /// bounded object cache (`cache_bytes`), avoiding `std::fs::read`.
   #[cfg(not(target_arch = "wasm32"))]
   pub fn open_streaming_bounded(
       path: impl AsRef<Path>,
       cache_bytes: usize,
   ) -> Result<Self> {
       let file = std::fs::File::open(path.as_ref())?;
       Self::from_external_reader_bounded(Box::new(file), cache_bytes)
   }
   ```

In [`app/rust_poc/src/lib.rs`](../app/rust_poc/src/lib.rs), `compress_pdf_file` now opens the input with `PdfDocument::open_streaming_bounded(input_path, 8 * 1024 * 1024)` (an `8 MiB` object cache) combined with `edit_save_with_options` and `CountingWriter<BufWriter<File>>`.

### Post-Patch Hardware Verification
Re-running the exact same Wave-1 benchmarks with the bounded streaming reader cut Peak PSS by **~59–61%** on Android 13 and brought memory well within bounds across tested hardware:

| Device | Benchmark | Elapsed | Peak PSS | Delta vs. Pre-Patch |
| --- | --- | --- | --- | --- |
| Android 13 (`2209116AG`, `arm64-v8a`) | `BM-04` | `5.09 s` | `132,298 KB` (`jniNative 71,559 KB`) | `-37.9%` |
| Android 13 (`2209116AG`, `arm64-v8a`) | `BM-03` | `19.73 s` | `199,379 KB` (`jniNative 130,388 KB`) | **`-58.9%`** (PASS) |
| Android 13 (`2209116AG`, `arm64-v8a`) | `BM-05` | `41.23 s` | `349,152 KB` (`jniNative 268,432 KB`) | **`-61.1%`** (`jniNative` `-67.5%`, PASS) |
| Android 16 (`2505DRP06E`, `arm64-v8a`) | `BM-04` | `5.69 s` | `131,768 KB` (`jniTotalPss 55,820 KB`) | — |
| Android 16 (`2505DRP06E`, `arm64-v8a`) | `BM-03` | `22.97 s` | `94,973 KB` | — |
| Android 16 (`2505DRP06E`, `arm64-v8a`) | `BM-05` | `48.22 s` | `90,770 KB` | — |

---

## 2. Dynamic Hydration & Build Architecture (Zero Vendored Bloat in Git)

Third-party vendored crates and compiled shared libraries do **not** live in git history. The following directories are ignored via [`.gitignore`](../.gitignore):
- `app/third_party/` (hydrated `pdf_oxide` + `tiny_skia` sources and `.patched_wave1` stamp)
- `app/android/app/src/main/cpp/include/` (pinned PDFium C headers and `.pdfium_chromium_8125` stamp)
- `app/android/app/src/main/jniLibs/**/*.so` (compiled `libpdf_poc_rust.so` and extracted `libpdfium.so` per ABI)

### How `scripts/prepare_native_deps.sh` Works
Run [`scripts/prepare_native_deps.sh`](../scripts/prepare_native_deps.sh) after a fresh clone, after editing `scripts/patches/pdf_oxide_streaming.patch`, or with `--force` to wipe and rebuild from scratch:

```bash
./scripts/prepare_native_deps.sh          # Idempotent: hydrates/patches/builds only if missing or patch SHA changed
./scripts/prepare_native_deps.sh --force  # Clean re-hydration, re-patch, and full rebuild
```

The script executes four deterministic stages:
1. **Hydrate & Patch Rust Sources (`app/third_party/`)**:
   - Locates `pdf_manipulator-6.0.9` in `~/.pub-cache` (running `dart pub get` in `tools/spikes/pdf_manipulator_gate1` if absent).
   - Copies `pdf_oxide` and `tiny_skia` into `app/third_party/`, applies `scripts/patches/pdf_oxide_streaming.patch`, and writes the patch's SHA-256 digest to `app/third_party/pdf_oxide/.patched_wave1`.
   - Future runs skip hydration automatically unless the stamp is missing or the patch SHA-256 changes.
2. **Hydrate & Verify PDFium (`chromium/8125`)**:
   - Downloads `pdfium-android-arm64.tgz`, `pdfium-android-arm.tgz`, and `pdfium-android-x64.tgz` from `bblanchon/pdfium-binaries` release `chromium%2F8125`.
   - Verifies each tarball against its pinned SHA-256 digest before extracting `libpdfium.so` (all 3 ABIs) and C headers (`app/android/app/src/main/cpp/include/`), then writes `.pdfium_chromium_8125`.
3. **Build 16 KB-Aligned Rust JNI Library (`libpdf_poc_rust.so`)**:
   - Runs `cargo ndk -t arm64-v8a -t x86_64 -t armeabi-v7a -P 31 -o "$JNI_LIBS_DIR" build --release --features android-jni` whenever sources were re-patched, `--force` is set, or any ABI `.so` is missing.
   - Removes redundant `libpdf_oxide.so` copies because `pdf_oxide` is statically linked (`rlib`) into `libpdf_poc_rust.so`.
4. **16 KB ELF Gate (`readelf -l`)**:
   - Verifies `0x4000` / `0x10000` `LOAD` segment alignment on `arm64-v8a` and `x86_64` binaries (`libpdfium.so` and `libpdf_poc_rust.so`).

### Gradle Preflight Guard (`:app:verifyNativeDeps`)
[`app/android/app/build.gradle.kts`](../app/android/app/build.gradle.kts) hooks `verifyNativeDeps` onto `preBuild`. If a developer or CI job runs Gradle before hydrating native artifacts, the build fails immediately with the exact path check and instruction to run `./scripts/prepare_native_deps.sh`.
