# AcePlay

AcePlay is a native macOS 14+ Ace Stream player written in Swift 6. It runs a bundled zero-Docker Linux microVM through `Virtualization.framework` and plays streams with embedded `libmpv` (`MPVKit`) and VideoToolbox hardware decoding.

## Capabilities

### Engine and network

- Bundled zero-Docker engine: runs Ace Stream 3.2.11 inside an embedded Apple `Virtualization.framework` Linux microVM (`1536 MB` RAM, `127.0.0.1:6878`), so you do not need Docker or manual VM setup. Also supports Remote Engine mode.
- Upload bandwidth cap and download-only mode: limits outbound P2P traffic (`Unlimited`, `256 KB/s`, `64 KB/s`, or `Download-Only <= 16 KB/s`) using Ace Stream's `--upload-limit` and guest `tc` HTB (`fq_codel`) traffic shaping.
- Live stream recovery: recovers from drops and stalls automatically with `is_live` tracking, a 3-attempt reconnect budget, tuned live buffer wait, and a centered buffering badge.

### Playback and casting

- Native hardware-accelerated player: chromeless `libmpv` (`MPVKit`) playback with Apple Silicon VideoToolbox decoding, aspect-ratio controls, `Off`/`Auto`/`Force` deinterlacing, debanding, upscaling, and `sRGB` / `target-prim=bt.709` color management.
- Video resolution cap: choose `Original`, `1080p`, `720p`, or `480p` in the HUD or Settings to clamp render resolution and use fast single-pass scaling for lower GPU and battery use.
- AirPlay TV casting: cast from the player HUD to Apple TV or AirPlay 2 TVs over an on-demand local HLS bridge with AAC audio transcoding, then switch back to Mac playback without dropping the P2P swarm.

### Stream management and interface

- Quick Switcher (`⌘K`) and custom stream names: open `acestream://` links, content IDs, infohashes, magnet links, and `.acelive` files; pin favorites and browse recents; rename any stream inline from `⌘K`, the loading screen, or the player HUD while watching.
- English and Vietnamese (`Tiếng Việt`) support: full English and Vietnamese UI localization, default audio and subtitle language preferences (`vie`/`vi` with `subs-with-matching-audio=forced`), and live track switching in the HUD.
- Menu bar controls and VLC fallback: icon-only macOS menu bar item with engine mode, `127.0.0.1:<port>`, peer count, and upload cap inside the dropdown menu, plus one-click Open in VLC fallback.

## AirPlay TV casting

The player HUD includes a native `AVRoutePickerView` button for casting streams to Apple TV. When casting starts, `AirPlayLANProxy` opens an on-demand LAN HTTP bridge that rewrites the local `127.0.0.1` HLS playlist for Apple TV. Bundled `pysegmenter.so` and `libfdk-aac` transcode audio to AAC. Switching between local `libmpv` and Apple TV hands off the active P2P swarm without restarting.

## Build, test, and package

Build the microVM kernel and initramfs assets:

```sh
./Scripts/build-vm-assets.sh
```

Run the test suite:

```sh
swift test --disable-keychain
```

Build and sign `build/AcePlay.app`:

```sh
./Scripts/package-app.sh
```

Pass `--skip-vm-assets` to `./Scripts/package-app.sh` to skip copying `build/vm-assets`.
