# Wave-1 Benchmark & Adversarial Corpus (`BM-01..BM-07`, `ADV-*`)

Generated into `tools/corpus/out/` (ignored by git).

## Quick Usage
```bash
python3 tools/corpus/generate_corpus.py
```

- Without `qpdf`, generates `BM-01`, `BM-02`, `BM-06` (EXIF `1..8`, alpha PNG, WebP, spoofed TIFF/BMP), and `ADV-01..ADV-03` (`malformed XRef`, `/JS` + `/XFA` XXE, `50k x 50k` pixel bomb).
- Once `qpdf` is installed via `./scripts/install_wave1_toolchain.sh`, re-running `python3 tools/corpus/generate_corpus.py` also generates the `BM-07` encrypted matrix (`RC4-128`, `AES-128`, `AES-256` with distinct user/owner passwords and `/P` permission bitmasks).
- Note: `BM-03` (250 MB / 120 pp scans), `BM-04` (80 MB / 5 pp poster), and `BM-05` (500 MB / 500 pp stress) are assembled on-demand from large local scan/poster assets during device benchmarking to avoid bloating source checkouts.
