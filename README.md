# eucaly

> [!IMPORTANT]
> **This repository is archived.** Development here has ended as eucaly has taken a new direction under [churchutils](https://churchutils.com/eucaly/). Existing `1.x` installs will not receive further updates from this repository — download `2.0` and later from [churchutils.com/eucaly](https://churchutils.com/eucaly/).

`eucaly` is a macOS presentation app for churches and teams that need reliable projection of lyrics and media.

New home & support page: https://churchutils.com/eucaly/

## License

This repository is publicly visible, but eucaly is proprietary software. Official releases may be used for personal, church, and other non-commercial presentation use. Redistribution, modification, resale, bundling, hosting, or commercial use requires written permission.

See `LICENSE` and `COMMERCIAL.md`.

Core interaction model:

1. Select an item in the sidebar
2. Preview it
3. Explicitly load it into **Current**
4. Project **Current** to the display

Browsing never silently replaces **Current**.

## Features

- Lyrics presentation from `.txt`
- Stacked or side-by-side lyric components, with Top / Middle / Bottom positioning and adjustable padding in Manage Profiles
- Manage Profiles holds per-profile layout, fonts and backgrounds; App Settings includes the same Profiles toolbar tab. A separate Thumbnails toolbar menu controls thumbnail size and font size. A “Small projected text” label flags affected lyrics cards; hover for adjustments tailored to the cause. The card's accessibility value includes the full explanation.
- PDF slides
- Images
- Videos
- Background visual layer for lyrics
- Background audio layer
- Native Confidence monitor with Current above Next, a centered 24-hour clock behind lyrics, and a full-strength standby clock when empty
- Live app-window capture with ScreenCaptureKit for native displays
- Recursive text search under library root
- [Named projection monitors](docs/projection-monitors.md) with remembered numbers, physical display identity, and an Identify action
- Keeps the Mac and displays awake while projection is open, including hidden slides and background-only output
- Named workspace tabs with independent Currents, detachable windows and exclusive output assignments.
- Per-output [NDI](docs/ndi-runtime.md) or [OMT](docs/omt-runtime.md) sources carry keyed lyrics, PDFs, images and video at 1080p30 with audio, shared workspace playback and one explicit background-music route. NDI uses a separately installed runtime; OMT includes its runtime and works with compatible receivers such as OMTReceiver on Apple TV. Screen sharing remains native-only. Physical receiver qualification is still required before production use.
- **Home** is the initial workspace. macOS restores your previous windows and tabs, including their sizes. If nothing is restored, eucaly reopens the last-used workspace.
- Local HTTP/WebSocket Remote Control plane with Bonjour discovery, TypeScript SDK (`Integrations/eucaly-control-client`), and [Bitfocus Companion module](Integrations/companion-module-eucaly/companion/HELP.md)
- Sparkle self-updates with quiet toolbar reminders during presentations

## Screenshots

### Main Window
![Main Window](docs/screenshots/main-window.png)

## Project Structure

- `Makefile`, `VERSION`, `scripts/`
  - build and release tooling, following ViewTheWord's layout; see the [release guide](docs/releasing.md#tooling-layout)
- `eucaly/ContentView.swift`
  - app-level orchestration
- `eucaly/PresentationFlowController.swift`
  - Preview -> Current flow
- `eucaly/PresentationWindowController.swift`
  - projection runtime, layers, playback
- `eucaly/SidebarView.swift`
  - source selection UI
- `eucaly/ScreenCaptureManager.swift`
  - window capture and picker integration
- `eucaly/LibraryTextSearchIndex.swift`
  - recursive text indexing and FTS search
- `eucaly/Control/`
  - v1 Remote Control HTTP/WebSocket server
- `Integrations/`
  - `@eucaly/control-client` SDK and Bitfocus Companion module (MIT-licensed)

## Requirements

- Apple Silicon Mac running macOS 26+
- Xcode
- Python 3.9+ for release tooling and script regressions

Notes:

- Window capture uses the system picker on supported macOS versions.
- Screen recording permission is requested lazily from explicit user action.

## Build

Run tests:

```sh
make test
```

Build and export an Apple Silicon app to `~/Applications`:

```sh
make build
```

`make build` runs `scripts/build.sh`, matching ViewTheWord's archive/export process.
The app version comes from `VERSION` for both Xcode and command-line builds.
Maintainers can sign, notarize, and publish with `make release`; see the
[release guide](docs/releasing.md) for setup and the
[self-update guide](docs/self-updates.md) for Sparkle behavior.

## Search

Library search behavior lives in the search controllers and their tests.

## Developer Notes

`AGENTS.md` is the short project guide: sidebar selection stays on Preview, and a disconnected monitor is not replaced automatically. Behavior beyond that is in the code and tests.
