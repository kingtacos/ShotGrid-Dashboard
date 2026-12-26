# ShotGrid Dashboard

A native macOS SwiftUI workspace for FX artists using **Autodesk Flow Production Tracking (ShotGrid)** — built for speed, zero browser tab clutter, and optional Houdini workstation automation.

<p align="center">
  <img src="icon/AppIcon-preview.png" width="112" alt="ShotGrid Dashboard icon">
</p>

<p align="center">
  <img src="docs/screenshots/ready.png" width="100%" alt="ShotGrid Dashboard — Ready Queue and Details Panel">
</p>

## Why?

ShotGrid's web UI is great as a database, but slow and fragmented when you're juggling 20–40 FX shots across Ready, Revisions, Approvals, QC renders, and notes. **ShotGrid Dashboard** talks directly to the ShotGrid REST API v1 in native Swift (`URLSession` + HTTP/2) and turns your daily workflow into a fast, keyboard-first macOS app (~150 MB RAM, instant tab switching, built-in media scrubbing).

## Highlights

- **Native Swift ShotGrid REST API v1 client** — Direct OAuth password grant + automatic token refresh, parallel section & inbox fetching, and a persistent local cache for instant warm starts.
- **Action-oriented lists** — Organized into **Inbox**, **Ready**, **Revisions**, **Approvals**, **Review**, **Pending**, and **Done**, with episode grouping, cut-order sorting, and deterministic next-step rules (playblast → caches → QC render → final).
- **Unified Review Hub** — One place for every unsubmitted workstation playblast and every farm QC render (Ready to Submit, Rendering, Needs Attention), with ShotGrid status filter chips and one-click RV playlist launching.
- **Built-in Media & Quick Look Viewer** — Hover filmstrip scrubbing, Spacebar Quick Look, frame-accurate video playback, drawover attachment inspection, and side-by-side version comparison.
- **Note Intelligence & Inbox** — Reads notes and replies (optionally enhanced with on-device Apple Intelligence), flags recurring asks, supports starring reviewers, pinning notes, and jumping straight to any shot via `⌘K` Quick Switcher.
- **Floating Overlay Mode (`--overlay`)** — Toggle the dashboard over any fullscreen Space (e.g. PCoIP / Houdini) with `⌥⌘G`.
- **Optional Houdini & Batch Run Queue** — Connects to a local or remote studio Houdini bridge for scene setup, playblasting, caching, publishing, QC submission, and batch queuing (plus a `--lite` ShotGrid-only build without Houdini UI).

## Screenshots

| Revisions & Run History | Built-in Media Viewer |
| :---: | :---: |
| ![Revisions and Run History](docs/screenshots/revisions.png) | ![Built-in Media Viewer](docs/screenshots/viewer.png) |

| Inbox & Note Threads |
| :---: |
| ![Inbox and Note Threads](docs/screenshots/inbox.png) |

## Try It Immediately (Demo Mode)

No ShotGrid credentials are required to explore the app — a full self-contained demo dataset (shots, assets, notes, thumbnails, and video playblasts) is included in `demo/`.

```bash
./build_app.sh
open "build/ShotGrid Dashboard.app" --args --demo
```

## Setup (Live ShotGrid)

1. Copy the example config and fill in your Flow Production Tracking / ShotGrid credentials and project ID:
   ```bash
   cp local_config.example.json local_config.json
   ```
   ```json
   {
     "site": "https://your-studio.shotgrid.autodesk.com",
     "login": "your.username",
     "password": "your-password",
     "project_id": 123,
     "project_name": "My Show"
   }
   ```
   `local_config.json` is gitignored and never leaves your Mac.

2. Build and launch:
   ```bash
   # Full build (ShotGrid + optional Houdini bridge)
   ./build_app.sh
   open "build/ShotGrid Dashboard.app"

   # Floating overlay mode (toggle anywhere with ⌥⌘G)
   open "build/ShotGrid Dashboard.app" --args --overlay

   # Lite build (ShotGrid-only, no Houdini integration)
   ./build_app.sh --lite
   ```

## Requirements

- macOS 15+ (Apple Silicon or Intel, Xcode / Swift 6 toolchain)
- Autodesk Flow Production Tracking (ShotGrid) account for live mode (or `--demo` with no account)

## Architecture

| Component | Purpose |
| --- | --- |
| `ShotGridClient.swift` | Native Swift REST API v1 client, OAuth token lifecycle, batch queries |
| `ShotGridDashboardSync.swift` | Parallel section + inbox sync and local disk cache |
| `ShotGridNextSteps.swift` | Next-step rules (playblast, published caches, QC versions) |
| `ShotGridMediaAndTimeline.swift` | Media versions, filmstrips, attachments, and shot timelines |
| `ReviewView.swift` | Unified Review hub (playblasts + farm QC renders + status filters) |
| `RunQueue.swift` & `ShotRun.swift` | Batch automation queue and step-by-step Houdini run tracking |
| `Media.swift` & `VideoCache.swift` | Built-in video player, Quick Look, and side-by-side compare |
| `OverlayMode.swift` | Borderless floating panel (`⌥⌘G`) across macOS Spaces |

## License

MIT — see [LICENSE](LICENSE).
