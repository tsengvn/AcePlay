# AcePlay

AcePlay is a native macOS 14+ Ace Stream player written in Swift 6. It runs a bundled zero-Docker Linux microVM through `Virtualization.framework` and plays streams with embedded `libmpv` (`MPVKit`) and VideoToolbox hardware decoding.

## Capabilities

- Concept B chromeless player UI with `⌘K` Quick Switcher, menu bar control, and an Open in VLC fallback.
- Bundled microVM (`1536 MB` RAM, `127.0.0.1:6878`) and Remote Engine mode.
- Upload Cap and Download-Only presets (`Unlimited`, `256 KB/s`, `64 KB/s`, `Download-Only <= 16 KB/s`) using guest `tc` HTB with `fq_codel` and `--upload-limit`.
- Live stream buffering auto-reconnect with `is_live` tracking, a 3-attempt consecutive reconnect budget, and a centered buffering pill.
- `libmpv` video quality controls with an `sRGB` layer, `target-prim=bt.709` color management, and `Off`/`Auto`/`Force` deinterlacing.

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
