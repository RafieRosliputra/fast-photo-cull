# Research — macOS image culler

Date: 2026-11-04 · machine: macOS 27.2 (26B123), M1 Pro, 16 GB, 10 cores
Toolchain: Swift 6.4.2 via Command Line Tools (no Xcode)

## 0. Verdict up front

A custom AppKit viewer is the right call, and the reason is measurable: the two
open-source macOS culling apps that exist are both SwiftUI apps, and neither
overrides `scrollWheel(with:)`. Their browsing path is a SwiftUI scroll view, which
is exactly the thing the spec forbids for frame-rate reasons. The engine-level
pieces worth copying — memory-pressure-aware cache accounting — are small enough to
re-implement from the pattern rather than fork a 463-file app.

## 1. Candidates examined

| Project | Approach | License | Maintenance | Fit |
|---|---|---|---|---|
| [rsyncOSX/RawCull](https://github.com/rsyncOSX/RawCull) | SwiftUI + Swift 6, macOS 27, 463 Swift files, 6.1 MB. RAW-centric: embedded previews, CLIP/SAM3/Qwen models, burst ranking. `SharedMemoryCache` actor with `DispatchSource.makeMemoryPressureSource` + `NSCache` cost accounting. | MIT | Active (pushed 2026-11-03, v3.3.6) | **Poor as a fork**: RAW pipeline, on-device AI models and a SwiftUI shell are all outside this spec's scope. **Good as a reference** for cache + pressure handling. |
| [RXNova/swift-cull-mac](https://github.com/RXNova/swift-cull-mac) | Swift culling app, keyboard-first | **none declared** | 2 stars, last push 2025-12-28 | **Rejected**: no license means no right to reuse. Not inspected further. |
| [RawCull announcement thread](https://www.dpreview.com/forums/threads/rawcull-a-new-free-and-open-source-macos-culling-application.4832283/) | Community context on RawCull | — | — | Context only. |

Grep evidence for the "neither overrides scrollWheel" claim, run against the RawCull
checkout:

```
$ cd RawCull && grep -rl "scrollWheel(with" --include=*.swift . | wc -l
0
$ grep -rln "DispatchSource.makeMemoryPressureSource" --include=*.swift . | head
./RawCull/Actors/SharedMemoryCache.swift
```

So: the event-handling architecture is genuinely ours to build, while the cache
pattern is borrowed.

## 2. Platform findings

### 2.1 ImageIO is asymmetric for WebP

Run on this machine (`STATE/evidence/imageio_capability_probe.txt`):

```
OS: Version 27.2 (Build 26B123)
DECODE webp: true
ENCODE webp: false
```

This matches ["ImageIO decodes formats it cannot encode"](https://raw.githubusercontent.com/Xpycode/LLM-Directions/refs/heads/main/cookbook/181-imageio-decode-encode-asymmetry.md),
which documents the same asymmetry on macOS 27.0 and recommends probing the
destination table rather than inferring from release notes. Consequence: reading
WebP needs no dependency, writing it needs libwebp — which only affects the test
corpus generator (`Pillow`), never the app.

### 2.2 Thumbnail generation is the latency floor

[`CGImageSourceCreateThumbnailAtIndex`](https://developer.apple.com/documentation/imageio/cgimagesourcecreatethumbnailatindex)
with `kCGImageSourceCreateThumbnailFromImageAlways` forces a real downsample rather
than an embedded EXIF thumbnail. Measured on this corpus (42.2 MP JPEG):

| maxPixelSize | p50 | p99 |
|---|---|---|
| 1024 | 42.8 ms | 1113 ms* |
| 2048 | 81.0 ms | 1140 ms* |
| 3200 | 95.3 ms | — |
| 4096 | 242.3 ms | — |
| 6400 | 317.8 ms | 1265 ms* |

\* p99 is dominated by the 5 % WebP-lossless frames (86 MB files), not by JPEG.

The shape of that table is the central design constraint: **4096 px is already 2.5×
the cost of 3200 px**. Any architecture that always decodes at "2× viewport" pays
that cost on every frame, which is why the implementation splits base decode from
zoom decode (see §3).

### 2.3 Layer-backed views and `contents`

[WWDC 2012 "Effectively Using Layer-Backed NSViews"](https://docs.huihoo.com/apple/wwdc/2012/session_217__layerbacked_views_appkit__core_animation.pdf)
is still the accurate description of the tradeoff: a layer-backed view can hand a
pre-rendered bitmap straight to the render server, bypassing the draw pass. That is
what `layer.contents = cgImage` buys here, and it is why the viewer never implements
`draw(_:)` for the image itself.

### 2.4 Memory pressure

[Apple: Responding to low-memory warnings](https://developer.apple.com/documentation/xcode/responding-to-low-memory-warnings)
and the `DispatchSourceMemoryPressure` pattern used by
[Osaurus' MemoryPressureResponder](https://github.com/osaurus-ai/osaurus/blob/f2112b252272f0b4adc2e494e2026dbc04b8b3c0/Packages/OsaurusCore/Services/MemoryPressureResponder.swift)
both drive the same model: subscribe to `.warning`/`.critical`, evict on warning,
keep only the pinned working set on critical.

## 3. Chosen architecture

```
folder ──► FileScanner (bg) ──► [ImageFile]  natural-sorted
                                   │
                     ┌─────────────┴──────────────┐
                     ▼                            ▼
          Prefetcher (nearest-first pool)   interactive decode
          N = activeProcessorCount-1        (current frame, token-guarded)
                     │                            │
                     └────────► ImageCache ◄──────┘
                                LRU, byte-capped,
                                DispatchSourceMemoryPressure
                                   │
                                   ▼
                     CALayer.contents  (single assignment,
                                        no animation, no draw pass)
```

**Why nearest-first pool instead of a job queue.** `setWindow` replaces the pending
set wholesale; workers always pop the entry closest to the cursor. A fast scroll
therefore *is* the cancellation — stale entries are gone from `pending`, and an
in-flight decode whose index is now out of window is discarded on completion instead
of polluting the cache.

**Why two decode sizes.** Base = viewport in device pixels (≈2560 px on this
machine, p50 89 ms). High-res = 2× viewport, fetched only when a hold-zoom actually
begins, delivered asynchronously (~318 ms later) and swapped into the same layer.
Entering 200 % zoom is therefore a transform commit (p99 0.01 ms), not a decode.

**Why `moveItem` and not `replaceItemAt`.** A cull decision is a rename within one
directory, which is `rename(2)` on APFS: atomic, inode-preserving, and impossible to
observe under both names. `replaceItemAt` adds a temp file and backup dance to buy
overwrite semantics this app never wants. Verified by inode comparison in
`bench-rename.json` (200/200 preserved).

## 4. Rejected alternatives

| Option | Why rejected |
|---|---|
| Fork RawCull | RAW-first, SwiftUI shell, 463 files and an on-device AI stack; would take longer to strip than to build. |
| `NSImageView` | Owns its own layout and animation policy; cannot present a bare `CGImage` as a single contents assignment, and adds a draw pass per frame. |
| `NSCollectionView` for the grid | Per-cell view allocation shows up as a stutter when a 1000-item catalog first appears. The grid is drawn directly. |
| Always decode at 2× viewport | 242 ms at 4096 px and 318 ms at 6400 px would blow the 150 ms first-frame target for a sharpness benefit that is only needed while zoomed. |
| `IKImageView` | Abandoned API, and its built-in zoom/pan would fight the hold-to-zoom gesture. |
| Core Image `CIImage` pipeline for the main image | Adds a GPU round-trip and a colour-managed render step per frame for no visible gain on a bitmap that is already decoded. Core Image is used only for focus peaking. |

## 5. Benchmark numbers from local runs

See `STATE/perf.json` and `DELIVERABLES/PERF_REPORT.md`. Headline: 1000 × 42 MP
thumbnails in **26.0 s** wall on 10 cores (7.5 cores average), first frame
**p50 88.9 ms / p99 140.8 ms**, rename 200/200 atomic with inode preserved, undo
200/200 restored.

## 6. Sources

1. https://github.com/rsyncOSX/RawCull
2. https://github.com/RXNova/swift-cull-mac
3. https://github.com/Xpycode/LLM-Directions/blob/main/cookbook/181-imageio-decode-encode-asymmetry.md
4. https://developer.apple.com/documentation/imageio/cgimagesourcecreatethumbnailatindex
5. https://developer.apple.com/documentation/xcode/responding-to-low-memory-warnings
6. https://docs.huihoo.com/apple/wwdc/2012/session_217__layerbacked_views_appkit__core_animation.pdf
7. https://github.com/osaurus-ai/osaurus/blob/f2112b252272f0b4adc2e494e2026dbc04b8b3c0/Packages/OsaurusCore/Services/MemoryPressureResponder.swift
8. https://www.dpreview.com/forums/threads/rawcull-a-new-free-and-open-source-macos-culling-application.4832283/
