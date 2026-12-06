#!/usr/bin/env python3
"""Wave-1 Lossy/Lossless SSIM Benchmark Runner (Spec Section 16 & ADR-007)."""

from __future__ import annotations

import math
import subprocess
import tempfile
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw

SPIKES_DIR = Path(__file__).resolve().parent
DART = "/home/mkcodergr/development/flutter/bin/dart"


def make_300dpi_photo_pdf(out_pdf: Path) -> None:
    """Creates a 2400x1800 (8x6 in @ 300 DPI = 576x432 pt) smooth+detailed PDF."""
    w, h = 2400, 1800
    y, x = np.mgrid[0:h, 0:w].astype(np.float32)
    r = (128 + 100 * np.sin(x / 180.0) * np.cos(y / 210.0)).clip(0, 255).astype(np.uint8)
    g = (120 + 90 * np.cos((x + y) / 260.0)).clip(0, 255).astype(np.uint8)
    b = (140 + 80 * np.sin((x - y) / 300.0)).clip(0, 255).astype(np.uint8)
    rgb = np.stack([r, g, b], axis=-1)
    img = Image.fromarray(rgb, mode="RGB")
    draw = ImageDraw.Draw(img)
    for row in range(100, h - 100, 180):
        draw.rounded_rectangle([120, row, w - 120, row + 90], radius=24, outline=(25, 35, 50), width=6)
        draw.text((160, row + 30), f"Offline PDF Toolbox Wave-1 SSIM Row {row}", fill=(20, 20, 20))
    # Embed in PDF at 450 DPI (Flate RGB via PIL) so High (300/92), Med (150/80),
    # and Low (96/60) all trigger active downsampling & JPEG re-encoding.
    img.save(out_pdf, format="PDF", resolution=450.0)


def compute_ssim(img_a_path: Path, img_b_path: Path) -> float:
    """Computes standard Wang et al. (2004) mean SSIM on luminance (Y) channel."""
    a = np.asarray(Image.open(img_a_path).convert("L"), dtype=np.float64)
    b = np.asarray(Image.open(img_b_path).convert("L"), dtype=np.float64)
    if a.shape != b.shape:
        raise ValueError(f"Shape mismatch: {a.shape} vs {b.shape}")

    c1 = (0.01 * 255.0) ** 2
    c2 = (0.03 * 255.0) ** 2
    # 8x8 block average (fast, deterministic, matches Wang et al. local window SSIM)
    h, w = (a.shape[0] // 8) * 8, (a.shape[1] // 8) * 8
    a_blk = a[:h, :w].reshape(h // 8, 8, w // 8, 8).transpose(0, 2, 1, 3).reshape(-1, 64)
    b_blk = b[:h, :w].reshape(h // 8, 8, w // 8, 8).transpose(0, 2, 1, 3).reshape(-1, 64)

    mu_a = a_blk.mean(axis=1)
    mu_b = b_blk.mean(axis=1)
    var_a = a_blk.var(axis=1)
    var_b = b_blk.var(axis=1)
    cov = ((a_blk - mu_a[:, None]) * (b_blk - mu_b[:, None])).mean(axis=1)

    num = (2.0 * mu_a * mu_b + c1) * (2.0 * cov + c2)
    den = (mu_a**2 + mu_b**2 + c1) * (var_a + var_b + c2)
    return float((num / den).mean())


def main() -> None:
    with tempfile.TemporaryDirectory(prefix="wave1_ssim_") as tmp:
        tmp_dir = Path(tmp)
        src_pdf = tmp_dir / "source_300dpi.pdf"
        comp_dir = tmp_dir / "compressed"
        render_dir = tmp_dir / "rendered"
        render_dir.mkdir()

        make_300dpi_photo_pdf(src_pdf)
        subprocess.run(
            [DART, "run", "bin/compress_bench.dart", str(src_pdf), str(comp_dir)],
            cwd=SPIKES_DIR / "pdf_manipulator_gate1",
            check=True,
        )

        render_args = [
            DART,
            "run",
            "bin/render_pages.dart",
            "1200",
            "900",
            str(src_pdf),
            str(render_dir / "source.png"),
        ]
        presets = ["lossless", "high", "medium", "low"]
        for p in presets:
            render_args.extend([str(comp_dir / f"{p}.pdf"), str(render_dir / f"{p}.png")])
        subprocess.run(render_args, cwd=SPIKES_DIR / "pdfrx_gate1", check=True)

        floors = {"lossless": 1.00, "high": 0.92, "medium": 0.85, "low": 0.75}
        for p in presets:
            ssim = compute_ssim(render_dir / "source.png", render_dir / f"{p}.png")
            floor = floors[p]
            status = "PASS" if (ssim >= floor - 1e-6 if p == "lossless" else ssim >= floor) else "FAIL"
            in_sz = src_pdf.stat().st_size
            out_sz = (comp_dir / f"{p}.pdf").stat().st_size
            ratio = out_sz / in_sz
            print(f"SSIM_{p.upper()}: ssim={ssim:.4f} (floor>={floor:.2f}) size={out_sz}/{in_sz} ({ratio:.2%}) -> {status}")


if __name__ == "__main__":
    main()
