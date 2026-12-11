//! Wave-1 Gate-1 Rust Spike Core + Direct JNI Bridge (`pdf_oxide`)
//!
//! Enforces ADR-002 secret zeroization (`zeroize`) and uses O(1)-memory
//! streaming file I/O (`PdfDocument::open_streaming_bounded` +
//! `edit_save_with_options`) so large PDFs (BM-03/BM-05) never buffer the
//! full source file in Native Heap. Also provides `Images to PDF` and
//! full non-incremental metadata GC scrubbing per ADR-005.

pub mod images_to_pdf;
pub mod metadata_scrub;

pub use images_to_pdf::{
    images_to_pdf_files, images_to_pdf_files_with_cancel, MAX_JPEG_QUALITY, MIN_JPEG_QUALITY,
};

use std::ffi::{c_char, CStr};
use std::io::{BufWriter, Write};
use std::path::Path;
use std::sync::atomic::AtomicBool;
use std::sync::Arc;
use zeroize::Zeroize;

use pdf_oxide::cancel::CancelCheck;
use pdf_oxide::document::PdfDocument;
use pdf_oxide::editor::{DocumentEditor, SaveOptions};
use pdf_oxide::host::dispatch::edit_save_with_options;
use pdf_oxide::host::images::execute::reduce_images;
use pdf_oxide::host::images::policy::{Chroma, Policy};
use pdf_oxide::host::positioned_write::CountingWriter;

const STREAM_OBJECT_CACHE_BYTES: usize = 8 * 1024 * 1024;
const MIN_TARGET_PPI: f64 = 72.0;
const MAX_TARGET_PPI: f64 = 600.0;
const MIN_IMAGE_SAVINGS_RATIO: f64 = 0.01;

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

fn map_pdf_oxide_error(cancel_check: &CancelCheck, err: impl std::fmt::Display) -> String {
    if cancel_check.is_cancelled() {
        "CANCELLED: operation cancelled".to_string()
    } else {
        err.to_string()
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
    compress_pdf_file_with_options(
        input_path,
        output_path,
        target_ppi,
        jpeg_quality,
        allow_lossy,
        false,
    )
}

/// Compresses [input_path] to [output_path] with optional full non-incremental
/// metadata GC scrub ([strip_metadata]).
pub fn compress_pdf_file_with_options(
    input_path: &Path,
    output_path: &Path,
    target_ppi: f64,
    jpeg_quality: u8,
    allow_lossy: bool,
    strip_metadata: bool,
) -> Result<u64, String> {
    compress_pdf_file_with_cancel(
        input_path,
        output_path,
        target_ppi,
        jpeg_quality,
        allow_lossy,
        strip_metadata,
        None,
    )
}

/// Cancellable variant of [`compress_pdf_file_with_options`] wired to [cancel].
pub fn compress_pdf_file_with_cancel(
    input_path: &Path,
    output_path: &Path,
    target_ppi: f64,
    jpeg_quality: u8,
    allow_lossy: bool,
    strip_metadata: bool,
    cancel: Option<&Arc<AtomicBool>>,
) -> Result<u64, String> {
    if !target_ppi.is_finite() || !(MIN_TARGET_PPI..=MAX_TARGET_PPI).contains(&target_ppi) {
        return Err(format!(
            "INVALID_ARGS: target_ppi {target_ppi} must be finite and within {MIN_TARGET_PPI}..={MAX_TARGET_PPI}"
        ));
    }
    if !(MIN_JPEG_QUALITY..=MAX_JPEG_QUALITY).contains(&jpeg_quality) {
        return Err(format!(
            "INVALID_ARGS: jpeg_quality {jpeg_quality} must be within {MIN_JPEG_QUALITY}..={MAX_JPEG_QUALITY}"
        ));
    }

    let cancel_check = match cancel {
        Some(flag) => CancelCheck::from_flags(Arc::clone(flag), Arc::clone(flag)),
        None => CancelCheck::none(),
    };

    if cancel_check.is_cancelled() {
        return Err("CANCELLED: operation cancelled".to_string());
    }

    let doc = PdfDocument::open_streaming_bounded(input_path, STREAM_OBJECT_CACHE_BYTES)
        .map_err(|e| map_pdf_oxide_error(&cancel_check, e))?;
    let mut editor =
        DocumentEditor::from_document(doc).map_err(|e| map_pdf_oxide_error(&cancel_check, e))?;

    if allow_lossy {
        let policy = Policy {
            color_ppi: Some(target_ppi),
            gray_ppi: Some(target_ppi),
            mono_ppi: Some(target_ppi.max(150.0)),
            downsample_threshold: 1.05,
            jpeg_quality,
            allow_lossy: true,
            convert_cmyk_to_rgb: false,
            min_pixels: 16,
            min_savings: MIN_IMAGE_SAVINGS_RATIO,
            chroma: Chroma::Auto,
            recompress_jpeg: true,
        };
        reduce_images(&mut editor, &policy, &cancel_check)
            .map_err(|e| map_pdf_oxide_error(&cancel_check, e))?;
    }

    if strip_metadata {
        metadata_scrub::scrub_editor_metadata_cancellable(&mut editor, &cancel_check).map_err(
            |e| {
                if cancel_check.is_cancelled() {
                    "CANCELLED: operation cancelled".to_string()
                } else {
                    e
                }
            },
        )?;
    }

    if cancel_check.is_cancelled() {
        return Err("CANCELLED: operation cancelled".to_string());
    }

    let out_file = std::fs::File::create(output_path)
        .map_err(|e| map_pdf_oxide_error(&cancel_check, e))?;
    let mut writer = CountingWriter::new(BufWriter::with_capacity(256 * 1024, out_file));
    let mut opts = SaveOptions::full_rewrite();
    opts.compress = true;

    let save_res = edit_save_with_options(&mut editor, &mut writer, &opts, &cancel_check)
        .and_then(|()| writer.flush().map_err(Into::into));
    drop(writer);
    drop(editor);

    if let Err(err) = save_res {
        let _ = std::fs::remove_file(output_path);
        return Err(map_pdf_oxide_error(&cancel_check, err));
    }
    if cancel_check.is_cancelled() {
        let _ = std::fs::remove_file(output_path);
        return Err("CANCELLED: operation cancelled".to_string());
    }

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

#[cfg(any(feature = "android-jni", test))]
mod cancel_registry {
    use std::collections::HashMap;
    use std::sync::atomic::{AtomicBool, AtomicI64, Ordering};
    use std::sync::{Arc, Mutex, OnceLock};

    static NEXT_CANCEL_HANDLE: AtomicI64 = AtomicI64::new(1);

    fn registry() -> &'static Mutex<HashMap<i64, Arc<AtomicBool>>> {
        static REGISTRY: OnceLock<Mutex<HashMap<i64, Arc<AtomicBool>>>> = OnceLock::new();
        REGISTRY.get_or_init(|| Mutex::new(HashMap::new()))
    }

    fn lock_registry() -> std::sync::MutexGuard<'static, HashMap<i64, Arc<AtomicBool>>> {
        registry()
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    pub(crate) fn create() -> i64 {
        let token = Arc::new(AtomicBool::new(false));
        let mut guard = lock_registry();
        loop {
            let id = NEXT_CANCEL_HANDLE.fetch_add(1, Ordering::Relaxed);
            if id > 0 && !guard.contains_key(&id) {
                guard.insert(id, token);
                return id;
            }
            if id <= 0 {
                let _ = NEXT_CANCEL_HANDLE.compare_exchange(
                    id.wrapping_add(1),
                    1,
                    Ordering::Relaxed,
                    Ordering::Relaxed,
                );
            }
        }
    }

    pub(crate) fn lookup(handle: i64) -> Option<Arc<AtomicBool>> {
        if handle <= 0 {
            return None;
        }
        let guard = lock_registry();
        guard.get(&handle).map(Arc::clone)
    }

    pub(crate) fn cancel(handle: i64) {
        if let Some(flag) = lookup(handle) {
            flag.store(true, Ordering::SeqCst);
        }
    }

    pub(crate) fn destroy(handle: i64) {
        if handle <= 0 {
            return;
        }
        let mut guard = lock_registry();
        guard.remove(&handle);
    }
}

#[cfg(feature = "android-jni")]
mod android_jni {
    use super::{cancel_registry, compress_pdf_file_with_cancel, images_to_pdf_files_with_cancel};
    use jni::objects::{JClass, JObjectArray, JString};
    use jni::sys::{jboolean, jint, jlong, JNI_TRUE};
    use jni::JNIEnv;
    use std::panic::{catch_unwind, AssertUnwindSafe};
    use std::path::{Path, PathBuf};

    const MAX_JNI_IMAGE_PATHS: i32 = 10_000;
    const ERR_CANCELLED: jlong = -5;

    fn clear_pending_jni_exception(env: &mut JNIEnv) {
        if let Ok(true) = env.exception_check() {
            let _ = env.exception_clear();
        }
    }

    fn read_nonempty_jstring(env: &mut JNIEnv, value: &JString) -> Option<String> {
        if value.is_null() {
            return None;
        }
        match env.get_string(value) {
            Ok(java_str) => {
                let s: String = java_str.into();
                if s.is_empty() {
                    None
                } else {
                    Some(s)
                }
            }
            Err(_) => {
                clear_pending_jni_exception(env);
                None
            }
        }
    }

    fn map_images_to_pdf_error(err: &str) -> jlong {
        if err.starts_with("CANCELLED:") {
            ERR_CANCELLED
        } else if err.starts_with("INVALID_ARGS:") {
            -1
        } else if err.starts_with("UNSUPPORTED_FORMAT:") {
            -2
        } else if err.starts_with("PIXEL_LIMIT_EXCEEDED:") {
            -3
        } else {
            -4
        }
    }

    #[no_mangle]
    pub extern "system" fn Java_com_offlinepdftoolbox_rust_PdfOxideJniBridge_nativeCreateCancelToken(
        _env: JNIEnv,
        _class: JClass,
    ) -> jlong {
        catch_unwind(AssertUnwindSafe(cancel_registry::create)).unwrap_or(0)
    }

    #[no_mangle]
    pub extern "system" fn Java_com_offlinepdftoolbox_rust_PdfOxideJniBridge_nativeCancelToken(
        _env: JNIEnv,
        _class: JClass,
        token_handle: jlong,
    ) {
        let _ = catch_unwind(AssertUnwindSafe(|| {
            cancel_registry::cancel(token_handle);
        }));
    }

    #[no_mangle]
    pub extern "system" fn Java_com_offlinepdftoolbox_rust_PdfOxideJniBridge_nativeDestroyCancelToken(
        _env: JNIEnv,
        _class: JClass,
        token_handle: jlong,
    ) {
        let _ = catch_unwind(AssertUnwindSafe(|| {
            cancel_registry::destroy(token_handle);
        }));
    }

    #[no_mangle]
    pub extern "system" fn Java_com_offlinepdftoolbox_rust_PdfOxideJniBridge_nativeCompressPdf(
        env: JNIEnv,
        class: JClass,
        input_path: JString,
        output_path: JString,
        target_ppi: jint,
        jpeg_quality: jint,
        allow_lossy: jboolean,
    ) -> jlong {
        Java_com_offlinepdftoolbox_rust_PdfOxideJniBridge_nativeCompressPdfEx(
            env,
            class,
            input_path,
            output_path,
            target_ppi,
            jpeg_quality,
            allow_lossy,
            0,
        )
    }

    #[no_mangle]
    pub extern "system" fn Java_com_offlinepdftoolbox_rust_PdfOxideJniBridge_nativeCompressPdfEx(
        env: JNIEnv,
        class: JClass,
        input_path: JString,
        output_path: JString,
        target_ppi: jint,
        jpeg_quality: jint,
        allow_lossy: jboolean,
        strip_metadata: jboolean,
    ) -> jlong {
        Java_com_offlinepdftoolbox_rust_PdfOxideJniBridge_nativeCompressPdfWithCancel(
            env,
            class,
            input_path,
            output_path,
            target_ppi,
            jpeg_quality,
            allow_lossy,
            strip_metadata,
            0,
        )
    }

    #[no_mangle]
    pub extern "system" fn Java_com_offlinepdftoolbox_rust_PdfOxideJniBridge_nativeCompressPdfWithCancel(
        mut env: JNIEnv,
        _class: JClass,
        input_path: JString,
        output_path: JString,
        target_ppi: jint,
        jpeg_quality: jint,
        allow_lossy: jboolean,
        strip_metadata: jboolean,
        cancel_handle: jlong,
    ) -> jlong {
        let res = catch_unwind(AssertUnwindSafe(|| -> jlong {
            let Some(in_str) = read_nonempty_jstring(&mut env, &input_path) else {
                return -1;
            };
            let Some(out_str) = read_nonempty_jstring(&mut env, &output_path) else {
                return -2;
            };
            let Ok(quality) = u8::try_from(jpeg_quality) else {
                return -1;
            };
            let cancel_arc = cancel_registry::lookup(cancel_handle);
            match compress_pdf_file_with_cancel(
                Path::new(&in_str),
                Path::new(&out_str),
                target_ppi as f64,
                quality,
                allow_lossy == JNI_TRUE,
                strip_metadata == JNI_TRUE,
                cancel_arc.as_ref(),
            ) {
                Ok(bytes) => jlong::try_from(bytes).unwrap_or(-3),
                Err(err) => {
                    if err.starts_with("CANCELLED:") {
                        ERR_CANCELLED
                    } else if err.starts_with("INVALID_ARGS:") {
                        -1
                    } else {
                        -3
                    }
                }
            }
        }));
        res.unwrap_or(-99)
    }

    #[no_mangle]
    pub extern "system" fn Java_com_offlinepdftoolbox_rust_PdfOxideJniBridge_nativeImagesToPdf(
        env: JNIEnv,
        class: JClass,
        image_paths: JObjectArray,
        output_path: JString,
        target_dpi: jint,
        jpeg_quality: jint,
        strip_metadata: jboolean,
    ) -> jlong {
        Java_com_offlinepdftoolbox_rust_PdfOxideJniBridge_nativeImagesToPdfWithCancel(
            env,
            class,
            image_paths,
            output_path,
            target_dpi,
            jpeg_quality,
            strip_metadata,
            0,
        )
    }

    #[no_mangle]
    pub extern "system" fn Java_com_offlinepdftoolbox_rust_PdfOxideJniBridge_nativeImagesToPdfWithCancel(
        mut env: JNIEnv,
        _class: JClass,
        image_paths: JObjectArray,
        output_path: JString,
        target_dpi: jint,
        jpeg_quality: jint,
        strip_metadata: jboolean,
        cancel_handle: jlong,
    ) -> jlong {
        let res = catch_unwind(AssertUnwindSafe(|| -> jlong {
            if image_paths.is_null() || output_path.is_null() {
                return -1;
            }
            let Some(out_str) = read_nonempty_jstring(&mut env, &output_path) else {
                return -1;
            };
            let len = match env.get_array_length(&image_paths) {
                Ok(n) => n,
                Err(_) => {
                    clear_pending_jni_exception(&mut env);
                    return -1;
                }
            };
            if len <= 0 || len > MAX_JNI_IMAGE_PATHS {
                return -1;
            }

            let mut owned_paths = Vec::with_capacity(len as usize);
            for idx in 0..len {
                let item_res =
                    env.with_local_frame(8, |env| -> jni::errors::Result<Option<String>> {
                        let elem = env.get_object_array_element(&image_paths, idx)?;
                        if elem.is_null() {
                            return Ok(None);
                        }
                        let jstr = JString::from(elem);
                        let s: String = env.get_string(&jstr)?.into();
                        if s.is_empty() {
                            return Ok(None);
                        }
                        Ok(Some(s))
                    });
                match item_res {
                    Ok(Some(s)) => owned_paths.push(PathBuf::from(s)),
                    Ok(None) => return -1,
                    Err(_) => {
                        clear_pending_jni_exception(&mut env);
                        return -1;
                    }
                }
            }

            let Ok(dpi) = u32::try_from(target_dpi) else {
                return -1;
            };
            let Ok(quality) = u8::try_from(jpeg_quality) else {
                return -1;
            };
            let cancel_arc = cancel_registry::lookup(cancel_handle);
            let path_refs: Vec<&Path> = owned_paths.iter().map(PathBuf::as_path).collect();

            match images_to_pdf_files_with_cancel(
                &path_refs,
                Path::new(&out_str),
                dpi,
                quality,
                strip_metadata == JNI_TRUE,
                cancel_arc.as_deref(),
            ) {
                Ok(bytes) => jlong::try_from(bytes).unwrap_or(-4),
                Err(err) => map_images_to_pdf_error(&err),
            }
        }));
        res.unwrap_or(-99)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::images_to_pdf::{
        apply_rgb_orientation_inplace, composite_alpha_onto_white, compute_page_size_points,
        parse_jpeg_exif_orientation, sniff_image_format, MAX_PDF_PAGE_PT,
    };
    use image::metadata::Orientation;
    use image::{DynamicImage, GenericImageView, ImageBuffer, ImageFormat, Luma, LumaA, Rgb, Rgba};
    use jpeg_encoder::{ColorType as JpegColorType, Encoder as JpegEncoder};
    use pdf_oxide::object::{Object, ObjectRef};
    use pdf_oxide::rendering::{render_page, ImageFormat as RenderImageFormat, RenderOptions};
    use std::collections::HashMap;
    use std::sync::atomic::Ordering;

    fn temp_path(name: &str) -> std::path::PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        std::env::temp_dir().join(format!("pdf_poc_rust_{nanos}_{name}"))
    }

    fn build_exif_app1_segment(little_endian: bool, orientation: u16) -> Vec<u8> {
        let mut tiff = Vec::new();
        if little_endian {
            tiff.extend_from_slice(b"II");
            tiff.extend_from_slice(&42u16.to_le_bytes());
            tiff.extend_from_slice(&8u32.to_le_bytes());
            tiff.extend_from_slice(&1u16.to_le_bytes());
            tiff.extend_from_slice(&0x0112u16.to_le_bytes());
            tiff.extend_from_slice(&3u16.to_le_bytes());
            tiff.extend_from_slice(&1u32.to_le_bytes());
            tiff.extend_from_slice(&orientation.to_le_bytes());
            tiff.extend_from_slice(&[0, 0]);
        } else {
            tiff.extend_from_slice(b"MM");
            tiff.extend_from_slice(&42u16.to_be_bytes());
            tiff.extend_from_slice(&8u32.to_be_bytes());
            tiff.extend_from_slice(&1u16.to_be_bytes());
            tiff.extend_from_slice(&0x0112u16.to_be_bytes());
            tiff.extend_from_slice(&3u16.to_be_bytes());
            tiff.extend_from_slice(&1u32.to_be_bytes());
            tiff.extend_from_slice(&orientation.to_be_bytes());
            tiff.extend_from_slice(&[0, 0]);
        }
        let seg_len = (2 + 6 + tiff.len()) as u16;
        let mut out = vec![0xFF, 0xE1];
        out.extend_from_slice(&seg_len.to_be_bytes());
        out.extend_from_slice(b"Exif\0\0");
        out.extend_from_slice(&tiff);
        out
    }

    fn build_synthetic_exif_jpeg(little_endian: bool, orientation: u16) -> Vec<u8> {
        let mut out = vec![0xFF, 0xD8];
        out.extend_from_slice(&build_exif_app1_segment(little_endian, orientation));
        out.extend_from_slice(&[0xFF, 0xD9]);
        out
    }

    fn build_decodable_jpeg_with_exif(width: u16, height: u16, orientation: u16) -> Vec<u8> {
        let mut pixels = Vec::with_capacity((width as usize) * (height as usize) * 3);
        for y in 0..height {
            for x in 0..width {
                pixels.push(((x * 6) % 255) as u8);
                pixels.push(((y * 11) % 255) as u8);
                pixels.push((((x + y) * 5) % 255) as u8);
            }
        }
        let mut encoded = Vec::new();
        JpegEncoder::new(&mut encoded, 90)
            .encode(&pixels, width, height, JpegColorType::Rgb)
            .unwrap();
        assert_eq!(&encoded[0..2], &[0xFF, 0xD8]);

        let mut with_exif = Vec::with_capacity(encoded.len() + 40);
        with_exif.extend_from_slice(&encoded[0..2]);
        with_exif.extend_from_slice(&build_exif_app1_segment(true, orientation));
        with_exif.extend_from_slice(&encoded[2..]);
        with_exif
    }

    fn build_synthetic_pdf_with_image_and_metadata(width: usize, height: usize) -> Vec<u8> {
        let mut pdf = Vec::new();
        let mut offsets = Vec::new();
        pdf.extend_from_slice(b"%PDF-1.7\n");

        let push_obj = |id: u32, body: &[u8], buf: &mut Vec<u8>, offs: &mut Vec<(u32, usize)>| {
            offs.push((id, buf.len()));
            buf.extend_from_slice(format!("{id} 0 obj\n").as_bytes());
            buf.extend_from_slice(body);
            buf.extend_from_slice(b"\nendobj\n");
        };

        push_obj(
            1,
            b"<< /Type /Catalog /Pages 2 0 R /Metadata 6 0 R /PieceInfo << /App 7 0 R >> >>",
            &mut pdf,
            &mut offsets,
        );
        push_obj(
            2,
            b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            &mut pdf,
            &mut offsets,
        );
        push_obj(
            3,
            b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Resources << /XObject << /Im0 9 0 R >> >> /Metadata 6 0 R /PieceInfo << /PageData (secret) >> /Thumb 8 0 R /Contents 4 0 R >>",
            &mut pdf,
            &mut offsets,
        );
        // Draw 64x64 image into 10x10 pt (~460 PPI) so 150 PPI lossy downsample triggers cleanly.
        let content = b"q 10 0 0 10 10 10 cm /Im0 Do Q";
        push_obj(
            4,
            format!(
                "<< /Length {} >>\nstream\n{}\nendstream",
                content.len(),
                std::str::from_utf8(content).unwrap()
            )
            .as_bytes(),
            &mut pdf,
            &mut offsets,
        );
        push_obj(
            5,
            b"<< /Title (Secret Title) /Author (Alice) /Creator (LeakyApp) /Producer (LeakyPDF) /CreationDate (D:20260101000000Z) >>",
            &mut pdf,
            &mut offsets,
        );
        let xmp = b"<x:xmpmeta>Sensitive XMP</x:xmpmeta>";
        push_obj(
            6,
            format!(
                "<< /Type /Metadata /Subtype /XML /Length {} >>\nstream\n{}\nendstream",
                xmp.len(),
                std::str::from_utf8(xmp).unwrap()
            )
            .as_bytes(),
            &mut pdf,
            &mut offsets,
        );
        push_obj(7, b"<< /PrivateTag (KeepOut) >>", &mut pdf, &mut offsets);
        let thumb = b"FAKE_THUMB_DATA";
        push_obj(
            8,
            format!(
                "<< /Width 1 /Height 1 /Length {} >>\nstream\nFAKE_THUMB_DATA\nendstream",
                thumb.len()
            )
            .as_bytes(),
            &mut pdf,
            &mut offsets,
        );

        let mut img_raw = Vec::with_capacity(width * height * 3);
        for y in 0..height {
            for x in 0..width {
                img_raw.push(((x * 4) % 256) as u8);
                img_raw.push(((y * 4) % 256) as u8);
                img_raw.push((((x + y) * 3) % 256) as u8);
            }
        }
        let mut img_obj = format!(
            "<< /Type /XObject /Subtype /Image /Width {width} /Height {height} /ColorSpace /DeviceRGB /BitsPerComponent 8 /Length {} >>\nstream\n",
            img_raw.len()
        )
        .into_bytes();
        img_obj.extend_from_slice(&img_raw);
        img_obj.extend_from_slice(b"\nendstream");
        push_obj(9, &img_obj, &mut pdf, &mut offsets);

        let xref_pos = pdf.len();
        pdf.extend_from_slice(
            format!("xref\n0 {}\n0000000000 65535 f \n", offsets.len() + 1).as_bytes(),
        );
        for (_, off) in &offsets {
            pdf.extend_from_slice(format!("{off:010} 00000 n \n").as_bytes());
        }
        pdf.extend_from_slice(
            format!(
                "trailer\n<< /Size {} /Root 1 0 R /Info 5 0 R >>\nstartxref\n{xref_pos}\n%%EOF\n",
                offsets.len() + 1
            )
            .as_bytes(),
        );
        pdf
    }

    fn build_synthetic_pdf_with_metadata() -> Vec<u8> {
        build_synthetic_pdf_with_image_and_metadata(64, 64)
    }

    /// Builds a synthetic single-page PDF with an embedded RGB image of `width x height`
    /// drawn into a `draw_pt x draw_pt` box on a `144 x 144 pt` page for SSIM testing.
    fn build_synthetic_rgb_pdf_for_ssim(width: usize, height: usize, draw_pt: usize) -> Vec<u8> {
        let mut pdf = Vec::new();
        let mut offsets = Vec::new();
        pdf.extend_from_slice(b"%PDF-1.7\n");

        let push_obj = |id: u32, body: &[u8], buf: &mut Vec<u8>, offs: &mut Vec<(u32, usize)>| {
            offs.push((id, buf.len()));
            buf.extend_from_slice(format!("{id} 0 obj\n").as_bytes());
            buf.extend_from_slice(body);
            buf.extend_from_slice(b"\nendobj\n");
        };

        push_obj(1, b"<< /Type /Catalog /Pages 2 0 R >>", &mut pdf, &mut offsets);
        push_obj(2, b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>", &mut pdf, &mut offsets);
        push_obj(
            3,
            b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 144 144] /Resources << /XObject << /Im0 5 0 R >> >> /Contents 4 0 R >>",
            &mut pdf,
            &mut offsets,
        );
        let content = format!("q {draw_pt} 0 0 {draw_pt} 12 12 cm /Im0 Do Q");
        push_obj(
            4,
            format!(
                "<< /Length {} >>\nstream\n{content}\nendstream",
                content.len()
            )
            .as_bytes(),
            &mut pdf,
            &mut offsets,
        );

        let mut img_raw = Vec::with_capacity(width * height * 3);
        for y in 0..height {
            for x in 0..width {
                let r = ((x * 255) / width.max(1)) as u8;
                let g = ((y * 255) / height.max(1)) as u8;
                let b = (((x + y) * 127) / (width + height).max(1)) as u8;
                img_raw.extend_from_slice(&[r, g, b]);
            }
        }
        let mut img_obj = format!(
            "<< /Type /XObject /Subtype /Image /Width {width} /Height {height} /ColorSpace /DeviceRGB /BitsPerComponent 8 /Length {} >>\nstream\n",
            img_raw.len()
        )
        .into_bytes();
        img_obj.extend_from_slice(&img_raw);
        img_obj.extend_from_slice(b"\nendstream");
        push_obj(5, &img_obj, &mut pdf, &mut offsets);

        let xref_pos = pdf.len();
        pdf.extend_from_slice(
            format!("xref\n0 {}\n0000000000 65535 f \n", offsets.len() + 1).as_bytes(),
        );
        for (_, off) in &offsets {
            pdf.extend_from_slice(format!("{off:010} 00000 n \n").as_bytes());
        }
        pdf.extend_from_slice(
            format!(
                "trailer\n<< /Size {} /Root 1 0 R >>\nstartxref\n{xref_pos}\n%%EOF\n",
                offsets.len() + 1
            )
            .as_bytes(),
        );
        pdf
    }

    fn build_multipage_synthetic_pdf(pages: usize, img_dim: usize) -> Vec<u8> {
        let mut pdf = Vec::new();
        let mut offsets = Vec::new();
        pdf.extend_from_slice(b"%PDF-1.7\n");

        let push_obj = |id: u32, body: &[u8], buf: &mut Vec<u8>, offs: &mut Vec<(u32, usize)>| {
            offs.push((id, buf.len()));
            buf.extend_from_slice(format!("{id} 0 obj\n").as_bytes());
            buf.extend_from_slice(body);
            buf.extend_from_slice(b"\nendobj\n");
        };

        push_obj(1, b"<< /Type /Catalog /Pages 2 0 R >>", &mut pdf, &mut offsets);
        let kids: String = (0..pages)
            .map(|i| format!("{} 0 R", 3 + i * 3))
            .collect::<Vec<_>>()
            .join(" ");
        push_obj(
            2,
            format!("<< /Type /Pages /Kids [{kids}] /Count {pages} >>").as_bytes(),
            &mut pdf,
            &mut offsets,
        );

        let mut img_raw = Vec::with_capacity(img_dim * img_dim * 3);
        for y in 0..img_dim {
            for x in 0..img_dim {
                img_raw.push(((x * 3 + y) % 256) as u8);
                img_raw.push(((y * 5 + x) % 256) as u8);
                img_raw.push((((x ^ y) * 7) % 256) as u8);
            }
        }

        for i in 0..pages {
            let page_id = (3 + i * 3) as u32;
            let content_id = page_id + 1;
            let img_id = page_id + 2;

            push_obj(
                page_id,
                format!(
                    "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 144 144] /Resources << /XObject << /Im0 {img_id} 0 R >> >> /Contents {content_id} 0 R >>"
                )
                .as_bytes(),
                &mut pdf,
                &mut offsets,
            );
            let content = b"q 48 0 0 48 12 12 cm /Im0 Do Q";
            push_obj(
                content_id,
                format!(
                    "<< /Length {} >>\nstream\n{}\nendstream",
                    content.len(),
                    std::str::from_utf8(content).unwrap()
                )
                .as_bytes(),
                &mut pdf,
                &mut offsets,
            );
            let mut img_obj = format!(
                "<< /Type /XObject /Subtype /Image /Width {img_dim} /Height {img_dim} /ColorSpace /DeviceRGB /BitsPerComponent 8 /Length {} >>\nstream\n",
                img_raw.len()
            )
            .into_bytes();
            img_obj.extend_from_slice(&img_raw);
            img_obj.extend_from_slice(b"\nendstream");
            push_obj(img_id, &img_obj, &mut pdf, &mut offsets);
        }

        let xref_pos = pdf.len();
        pdf.extend_from_slice(
            format!("xref\n0 {}\n0000000000 65535 f \n", offsets.len() + 1).as_bytes(),
        );
        for (_, off) in &offsets {
            pdf.extend_from_slice(format!("{off:010} 00000 n \n").as_bytes());
        }
        pdf.extend_from_slice(
            format!(
                "trailer\n<< /Size {} /Root 1 0 R >>\nstartxref\n{xref_pos}\n%%EOF\n",
                offsets.len() + 1
            )
            .as_bytes(),
        );
        pdf
    }

    fn render_page_rgba(path: &Path, page: usize, dpi: u32) -> (u32, u32, Vec<u8>) {
        let doc = PdfDocument::open(path).expect("open rendered PDF");
        let opts = RenderOptions::with_dpi(dpi).as_raw();
        let rendered = render_page(&doc, page, &opts).expect("render_page succeeds");
        assert_eq!(rendered.format, RenderImageFormat::RawRgba8);
        assert_eq!(
            rendered.data.len(),
            (rendered.width as usize) * (rendered.height as usize) * 4
        );
        (rendered.width, rendered.height, rendered.data)
    }

    /// Computes mean 8x8 windowed luminance SSIM (Wang et al. 2004) between two RGBA8 buffers.
    fn compute_luminance_ssim(ref_rgba: &[u8], test_rgba: &[u8], width: u32, height: u32) -> f64 {
        assert_eq!(ref_rgba.len(), test_rgba.len());
        let w = width as usize;
        let h = height as usize;
        assert!(w >= 8 && h >= 8, "image too small for 8x8 SSIM window");

        let to_luma = |rgba: &[u8]| -> Vec<f64> {
            rgba.as_chunks::<4>()
                .0
                .iter()
                .map(|px| 0.299 * (px[0] as f64) + 0.587 * (px[1] as f64) + 0.114 * (px[2] as f64))
                .collect()
        };
        let lx = to_luma(ref_rgba);
        let ly = to_luma(test_rgba);

        const C1: f64 = (0.01 * 255.0) * (0.01 * 255.0);
        const C2: f64 = (0.03 * 255.0) * (0.03 * 255.0);
        const WIN: usize = 8;
        const N: f64 = (WIN * WIN) as f64;

        let mut ssim_sum = 0.0f64;
        let mut win_count = 0usize;
        for y0 in (0..=h - WIN).step_by(4) {
            for x0 in (0..=w - WIN).step_by(4) {
                let mut sum_x = 0.0;
                let mut sum_y = 0.0;
                for dy in 0..WIN {
                    let row = (y0 + dy) * w + x0;
                    for dx in 0..WIN {
                        sum_x += lx[row + dx];
                        sum_y += ly[row + dx];
                    }
                }
                let mu_x = sum_x / N;
                let mu_y = sum_y / N;

                let mut var_x = 0.0;
                let mut var_y = 0.0;
                let mut cov_xy = 0.0;
                for dy in 0..WIN {
                    let row = (y0 + dy) * w + x0;
                    for dx in 0..WIN {
                        let dx_v = lx[row + dx] - mu_x;
                        let dy_v = ly[row + dx] - mu_y;
                        var_x += dx_v * dx_v;
                        var_y += dy_v * dy_v;
                        cov_xy += dx_v * dy_v;
                    }
                }
                var_x /= N - 1.0;
                var_y /= N - 1.0;
                cov_xy /= N - 1.0;

                let num = (2.0 * mu_x * mu_y + C1) * (2.0 * cov_xy + C2);
                let den = (mu_x * mu_x + mu_y * mu_y + C1) * (var_x + var_y + C2);
                ssim_sum += num / den;
                win_count += 1;
            }
        }
        ssim_sum / (win_count as f64)
    }

    #[test]
    fn transient_secret_stores_and_drops_cleanly() {
        let s = TransientSecret::from_slice(b"S3cr3tPass!");
        assert_eq!(s.as_bytes(), b"S3cr3tPass!");
        drop(s);
    }

    #[test]
    fn streaming_compress_preserves_ssim_across_presets_and_optional_bm01() {
        let input = temp_path("synth_ssim_in.pdf");
        let raw_pdf = build_synthetic_rgb_pdf_for_ssim(256, 256, 72);
        std::fs::write(&input, &raw_pdf).unwrap();
        let (ref_w, ref_h, ref_rgba) = render_page_rgba(&input, 0, 150);

        let presets: [(&str, f64, u8, bool, f64); 4] = [
            ("lossless", 150.0, 80, false, 0.9999),
            ("low", 200.0, 85, true, 0.95),
            ("med", 150.0, 75, true, 0.90),
            ("high", 96.0, 55, true, 0.80),
        ];

        for (name, ppi, quality, allow_lossy, min_ssim) in presets {
            let out = temp_path(&format!("synth_ssim_{name}.pdf"));
            let out_bytes = compress_pdf_file(&input, &out, ppi, quality, allow_lossy)
                .unwrap_or_else(|e| panic!("preset {name} compress failed: {e}"));
            assert!(out_bytes > 0);
            if allow_lossy {
                assert!(
                    out_bytes < raw_pdf.len() as u64,
                    "preset {name}: expected {out_bytes} < {}",
                    raw_pdf.len()
                );
            }
            let doc = PdfDocument::open(&out).unwrap();
            assert_eq!(doc.page_count().unwrap(), 1);
            drop(doc);

            let (w, h, rgba) = render_page_rgba(&out, 0, 150);
            assert_eq!((w, h), (ref_w, ref_h), "dimensions changed for {name}");
            let ssim = compute_luminance_ssim(&ref_rgba, &rgba, w, h);
            assert!(
                ssim >= min_ssim,
                "preset {name}: SSIM {ssim:.5} < threshold {min_ssim:.5}"
            );
            let _ = std::fs::remove_file(out);
        }

        let bm01 = Path::new("../../tools/corpus/out/BM-01_baseline_10pp.pdf");
        if bm01.exists() {
            let (bm_w, bm_h, bm_ref) = render_page_rgba(bm01, 0, 150);
            for (name, ppi, quality, allow_lossy, min_ssim) in presets {
                let out_bm01 = temp_path(&format!("bm01_ssim_{name}.pdf"));
                let bytes = compress_pdf_file(bm01, &out_bm01, ppi, quality, allow_lossy)
                    .unwrap_or_else(|e| panic!("BM-01 preset {name} failed: {e}"));
                assert!(bytes > 0);
                let doc = PdfDocument::open(&out_bm01).unwrap();
                assert_eq!(doc.page_count().unwrap(), 10);
                drop(doc);

                let (w, h, rgba) = render_page_rgba(&out_bm01, 0, 150);
                assert_eq!((w, h), (bm_w, bm_h));
                let ssim = compute_luminance_ssim(&bm_ref, &rgba, w, h);
                assert!(
                    ssim >= min_ssim,
                    "BM-01 preset {name}: SSIM {ssim:.5} < threshold {min_ssim:.5}"
                );
                let _ = std::fs::remove_file(out_bm01);
            }
        }

        let _ = std::fs::remove_file(input);
    }

    #[test]
    fn compress_validates_jpeg_quality_bounds() {
        let input = temp_path("quality_val_in.pdf");
        let out = temp_path("quality_val_out.pdf");
        std::fs::write(&input, build_synthetic_pdf_with_image_and_metadata(32, 32)).unwrap();

        for bad_q in [0u8, 9u8, 101u8, 255u8] {
            let err =
                compress_pdf_file_with_options(&input, &out, 150.0, bad_q, true, false).unwrap_err();
            assert!(
                err.starts_with("INVALID_ARGS:"),
                "expected INVALID_ARGS for jpeg_quality={bad_q}, got {err}"
            );
            assert!(!out.exists());
        }

        for ok_q in [MIN_JPEG_QUALITY, MAX_JPEG_QUALITY] {
            let bytes = compress_pdf_file_with_options(&input, &out, 150.0, ok_q, true, false)
                .expect("boundary jpeg_quality succeeds");
            assert!(bytes > 0);
            let _ = std::fs::remove_file(&out);
        }

        let _ = std::fs::remove_file(input);
    }

    #[test]
    fn compress_validates_target_ppi_bounds() {
        let input = temp_path("ppi_val_in.pdf");
        let out = temp_path("ppi_val_out.pdf");
        std::fs::write(&input, build_synthetic_pdf_with_image_and_metadata(32, 32)).unwrap();

        for bad_ppi in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY, 71.9, 600.1, 0.0, -150.0] {
            let err = compress_pdf_file_with_options(&input, &out, bad_ppi, 80, true, false)
                .unwrap_err();
            assert!(
                err.starts_with("INVALID_ARGS:"),
                "expected INVALID_ARGS for ppi={bad_ppi}, got {err}"
            );
            assert!(!out.exists());
        }

        for ok_ppi in [72.0, 600.0] {
            let bytes = compress_pdf_file_with_options(&input, &out, ok_ppi, 80, false, false)
                .expect("boundary target_ppi succeeds");
            assert!(bytes > 0);
            let _ = std::fs::remove_file(&out);
        }

        let _ = std::fs::remove_file(input);
    }

    #[test]
    fn compress_and_images_to_pdf_honor_cancel_token() {
        let pdf_in = temp_path("cancel_in.pdf");
        let pdf_out = temp_path("cancel_out.pdf");
        std::fs::write(&pdf_in, build_synthetic_pdf_with_image_and_metadata(32, 32)).unwrap();

        let cancelled = Arc::new(AtomicBool::new(true));
        let err_pdf = compress_pdf_file_with_cancel(
            &pdf_in,
            &pdf_out,
            150.0,
            80,
            true,
            true,
            Some(&cancelled),
        )
        .unwrap_err();
        assert!(err_pdf.starts_with("CANCELLED:"), "got {err_pdf}");
        assert!(!pdf_out.exists());

        let img_in = temp_path("cancel_img.png");
        let img_out = temp_path("cancel_img_out.pdf");
        let img = DynamicImage::new_rgb8(16, 16);
        img.save(&img_in).unwrap();

        let err_img = images_to_pdf_files_with_cancel(
            &[img_in.as_path()],
            &img_out,
            150,
            80,
            true,
            Some(cancelled.as_ref()),
        )
        .unwrap_err();
        assert!(err_img.starts_with("CANCELLED:"), "got {err_img}");
        assert!(!img_out.exists());

        let active = Arc::new(AtomicBool::new(false));
        let ok_bytes = images_to_pdf_files_with_cancel(
            &[img_in.as_path()],
            &img_out,
            150,
            80,
            true,
            Some(active.as_ref()),
        )
        .expect("uncancelled images_to_pdf succeeds");
        assert!(ok_bytes > 0);

        for p in [pdf_in, pdf_out, img_in, img_out] {
            let _ = std::fs::remove_file(p);
        }
    }

    #[test]
    fn cancel_registry_prevents_uaf_and_double_free() {
        assert!(cancel_registry::lookup(0).is_none());
        assert!(cancel_registry::lookup(-42).is_none());

        let h1 = cancel_registry::create();
        let h2 = cancel_registry::create();
        assert!(h1 >= 1 && h2 > h1);

        let arc1 = cancel_registry::lookup(h1).expect("live handle resolves");
        assert!(!arc1.load(Ordering::SeqCst));

        // Destroying h1 removes it from registry without invalidating cloned Arcs.
        cancel_registry::destroy(h1);
        assert!(cancel_registry::lookup(h1).is_none());
        // Double-destroy and cancel-after-destroy are safe no-ops.
        cancel_registry::destroy(h1);
        cancel_registry::cancel(h1);
        assert!(!arc1.load(Ordering::SeqCst));

        // Cancelling h2 flips only h2's flag.
        let arc2 = cancel_registry::lookup(h2).expect("h2 live");
        cancel_registry::cancel(h2);
        assert!(arc2.load(Ordering::SeqCst));
        cancel_registry::destroy(h2);
        // Existing clone remains valid after destroy.
        assert!(arc2.load(Ordering::SeqCst));
    }

    #[test]
    fn in_flight_cancellation_aborts_mid_execution() {
        // 1. In-flight cancellation of images_to_pdf_files_with_cancel via BoundedVecWriter/page loop.
        let mut img_paths = Vec::new();
        for i in 0..8 {
            let p = temp_path(&format!("inflight_img_{i}.png"));
            let mut buf = ImageBuffer::<Rgb<u8>, Vec<u8>>::new(512, 512);
            for (x, y, px) in buf.enumerate_pixels_mut() {
                *px = Rgb([
                    ((x.wrapping_mul(17) ^ y.wrapping_mul(31)) & 0xFF) as u8,
                    ((x.wrapping_add(y.wrapping_mul(13))) & 0xFF) as u8,
                    (((x ^ y).wrapping_mul(29) + i as u32 * 7) & 0xFF) as u8,
                ]);
            }
            DynamicImage::ImageRgb8(buf).save(&p).unwrap();
            img_paths.push(p);
        }
        let img_refs: Vec<&Path> = img_paths.iter().map(std::path::PathBuf::as_path).collect();
        let img_pdf_out = temp_path("inflight_img_out.pdf");
        let _ = std::fs::remove_file(&img_pdf_out);

        let img_handle = cancel_registry::create();
        let img_arc = cancel_registry::lookup(img_handle).unwrap();
        let out_watch = img_pdf_out.clone();
        let img_canceller = std::thread::spawn(move || {
            // Wait until StreamingPdfImageWriter has created the output file (mid-execution).
            for _ in 0..10_000 {
                if out_watch.exists() {
                    break;
                }
                std::thread::sleep(std::time::Duration::from_micros(200));
            }
            cancel_registry::cancel(img_handle);
        });
        let img_res = images_to_pdf_files_with_cancel(
            &img_refs,
            &img_pdf_out,
            150,
            80,
            true,
            Some(img_arc.as_ref()),
        );
        img_canceller.join().unwrap();
        cancel_registry::destroy(img_handle);
        let img_err = img_res.expect_err("expected in-flight images_to_pdf cancellation");
        assert!(img_err.starts_with("CANCELLED:"), "got {img_err}");
        assert!(!img_pdf_out.exists(), "partial output PDF must be removed");

        for p in img_paths {
            let _ = std::fs::remove_file(p);
        }

        // 2. In-flight cancellation of compress_pdf_file_with_cancel mid-execution.
        let multi_pdf_in = temp_path("inflight_compress_in.pdf");
        let multi_pdf_out = temp_path("inflight_compress_out.pdf");
        std::fs::write(&multi_pdf_in, build_multipage_synthetic_pdf(48, 256)).unwrap();

        let pdf_handle = cancel_registry::create();
        let pdf_arc = cancel_registry::lookup(pdf_handle).unwrap();
        let pdf_canceller = std::thread::spawn(move || {
            std::thread::sleep(std::time::Duration::from_millis(5));
            cancel_registry::cancel(pdf_handle);
        });
        let pdf_res = compress_pdf_file_with_cancel(
            &multi_pdf_in,
            &multi_pdf_out,
            150.0,
            75,
            true,
            true,
            Some(&pdf_arc),
        );
        pdf_canceller.join().unwrap();
        cancel_registry::destroy(pdf_handle);
        let pdf_err = pdf_res.expect_err("expected in-flight compress_pdf cancellation");
        assert!(pdf_err.starts_with("CANCELLED:"), "got {pdf_err}");
        assert!(!multi_pdf_out.exists(), "partial compressed PDF must be removed");

        let _ = std::fs::remove_file(multi_pdf_in);
    }

    #[test]
    fn compress_strip_metadata_removes_info_xmp_pieceinfo_and_thumb() {
        let input = temp_path("meta_in.pdf");
        let out_lossless_keep = temp_path("meta_keep.pdf");
        let out_lossless_scrub = temp_path("meta_scrub_lossless.pdf");
        let out_lossy_scrub = temp_path("meta_scrub_lossy.pdf");
        std::fs::write(&input, build_synthetic_pdf_with_metadata()).unwrap();

        let keep_bytes = compress_pdf_file_with_options(
            &input,
            &out_lossless_keep,
            150.0,
            80,
            false,
            false,
        )
        .expect("lossless keep succeeds");
        assert!(keep_bytes > 0);

        let scrub_lossless_bytes = compress_pdf_file_with_options(
            &input,
            &out_lossless_scrub,
            150.0,
            80,
            false,
            true,
        )
        .expect("lossless scrub succeeds");
        assert!(scrub_lossless_bytes > 0);

        let scrub_lossy_bytes = compress_pdf_file_with_options(
            &input,
            &out_lossy_scrub,
            150.0,
            80,
            true,
            true,
        )
        .expect("lossy scrub succeeds");
        assert!(scrub_lossy_bytes > 0);

        // Verify un-scrubbed still carries Info fields
        let doc_keep = PdfDocument::open(&out_lossless_keep).unwrap();
        let info_ref_keep = doc_keep
            .trailer()
            .as_dict()
            .and_then(|d| d.get("Info"))
            .and_then(|o| o.as_reference())
            .expect("Info ref present");
        let info_keep = doc_keep.load_object(info_ref_keep).unwrap();
        assert!(info_keep.as_dict().unwrap().contains_key("Producer"));

        // Verify scrubbed outputs have empty Info, no Metadata/PieceInfo/Thumb, and no leaked strings
        for scrubbed_path in [&out_lossless_scrub, &out_lossy_scrub] {
            let doc = PdfDocument::open(scrubbed_path).unwrap();
            let catalog = doc.catalog().unwrap();
            let cat_dict = catalog.as_dict().unwrap();
            assert!(!cat_dict.contains_key("Metadata"));
            assert!(!cat_dict.contains_key("PieceInfo"));

            if let Some(info_ref) = doc
                .trailer()
                .as_dict()
                .and_then(|d| d.get("Info"))
                .and_then(|o| o.as_reference())
            {
                let info_obj = doc.load_object(info_ref).unwrap();
                assert!(info_obj.as_dict().unwrap().is_empty());
            }

            for id in doc.all_object_ids() {
                if id == 0 {
                    continue;
                }
                if let Ok(obj) = doc.load_object(ObjectRef { id, gen: 0 }) {
                    let dict_opt = match &obj {
                        Object::Dictionary(d) => Some(d),
                        Object::Stream { dict, .. } => Some(dict),
                        _ => None,
                    };
                    if let Some(dict) = dict_opt {
                        assert!(!dict.contains_key("Metadata"));
                        assert!(!dict.contains_key("PieceInfo"));
                        assert!(!dict.contains_key("Thumb"));
                    }
                }
            }

            let raw = std::fs::read(scrubbed_path).unwrap();
            let raw_lossy = String::from_utf8_lossy(&raw);
            assert!(!raw_lossy.contains("LeakyApp"));
            assert!(!raw_lossy.contains("LeakyPDF"));
            assert!(!raw_lossy.contains("Sensitive XMP"));
            assert!(!raw_lossy.contains("FAKE_THUMB_DATA"));
            assert!(!raw_lossy.contains("KeepOut"));
        }

        let bm01 = Path::new("../../tools/corpus/out/BM-01_baseline_10pp.pdf");
        if bm01.exists() {
            let out_bm01 = temp_path("bm01_scrub.pdf");
            let bytes = compress_pdf_file_with_options(bm01, &out_bm01, 150.0, 80, false, true)
                .expect("BM-01 lossless scrub succeeds");
            assert!(bytes > 0);
            let doc = PdfDocument::open(&out_bm01).unwrap();
            let catalog = doc.catalog().unwrap();
            assert!(!catalog.as_dict().unwrap().contains_key("Metadata"));
            let _ = std::fs::remove_file(out_bm01);
        }

        for p in [input, out_lossless_keep, out_lossless_scrub, out_lossy_scrub] {
            let _ = std::fs::remove_file(p);
        }
    }

    #[test]
    fn metadata_scrub_handles_deeply_nested_objects_without_stack_overflow() {
        let input = temp_path("nested_meta_in.pdf");
        std::fs::write(&input, build_synthetic_pdf_with_metadata()).unwrap();

        // Depth 64 nested dicts/arrays inside modified_objects_mut() must scrub cleanly in place.
        let doc = PdfDocument::open(&input).unwrap();
        let mut editor = DocumentEditor::from_document(doc).unwrap();
        let mut inner = HashMap::new();
        inner.insert("PieceInfo".to_string(), Object::Name("Secret".to_string()));
        inner.insert("Thumb".to_string(), Object::Integer(1));
        let mut nested = Object::Dictionary(inner);
        for _ in 0..64 {
            let mut outer = HashMap::new();
            outer.insert("Child".to_string(), nested);
            nested = Object::Array(vec![Object::Dictionary(outer)]);
        }
        let mut stream_dict = HashMap::new();
        stream_dict.insert("Nested".to_string(), nested);
        stream_dict.insert("Metadata".to_string(), Object::Integer(99));
        editor.modified_objects_mut().insert(
            999,
            Object::Stream {
                dict: stream_dict,
                body: b"STREAM_PAYLOAD_INTACT".to_vec().into(),
            },
        );

        metadata_scrub::scrub_editor_metadata(&mut editor)
            .expect("depth 64 metadata scrub succeeds");
        let scrubbed = editor.modified_objects_mut().get(&999).unwrap();
        match scrubbed {
            Object::Stream { dict, body } => {
                assert!(!dict.contains_key("Metadata"));
                assert_eq!(body.read_whole_raw().unwrap(), b"STREAM_PAYLOAD_INTACT");
            }
            _ => panic!("expected Object::Stream"),
        }

        // Depth 400 (> MAX_SCRUB_DEPTH=256) must fail gracefully without stack overflow.
        let doc2 = PdfDocument::open(&input).unwrap();
        let mut editor2 = DocumentEditor::from_document(doc2).unwrap();
        let mut deep = Object::Dictionary(HashMap::new());
        for _ in 0..400 {
            let mut wrap = HashMap::new();
            wrap.insert("Next".to_string(), deep);
            deep = Object::Dictionary(wrap);
        }
        editor2.modified_objects_mut().insert(1000, deep);
        let err = metadata_scrub::scrub_editor_metadata(&mut editor2).unwrap_err();
        assert!(err.starts_with("METADATA_SCRUB_LIMIT:"), "got {err}");

        let _ = std::fs::remove_file(input);
    }

    #[test]
    fn rejects_spoofed_tiff_and_bmp_by_magic_bytes() {
        assert!(sniff_image_format(b"II*\0\x08\0\0\0")
            .unwrap_err()
            .starts_with("UNSUPPORTED_FORMAT:"));
        assert!(sniff_image_format(b"MM\0*\0\0\0\x08")
            .unwrap_err()
            .starts_with("UNSUPPORTED_FORMAT:"));
        assert!(sniff_image_format(b"BM\x36\0\0\0\0\0")
            .unwrap_err()
            .starts_with("UNSUPPORTED_FORMAT:"));
        assert!(sniff_image_format(b"GIF89a").is_err());

        let fake_tiff = temp_path("spoofed_tiff.jpg");
        let fake_bmp = temp_path("spoofed_bmp.png");
        let out = temp_path("spoofed_out.pdf");
        std::fs::write(&fake_tiff, b"II*\0\x08\0\0\0payload").unwrap();
        std::fs::write(&fake_bmp, b"BM\x10\0\0\0\0\0\0\0\x0e\0\0\0").unwrap();

        let err1 = images_to_pdf_files(&[fake_tiff.as_path()], &out, 150, 80, true).unwrap_err();
        assert!(err1.starts_with("UNSUPPORTED_FORMAT:"), "got {err1}");
        assert!(!out.exists());

        let err2 = images_to_pdf_files(&[fake_bmp.as_path()], &out, 150, 80, true).unwrap_err();
        assert!(err2.starts_with("UNSUPPORTED_FORMAT:"), "got {err2}");
        assert!(!out.exists());

        for corpus_spoof in [
            Path::new("../../tools/corpus/out/BM-06_images/spoofed_bmp_as_png.png"),
            Path::new("../../tools/corpus/out/BM-06_images/spoofed_tiff_as_jpg.jpg"),
        ] {
            if corpus_spoof.exists() {
                let err = images_to_pdf_files(&[corpus_spoof], &out, 150, 80, true).unwrap_err();
                assert!(err.starts_with("UNSUPPORTED_FORMAT:"), "got {err}");
            }
        }

        let _ = std::fs::remove_file(fake_tiff);
        let _ = std::fs::remove_file(fake_bmp);
    }

    fn crc32(data: &[u8]) -> u32 {
        let mut crc = 0xFFFF_FFFFu32;
        for &b in data {
            crc ^= b as u32;
            for _ in 0..8 {
                let mask = (crc & 1).wrapping_neg();
                crc = (crc >> 1) ^ (0xEDB8_8320 & mask);
            }
        }
        !crc
    }

    fn push_png_chunk(png: &mut Vec<u8>, chunk_type: &[u8; 4], data: &[u8]) {
        png.extend_from_slice(&(data.len() as u32).to_be_bytes());
        let mut crc_input = Vec::with_capacity(4 + data.len());
        crc_input.extend_from_slice(chunk_type);
        crc_input.extend_from_slice(data);
        png.extend_from_slice(&crc_input);
        png.extend_from_slice(&crc32(&crc_input).to_be_bytes());
    }

    fn build_png_header_with_dimensions(width: u32, height: u32) -> Vec<u8> {
        let mut ihdr = Vec::with_capacity(13);
        ihdr.extend_from_slice(&width.to_be_bytes());
        ihdr.extend_from_slice(&height.to_be_bytes());
        ihdr.extend_from_slice(&[8, 2, 0, 0, 0]);

        let mut png = vec![0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
        push_png_chunk(&mut png, b"IHDR", &ihdr);
        push_png_chunk(&mut png, b"IDAT", &[0x78, 0x9C]);
        push_png_chunk(&mut png, b"IEND", &[]);
        png
    }

    #[test]
    fn rejects_pixel_bomb_before_allocating_buffer() {
        let bomb_edge = temp_path("pixel_bomb_10000x10000.png");
        let bomb_mp = temp_path("pixel_bomb_7100x7100.png");
        let out = temp_path("bomb_out.pdf");

        std::fs::write(&bomb_edge, build_png_header_with_dimensions(10_000, 10_000)).unwrap();
        let err = images_to_pdf_files(&[bomb_edge.as_path()], &out, 150, 80, true).unwrap_err();
        assert!(err.starts_with("PIXEL_LIMIT_EXCEEDED:"), "got {err}");

        // Edge <= 8192 (7100), but total pixels = 50,410,000 > 50,000,000
        std::fs::write(&bomb_mp, build_png_header_with_dimensions(7_100, 7_100)).unwrap();
        let err_mp = images_to_pdf_files(&[bomb_mp.as_path()], &out, 150, 80, true).unwrap_err();
        assert!(err_mp.starts_with("PIXEL_LIMIT_EXCEEDED:"), "got {err_mp}");

        let adv03 = Path::new("../../tools/corpus/out/adversarial/ADV-03_pixel_bomb_50k.png");
        if adv03.exists() {
            let err2 = images_to_pdf_files(&[adv03], &out, 150, 80, true).unwrap_err();
            assert!(err2.starts_with("PIXEL_LIMIT_EXCEEDED:"), "got {err2}");
        }

        let _ = std::fs::remove_file(bomb_edge);
        let _ = std::fs::remove_file(bomb_mp);
    }

    #[test]
    fn exif_orientation_parser_and_14400pt_clamping() {
        for tag in 1u16..=8 {
            let le = build_synthetic_exif_jpeg(true, tag);
            let be = build_synthetic_exif_jpeg(false, tag);
            assert_eq!(parse_jpeg_exif_orientation(&le), Some(tag as u8));
            assert_eq!(parse_jpeg_exif_orientation(&be), Some(tag as u8));
        }

        // Standard 150 DPI Fit Image: 300x600 px -> 144x288 pt
        let (w, h) = compute_page_size_points(300, 600, 150);
        assert!((w - 144.0).abs() < 1e-6);
        assert!((h - 288.0).abs() < 1e-6);

        // Proportional clamping at 14,400 pt preserving exact 2:1 ratio
        let (cw, ch) = compute_page_size_points(30_000, 15_000, 72);
        assert!((cw - MAX_PDF_PAGE_PT).abs() < 1e-6);
        assert!((ch - 7_200.0).abs() < 1e-6);
    }

    #[test]
    fn exif_tags_1_to_8_swap_dimensions_for_5_to_8_unconditionally() {
        let out = temp_path("exif_1_to_8_synth.pdf");
        let mut paths = Vec::new();
        for tag in 1u16..=8 {
            let p = temp_path(&format!("synth_exif_{tag}.jpg"));
            std::fs::write(&p, build_decodable_jpeg_with_exif(40, 20, tag)).unwrap();
            paths.push(p);
        }
        let refs: Vec<&Path> = paths.iter().map(std::path::PathBuf::as_path).collect();
        let bytes = images_to_pdf_files(&refs, &out, 150, 80, true).expect("exif 1..8 succeeds");
        assert!(bytes > 0);

        let doc = PdfDocument::open(&out).unwrap();
        assert_eq!(doc.page_count().unwrap(), 8);

        let mut editor = DocumentEditor::from_document(doc).unwrap();
        let mut boxes = Vec::with_capacity(8);
        for page_idx in 0..8 {
            boxes.push(editor.get_page_media_box(page_idx).unwrap());
        }
        let (w0, h0) = (boxes[0][2], boxes[0][3]);
        assert!(w0 > h0, "expected 40x20 aspect w0 > h0, got {w0}x{h0}");
        for b in &boxes[0..4] {
            assert!((b[2] - w0).abs() < 0.05 && (b[3] - h0).abs() < 0.05);
        }
        for b in &boxes[4..8] {
            assert!(
                (b[2] - h0).abs() < 0.05 && (b[3] - w0).abs() < 0.05,
                "expected swapped ({h0}, {w0}), got ({}, {})",
                b[2],
                b[3]
            );
        }

        for p in paths {
            let _ = std::fs::remove_file(p);
        }
        let _ = std::fs::remove_file(out);
    }

    #[test]
    fn in_place_rgb_orientation_matches_dynamic_image_for_all_8_tags() {
        let mut base = ImageBuffer::<Rgb<u8>, Vec<u8>>::new(5, 3);
        for y in 0..3u32 {
            for x in 0..5u32 {
                base.put_pixel(x, y, Rgb([(x * 40) as u8, (y * 80) as u8, (x + y * 10) as u8]));
            }
        }
        let dyn_base = DynamicImage::ImageRgb8(base);
        for tag in 1u8..=8 {
            let orientation = Orientation::from_exif(tag).unwrap();
            let mut expected = dyn_base.clone();
            expected.apply_orientation(orientation);

            let mut actual_buf = dyn_base.clone().into_rgb8().into_raw();
            let (aw, ah) = apply_rgb_orientation_inplace(&mut actual_buf, 5, 3, orientation)
                .expect("in-place orientation succeeds");
            assert_eq!((aw, ah), expected.dimensions(), "dims mismatch for tag {tag}");
            assert_eq!(actual_buf, expected.into_rgb8().into_raw(), "pixel mismatch for tag {tag}");
        }
    }

    #[test]
    fn png_alpha_composited_onto_white_and_webp_and_exif_stripped() {
        // 2x2 RGBA PNG: top-left transparent (0,0,0,0), top-right red (255,0,0,255),
        // bottom-left 50% black (0,0,0,128 -> ~127 gray on white), bottom-right transparent
        let mut rgba = ImageBuffer::<Rgba<u8>, Vec<u8>>::new(2, 2);
        rgba.put_pixel(0, 0, Rgba([0, 0, 0, 0]));
        rgba.put_pixel(1, 0, Rgba([255, 0, 0, 255]));
        rgba.put_pixel(0, 1, Rgba([0, 0, 0, 128]));
        rgba.put_pixel(1, 1, Rgba([10, 20, 30, 0]));

        let dyn_img = DynamicImage::ImageRgba8(rgba);
        let composited = composite_alpha_onto_white(dyn_img.clone()).unwrap();
        assert_eq!(&composited[0..3], &[255, 255, 255]); // transparent -> white
        assert_eq!(&composited[3..6], &[255, 0, 0]); // opaque red preserved
        assert!((composited[6] as i32 - 127).abs() <= 1); // 50% black on white
        assert_eq!(&composited[9..12], &[255, 255, 255]); // transparent -> white

        let png_path = temp_path("alpha_white.png");
        let webp_path = temp_path("synth_sample.webp");
        let out_pdf = temp_path("alpha_white.pdf");
        dyn_img.save(&png_path).unwrap();
        DynamicImage::new_rgb8(4, 4)
            .save_with_format(&webp_path, ImageFormat::WebP)
            .unwrap();

        let inputs = vec![png_path.as_path(), webp_path.as_path()];
        let bytes =
            images_to_pdf_files(&inputs, &out_pdf, 150, 85, true).expect("images_to_pdf succeeds");
        assert!(bytes > 0);

        let doc = PdfDocument::open(&out_pdf).unwrap();
        assert_eq!(doc.page_count().unwrap(), 2);
        assert!(doc
            .trailer()
            .as_dict()
            .and_then(|d| d.get("Info"))
            .is_none());

        // Ensure no Exif APP1 bytes leaked into embedded JPEG streams
        let raw_pdf = std::fs::read(&out_pdf).unwrap();
        assert!(!raw_pdf.windows(6).any(|w| w == b"Exif\0\0"));

        for p in [png_path, webp_path, out_pdf] {
            let _ = std::fs::remove_file(p);
        }
    }

    #[test]
    fn composite_alpha_handles_non_rgba8_variants_and_malformed_exif_offsets() {
        // Luma8
        let mut luma8 = ImageBuffer::<Luma<u8>, Vec<u8>>::new(2, 1);
        luma8.put_pixel(0, 0, Luma([42]));
        luma8.put_pixel(1, 0, Luma([200]));
        assert_eq!(
            composite_alpha_onto_white(DynamicImage::ImageLuma8(luma8)).unwrap(),
            vec![42, 42, 42, 200, 200, 200]
        );

        // LumaA8
        let mut lumaa8 = ImageBuffer::<LumaA<u8>, Vec<u8>>::new(2, 1);
        lumaa8.put_pixel(0, 0, LumaA([0, 0]));
        lumaa8.put_pixel(1, 0, LumaA([10, 255]));
        assert_eq!(
            composite_alpha_onto_white(DynamicImage::ImageLumaA8(lumaa8)).unwrap(),
            vec![255, 255, 255, 10, 10, 10]
        );

        // Luma16 & LumaA16
        let mut luma16 = ImageBuffer::<Luma<u16>, Vec<u16>>::new(1, 1);
        luma16.put_pixel(0, 0, Luma([0x8000]));
        assert_eq!(
            composite_alpha_onto_white(DynamicImage::ImageLuma16(luma16)).unwrap(),
            vec![0x80, 0x80, 0x80]
        );
        let mut lumaa16 = ImageBuffer::<LumaA<u16>, Vec<u16>>::new(2, 1);
        lumaa16.put_pixel(0, 0, LumaA([0, 0]));
        lumaa16.put_pixel(1, 0, LumaA([0x4000, 65_535]));
        assert_eq!(
            composite_alpha_onto_white(DynamicImage::ImageLumaA16(lumaa16)).unwrap(),
            vec![255, 255, 255, 0x40, 0x40, 0x40]
        );

        // Rgb16 & Rgba16
        let mut rgb16 = ImageBuffer::<Rgb<u16>, Vec<u16>>::new(1, 1);
        rgb16.put_pixel(0, 0, Rgb([0x1200, 0x3400, 0x5600]));
        assert_eq!(
            composite_alpha_onto_white(DynamicImage::ImageRgb16(rgb16)).unwrap(),
            vec![0x12, 0x34, 0x56]
        );
        let mut rgba16 = ImageBuffer::<Rgba<u16>, Vec<u16>>::new(2, 1);
        rgba16.put_pixel(0, 0, Rgba([0, 0, 0, 0]));
        rgba16.put_pixel(1, 0, Rgba([0xAA00, 0xBB00, 0xCC00, 65_535]));
        assert_eq!(
            composite_alpha_onto_white(DynamicImage::ImageRgba16(rgba16)).unwrap(),
            vec![255, 255, 255, 0xAA, 0xBB, 0xCC]
        );

        // Malformed EXIF IFD0 offset (0xFFFFFFFF) must fail cleanly without overflow
        let mut malformed = vec![0xFF, 0xD8, 0xFF, 0xE1, 0x00, 0x10];
        malformed.extend_from_slice(b"Exif\0\0");
        malformed.extend_from_slice(b"II*\0\xFF\xFF\xFF\xFF");
        malformed.extend_from_slice(&[0xFF, 0xD9]);
        assert_eq!(parse_jpeg_exif_orientation(&malformed), None);
    }

    #[test]
    fn orientation_apply_swaps_non_square_image_dimensions() {
        let img = DynamicImage::new_rgb8(40, 20);
        let mut rotated = img.clone();
        rotated.apply_orientation(Orientation::Rotate90);
        assert_eq!(rotated.dimensions(), (20, 40));

        let mut transposed = img;
        transposed.apply_orientation(Orientation::Rotate270FlipH);
        assert_eq!(transposed.dimensions(), (20, 40));
    }

    #[test]
    fn invalid_args_rejected_cleanly() {
        let out = temp_path("invalid_out.pdf");
        let dummy = temp_path("dummy.jpg");
        assert!(images_to_pdf_files(&[], &out, 150, 80, true)
            .unwrap_err()
            .starts_with("INVALID_ARGS:"));
        assert!(images_to_pdf_files(&[dummy.as_path()], &out, 50, 80, true)
            .unwrap_err()
            .starts_with("INVALID_ARGS:"));
        assert!(images_to_pdf_files(&[dummy.as_path()], &out, 150, 5, true)
            .unwrap_err()
            .starts_with("INVALID_ARGS:"));
    }
}
