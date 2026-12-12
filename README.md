# AcePlay

Native macOS Ace Stream player built with Swift 6, embedded `libmpv` (`MPVKit`) with VideoToolbox hardware decoding, and a bundled zero-Docker Linux microVM (`Virtualization.framework`).

## Architecture (Locked)
- **UI:** Concept B — Chromeless IINA-style full-bleed player window, floating `⌘K` Spotlight Quick Switcher, and macOS Menu-Bar engine status item.
- **Engine:** Bundled zero-Docker Ace Stream Linux microVM (`127.0.0.1:6878`) + Remote Engine fallback.
- **Player:** Embedded `libmpv` (`MPVKit`) over MPEG-TS (`/ace/getstream`) + Open in VLC fallback.
