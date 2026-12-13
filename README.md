<div align="center">
  <img src="docs/screenshots/app-icon.png" width="96" height="96" alt="AcePlay" />
  <h1>AcePlay</h1>
  <p>Native macOS Ace Stream player with a built-in engine, AirPlay TV casting, and zero Docker setup.</p>
  <p>
    <a href="https://github.com/tsengvn/AcePlay/releases/tag/v0.4"><img src="https://img.shields.io/badge/release-v0.4-facc15?style=flat-square&labelColor=1e293b" alt="v0.4" /></a>
    <a href="https://github.com/tsengvn/AcePlay/releases/download/v0.4/AcePlay-v0.4-macos-arm64.zip"><img src="https://img.shields.io/badge/Download-macOS_arm64_(.zip)-2563eb?style=flat-square&labelColor=1e293b" alt="Download macOS arm64" /></a>
    <img src="https://img.shields.io/badge/macOS-14%2B_(Apple_Silicon)-4f46e5?style=flat-square&labelColor=1e293b" alt="macOS 14+" />
    <img src="https://img.shields.io/badge/Engine-Zero_Docker-16a34a?style=flat-square&labelColor=1e293b" alt="Zero Docker" />
    <img src="https://img.shields.io/badge/Casting-AirPlay_2-0d9488?style=flat-square&labelColor=1e293b" alt="AirPlay 2" />
  </p>
  <img src="docs/screenshots/quick-switcher.png" width="100%" alt="AcePlay Quick Switcher" />
</div>

## Download and open on macOS

**[Download AcePlay v0.4 for macOS (Apple Silicon `.zip`)](https://github.com/tsengvn/AcePlay/releases/download/v0.4/AcePlay-v0.4-macos-arm64.zip)** or browse [all releases](https://github.com/tsengvn/AcePlay/releases).

1. Download and unzip `AcePlay-v0.4-macos-arm64.zip`.
2. Drag `AcePlay.app` into `/Applications`.
3. Clear macOS quarantine on first launch (required because the app is self-signed):

```sh
xattr -dr com.apple.quarantine /Applications/AcePlay.app && open /Applications/AcePlay.app
```

If you downloaded `run-unquarantined.sh` from the release page, you can run `bash ~/Downloads/run-unquarantined.sh` instead. From a source checkout, that helper is at `./Scripts/run-unquarantined.sh`.

## Capabilities

- No Docker or setup required: everything runs inside the app out of the box, so you can open AcePlay and start watching right away.
- Built-in Mac video player: watch streams in a borderless window with smooth Apple Silicon playback and aspect-ratio controls.
- AirPlay TV casting: cast live streams to Apple TV or AirPlay-compatible smart TVs from the player controls, and switch back to your Mac anytime without dropping the stream.
- Quick Switcher (`⌘K`), custom names, and recents management: open `acestream://` links, content IDs, infohashes, magnet links, and `.acelive` files. Save favorites, rename any stream while loading or watching, and delete individual recent streams or clear all recents from `⌘K`, the landing screen, or the menu bar.
- Resolution presets for battery and speed: pick `Original`, `1080p`, `720p`, or `480p` in Settings to lower system load and save battery on laptops.
- Upload limit and download-only mode: cap upload speeds (`Unlimited`, `256 KB/s`, `64 KB/s`, or `Download-Only`) so streaming does not slow down your internet connection.
- Automatic stream recovery: reconnects automatically if a live stream stalls or drops, with an on-screen buffering indicator.
- English and Vietnamese (`Tiếng Việt`): full English and Vietnamese interface, preferred audio and subtitle languages, and live track switching.
- Menu bar icon and VLC option: icon-only menu bar shortcut with engine status in the menu and one-click open in VLC.

## More screenshots

### Player HUD

![Player HUD](docs/screenshots/player-hud.png)

### Settings

![Settings](docs/screenshots/settings.png)

## Development and build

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
