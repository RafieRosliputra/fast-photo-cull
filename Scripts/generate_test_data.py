#!/usr/bin/env python3
"""Generate a 42MP synthetic photo corpus (JPEG/WebP) for culler benchmarks.

Design notes
------------
* 7952 x 5304 = 42.18 MP, matching a Sony A7R-class frame.
* Deterministic per index, so a rerun produces the same structure.
* Content is deliberately *not* a flat colour: smooth gradient + structured
  detail + film grain, which puts file size in the multi-megabyte range a real
  42MP frame occupies instead of the ~1 MB a flat fill would compress to.
* WebP cannot be written by ImageIO on macOS (see
  STATE/evidence/imageio_capability_probe.txt), so WebP encoding goes through
  Pillow/libwebp while JPEG also goes through Pillow for a single encoder path.
* Memory: the first version built several float32 full-frame temporaries
  (~500 MB each) per worker; at 8 workers that swapped a 16 GB machine. This
  version keeps the float work at 1/16 scale and adds grain strip by strip, so
  peak RSS is roughly one RGB frame (~126 MB).
"""

from __future__ import annotations

import argparse
import multiprocessing as mp
import os
import sys
import time

import numpy as np
from PIL import Image, ImageDraw

WIDTH, HEIGHT = 7952, 5304  # 42.18 MP
COARSE = 16  # low-frequency field scale


def _frame(index: int) -> Image.Image:
    rng = np.random.default_rng(1000 + index)
    h, w = HEIGHT, WIDTH
    ch, cw = h // COARSE, w // COARSE

    # --- low-frequency field at 1/16 scale -------------------------------
    gy = np.linspace(0.0, 1.0, ch, dtype=np.float32)[:, None]
    gx = np.linspace(0.0, 1.0, cw, dtype=np.float32)[None, :]
    coarse = np.empty((ch, cw, 3), dtype=np.float32)
    coarse[..., 0] = 45 + 115 * gy
    coarse[..., 1] = 62 + 105 * gy
    coarse[..., 2] = 108 + 92 * (1.0 - gy)

    for _ in range(6):
        cx, cy = rng.random(2)
        rr = 0.12 + 0.35 * rng.random()
        blob = np.exp(-((gx - cx) ** 2 + (gy - cy) ** 2) / (2 * rr * rr)).astype(np.float32)
        tint = (rng.random(3).astype(np.float32) - 0.5) * 95.0
        coarse += blob[..., None] * tint

    small = Image.fromarray(np.clip(coarse, 0, 255).astype(np.uint8), "RGB")
    pil = small.resize((w, h), Image.BILINEAR)

    # --- structured detail: blocky foliage/gravel texture ----------------
    d = rng.normal(0.0, 1.0, (ch, cw)).astype(np.float32)
    d = np.clip(d, -2.5, 2.5)[..., None] * 14.0
    detail = Image.fromarray(
        np.clip(coarse * 0.5 + 128 + d, 0, 255).astype(np.uint8), "RGB"
    ).resize((w, h), Image.NEAREST)
    pil = Image.blend(pil, detail, 0.16)

    # --- film grain, strip by strip --------------------------------------
    arr = np.asarray(pil)
    out = np.empty_like(arr)
    band = 768
    for y in range(0, h, band):
        y2 = min(h, y + band)
        noise = rng.normal(0.0, 5.5, (y2 - y, w, 3)).astype(np.float32)
        out[y:y2] = np.clip(arr[y:y2].astype(np.float32) + noise, 0, 255).astype(np.uint8)
    pil = Image.fromarray(out, "RGB")

    # --- geometric landmarks so thumbnails are visibly distinct ----------
    draw = ImageDraw.Draw(pil)
    for _ in range(3):
        bx, by = int(rng.integers(0, w - 700)), int(rng.integers(0, h - 700))
        bw, bh = int(rng.integers(500, 1600)), int(rng.integers(350, 1100))
        draw.rectangle(
            [bx, by, bx + bw, by + bh],
            outline=tuple(int(v) for v in rng.integers(190, 256, 3)),
            width=8,
        )
    draw.text((90, 90), f"SYNTH {index:04d}  42.2MP  {w}x{h}", fill=(255, 255, 255))
    return pil


def _plan(count: int) -> list[tuple[str, int]]:
    """60% q85 jpg, 20% q95 jpg, 15% webp80, 5% webp lossless."""
    plan: list[tuple[str, int]] = []
    for i in range(count):
        b = i % 20
        if b < 12:
            plan.append(("jpg85", i))
        elif b < 16:
            plan.append(("jpg95", i))
        elif b < 19:
            plan.append(("webp80", i))
        else:
            plan.append(("webplossless", i))
    return plan


def _write(job: tuple[str, int, str]) -> tuple[str, int, float]:
    kind, index, outdir = job
    t0 = time.perf_counter()
    pil = _frame(index)
    stem = f"DSC_{index:04d}"
    if kind == "jpg85":
        path = os.path.join(outdir, stem + ".jpg")
        pil.save(path, "JPEG", quality=85, optimize=False, subsampling=2)
    elif kind == "jpg95":
        path = os.path.join(outdir, stem + ".jpg")
        pil.save(path, "JPEG", quality=95, optimize=False, subsampling=0)
    elif kind == "webp80":
        path = os.path.join(outdir, stem + ".webp")
        pil.save(path, "WEBP", quality=80, method=2)
    else:
        path = os.path.join(outdir, stem + ".webp")
        pil.save(path, "WEBP", lossless=True, method=0)
    return path, os.path.getsize(path), time.perf_counter() - t0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--count", type=int, default=1000)
    ap.add_argument("--out", default="TEST_DATA/corpus")
    ap.add_argument("--workers", type=int, default=0)
    ap.add_argument("--skip-existing", action="store_true")
    args = ap.parse_args()

    os.makedirs(args.out, exist_ok=True)
    workers = args.workers or max(1, min(4, (os.cpu_count() or 8) // 2))

    jobs = []
    for kind, index in _plan(args.count):
        stem = f"DSC_{index:04d}"
        ext = ".jpg" if kind.startswith("jpg") else ".webp"
        if args.skip_existing and os.path.exists(os.path.join(args.out, stem + ext)):
            continue
        jobs.append((kind, index, args.out))

    if not jobs:
        print(f"nothing to do, {args.out} already populated")
        return 0

    print(f"generating {len(jobs)} x 42.2MP files with {workers} workers -> {args.out}", flush=True)
    t0 = time.perf_counter()
    total = 0
    slowest = 0.0
    with mp.Pool(workers) as pool:
        for n, (path, size, dt) in enumerate(pool.imap_unordered(_write, jobs), 1):
            total += size
            slowest = max(slowest, dt)
            if n % 25 == 0 or n == len(jobs):
                el = time.perf_counter() - t0
                print(
                    f"  {n}/{len(jobs)}  {total/1e9:.2f} GB  {el:6.1f}s  "
                    f"({n/el:.2f}/s)  slowest {slowest:.1f}s  eta {(len(jobs)-n)/max(1e-9, n/el)/60:.1f}m",
                    flush=True,
                )
    el = time.perf_counter() - t0
    print(f"done: {len(jobs)} files, {total/1e9:.2f} GB, {el:.1f}s", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
