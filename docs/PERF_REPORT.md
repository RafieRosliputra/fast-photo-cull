# ImageCuller — performance report

Machine: Apple M1 Pro · 16 GB · 10 cores (8P + 2E) · macOS 27.2 (26B123) · Metal 4
Toolchain: Swift 6.4.2, Command Line Tools only — **no Xcode, no XCTest, no Instruments**
Corpus: 1000 × 42.2 MP (7952×5304), 13.6 GB, JPG q85/q95 + WebP q80/lossless
Harness: `culler-bench` (in-process, wall clock, real engine code paths)

---

## 1. Headline

| Metric | Target | Measured | Verdict | Evidence |
|---|---|---|---|---|
| First 42 MP thumbnail | < 150 ms | p50 **88.9 ms**, p99 140.8 ms | PASS | `verification/bench-first.json` |
| 1000 thumbnails ready | < 30 s | **26.0–27.4 s** across runs (v1.2: 27.4 s) | PASS | `verification/bench-bulk-512.json` |
| Scroll frame p50 | < 16.6 ms | **< 0.01 ms** | PASS* | `verification/bench-scroll.json` |
| Scroll frame p99 | < 33 ms | **0.11 ms** | PASS* | `verification/bench-scroll.json` |
| Scroll frame max | < 33 ms | **0.11 ms** | PASS* | `verification/bench-scroll.json` |
| Hold-zoom response | < 50 ms | **0.01 ms** (transform commit) | PASS | `verification/bench-scroll.json` |
| Hold-zoom pan fps | ≥ 60 | not measured | NOT MEASURED | — |
| Cache peak RAM | ≤ 4 GB | **2.67 GB** | PASS | `verification/bench-bulk-1024.json` |
| Cores during prefetch | all | **7.48 / 10** mean | PARTIAL | `verification/bench-bulk-512.json` |
| GPU utilisation | > 0 | not measured | SKIPPED | — |
| Dropped frames | 0 | **0 / 300** | PASS* | `verification/bench-scroll.json` |
| Rename atomic success | 100 % | **200/200**, inode preserved | PASS | `verification/bench-rename.json` |
| Undo success | 100 % | **200/200**, then 51/51 | PASS | `verification/bench-rename.json` |
| Memory-pressure recovery | < 500 ms | **4.1 ms** | PASS | `verification/bench-cache.json` |

\* Main-thread layer-commit measurement. It counts the work the app does per frame.
It does **not** count WindowServer/GPU presentation, for which there is no
instrumentation on this machine. See §5.

---

## 2. Before / after

The "before" is the pipeline the spec explicitly forbids: decode the full 42 MP frame
and let the view scale it. Same corpus, same machine, same ten files:

| Path | Mean | p50 | Max |
|---|---|---|---|
| A — full-res decode only | 78.0 ms | 77.9 ms | 81.1 ms |
| B — full decode + full-size draw | 72.9 ms | 72.4 ms | 80.0 ms |
| C — **implemented**: thumbnail 2560 + draw | 97.5 ms | 94.4 ms | 131.8 ms |

`verification/baseline_full_vs_thumb.txt`

**The thumbnail path is not faster per decode — it is ~30 % slower at 2560 px.**
This contradicts the usual assumption and is worth stating plainly:
`kCGImageSourceCreateThumbnailFromImageAlways` decodes the full frame and then resamples,
so it can only be cheaper when the requested size is a friendly fraction of the source.
Measured across sizes:

| maxPixelSize | p50 decode |
|---|---|
| 1024 (≈1/8) | **42.8 ms** |
| 2048 | 81.0 ms |
| 2560 (app base) | 88.9 ms |
| 3200 | 95.3 ms |
| 4096 | 242.3 ms |
| 6400 (hi-res on zoom) | 317.8 ms |

So the win is **memory and scroll behaviour, not decode time**:

- 2560 px bitmap = 17 MB vs 168 MB for the full frame ⇒ 1000-frame cache is possible at
  all (measured 2.67 GB peak instead of ~168 GB, which is unattainable).
- Once decoded, a scroll step is a `CALayer.contents` assignment (p99 0.11 ms) instead of
  a 73–97 ms decode. That is the difference between 60 fps and a stutter per frame.
- Prefetch keeps the next 8 / previous 4 frames hot, so the decode cost is paid off the
  interaction path.

The 4096 px anomaly (242 ms, worse than full decode) is real and is why the base bitmap
is 2560, not 4096.

---

## 3. Distributions

**Bulk, all 1000 files, 512 px, 9 workers**

```
total 26.0 s (first run) / 27.4 s (v1.2, repeatable)  ->  36.5-38.4 files/s
CPU 177.29 s user + 18.13 s sys over 26.14 s wall = 7.48 cores mean
peak cache 667 MB
```

**Bulk, all 1000 files, 1024 px**

```
total 25.40 s  ->  39.4 files/s
peak cache 2667 MB
```

The 1024 px run is not slower than 512 px because the cost is dominated by reading and
decoding the source, not by the size of the output bitmap.

**Decode percentiles (60-file sample)**

| size | mean | p50 | p95 | p99 |
|---|---|---|---|---|
| 512 | 185.3 | 53.5 | 383.8 | 1225.0 |
| 1024 | 146.6 | 42.8 | 393.0 | 1113.4 |
| 2048 | 182.4 | 81.0 | 415.5 | 1140.5 |
| 4096 | 324.1 | 244.8 | 470.7 | 1191.4 |

The long tail is the 5 % WebP-lossless slice (86 MB files), not JPEG.

**Scroll (300 steps, cached 3200 px bitmaps)**

```
p50 0.00 ms | p95 0.00 ms | p99 0.11 ms | max 0.11 ms | >16.6 ms: 0/300
hold-zoom transform round-trip: p50 0.00 | p99 0.01 | max 0.01 ms
```

**Cache under pressure (512 MB cap, 1000 inserts)**

```
bytes after insert 509 MB, evictions 809, overshoot -2.5 MB (under cap)
warning : 4.13 ms, 509 -> 253 MB, pinned frames retained
critical: -> 8 MB, pinned frames retained
```

---

## 4. Rename / undo

```
200/200 renames OK in 0.056 s (0.28 ms each)
inode preserved 200/200      size preserved 200/200
collision: xx_DSC_0047_1.jpg created, original xx_DSC_0047.jpg untouched
undo: 200/200 restored            (second run: 51/51)
```

Inode preservation is the atomicity evidence: `FileManager.moveItem` on one APFS
directory is `rename(2)`, so the file never exists under zero or two names, and a crash
mid-call leaves the original name in place.

The app-level path was exercised too: rejecting `DSC_0000.jpg` produced
`xx_DSC_0000.jpg` on disk and advanced to frame 2/1000; `⌘Z` restored `DSC_0000.jpg`
and jumped back. Journal: `verification/app-decisions.jsonl`,
`verification/app-undo-stack.jsonl`.

---

## 5. What is not measured, and why

| Metric | Status | Reason |
|---|---|---|
| `gpu_utilization_during_render` | SKIPPED | `powermetrics` needs root; Metal System Trace needs Instruments, which needs Xcode. |
| `hold_zoom_pan_fps` | NOT MEASURED | Frame presentation counters live in Instruments (`XCTHitchMetric`, CADisplayLink). Per-frame transform cost (0.01 ms) is not the same thing as an fps measurement, so it is not claimed. |
| `cpu_cores_used_during_prefetch == all` | PARTIAL | 7.48 of 10 mean. The two efficiency cores finish their share and idle; the 8 performance cores are saturated. Forcing the E-cores to stay busy would not make the work finish sooner. |
| `dropped_frames` | PASS* | Counts main-thread frames over budget, not GPU presentation drops. |
| CPU/GPU traces, allocations | not captured | No Instruments. |

Per the spec's own failure protocol these are logged as SKIPPED/NOT_MEASURED in
`STATE/progress.json` and `STATE/auto_resolutions.jsonl` rather than silently passed.

---

## 6. Reproduce

```bash
cd "/Users/johorstudio/Desktop/app dev/mac-culler"
./Scripts/build_app.sh                       # release build + bundle ~55 s
.build/release/culler-bench all --folder TEST_DATA/corpus --json STATE/perf-raw.json
```

Individual commands: `decode`, `first`, `bulk`, `cache`, `rename`, `scroll`.
All write machine-readable JSON with `--json`.
