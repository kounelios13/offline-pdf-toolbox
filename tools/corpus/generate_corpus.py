#!/usr/bin/env python3
"""Wave-1 Benchmark & Adversarial Corpus Generator (BM-01..BM-07, ADV-*).

Generates deterministic fixtures using Python 3 + Pillow (already available),
and automatically generates BM-07 encrypted matrices when `qpdf` is installed.
"""

from __future__ import annotations

import argparse
import io
import json
import shutil
import struct
import subprocess
import zlib
from pathlib import Path

from PIL import Image, ImageDraw


def build_minimal_pdf(pages: list[bytes]) -> bytes:
    """Builds a clean, valid PDF 1.4 document from raw page content streams."""
    objects: list[bytes] = []

    # 1: Catalog, 2: Pages, 3: Helvetica Font
    kids_refs = " ".join(f"{4 + i * 2} 0 R" for i in range(len(pages)))
    objects.append(b"<< /Type /Catalog /Pages 2 0 R >>")
    objects.append(f"<< /Type /Pages /Count {len(pages)} /Kids [{kids_refs}] >>".encode("ascii"))
    objects.append(b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")

    for i, stream in enumerate(pages):
        page_obj_num = 4 + i * 2
        content_obj_num = page_obj_num + 1
        objects.append(
            (
                f"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] "
                f"/Resources << /Font << /F1 3 0 R >> >> /Contents {content_obj_num} 0 R >>"
            ).encode("ascii")
        )
        compressed = zlib.compress(stream)
        objects.append(
            b"<< /Length "
            + str(len(compressed)).encode("ascii")
            + b" /Filter /FlateDecode >>\nstream\n"
            + compressed
            + b"\nendstream"
        )

    out = bytearray(b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n")
    offsets: list[int] = [0]
    for idx, body in enumerate(objects, start=1):
        offsets.append(len(out))
        out.extend(f"{idx} 0 obj\n".encode("ascii"))
        out.extend(body)
        out.extend(b"\nendobj\n")

    xref_pos = len(out)
    out.extend(f"xref\n0 {len(objects) + 1}\n".encode("ascii"))
    out.extend(b"0000000000 65535 f \n")
    for off in offsets[1:]:
        out.extend(f"{off:010d} 00000 n \n".encode("ascii"))
    out.extend(
        (
            f"trailer\n<< /Size {len(objects) + 1} /Root 1 0 R >>\n"
            f"startxref\n{xref_pos}\n%%EOF\n"
        ).encode("ascii")
    )
    return bytes(out)


def make_text_stream(title: str, lines: int = 12) -> bytes:
    cmds = ["BT", "/F1 14 Tf", "50 740 Td", f"({title}) Tj", "/F1 10 Tf"]
    for i in range(lines):
        cmds.append("0 -18 Td")
        cmds.append(f"(Offline PDF Toolbox Wave-1 Benchmark Line {i + 1:02d}) Tj")
    cmds.append("ET")
    return "\n".join(cmds).encode("ascii")


def generate_bm01_bm02(out_dir: Path) -> list[dict[str, str]]:
    records: list[dict[str, str]] = []

    # BM-01: 10-page baseline
    bm01 = out_dir / "BM-01_baseline_10pp.pdf"
    bm01.write_bytes(build_minimal_pdf([make_text_stream(f"BM-01 Page {i+1}") for i in range(10)]))
    records.append({"id": "BM-01", "path": bm01.name, "notes": "10pp baseline text PDF"})

    # BM-02: 1,000-page text/vector stress
    bm02 = out_dir / "BM-02_text_1000pp.pdf"
    bm02.write_bytes(
        build_minimal_pdf([make_text_stream(f"BM-02 Page {i+1}", lines=20) for i in range(1000)])
    )
    records.append({"id": "BM-02", "path": bm02.name, "notes": "1000pp text/vector PDF"})
    return records


def generate_bm06_images(out_dir: Path) -> list[dict[str, str]]:
    img_dir = out_dir / "BM-06_images"
    img_dir.mkdir(parents=True, exist_ok=True)
    records: list[dict[str, str]] = []

    # 1..8 EXIF orientation JPEGs (asymmetric 640x400 so orientation bugs are obvious)
    for orientation in range(1, 9):
        img = Image.new("RGB", (640, 400), (240, 240, 245))
        draw = ImageDraw.Draw(img)
        draw.rectangle([20, 20, 220, 140], fill=(30, 90, 200))
        draw.text((30, 60), f"EXIF_{orientation}", fill=(255, 255, 255))
        exif = img.getexif()
        exif[0x0112] = orientation
        path = img_dir / f"photo_exif_{orientation}.jpg"
        img.save(path, format="JPEG", quality=88, exif=exif.tobytes())
        records.append({"id": f"BM-06-EXIF-{orientation}", "path": f"BM-06_images/{path.name}"})

    # Alpha PNG (must composite onto white in JPEG target)
    rgba = Image.new("RGBA", (512, 512), (0, 0, 0, 0))
    draw_a = ImageDraw.Draw(rgba)
    draw_a.ellipse([64, 64, 448, 448], fill=(220, 40, 40, 200))
    png_path = img_dir / "alpha_overlay.png"
    rgba.save(png_path, format="PNG")
    records.append({"id": "BM-06-PNG-ALPHA", "path": f"BM-06_images/{png_path.name}"})

    # WebP image
    webp = Image.new("RGB", (800, 600), (30, 140, 90))
    webp_path = img_dir / "sample_lossy.webp"
    webp.save(webp_path, format="WEBP", quality=85)
    records.append({"id": "BM-06-WEBP", "path": f"BM-06_images/{webp_path.name}"})

    # Spoofed TIFF & BMP renamed as .jpg / .png (must be rejected by magic bytes)
    tiff_buf = io.BytesIO()
    Image.new("RGB", (128, 128), (10, 20, 30)).save(tiff_buf, format="TIFF")
    spoof_tiff = img_dir / "spoofed_tiff_as_jpg.jpg"
    spoof_tiff.write_bytes(tiff_buf.getvalue())
    records.append({"id": "BM-06-SPOOF-TIFF", "path": f"BM-06_images/{spoof_tiff.name}"})

    bmp_buf = io.BytesIO()
    Image.new("RGB", (128, 128), (30, 20, 10)).save(bmp_buf, format="BMP")
    spoof_bmp = img_dir / "spoofed_bmp_as_png.png"
    spoof_bmp.write_bytes(bmp_buf.getvalue())
    records.append({"id": "BM-06-SPOOF-BMP", "path": f"BM-06_images/{spoof_bmp.name}"})

    return records


def generate_adversarial(out_dir: Path) -> list[dict[str, str]]:
    adv_dir = out_dir / "adversarial"
    adv_dir.mkdir(parents=True, exist_ok=True)
    records: list[dict[str, str]] = []

    # ADV-01: Malformed XRef / truncated trailer
    malformed = adv_dir / "ADV-01_malformed_xref.pdf"
    malformed.write_bytes(b"%PDF-1.7\n1 0 obj\n<< /Type /Catalog >>\nendobj\nxref\n0 999999\n0000000000 65535 f \ntrailer\n<< /Size 999999 /Root 1 0 R >>\nstartxref\n99999999\n%%EOF\n")
    records.append({"id": "ADV-01", "path": f"adversarial/{malformed.name}"})

    # ADV-02: /JS + /XFA XXE payload inside PDF
    js_xfa = adv_dir / "ADV-02_js_xfa_xxe.pdf"
    xfa_xml = (
        b'<?xml version="1.0"?>'
        b'<!DOCTYPE xd [<!ENTITY xxe SYSTEM "file:///etc/passwd">]>'
        b'<xdp:xdp xmlns:xdp="http://ns.adobe.com/xdp/">&xxe;</xdp:xdp>'
    )
    js_xfa.write_bytes(
        build_minimal_pdf([make_text_stream("ADV-02 JS/XFA")])
        + b"\n% /JS /JavaScript /XFA marker:\n% "
        + xfa_xml
    )
    records.append({"id": "ADV-02", "path": f"adversarial/{js_xfa.name}"})

    # ADV-03: 50,000 x 50,000 PNG IHDR pixel-bomb header (small file, huge dimensions)
    def png_chunk(tag: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", 50000, 50000, 8, 2, 0, 0, 0)
    bomb_png = adv_dir / "ADV-03_pixel_bomb_50k.png"
    bomb_png.write_bytes(
        b"\x89PNG\r\n\x1a\n"
        + png_chunk(b"IHDR", ihdr)
        + png_chunk(b"IDAT", zlib.compress(b"\x00" * 16))
        + png_chunk(b"IEND", b"")
    )
    records.append({"id": "ADV-03", "path": f"adversarial/{bomb_png.name}"})
    return records


def generate_bm07_encrypted(out_dir: Path, source_pdf: Path) -> list[dict[str, str]]:
    qpdf_bin = shutil.which("qpdf")
    if not qpdf_bin:
        return [{"id": "BM-07", "path": "SKIPPED", "notes": "Install qpdf to generate RC4/AES encrypted fixtures"}]

    sec_dir = out_dir / "BM-07_security"
    sec_dir.mkdir(parents=True, exist_ok=True)
    user_pw = "UserPass123!"
    owner_pw = "OwnerPass!999"

    configs = [
        ("BM-07_rc4_40_restricted.pdf", ["--allow-weak-crypto", "--encrypt", user_pw, owner_pw, "40", "--modify=n", "--extract=n"]),
        ("BM-07_rc4_128_restricted.pdf", ["--allow-weak-crypto", "--encrypt", user_pw, owner_pw, "128", "--use-aes=n", "--modify=none", "--extract=n", "--assemble=n"]),
        ("BM-07_aes128_restricted.pdf", ["--allow-weak-crypto", "--encrypt", user_pw, owner_pw, "128", "--use-aes=y", "--modify=none", "--extract=n", "--assemble=n"]),
        ("BM-07_aes256_restricted.pdf", ["--encrypt", user_pw, owner_pw, "256", "--modify=none", "--extract=n", "--assemble=n"]),
        ("BM-07_aes256_allow_extract_only.pdf", ["--encrypt", user_pw, owner_pw, "256", "--modify=none", "--extract=y", "--assemble=n"]),
    ]
    records: list[dict[str, str]] = []
    for filename, flags in configs:
        target = sec_dir / filename
        subprocess.run([qpdf_bin, *flags, "--", str(source_pdf), str(target)], check=True)
        records.append({
            "id": filename.replace(".pdf", ""),
            "path": f"BM-07_security/{filename}",
            "user_password": user_pw,
            "owner_password": owner_pw,
        })
    return records


def make_noisy_jpeg(width: int, height: int, quality: int, seed: int, label: str) -> bytes:
    """Generates a realistic high-entropy JPEG buffer of controlled size."""
    import random

    rng = random.Random(seed)
    # Generate a 256x256 random grain tile and tile it to keep Python generation <1s,
    # then draw unique vector overlays so every page has distinct image content.
    tile = bytes(rng.randrange(80, 210) for _ in range(256 * 256 * 3))
    tile_img = Image.frombytes("RGB", (256, 256), tile)
    img = Image.new("RGB", (width, height))
    for y in range(0, height, 256):
        for x in range(0, width, 256):
            img.paste(tile_img, (x, y))
    draw = ImageDraw.Draw(img)
    draw.rectangle([40, 40, width - 40, height - 40], outline=(20, 40, 120), width=8)
    draw.text((80, 80), label, fill=(255, 255, 255))
    buf = io.BytesIO()
    img.save(buf, format="JPEG", quality=quality, subsampling=0)
    return buf.getvalue()


def stream_write_image_pdf(
    out_path: Path,
    page_count: int,
    page_w_pt: int,
    page_h_pt: int,
    img_w_px: int,
    img_h_px: int,
    jpeg_variants: list[bytes],
) -> None:
    """Streams a multi-page DCTDecode JPEG PDF directly to disk with minimal RAM."""
    # Objects: 1=Catalog, 2=Pages, per page i: (3+3*i)=Page, (4+3*i)=Contents, (5+3*i)=Image XObject
    total_objs = 2 + 3 * page_count
    offsets: list[int] = [0] * (total_objs + 1)

    with out_path.open("wb") as f:
        f.write(b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n")

        def write_obj(obj_id: int, body: bytes) -> None:
            offsets[obj_id] = f.tell()
            f.write(f"{obj_id} 0 obj\n".encode("ascii"))
            f.write(body)
            f.write(b"\nendobj\n")

        kids = " ".join(f"{3 + 3 * i} 0 R" for i in range(page_count))
        write_obj(1, b"<< /Type /Catalog /Pages 2 0 R >>")
        write_obj(2, f"<< /Type /Pages /Count {page_count} /Kids [{kids}] >>".encode("ascii"))

        content_bytes = f"q\n{page_w_pt} 0 0 {page_h_pt} 0 0 cm\n/Im0 Do\nQ\n".encode("ascii")
        for i in range(page_count):
            page_id = 3 + 3 * i
            content_id = page_id + 1
            img_id = page_id + 2
            jpeg = jpeg_variants[i % len(jpeg_variants)]

            write_obj(
                page_id,
                (
                    f"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {page_w_pt} {page_h_pt}] "
                    f"/Resources << /XObject << /Im0 {img_id} 0 R >> >> /Contents {content_id} 0 R >>"
                ).encode("ascii"),
            )
            write_obj(
                content_id,
                b"<< /Length " + str(len(content_bytes)).encode("ascii") + b" >>\nstream\n" + content_bytes + b"endstream",
            )
            offsets[img_id] = f.tell()
            f.write(
                (
                    f"{img_id} 0 obj\n<< /Type /XObject /Subtype /Image /Width {img_w_px} "
                    f"/Height {img_h_px} /ColorSpace /DeviceRGB /BitsPerComponent 8 "
                    f"/Filter /DCTDecode /Length {len(jpeg)} >>\nstream\n"
                ).encode("ascii")
            )
            f.write(jpeg)
            f.write(b"\nendstream\nendobj\n")

        xref_pos = f.tell()
        f.write(f"xref\n0 {total_objs + 1}\n".encode("ascii"))
        f.write(b"0000000000 65535 f \n")
        for obj_id in range(1, total_objs + 1):
            f.write(f"{offsets[obj_id]:010d} 00000 n \n".encode("ascii"))
        f.write(
            f"trailer\n<< /Size {total_objs + 1} /Root 1 0 R >>\nstartxref\n{xref_pos}\n%%EOF\n".encode("ascii")
        )


def generate_large_scale_corpus(out_dir: Path) -> list[dict[str, str]]:
    records: list[dict[str, str]] = []

    # BM-04: ~80 MB / 5 pp ultra-high-res poster (5 x ~16 MB @ 2800x2000 Q98)
    poster_variants = [make_noisy_jpeg(2800, 2000, 98, 400 + i, f"BM-04 Poster {i+1}") for i in range(5)]
    bm04 = out_dir / "BM-04_poster_80mb_5pp.pdf"
    stream_write_image_pdf(bm04, 5, 1344, 960, 2800, 2000, poster_variants)
    records.append({"id": "BM-04", "path": bm04.name, "sizeBytes": str(bm04.stat().st_size)})

    # BM-03: ~250 MB / 120 pp scans (120 x ~2.1 MB @ 1400x1050 Q94)
    scan_variants = [make_noisy_jpeg(1400, 1050, 94, 300 + i, f"BM-03 Scan {i+1}") for i in range(4)]
    bm03 = out_dir / "BM-03_scans_250mb_120pp.pdf"
    stream_write_image_pdf(bm03, 120, 672, 504, 1400, 1050, scan_variants)
    records.append({"id": "BM-03", "path": bm03.name, "sizeBytes": str(bm03.stat().st_size)})

    # BM-05: ~500 MB / 500 pp streaming stress (500 x ~1.0 MB @ 1000x750 Q92)
    stress_variants = [make_noisy_jpeg(1000, 750, 92, 500 + i, f"BM-05 Stress {i+1}") for i in range(4)]
    bm05 = out_dir / "BM-05_stress_500mb_500pp.pdf"
    stream_write_image_pdf(bm05, 500, 480, 360, 1000, 750, stress_variants)
    records.append({"id": "BM-05", "path": bm05.name, "sizeBytes": str(bm05.stat().st_size)})

    return records


def main() -> None:
    parser = argparse.ArgumentParser(description="Generate Wave-1 benchmark and adversarial corpus.")
    parser.add_argument(
        "--out-dir",
        type=Path,
        default=Path(__file__).resolve().parent / "out",
        help="Output directory for generated fixtures",
    )
    parser.add_argument(
        "--include-large",
        action="store_true",
        help="Also generate BM-03 (250MB), BM-04 (80MB), and BM-05 (500MB) scale PDFs",
    )
    args = parser.parse_args()
    args.out_dir.mkdir(parents=True, exist_ok=True)

    manifest: list[dict[str, str]] = []
    manifest.extend(generate_bm01_bm02(args.out_dir))
    manifest.extend(generate_bm06_images(args.out_dir))
    manifest.extend(generate_adversarial(args.out_dir))
    manifest.extend(generate_bm07_encrypted(args.out_dir, args.out_dir / "BM-01_baseline_10pp.pdf"))
    if args.include_large:
        manifest.extend(generate_large_scale_corpus(args.out_dir))

    manifest_path = args.out_dir / "manifest.json"
    manifest_path.write_text(json.dumps({"fixtures": manifest}, indent=2) + "\n", encoding="utf-8")
    print(f"Generated {len(manifest)} corpus entries in {args.out_dir}")


if __name__ == "__main__":
    main()
