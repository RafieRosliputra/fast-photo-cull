# fast-photo-cull · ImageCuller

![ImageCuller](docs/images/icon.png)

A native macOS culler for large JPG/WebP folders. Built for speed: scroll to move,
hold to zoom, one keystroke to reject, instant undo.

![Loupe](docs/images/loupe.jpg)
![Grid](docs/images/grid.jpg)

Built for 42 MP files and 1000+ images per folder. No Electron, no web view — AppKit,
ImageIO and Core Animation only.

## Measured on an M1 Pro / 16 GB / macOS 27.2

| | |
|---|---|
| First 42 MP thumbnail | **89 ms** p50 (150 ms target) |
| 1000 × 42 MP thumbnails | **26–27 s** |
| Rename, atomic | **200/200**, inode preserved |
| Undo | **200/200** |
| Scroll frame, main thread | **0.11 ms** p99 |
| Memory-pressure recovery | **4.1 ms** |
| Real folder, 113 × 21 MP WebP | all thumbnails in **2.0 s** |

## Controls

| | |
|---|---|
| Scroll | next / previous image |
| Shift + scroll | jump N images (default 10) |
| Left button held | zoom in at the cursor, instantly |
| Right button (while held) | double the zoom |
| Drag | pan; dragging to the window edge reaches the photo edge |
| Space | toggle sticky zoom (level comes from the toolbar slider) |
| ⌘= / ⌘− | zoom in / out, stays while you navigate |
| Esc | zoom → fullscreen (to grid) → quit, one step at a time |
| F | fullscreen toggle — bars hidden, floating file name + rating top-left |
| ← / → | previous / next |
| S / P / X | pick / pending / reject (`pending_`, `xx_`) |
| ⌘Z | undo the last cull |
| 1–5 | star rating, then advance |
| Middle click | 5 stars or none, then advance |
| F2 | rename |
| G / H / C / Tab | grid, histogram, clipping, compare |
| Right click | open with, reveal, copy path, rename, rating, cull, trash, empty cache |
| Edge of folder | toast on the left (first) or right (last) + a small rebound |
| Loop (status bar) | wrap navigation around the folder |
| Hover left edge | folder sidebar: pinned + last 30 folders, scrollable |
| ⌘D | pin / unpin the current folder |
| View ▸ Include Subfolders | scan deeper than the folder you opened |
| Hover bottom edge | filmstrip, current frame ringed |

Every binding is editable in Settings ▸ Shortcuts (click the key, press a new one), and
each action takes an **optional second shortcut** — empty by default, set only if you want one.

Dropping a file on the Dock icon, or double-clicking an image with this app as its
handler, opens that file's folder fullscreen on that frame.

**Make it the default for JPG/WebP:** ImageCuller ▸ *Set as Default for JPG & WebP*.
The bundle declares `LSHandlerRank = Default` for `public.jpeg` and
`org.webmproject.webp`; if Finder still opens Preview, a stale LaunchServices entry is
usually to blame — `lsregister -u` the old copy (or move the app once) and try again.

## Build

Requires macOS 14+ and Swift 6 command line tools. **No Xcode needed** — the `.app`
bundle is assembled by the build script.

```bash
./Scripts/build_app.sh          # -> DELIVERABLES/ImageCuller.app
open DELIVERABLES/ImageCuller.app
```

The first launch from a protected folder (`~/Desktop`, `~/Documents`, `~/Downloads`)
asks for Files-and-Folders permission once, as every photo app does.

## Design notes

- **`CALayer.contents` only.** The viewer never implements `draw(_:)` for the image, so
  Core Animation hands the bitmap straight to the window server. No `NSImageView`, no
  SwiftUI scroll view.
- **Two decode sizes.** The browsing bitmap is the viewport in device pixels (~2560 px,
  p50 89 ms). The 2× bitmap needed for a sharp 200% zoom is fetched when the zoom
  actually starts and swapped into the same layer — so entering zoom is a transform
  (0.01 ms), not a decode.
- **Absolute pan.** The cursor's travel from the grab point is mapped onto the remaining
  pan range, so the window edge is always the photo edge regardless of zoom level.
- **Nearest-first prefetch.** `setWindow` replaces the pending set, and workers always
  take the frame closest to the cursor, so a fast scroll *is* the cancellation.
- **Atomic rename.** `FileManager.moveItem` inside one directory is `rename(2)` on APFS:
  the file is never visible under two names, and the inode is preserved (verified).
- **Ratings stay out of your folders.** Stars live in the app cache with a 7-day
  lifetime, not in filenames or sidecars.

## Repository layout

```
Sources/CullerCore/    engine: scan, decode, LRU cache, prefetch, rename, undo, ratings
Sources/ImageCuller/   AppKit app: viewer, grid, filmstrip, sidebar, overlay, menus
Sources/CullerBench/   headless benchmark and verification harness
Scripts/               build_app.sh, generate_test_data.py
docs/                  performance report, verification notes, screenshots
```

## Benchmarks

```bash
.build/release/culler-bench all --folder /path/to/folder
```

`decode`, `first`, `bulk`, `cache`, `rename`, `scroll` — each writes JSON with `--json`.
Test data: `python3 Scripts/generate_test_data.py --count 1000`.

See [docs/PERF_REPORT.md](docs/PERF_REPORT.md) for the full numbers and what was **not**
measured (GPU utilisation and pan fps need Instruments, which needs Xcode).

## Limitations

- Persistent thumbnail cache covers browsing sizes only (≤768 px); the loupe always
  decodes fresh so sharpness is never JPEG-degraded.
- Compare mode pins a reference frame but does not sync zoom/pan between panes.
- Not localised; UI is English.
- The release build is ad-hoc signed, so Gatekeeper asks once:
  `xattr -dr com.apple.quarantine /Applications/ImageCuller.app`
