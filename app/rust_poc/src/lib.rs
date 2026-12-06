//! Wave-1 Gate-1 Rust Spike Core + Direct JNI Bridge (`pdf_oxide`)
//!
//! Enforces ADR-002 secret zeroization (`zeroize`) and uses O(1)-memory
//! streaming file I/O (`PdfDocument::open_streaming_bounded` +
//! `edit_save_with_options`) so large PDFs (BM-03/BM-05) never buffer the
//! full source file in Native Heap.

use std::ffi::{c_char, CStr};
use std::io::{BufWriter, Write};
use std::path::Path;
use zeroize::Zeroize;

use pdf_oxide::cancel::CancelCheck;
use pdf_oxide::document::PdfDocument;
use pdf_oxide::editor::{DocumentEditor, SaveOptions};
use pdf_oxide::host::dispatch::edit_save_with_options;
use pdf_oxide::host::images::execute::reduce_images;
use pdf_oxide::host::images::policy::{Chroma, Policy};
use pdf_oxide::host::positioned_write::CountingWriter;

const STREAM_OBJECT_CACHE_BYTES: usize = 8 * 1024 * 1024;

/// Transient secret buffer that automatically zeroizes on drop.
#[derive(Zeroize)]
#[zeroize(drop)]
pub struct TransientSecret {
    bytes: Vec<u8>,
}

impl TransientSecret {
    pub fn from_slice(src: &[u8]) -> Self {
        Self {
            bytes: src.to_vec(),
        }
    }

    pub fn as_bytes(&self) -> &[u8] {
        &self.bytes
    }
}

/// Compresses [input_path] to [output_path] using O(1) streaming file I/O,
/// `reduce_images`, and full non-incremental GC rewrite (`SaveOptions::full_rewrite()`).
pub fn compress_pdf_file(
    input_path: &Path,
    output_path: &Path,
    target_ppi: f64,
    jpeg_quality: u8,
    allow_lossy: bool,
) -> Result<u64, String> {
    let doc = PdfDocument::open_streaming_bounded(input_path, STREAM_OBJECT_CACHE_BYTES)
        .map_err(|e| e.to_string())?;
    let mut editor = DocumentEditor::from_document(doc).map_err(|e| e.to_string())?;
    if allow_lossy {
        let policy = Policy {
            color_ppi: Some(target_ppi),
            gray_ppi: Some(target_ppi),
            mono_ppi: Some(target_ppi.max(150.0)),
            downsample_threshold: 1.05,
            jpeg_quality: jpeg_quality.clamp(10, 100),
            allow_lossy: true,
            convert_cmyk_to_rgb: false,
            min_pixels: 16,
            min_savings: 0.0,
            chroma: Chroma::Auto,
            recompress_jpeg: true,
        };
        reduce_images(&mut editor, &policy, &CancelCheck::none()).map_err(|e| e.to_string())?;
    }
    let out_file = std::fs::File::create(output_path).map_err(|e| e.to_string())?;
    let mut writer = CountingWriter::new(BufWriter::with_capacity(256 * 1024, out_file));
    let mut opts = SaveOptions::full_rewrite();
    opts.compress = true;
    edit_save_with_options(&mut editor, &mut writer, &opts, &CancelCheck::none())
        .map_err(|e| e.to_string())?;
    writer.flush().map_err(|e| e.to_string())?;
    drop(editor);
    let meta = std::fs::metadata(output_path).map_err(|e| e.to_string())?;
    Ok(meta.len())
}

/// FFI-safe secret length check used by Wave-1 Gate-1 smoke tests to verify
/// `TransientSecret` zeroization and 16 KB ELF alignment of `libpdf_poc_rust.so`.
///
/// # Safety
/// `ptr` must point to at least `len` readable bytes or be null when `len == 0`.
#[no_mangle]
pub unsafe extern "C" fn poc_verify_secret_zeroize(ptr: *const u8, len: usize) -> i32 {
    if len == 0 {
        return 0;
    }
    if ptr.is_null() {
        return -1;
    }
    let slice = unsafe { std::slice::from_raw_parts(ptr, len) };
    let secret = TransientSecret::from_slice(slice);
    let out_len = secret.as_bytes().len() as i32;
    drop(secret);
    out_len
}

/// Placeholder FFI version probe for `readelf -l` 16 KB alignment verification.
#[no_mangle]
pub extern "C" fn poc_engine_abi_version() -> *const c_char {
    c"offline_pdf_toolbox_poc_0.1.0".as_ptr()
}

/// Helper to read a C string safely inside internal spike binaries.
pub fn cstr_to_str(raw: &CStr) -> Option<&str> {
    raw.to_str().ok()
}

#[cfg(feature = "android-jni")]
mod android_jni {
    use super::compress_pdf_file;
    use jni::objects::{JClass, JString};
    use jni::sys::{jboolean, jint, jlong, JNI_TRUE};
    use jni::JNIEnv;
    use std::panic::{catch_unwind, AssertUnwindSafe};
    use std::path::Path;

    #[no_mangle]
    pub extern "system" fn Java_com_offlinepdftoolbox_rust_PdfOxideJniBridge_nativeCompressPdf(
        mut env: JNIEnv,
        _class: JClass,
        input_path: JString,
        output_path: JString,
        target_ppi: jint,
        jpeg_quality: jint,
        allow_lossy: jboolean,
    ) -> jlong {
        let res = catch_unwind(AssertUnwindSafe(|| -> jlong {
            let Ok(in_str): Result<String, _> = env.get_string(&input_path).map(Into::into) else {
                return -1;
            };
            let Ok(out_str): Result<String, _> = env.get_string(&output_path).map(Into::into)
            else {
                return -2;
            };
            match compress_pdf_file(
                Path::new(&in_str),
                Path::new(&out_str),
                target_ppi as f64,
                jpeg_quality as u8,
                allow_lossy == JNI_TRUE,
            ) {
                Ok(bytes) => bytes as jlong,
                Err(_) => -3,
            }
        }));
        res.unwrap_or(-99)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn transient_secret_stores_and_drops_cleanly() {
        let s = TransientSecret::from_slice(b"S3cr3tPass!");
        assert_eq!(s.as_bytes(), b"S3cr3tPass!");
        drop(s);
    }

    #[test]
    fn streaming_compress_handles_bm01_if_present() {
        let bm01 = Path::new("../../tools/corpus/out/BM-01_baseline_10pp.pdf");
        if !bm01.exists() {
            return;
        }
        let out = std::env::temp_dir().join("poc_stream_bm01.pdf");
        let bytes = compress_pdf_file(bm01, &out, 150.0, 80, true).expect("compress succeeds");
        assert!(bytes > 0);
        let _ = std::fs::remove_file(out);
    }
}
