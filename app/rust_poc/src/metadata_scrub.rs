//! Full non-incremental metadata GC scrub helpers (ADR-005).
//!
//! Strips `/Info` (neutralizing `/Producer`, `/Creator`, timestamps, and custom keys),
//! catalog `/Metadata` (root XMP), per-page/XObject `/Metadata`, `/PieceInfo`,
//! `/Thumb`, and embedded JPEG APP1 (EXIF/GPS/XMP), APP13 (IPTC), and COM segments
//! before a full GC rewrite (`SaveOptions::full_rewrite()`).

use std::collections::HashMap;

use pdf_oxide::cancel::CancelCheck;
use pdf_oxide::document::PdfDocument;
use pdf_oxide::editor::DocumentEditor;
use pdf_oxide::object::{Object, ObjectRef, StreamBody};
use pdf_oxide::redaction::{OcgPolicy, RedactionOptions};

const SCRUBBED_DICT_KEYS: &[&str] = &["Metadata", "PieceInfo", "Thumb"];
const MAX_SCRUB_DEPTH: usize = 256;
const MAX_SCRUB_VISITS: usize = 250_000;

enum ScrubTarget<'a> {
    Dict(&'a mut HashMap<String, Object>),
    Obj(&'a mut Object),
}

fn is_dct_filter_name(name: &str) -> bool {
    matches!(name, "DCTDecode" | "DCT")
}

fn is_bare_dct_image_stream(dict: &HashMap<String, Object>, source: Option<&PdfDocument>) -> bool {
    if let Some(subtype) = dict.get("Subtype").and_then(Object::as_name) {
        if subtype != "Image" {
            return false;
        }
    }
    let Some(filter_obj) = dict.get("Filter") else {
        return false;
    };
    let resolved_owned;
    let filter = match filter_obj {
        Object::Reference(_) => {
            let Some(doc) = source else {
                return false;
            };
            match doc.resolve_object(filter_obj) {
                Ok(obj) => {
                    resolved_owned = obj;
                    &resolved_owned
                }
                Err(_) => return false,
            }
        }
        other => other,
    };
    match filter {
        Object::Name(name) => is_dct_filter_name(name),
        Object::Array(items) => {
            items.len() == 1 && items[0].as_name().is_some_and(is_dct_filter_name)
        }
        _ => false,
    }
}

/// Strips `APP1` (`0xFFE1`: EXIF/GPS/XMP), `APP13` (`0xFFED`: IPTC), and `COM`
/// (`0xFFFE`) marker segments from a raw JPEG bitstream while preserving `APP0`,
/// `APP2` (ICC), `DQT`, `DHT`, `SOF`, and the `SOS` (`0xFFDA`) entropy stream.
///
/// Returns `Some(stripped)` if at least one metadata segment was removed, or
/// `None` if no target segments were present or the header is not a valid JPEG.
pub fn strip_jpeg_metadata(bytes: &[u8]) -> Option<Vec<u8>> {
    if bytes.len() < 4 || bytes[0] != 0xFF || bytes[1] != 0xD8 {
        return None;
    }

    let mut pos = 2usize;
    let mut last_copied = 0usize;
    let mut out: Option<Vec<u8>> = None;

    while pos < bytes.len() {
        if bytes[pos] != 0xFF {
            return None;
        }
        let marker_start = pos;
        while pos < bytes.len() && bytes[pos] == 0xFF {
            pos += 1;
        }
        if pos >= bytes.len() {
            return None;
        }
        let marker = bytes[pos];
        pos += 1;

        if marker == 0x00 {
            return None;
        }
        // EOI (0xD9) or SOS (0xDA): stop header scan and preserve entropy data verbatim.
        if marker == 0xD9 || marker == 0xDA {
            break;
        }
        // Standalone markers without a length field (TEM, RST0..RST7).
        if marker == 0x01 || (0xD0..=0xD7).contains(&marker) {
            continue;
        }

        let len_end = pos.checked_add(2)?;
        if len_end > bytes.len() {
            return None;
        }
        let seg_len = u16::from_be_bytes([bytes[pos], bytes[pos + 1]]) as usize;
        let seg_end = pos.checked_add(seg_len)?;
        if seg_len < 2 || seg_end > bytes.len() {
            return None;
        }

        if matches!(marker, 0xE1 | 0xED | 0xFE) {
            let buf = out.get_or_insert_with(|| Vec::with_capacity(bytes.len()));
            buf.extend_from_slice(&bytes[last_copied..marker_start]);
            last_copied = seg_end;
        }

        pos = seg_end;
    }

    let mut buf = out?;
    buf.extend_from_slice(&bytes[last_copied..]);
    Some(buf)
}

fn scrub_object_inplace(
    root: &mut Object,
    source: Option<&PdfDocument>,
) -> Result<bool, String> {
    let mut stack: Vec<(ScrubTarget<'_>, usize)> = vec![(ScrubTarget::Obj(root), 0)];
    let mut changed = false;
    let mut visits: usize = 0;

    while let Some((target, depth)) = stack.pop() {
        visits += 1;
        if visits > MAX_SCRUB_VISITS {
            return Err("METADATA_SCRUB_LIMIT: object traversal limit exceeded".to_string());
        }
        if depth > MAX_SCRUB_DEPTH {
            return Err("METADATA_SCRUB_LIMIT: object nesting depth limit exceeded".to_string());
        }

        match target {
            ScrubTarget::Dict(dict) => {
                for key in SCRUBBED_DICT_KEYS {
                    if dict.remove(*key).is_some() {
                        changed = true;
                    }
                }
                let next_depth = depth + 1;
                for value in dict.values_mut() {
                    if matches!(
                        value,
                        Object::Dictionary(_) | Object::Array(_) | Object::Stream { .. }
                    ) {
                        stack.push((ScrubTarget::Obj(value), next_depth));
                    }
                }
            }
            ScrubTarget::Obj(obj) => match obj {
                Object::Dictionary(dict) => {
                    stack.push((ScrubTarget::Dict(dict), depth));
                }
                Object::Stream { dict, body } => {
                    if is_bare_dct_image_stream(dict, source) {
                        if let Ok(raw) = body.read_whole_raw() {
                            if let Some(stripped) = strip_jpeg_metadata(&raw) {
                                dict.insert(
                                    "Length".to_string(),
                                    Object::Integer(stripped.len() as i64),
                                );
                                *body = StreamBody::Inline(stripped.into());
                                changed = true;
                            }
                        }
                    }
                    stack.push((ScrubTarget::Dict(dict), depth));
                }
                Object::Array(items) => {
                    let next_depth = depth + 1;
                    for item in items.iter_mut() {
                        if matches!(
                            item,
                            Object::Dictionary(_) | Object::Array(_) | Object::Stream { .. }
                        ) {
                            stack.push((ScrubTarget::Obj(item), next_depth));
                        }
                    }
                }
                _ => {}
            },
        }
    }

    Ok(changed)
}

/// Scrubs `/Info`, root + object XMP `/Metadata`, `/PieceInfo`, `/Thumb`, and
/// embedded JPEG APP1/APP13/COM metadata segments from [editor] so the
/// subsequent `SaveOptions::full_rewrite()` drops all orphaned metadata objects cleanly.
pub fn scrub_editor_metadata(editor: &mut DocumentEditor) -> Result<(), String> {
    scrub_editor_metadata_cancellable(editor, &CancelCheck::none())
}

/// Cancellable variant of [`scrub_editor_metadata`].
pub fn scrub_editor_metadata_cancellable(
    editor: &mut DocumentEditor,
    cancel: &CancelCheck,
) -> Result<(), String> {
    cancel.check().map_err(|e| e.to_string())?;

    let mut opts = RedactionOptions::default();
    opts.scrub_metadata = true;
    opts.remove_javascript = false;
    opts.remove_embedded_files = false;
    opts.optional_content = OcgPolicy::Keep;
    opts.emit_redaction_artifacts = false;

    editor
        .sanitize_document_cancellable(opts, cancel)
        .map_err(|e| e.to_string())?;

    let mut any_modified = false;
    for (idx, obj) in editor.modified_objects_mut().values_mut().enumerate() {
        if idx & 63 == 0 {
            cancel.check().map_err(|e| e.to_string())?;
        }
        if scrub_object_inplace(obj, None)? {
            any_modified = true;
        }
    }

    let mut source_ids = editor.source().all_object_ids();
    source_ids.sort_unstable();
    source_ids.dedup();

    for (idx, id) in source_ids.into_iter().enumerate() {
        if idx & 63 == 0 {
            cancel.check().map_err(|e| e.to_string())?;
        }
        if id == 0 || editor.modified_objects_mut().contains_key(&id) {
            continue;
        }
        if let Ok(mut obj) = editor.source().load_object(ObjectRef { id, gen: 0 }) {
            if scrub_object_inplace(&mut obj, Some(editor.source()))? {
                editor.modified_objects_mut().insert(id, obj);
                any_modified = true;
            }
        }
    }

    if any_modified {
        editor.set_modified(true);
    }

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::ImageFormat;
    use jpeg_encoder::{ColorType as JpegColorType, Encoder as JpegEncoder};
    use pdf_oxide::editor::SaveOptions;
    use pdf_oxide::host::dispatch::edit_save_with_options;
    use pdf_oxide::host::positioned_write::CountingWriter;
    use std::io::Write;

    fn make_segment(marker: u8, payload: &[u8]) -> Vec<u8> {
        let seg_len = u16::try_from(payload.len() + 2).unwrap();
        let mut seg = Vec::with_capacity(2 + seg_len as usize);
        seg.push(0xFF);
        seg.push(marker);
        seg.extend_from_slice(&seg_len.to_be_bytes());
        seg.extend_from_slice(payload);
        seg
    }

    fn build_exif_with_gps_payload() -> Vec<u8> {
        let mut payload = b"Exif\0\0".to_vec();
        payload.extend_from_slice(b"II*\0\x08\0\0\0\x01\0\x25\x88\x04\0\x01\0\0\0\x1e\0\0\0GPS_LAT_37_42");
        payload
    }

    fn build_jpeg_with_rich_metadata(width: u16, height: u16) -> Vec<u8> {
        let mut pixels = Vec::with_capacity((width as usize) * (height as usize) * 3);
        for y in 0..height {
            for x in 0..width {
                pixels.push(((x * 9) % 255) as u8);
                pixels.push(((y * 7) % 255) as u8);
                pixels.push((((x + y) * 5) % 255) as u8);
            }
        }
        let mut encoded = Vec::new();
        JpegEncoder::new(&mut encoded, 90)
            .encode(&pixels, width, height, JpegColorType::Rgb)
            .unwrap();
        assert_eq!(&encoded[0..2], &[0xFF, 0xD8]);

        // Inject APP1 EXIF/GPS, APP1 XMP, APP2 ICC_PROFILE (must survive), APP13 IPTC, COM.
        let mut out = Vec::with_capacity(encoded.len() + 512);
        out.extend_from_slice(&encoded[0..2]); // SOI
        out.extend_from_slice(&make_segment(0xE1, &build_exif_with_gps_payload()));
        out.extend_from_slice(&make_segment(
            0xE1,
            b"http://ns.adobe.com/xap/1.0/\0<x:xmpmeta>SecretXMP</x:xmpmeta>",
        ));
        out.extend_from_slice(&make_segment(0xE2, b"ICC_PROFILE\0\x01\x01DUMMY_ICC"));
        out.extend_from_slice(&make_segment(0xED, b"Photoshop 3.0\08BIM_SECRET_IPTC"));
        out.extend_from_slice(&make_segment(0xFE, b"SecretCameraComment"));
        out.extend_from_slice(&encoded[2..]);
        out
    }

    fn build_pdf_with_dct_image(jpeg: &[u8]) -> Vec<u8> {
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
            b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Resources << /XObject << /Im0 5 0 R >> >> /Contents 4 0 R >>",
            &mut pdf,
            &mut offsets,
        );
        let content = b"q 100 0 0 100 0 0 cm /Im0 Do Q";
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

        let mut img_obj = format!(
            "<< /Type /XObject /Subtype /Image /Width 24 /Height 24 /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode /Length {} >>\nstream\n",
            jpeg.len()
        )
        .into_bytes();
        img_obj.extend_from_slice(jpeg);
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

    #[test]
    fn scrub_editor_metadata_strips_embedded_jpeg_app1_exif_gps_xmp_iptc_and_com() {
        let jpeg = build_jpeg_with_rich_metadata(24, 24);
        assert!(jpeg.windows(6).any(|w| w == b"Exif\0\0"));
        assert!(jpeg.windows(14).any(|w| w == b"GPS_LAT_37_42\0") || jpeg.windows(13).any(|w| w == b"GPS_LAT_37_42"));
        assert!(jpeg.windows(9).any(|w| w == b"SecretXMP"));
        assert!(jpeg.windows(11).any(|w| w == b"ICC_PROFILE"));
        assert!(jpeg.windows(13).any(|w| w == b"Photoshop 3.0"));
        assert!(jpeg.windows(19).any(|w| w == b"SecretCameraComment"));

        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let in_path = std::env::temp_dir().join(format!("meta_jpeg_in_{nanos}.pdf"));
        let out_path = std::env::temp_dir().join(format!("meta_jpeg_out_{nanos}.pdf"));
        std::fs::write(&in_path, build_pdf_with_dct_image(&jpeg)).unwrap();

        let doc = PdfDocument::open(&in_path).unwrap();
        let mut editor = DocumentEditor::from_document(doc).unwrap();
        scrub_editor_metadata(&mut editor).expect("scrub_editor_metadata succeeds");

        let mut writer = CountingWriter::new(std::fs::File::create(&out_path).unwrap());
        let mut opts = SaveOptions::full_rewrite();
        opts.compress = true;
        edit_save_with_options(&mut editor, &mut writer, &opts, &CancelCheck::none()).unwrap();
        writer.flush().unwrap();
        drop(writer);
        drop(editor);

        let out_doc = PdfDocument::open(&out_path).unwrap();
        let img_obj = out_doc.load_object(ObjectRef { id: 5, gen: 0 }).unwrap();
        let Object::Stream { dict, body } = img_obj else {
            panic!("expected image stream object");
        };
        let scrubbed_jpeg = body.read_whole_raw().unwrap();
        assert_eq!(
            dict.get("Length").and_then(Object::as_integer),
            Some(scrubbed_jpeg.len() as i64)
        );

        // EXIF/GPS, XMP, IPTC, and COM must be gone from both stream and full PDF bytes.
        assert!(!scrubbed_jpeg.windows(6).any(|w| w == b"Exif\0\0"));
        assert!(!scrubbed_jpeg.windows(13).any(|w| w == b"GPS_LAT_37_42"));
        assert!(!scrubbed_jpeg.windows(9).any(|w| w == b"SecretXMP"));
        assert!(!scrubbed_jpeg.windows(13).any(|w| w == b"Photoshop 3.0"));
        assert!(!scrubbed_jpeg.windows(19).any(|w| w == b"SecretCameraComment"));

        // APP0 (JFIF) and APP2 (ICC_PROFILE) + decodable pixel data must be preserved.
        assert!(scrubbed_jpeg.windows(4).any(|w| w == b"JFIF"));
        assert!(scrubbed_jpeg.windows(11).any(|w| w == b"ICC_PROFILE"));
        let decoded = image::load_from_memory_with_format(&scrubbed_jpeg, ImageFormat::Jpeg)
            .expect("stripped JPEG remains valid and decodable");
        assert_eq!(decoded.width(), 24);
        assert_eq!(decoded.height(), 24);

        let raw_pdf = std::fs::read(&out_path).unwrap();
        assert!(!raw_pdf.windows(6).any(|w| w == b"Exif\0\0"));
        assert!(!raw_pdf.windows(9).any(|w| w == b"SecretXMP"));

        let _ = std::fs::remove_file(in_path);
        let _ = std::fs::remove_file(out_path);
    }
}
