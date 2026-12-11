//! `Images to PDF` pipeline with magic-byte sniffing, pixel-bomb guardrails,
//! EXIF Orientation (1..=8) normalization, alpha-on-white compositing,
//! Fit Image DPI scaling + 14,400 pt clamping, and O(1)-page streaming PDF output (ADR-005).

use std::fs::File;
use std::io::{BufReader, BufWriter, Read, Seek, SeekFrom, Write};
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};

use image::metadata::Orientation;
use image::{
    DynamicImage, GenericImageView, ImageDecoder, ImageError, ImageFormat, ImageReader, Limits,
};
use jpeg_encoder::{ColorType as JpegColorType, Encoder as JpegEncoder};

use pdf_oxide::host::positioned_write::{CountingWriter, PositionedWrite};

pub const DEFAULT_FIT_IMAGE_DPI: u32 = 150;
pub const MIN_CUSTOM_DPI: u32 = 72;
pub const MAX_CUSTOM_DPI: u32 = 600;
pub const MIN_JPEG_QUALITY: u8 = 10;
pub const MAX_JPEG_QUALITY: u8 = 100;
pub const MAX_IMAGE_EDGE_PX: u32 = 8_192;
pub const MAX_IMAGE_PIXELS: u64 = 50_000_000;
pub const MAX_PDF_PAGE_PT: f64 = 14_400.0;
pub const MAX_DECODE_ALLOC_BYTES: u64 = 200 * 1024 * 1024;
pub const MAX_COMBINED_LIVE_BYTES: usize = 224 * 1024 * 1024;

const JPEG_MAGIC: [u8; 3] = [0xFF, 0xD8, 0xFF];
const PNG_MAGIC: [u8; 8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];

/// Sniffs supported image formats strictly from magic header bytes.
///
/// Only JPEG, PNG, and WebP are accepted; TIFF, BMP, and unknown formats are
/// rejected even when disguised with `.jpg`/`.png`/`.webp` extensions.
pub fn sniff_image_format(header: &[u8]) -> Result<ImageFormat, String> {
    if header.len() >= JPEG_MAGIC.len() && header[..3] == JPEG_MAGIC {
        return Ok(ImageFormat::Jpeg);
    }
    if header.len() >= PNG_MAGIC.len() && header[..8] == PNG_MAGIC {
        return Ok(ImageFormat::Png);
    }
    if header.len() >= 12 && &header[0..4] == b"RIFF" && &header[8..12] == b"WEBP" {
        return Ok(ImageFormat::WebP);
    }
    if header.len() >= 4
        && (&header[0..4] == b"II*\0" || &header[0..4] == b"MM\0*")
    {
        return Err("UNSUPPORTED_FORMAT: TIFF images are not supported".to_string());
    }
    if header.len() >= 2 && &header[0..2] == b"BM" {
        return Err("UNSUPPORTED_FORMAT: BMP images are not supported".to_string());
    }
    Err("UNSUPPORTED_FORMAT: unrecognized or unsupported image format".to_string())
}

/// Parses EXIF Orientation (`1..=8`) from raw JPEG bytes by scanning APP1 (`0xFFE1`)
/// `Exif\0\0` TIFF IFD0 entries. Returns `None` if no valid orientation tag is present.
pub fn parse_jpeg_exif_orientation(bytes: &[u8]) -> Option<u8> {
    if bytes.len() < 4 || bytes[0] != 0xFF || bytes[1] != 0xD8 {
        return None;
    }
    let mut pos = 2usize;
    while pos < bytes.len() {
        while pos < bytes.len() && bytes[pos] == 0xFF {
            pos += 1;
        }
        if pos >= bytes.len() {
            break;
        }
        let marker = bytes[pos];
        pos += 1;

        // End of headers / standalone markers.
        if marker == 0xD9 || marker == 0xDA || marker == 0x00 {
            break;
        }
        if marker == 0x01 || (0xD0..=0xD8).contains(&marker) {
            continue;
        }

        let Some(len_end) = pos.checked_add(2) else {
            break;
        };
        if len_end > bytes.len() {
            break;
        }
        let seg_len = u16::from_be_bytes([bytes[pos], bytes[pos + 1]]) as usize;
        let Some(seg_end) = pos.checked_add(seg_len) else {
            break;
        };
        if seg_len < 2 || seg_end > bytes.len() {
            break;
        }
        let payload = &bytes[pos + 2..seg_end];
        if marker == 0xE1 && payload.len() >= 14 && &payload[..6] == b"Exif\0\0" {
            if let Some(code) = parse_tiff_ifd0_orientation(&payload[6..]) {
                return Some(code);
            }
        }
        pos = seg_end;
    }
    None
}

fn parse_tiff_ifd0_orientation(tiff: &[u8]) -> Option<u8> {
    if tiff.len() < 8 {
        return None;
    }
    let little_endian = match &tiff[0..2] {
        b"II" => true,
        b"MM" => false,
        _ => return None,
    };
    let read_u16 = |off: usize| -> Option<u16> {
        let end = off.checked_add(2)?;
        let slice = tiff.get(off..end)?;
        Some(if little_endian {
            u16::from_le_bytes([slice[0], slice[1]])
        } else {
            u16::from_be_bytes([slice[0], slice[1]])
        })
    };
    let read_u32 = |off: usize| -> Option<u32> {
        let end = off.checked_add(4)?;
        let slice = tiff.get(off..end)?;
        Some(if little_endian {
            u32::from_le_bytes([slice[0], slice[1], slice[2], slice[3]])
        } else {
            u32::from_be_bytes([slice[0], slice[1], slice[2], slice[3]])
        })
    };

    if read_u16(2)? != 42 {
        return None;
    }
    let ifd0 = read_u32(4)? as usize;
    let count = read_u16(ifd0)? as usize;
    let entries_start = ifd0.checked_add(2)?;

    for idx in 0..count {
        let entry = entries_start.checked_add(idx.checked_mul(12)?)?;
        let tag = read_u16(entry)?;
        let field_type = read_u16(entry.checked_add(2)?)?;
        let val_count = read_u32(entry.checked_add(4)?)?;
        if tag == 0x0112 && field_type == 3 && val_count >= 1 {
            let val = read_u16(entry.checked_add(8)?)?;
            if (1..=8).contains(&val) {
                return Some(val as u8);
            }
            return None;
        }
    }
    None
}

/// Computes PDF page `(width_pt, height_pt)` from visual pixel dimensions at [target_dpi],
/// clamping proportionally so `max(width_pt, height_pt) <= 14_400.0` (ADR-005).
pub fn compute_page_size_points(width_px: u32, height_px: u32, target_dpi: u32) -> (f64, f64) {
    let dpi = target_dpi.max(1) as f64;
    let mut w_pt = (width_px as f64) * 72.0 / dpi;
    let mut h_pt = (height_px as f64) * 72.0 / dpi;
    let max_edge = w_pt.max(h_pt);
    if max_edge > MAX_PDF_PAGE_PT {
        let scale = MAX_PDF_PAGE_PT / max_edge;
        w_pt *= scale;
        h_pt *= scale;
    }
    (w_pt, h_pt)
}

#[inline]
fn composite_u8_on_white(c: u8, alpha: u8) -> u8 {
    let a = alpha as u16;
    let inv = 255 - a;
    (((c as u16) * a + 255 * inv + 127) / 255) as u8
}

#[inline]
fn composite_u16_on_white(c: u16, alpha: u16) -> u8 {
    let a = alpha as u64;
    let inv = 65_535u64 - a;
    let blended_16 = ((c as u64) * a + 65_535u64 * inv + 32_767u64) / 65_535u64;
    (blended_16 >> 8) as u8
}

#[inline]
fn f32_to_u8(v: f32) -> u8 {
    (v.clamp(0.0, 1.0) * 255.0).round() as u8
}

#[inline]
fn composite_f32_on_white(c: f32, alpha: f32) -> u8 {
    let a = alpha.clamp(0.0, 1.0);
    let blended = c.clamp(0.0, 1.0) * a + (1.0 - a);
    (blended.clamp(0.0, 1.0) * 255.0).round() as u8
}

fn alloc_bounded_rgb_buffer(rgb_len: usize) -> Result<Vec<u8>, String> {
    if rgb_len > MAX_COMBINED_LIVE_BYTES {
        return Err("PIXEL_LIMIT_EXCEEDED: RGB buffer exceeds live memory budget".to_string());
    }
    let mut out = Vec::new();
    out.try_reserve_exact(rgb_len)
        .map_err(|_| "PIXEL_LIMIT_EXCEEDED: failed to allocate RGB buffer".to_string())?;
    Ok(out)
}

/// Composites an image's alpha channel (if any) onto solid white (`#FFFFFF`)
/// without cloning `Rgb8` or calling `into_rgba8()` on non-`Rgba8` variants,
/// returning tightly packed RGB8 pixels.
pub fn composite_alpha_onto_white(img: DynamicImage) -> Result<Vec<u8>, String> {
    let (w, h) = img.dimensions();
    let w_usize = w as usize;
    let h_usize = h as usize;
    let pixel_count = w_usize
        .checked_mul(h_usize)
        .ok_or_else(|| "PIXEL_LIMIT_EXCEEDED: image dimensions overflow".to_string())?;
    let rgb_len = pixel_count
        .checked_mul(3)
        .ok_or_else(|| "PIXEL_LIMIT_EXCEEDED: RGB buffer size overflow".to_string())?;

    match img {
        DynamicImage::ImageRgb8(buf) => {
            let raw = buf.into_raw();
            if raw.len() < rgb_len {
                return Err("IO_ERROR: unexpected RGB buffer length".to_string());
            }
            Ok(raw)
        }
        DynamicImage::ImageRgba8(buf) => {
            let expected_rgba_len = pixel_count
                .checked_mul(4)
                .ok_or_else(|| "PIXEL_LIMIT_EXCEEDED: RGBA buffer size overflow".to_string())?;
            let mut raw = buf.into_raw();
            if raw.len() < expected_rgba_len {
                return Err("IO_ERROR: unexpected RGBA buffer length".to_string());
            }
            // Write index (3 * i) never overtakes read index (4 * i), so in-place compaction is safe.
            for i in 0..pixel_count {
                let src = i * 4;
                let dst = i * 3;
                let a = raw[src + 3];
                raw[dst] = composite_u8_on_white(raw[src], a);
                raw[dst + 1] = composite_u8_on_white(raw[src + 1], a);
                raw[dst + 2] = composite_u8_on_white(raw[src + 2], a);
            }
            raw.truncate(rgb_len);
            Ok(raw)
        }
        DynamicImage::ImageLuma8(buf) => {
            let src = buf.as_raw();
            if src.len() < pixel_count {
                return Err("IO_ERROR: unexpected Luma8 buffer length".to_string());
            }
            let mut out = alloc_bounded_rgb_buffer(rgb_len)?;
            for row in src.chunks_exact(w_usize).take(h_usize) {
                for &y in row {
                    out.extend_from_slice(&[y, y, y]);
                }
            }
            Ok(out)
        }
        DynamicImage::ImageLumaA8(buf) => {
            let row_elems = w_usize
                .checked_mul(2)
                .ok_or_else(|| "PIXEL_LIMIT_EXCEEDED: LumaA8 row overflow".to_string())?;
            let expected = row_elems
                .checked_mul(h_usize)
                .ok_or_else(|| "PIXEL_LIMIT_EXCEEDED: LumaA8 buffer overflow".to_string())?;
            let src = buf.as_raw();
            if src.len() < expected {
                return Err("IO_ERROR: unexpected LumaA8 buffer length".to_string());
            }
            let mut out = alloc_bounded_rgb_buffer(rgb_len)?;
            for row in src.chunks_exact(row_elems).take(h_usize) {
                for px in row.as_chunks::<2>().0 {
                    let y = composite_u8_on_white(px[0], px[1]);
                    out.extend_from_slice(&[y, y, y]);
                }
            }
            Ok(out)
        }
        DynamicImage::ImageLuma16(buf) => {
            let src = buf.as_raw();
            if src.len() < pixel_count {
                return Err("IO_ERROR: unexpected Luma16 buffer length".to_string());
            }
            let mut out = alloc_bounded_rgb_buffer(rgb_len)?;
            for row in src.chunks_exact(w_usize).take(h_usize) {
                for &v in row {
                    let y = (v >> 8) as u8;
                    out.extend_from_slice(&[y, y, y]);
                }
            }
            Ok(out)
        }
        DynamicImage::ImageLumaA16(buf) => {
            let row_elems = w_usize
                .checked_mul(2)
                .ok_or_else(|| "PIXEL_LIMIT_EXCEEDED: LumaA16 row overflow".to_string())?;
            let expected = row_elems
                .checked_mul(h_usize)
                .ok_or_else(|| "PIXEL_LIMIT_EXCEEDED: LumaA16 buffer overflow".to_string())?;
            let src = buf.as_raw();
            if src.len() < expected {
                return Err("IO_ERROR: unexpected LumaA16 buffer length".to_string());
            }
            let mut out = alloc_bounded_rgb_buffer(rgb_len)?;
            for row in src.chunks_exact(row_elems).take(h_usize) {
                for px in row.as_chunks::<2>().0 {
                    let y = composite_u16_on_white(px[0], px[1]);
                    out.extend_from_slice(&[y, y, y]);
                }
            }
            Ok(out)
        }
        DynamicImage::ImageRgb16(buf) => {
            let src = buf.as_raw();
            if src.len() < rgb_len {
                return Err("IO_ERROR: unexpected Rgb16 buffer length".to_string());
            }
            let row_elems = w_usize * 3;
            let mut out = alloc_bounded_rgb_buffer(rgb_len)?;
            for row in src.chunks_exact(row_elems).take(h_usize) {
                for px in row.as_chunks::<3>().0 {
                    out.extend_from_slice(&[
                        (px[0] >> 8) as u8,
                        (px[1] >> 8) as u8,
                        (px[2] >> 8) as u8,
                    ]);
                }
            }
            Ok(out)
        }
        DynamicImage::ImageRgba16(buf) => {
            let row_elems = w_usize
                .checked_mul(4)
                .ok_or_else(|| "PIXEL_LIMIT_EXCEEDED: Rgba16 row overflow".to_string())?;
            let expected = row_elems
                .checked_mul(h_usize)
                .ok_or_else(|| "PIXEL_LIMIT_EXCEEDED: Rgba16 buffer overflow".to_string())?;
            let src = buf.as_raw();
            if src.len() < expected {
                return Err("IO_ERROR: unexpected Rgba16 buffer length".to_string());
            }
            let mut out = alloc_bounded_rgb_buffer(rgb_len)?;
            for row in src.chunks_exact(row_elems).take(h_usize) {
                for px in row.as_chunks::<4>().0 {
                    let a = px[3];
                    out.extend_from_slice(&[
                        composite_u16_on_white(px[0], a),
                        composite_u16_on_white(px[1], a),
                        composite_u16_on_white(px[2], a),
                    ]);
                }
            }
            Ok(out)
        }
        DynamicImage::ImageRgb32F(buf) => {
            let src = buf.as_raw();
            if src.len() < rgb_len {
                return Err("IO_ERROR: unexpected Rgb32F buffer length".to_string());
            }
            let row_elems = w_usize * 3;
            let mut out = alloc_bounded_rgb_buffer(rgb_len)?;
            for row in src.chunks_exact(row_elems).take(h_usize) {
                for px in row.as_chunks::<3>().0 {
                    out.extend_from_slice(&[
                        f32_to_u8(px[0]),
                        f32_to_u8(px[1]),
                        f32_to_u8(px[2]),
                    ]);
                }
            }
            Ok(out)
        }
        DynamicImage::ImageRgba32F(buf) => {
            let row_elems = w_usize
                .checked_mul(4)
                .ok_or_else(|| "PIXEL_LIMIT_EXCEEDED: Rgba32F row overflow".to_string())?;
            let expected = row_elems
                .checked_mul(h_usize)
                .ok_or_else(|| "PIXEL_LIMIT_EXCEEDED: Rgba32F buffer overflow".to_string())?;
            let src = buf.as_raw();
            if src.len() < expected {
                return Err("IO_ERROR: unexpected Rgba32F buffer length".to_string());
            }
            let mut out = alloc_bounded_rgb_buffer(rgb_len)?;
            for row in src.chunks_exact(row_elems).take(h_usize) {
                for px in row.as_chunks::<4>().0 {
                    let a = px[3];
                    out.extend_from_slice(&[
                        composite_f32_on_white(px[0], a),
                        composite_f32_on_white(px[1], a),
                        composite_f32_on_white(px[2], a),
                    ]);
                }
            }
            Ok(out)
        }
        other => {
            let mut out = alloc_bounded_rgb_buffer(rgb_len)?;
            for y in 0..h {
                for x in 0..w {
                    let px = other.get_pixel(x, y).0;
                    out.extend_from_slice(&[
                        composite_u8_on_white(px[0], px[3]),
                        composite_u8_on_white(px[1], px[3]),
                        composite_u8_on_white(px[2], px[3]),
                    ]);
                }
            }
            Ok(out)
        }
    }
}

#[inline]
fn swap_rgb_pixels(rgb: &mut [u8], a_idx: usize, b_idx: usize) {
    let a = a_idx * 3;
    let b = b_idx * 3;
    for c in 0..3 {
        rgb.swap(a + c, b + c);
    }
}

#[inline]
fn read_rgb_px(rgb: &[u8], idx: usize) -> [u8; 3] {
    let off = idx * 3;
    [rgb[off], rgb[off + 1], rgb[off + 2]]
}

#[inline]
fn write_rgb_px(rgb: &mut [u8], idx: usize, px: [u8; 3]) {
    let off = idx * 3;
    rgb[off] = px[0];
    rgb[off + 1] = px[1];
    rgb[off + 2] = px[2];
}

fn flip_h_rgb(rgb: &mut [u8], w: usize, h: usize) {
    for y in 0..h {
        let row_start = y * w;
        for x in 0..(w / 2) {
            swap_rgb_pixels(rgb, row_start + x, row_start + (w - 1 - x));
        }
    }
}

fn flip_v_rgb(rgb: &mut [u8], w: usize, h: usize) {
    let row_bytes = w * 3;
    for y in 0..(h / 2) {
        let bot_row_start = (h - 1 - y) * row_bytes;
        let (top, bot) = rgb.split_at_mut(bot_row_start);
        top[y * row_bytes..(y + 1) * row_bytes].swap_with_slice(&mut bot[..row_bytes]);
    }
}

fn rotate180_rgb(rgb: &mut [u8], w: usize, h: usize) {
    let n = w * h;
    for i in 0..(n / 2) {
        swap_rgb_pixels(rgb, i, n - 1 - i);
    }
}

fn transpose_rgb_inplace(rgb: &mut [u8], w: usize, h: usize) -> Result<(), String> {
    if w <= 1 || h <= 1 {
        return Ok(());
    }
    let n = w
        .checked_mul(h)
        .ok_or_else(|| "PIXEL_LIMIT_EXCEEDED: transpose dimensions overflow".to_string())?;
    let word_count = n.div_ceil(64);
    let bitset_bytes = word_count
        .checked_mul(std::mem::size_of::<u64>())
        .ok_or_else(|| "PIXEL_LIMIT_EXCEEDED: transpose bitset size overflow".to_string())?;
    if rgb
        .len()
        .checked_add(bitset_bytes)
        .is_none_or(|total| total > MAX_COMBINED_LIVE_BYTES)
    {
        return Err("PIXEL_LIMIT_EXCEEDED: transpose exceeds live memory budget".to_string());
    }

    let mut visited = vec![0u64; word_count];
    for start in 0..n {
        if (visited[start / 64] & (1u64 << (start % 64))) != 0 {
            continue;
        }
        let mut cur = start;
        let mut carried = read_rgb_px(rgb, cur);
        loop {
            visited[cur / 64] |= 1u64 << (cur % 64);
            let dst = (cur % w) * h + (cur / w);
            let prev = read_rgb_px(rgb, dst);
            write_rgb_px(rgb, dst, carried);
            carried = prev;
            cur = dst;
            if cur == start {
                break;
            }
        }
    }
    Ok(())
}

/// Applies EXIF [orientation] to a tightly packed RGB8 buffer in-place so 90/270
/// rotations never allocate a second full-frame image buffer.
pub(crate) fn apply_rgb_orientation_inplace(
    rgb: &mut [u8],
    width: u32,
    height: u32,
    orientation: Orientation,
) -> Result<(u32, u32), String> {
    let w = width as usize;
    let h = height as usize;
    let expected_len = w
        .checked_mul(h)
        .and_then(|px| px.checked_mul(3))
        .ok_or_else(|| "PIXEL_LIMIT_EXCEEDED: RGB orientation size overflow".to_string())?;
    if rgb.len() != expected_len {
        return Err("IO_ERROR: RGB buffer length mismatch".to_string());
    }

    match orientation {
        Orientation::NoTransforms => Ok((width, height)),
        Orientation::FlipHorizontal => {
            flip_h_rgb(rgb, w, h);
            Ok((width, height))
        }
        Orientation::FlipVertical => {
            flip_v_rgb(rgb, w, h);
            Ok((width, height))
        }
        Orientation::Rotate180 => {
            rotate180_rgb(rgb, w, h);
            Ok((width, height))
        }
        Orientation::Rotate90 => {
            transpose_rgb_inplace(rgb, w, h)?;
            flip_h_rgb(rgb, h, w);
            Ok((height, width))
        }
        Orientation::Rotate270 => {
            transpose_rgb_inplace(rgb, w, h)?;
            flip_v_rgb(rgb, h, w);
            Ok((height, width))
        }
        Orientation::Rotate90FlipH => {
            transpose_rgb_inplace(rgb, w, h)?;
            Ok((height, width))
        }
        Orientation::Rotate270FlipH => {
            transpose_rgb_inplace(rgb, w, h)?;
            rotate180_rgb(rgb, h, w);
            Ok((height, width))
        }
    }
}

struct BoundedVecWriter<'a> {
    buf: &'a mut Vec<u8>,
    max_bytes: usize,
    cancel: Option<&'a AtomicBool>,
}

impl Write for BoundedVecWriter<'_> {
    fn write(&mut self, data: &[u8]) -> std::io::Result<usize> {
        if is_cancelled(self.cancel) {
            return Err(std::io::Error::other("CANCELLED: operation cancelled"));
        }
        let new_len = self
            .buf
            .len()
            .checked_add(data.len())
            .ok_or_else(|| std::io::Error::other("PIXEL_LIMIT_EXCEEDED: JPEG buffer overflow"))?;
        if new_len > self.max_bytes {
            return Err(std::io::Error::other(
                "PIXEL_LIMIT_EXCEEDED: combined live image/PDF allocation limit exceeded",
            ));
        }
        self.buf.extend_from_slice(data);
        Ok(data.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

struct PreparedImagePage {
    width_px: u32,
    height_px: u32,
    width_pt: f64,
    height_pt: f64,
    jpeg_bytes: Vec<u8>,
}

fn decode_and_prepare_page(
    path: &Path,
    target_dpi: u32,
    jpeg_quality: u8,
    cancel: Option<&AtomicBool>,
) -> Result<PreparedImagePage, String> {
    let mut file = File::open(path).map_err(|e| format!("IO_ERROR: open failed: {e}"))?;
    let mut header = [0u8; 16];
    let n = file
        .read(&mut header)
        .map_err(|e| format!("IO_ERROR: header read failed: {e}"))?;
    let fmt = sniff_image_format(&header[..n])?;

    file.seek(SeekFrom::Start(0))
        .map_err(|e| format!("IO_ERROR: seek failed: {e}"))?;

    let mut reader = ImageReader::with_format(BufReader::new(file), fmt);
    let mut limits = Limits::default();
    limits.max_image_width = Some(MAX_IMAGE_EDGE_PX);
    limits.max_image_height = Some(MAX_IMAGE_EDGE_PX);
    limits.max_alloc = Some(MAX_DECODE_ALLOC_BYTES);
    reader.limits(limits.clone());

    let mut decoder = reader.into_decoder().map_err(|e| match e {
        ImageError::Limits(limit_err) => format!("PIXEL_LIMIT_EXCEEDED: {limit_err}"),
        other => format!("UNSUPPORTED_FORMAT: invalid image header: {other}"),
    })?;

    let (raw_w, raw_h) = decoder.dimensions();
    if raw_w == 0 || raw_h == 0 {
        return Err("INVALID_ARGS: image has zero dimensions".to_string());
    }
    let total_pixels = (raw_w as u64)
        .checked_mul(raw_h as u64)
        .ok_or_else(|| "PIXEL_LIMIT_EXCEEDED: pixel count overflow".to_string())?;
    if raw_w > MAX_IMAGE_EDGE_PX || raw_h > MAX_IMAGE_EDGE_PX || total_pixels > MAX_IMAGE_PIXELS {
        return Err(format!(
            "PIXEL_LIMIT_EXCEEDED: {}x{} ({} px) exceeds {}px edge or {} px cap",
            raw_w, raw_h, total_pixels, MAX_IMAGE_EDGE_PX, MAX_IMAGE_PIXELS
        ));
    }
    let decoded_bytes = total_pixels
        .checked_mul(decoder.color_type().bytes_per_pixel() as u64)
        .ok_or_else(|| "PIXEL_LIMIT_EXCEEDED: decoded byte size overflow".to_string())?;
    if decoded_bytes > MAX_DECODE_ALLOC_BYTES {
        return Err(format!(
            "PIXEL_LIMIT_EXCEEDED: decoded buffer {} bytes exceeds {} byte cap",
            decoded_bytes, MAX_DECODE_ALLOC_BYTES
        ));
    }

    decoder
        .set_limits(limits)
        .map_err(|e| format!("PIXEL_LIMIT_EXCEEDED: {e}"))?;

    let mut orientation = decoder.orientation().unwrap_or(Orientation::NoTransforms);
    if orientation == Orientation::NoTransforms {
        if let Ok(Some(exif)) = decoder.exif_metadata() {
            if let Some(parsed) = Orientation::from_exif_chunk(&exif) {
                orientation = parsed;
            }
        }
    }
    if fmt == ImageFormat::Jpeg && orientation == Orientation::NoTransforms {
        if let Some(code) = read_jpeg_exif_orientation_fallback(path) {
            if let Some(parsed) = Orientation::from_exif(code) {
                orientation = parsed;
            }
        }
    }

    let img = DynamicImage::from_decoder(decoder).map_err(|e| match e {
        ImageError::Limits(limit_err) => format!("PIXEL_LIMIT_EXCEEDED: {limit_err}"),
        other => format!("IO_ERROR: image decode failed: {other}"),
    })?;

    // Composite alpha onto white first (shrinking 4bpp -> 3bpp in-place), then
    // apply EXIF orientation in-place to keep peak RSS well under Tier-1 320 MB.
    let mut rgb = composite_alpha_onto_white(img)?;
    let (vis_w, vis_h) = apply_rgb_orientation_inplace(&mut rgb, raw_w, raw_h, orientation)?;
    if vis_w == 0 || vis_h == 0 || vis_w > MAX_IMAGE_EDGE_PX || vis_h > MAX_IMAGE_EDGE_PX {
        return Err(format!(
            "PIXEL_LIMIT_EXCEEDED: oriented dimensions {}x{} invalid",
            vis_w, vis_h
        ));
    }

    let max_jpeg_bytes = MAX_COMBINED_LIVE_BYTES.saturating_sub(rgb.len());
    if max_jpeg_bytes == 0 {
        return Err(
            "PIXEL_LIMIT_EXCEEDED: combined live image/PDF allocation limit exceeded".to_string(),
        );
    }

    let w_u16 = u16::try_from(vis_w)
        .map_err(|_| "PIXEL_LIMIT_EXCEEDED: width exceeds u16 JPEG limit".to_string())?;
    let h_u16 = u16::try_from(vis_h)
        .map_err(|_| "PIXEL_LIMIT_EXCEEDED: height exceeds u16 JPEG limit".to_string())?;

    let mut jpeg_bytes = Vec::new();
    let encoder = JpegEncoder::new(
        BoundedVecWriter {
            buf: &mut jpeg_bytes,
            max_bytes: max_jpeg_bytes,
            cancel,
        },
        jpeg_quality,
    );
    encoder.encode(&rgb, w_u16, h_u16, JpegColorType::Rgb).map_err(|e| {
        if is_cancelled(cancel) {
            return "CANCELLED: operation cancelled".to_string();
        }
        let msg = e.to_string();
        if msg.starts_with("PIXEL_LIMIT_EXCEEDED:") {
            msg
        } else {
            format!("IO_ERROR: jpeg encode failed: {msg}")
        }
    })?;
    drop(rgb);

    let (width_pt, height_pt) = compute_page_size_points(vis_w, vis_h, target_dpi);
    Ok(PreparedImagePage {
        width_px: vis_w,
        height_px: vis_h,
        width_pt,
        height_pt,
        jpeg_bytes,
    })
}

fn read_jpeg_exif_orientation_fallback(path: &Path) -> Option<u8> {
    let mut f = File::open(path).ok()?;
    let mut prefix = vec![0u8; 64 * 1024];
    let n = f.read(&mut prefix).ok()?;
    prefix.truncate(n);
    parse_jpeg_exif_orientation(&prefix)
}

struct StreamingPdfImageWriter {
    writer: CountingWriter<BufWriter<File>>,
    next_obj_id: u32,
    xref_offsets: Vec<(u32, u64)>,
    page_ids: Vec<u32>,
}

impl StreamingPdfImageWriter {
    const CATALOG_ID: u32 = 1;
    const PAGES_ID: u32 = 2;

    fn create(output_path: &Path) -> Result<Self, String> {
        let file = File::create(output_path).map_err(|e| format!("IO_ERROR: create failed: {e}"))?;
        let mut writer = CountingWriter::new(BufWriter::with_capacity(256 * 1024, file));
        writer
            .write_all(b"%PDF-1.7\n%\xE2\xE3\xCF\xD3\n")
            .map_err(|e| format!("IO_ERROR: header write failed: {e}"))?;
        Ok(Self {
            writer,
            next_obj_id: 3,
            xref_offsets: Vec::new(),
            page_ids: Vec::new(),
        })
    }

    fn alloc_id(&mut self) -> u32 {
        let id = self.next_obj_id;
        self.next_obj_id += 1;
        id
    }

    fn write_page(&mut self, page: &PreparedImagePage) -> Result<(), String> {
        let img_id = self.alloc_id();
        let content_id = self.alloc_id();
        let page_id = self.alloc_id();

        let img_offset = self.writer.position();
        self.xref_offsets.push((img_id, img_offset));
        write!(
            self.writer,
            "{img_id} 0 obj\n<< /Type /XObject /Subtype /Image /Width {} /Height {} /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode /Length {} >>\nstream\n",
            page.width_px,
            page.height_px,
            page.jpeg_bytes.len()
        )
        .and_then(|_| self.writer.write_all(&page.jpeg_bytes))
        .and_then(|_| self.writer.write_all(b"\nendstream\nendobj\n"))
        .map_err(|e| format!("IO_ERROR: image stream write failed: {e}"))?;

        let content_stream = format!(
            "q {:.4} 0 0 {:.4} 0 0 cm /Im0 Do Q\n",
            page.width_pt, page.height_pt
        );
        let content_offset = self.writer.position();
        self.xref_offsets.push((content_id, content_offset));
        write!(
            self.writer,
            "{content_id} 0 obj\n<< /Length {} >>\nstream\n{}endstream\nendobj\n",
            content_stream.len(),
            content_stream
        )
        .map_err(|e| format!("IO_ERROR: content stream write failed: {e}"))?;

        let page_offset = self.writer.position();
        self.xref_offsets.push((page_id, page_offset));
        write!(
            self.writer,
            "{page_id} 0 obj\n<< /Type /Page /Parent {} 0 R /MediaBox [0 0 {:.4} {:.4}] /Resources << /XObject << /Im0 {img_id} 0 R >> >> /Contents {content_id} 0 R >>\nendobj\n",
            Self::PAGES_ID,
            page.width_pt,
            page.height_pt
        )
        .map_err(|e| format!("IO_ERROR: page object write failed: {e}"))?;

        self.page_ids.push(page_id);
        Ok(())
    }

    fn finish(mut self, strip_metadata: bool) -> Result<u64, String> {
        let catalog_offset = self.writer.position();
        self.xref_offsets.push((Self::CATALOG_ID, catalog_offset));
        write!(
            self.writer,
            "{} 0 obj\n<< /Type /Catalog /Pages {} 0 R >>\nendobj\n",
            Self::CATALOG_ID,
            Self::PAGES_ID
        )
        .map_err(|e| format!("IO_ERROR: catalog write failed: {e}"))?;

        let kids: String = self
            .page_ids
            .iter()
            .map(|id| format!("{id} 0 R"))
            .collect::<Vec<_>>()
            .join(" ");
        let pages_offset = self.writer.position();
        self.xref_offsets.push((Self::PAGES_ID, pages_offset));
        write!(
            self.writer,
            "{} 0 obj\n<< /Type /Pages /Kids [{}] /Count {} >>\nendobj\n",
            Self::PAGES_ID,
            kids,
            self.page_ids.len()
        )
        .map_err(|e| format!("IO_ERROR: pages tree write failed: {e}"))?;

        let info_id = if !strip_metadata {
            let id = self.alloc_id();
            let offset = self.writer.position();
            self.xref_offsets.push((id, offset));
            write!(
                self.writer,
                "{id} 0 obj\n<< /Creator (Offline PDF Toolbox) >>\nendobj\n"
            )
            .map_err(|e| format!("IO_ERROR: info write failed: {e}"))?;
            Some(id)
        } else {
            None
        };

        self.xref_offsets.sort_by_key(|(id, _)| *id);
        let total_objs = self.next_obj_id;
        let xref_offset = self.writer.position();

        writeln!(self.writer, "xref").map_err(|e| format!("IO_ERROR: xref write failed: {e}"))?;
        writeln!(self.writer, "0 {total_objs}")
            .map_err(|e| format!("IO_ERROR: xref size write failed: {e}"))?;
        writeln!(self.writer, "0000000000 65535 f ")
            .map_err(|e| format!("IO_ERROR: xref entry write failed: {e}"))?;
        for (_, offset) in &self.xref_offsets {
            writeln!(self.writer, "{offset:010} 00000 n ")
                .map_err(|e| format!("IO_ERROR: xref entry write failed: {e}"))?;
        }

        match info_id {
            Some(id) => write!(
                self.writer,
                "trailer\n<< /Size {total_objs} /Root {} 0 R /Info {id} 0 R >>\nstartxref\n{xref_offset}\n%%EOF\n",
                Self::CATALOG_ID
            ),
            None => write!(
                self.writer,
                "trailer\n<< /Size {total_objs} /Root {} 0 R >>\nstartxref\n{xref_offset}\n%%EOF\n",
                Self::CATALOG_ID
            ),
        }
        .map_err(|e| format!("IO_ERROR: trailer write failed: {e}"))?;

        self.writer
            .flush()
            .map_err(|e| format!("IO_ERROR: flush failed: {e}"))?;
        Ok(self.writer.position())
    }
}

#[inline]
fn is_cancelled(cancel: Option<&AtomicBool>) -> bool {
    cancel.is_some_and(|flag| flag.load(Ordering::Relaxed))
}

/// Converts [image_paths] (JPEG/PNG/WebP verified via magic bytes) into a multi-page
/// PDF at [output_path] using Fit Image DPI scaling (`72..=600`, default `150`),
/// EXIF orientation normalization (`1..=8`), alpha-on-white compositing, and
/// streaming PDF output. Returns output byte count on success.
pub fn images_to_pdf_files(
    image_paths: &[&Path],
    output_path: &Path,
    target_dpi: u32,
    jpeg_quality: u8,
    strip_metadata: bool,
) -> Result<u64, String> {
    images_to_pdf_files_with_cancel(
        image_paths,
        output_path,
        target_dpi,
        jpeg_quality,
        strip_metadata,
        None,
    )
}

/// Cancellable variant of [`images_to_pdf_files`] polling [cancel] between pages.
pub fn images_to_pdf_files_with_cancel(
    image_paths: &[&Path],
    output_path: &Path,
    target_dpi: u32,
    jpeg_quality: u8,
    strip_metadata: bool,
    cancel: Option<&AtomicBool>,
) -> Result<u64, String> {
    if is_cancelled(cancel) {
        return Err("CANCELLED: operation cancelled".to_string());
    }
    if image_paths.is_empty() {
        return Err("INVALID_ARGS: image_paths must not be empty".to_string());
    }
    if !(MIN_CUSTOM_DPI..=MAX_CUSTOM_DPI).contains(&target_dpi) {
        return Err(format!(
            "INVALID_ARGS: target_dpi {} outside {}..={}",
            target_dpi, MIN_CUSTOM_DPI, MAX_CUSTOM_DPI
        ));
    }
    if !(MIN_JPEG_QUALITY..=MAX_JPEG_QUALITY).contains(&jpeg_quality) {
        return Err(format!(
            "INVALID_ARGS: jpeg_quality {} outside {}..={}",
            jpeg_quality, MIN_JPEG_QUALITY, MAX_JPEG_QUALITY
        ));
    }

    let mut pdf = StreamingPdfImageWriter::create(output_path)?;
    for path in image_paths {
        if is_cancelled(cancel) {
            drop(pdf);
            let _ = std::fs::remove_file(output_path);
            return Err("CANCELLED: operation cancelled".to_string());
        }
        let page = match decode_and_prepare_page(path, target_dpi, jpeg_quality, cancel) {
            Ok(p) => p,
            Err(e) => {
                drop(pdf);
                let _ = std::fs::remove_file(output_path);
                return Err(e);
            }
        };
        if is_cancelled(cancel) {
            drop(page);
            drop(pdf);
            let _ = std::fs::remove_file(output_path);
            return Err("CANCELLED: operation cancelled".to_string());
        }
        if let Err(e) = pdf.write_page(&page) {
            drop(pdf);
            let _ = std::fs::remove_file(output_path);
            return Err(e);
        }
    }

    if is_cancelled(cancel) {
        drop(pdf);
        let _ = std::fs::remove_file(output_path);
        return Err("CANCELLED: operation cancelled".to_string());
    }

    match pdf.finish(strip_metadata) {
        Ok(bytes) => Ok(bytes),
        Err(e) => {
            let _ = std::fs::remove_file(output_path);
            Err(e)
        }
    }
}
