# AcePlay

AcePlay is a native macOS 14+ Ace Stream player. Everything runs inside the app out of the box, so you can open a stream and start watching without Docker or manual setup.

## Capabilities

- No Docker or setup required: everything runs inside the app out of the box, so you can open AcePlay and start watching right away.
- Built-in Mac video player: watch streams in a borderless window with smooth Apple Silicon playback and aspect-ratio controls.
- AirPlay TV casting: cast live streams to Apple TV or AirPlay-compatible smart TVs from the player controls, and switch back to your Mac anytime without dropping the stream.
- Quick Switcher (`⌘K`) and custom stream names: open `acestream://` links, content IDs, infohashes, magnet links, and `.acelive` files. Save favorites, browse recent streams, and rename any stream in `⌘K`, while loading, or in the player bar while watching.
- Resolution presets for battery and speed: pick `Original`, `1080p`, `720p`, or `480p` in Settings to lower system load and save battery on laptops.
- Upload limit and download-only mode: cap upload speeds (`Unlimited`, `256 KB/s`, `64 KB/s`, or `Download-Only`) so streaming does not slow down your internet connection.
- Automatic stream recovery: reconnects automatically if a live stream stalls or drops, with an on-screen buffering indicator.
- English and Vietnamese (`Tiếng Việt`): full English and Vietnamese interface, preferred audio and subtitle languages, and live track switching.
- Menu bar icon and VLC option: icon-only menu bar shortcut with engine status in the menu and one-click open in VLC.

## Download and open on macOS

Pre-built `.zip` releases for Apple Silicon Macs (macOS 14+) are on GitHub Releases, and the latest builds are under GitHub Actions.

1. Download the `.zip` file, unzip it, and drag `AcePlay.app` to `/Applications`.
2. Because the app is self-signed, macOS blocks downloaded copies the first time you open them. Open Terminal and run:

```sh
xattr -dr com.apple.quarantine /Applications/AcePlay.app && open /Applications/AcePlay.app
```

If you also downloaded `run-unquarantined.sh` from the release page, you can run `bash ~/Downloads/run-unquarantined.sh` instead. In a source checkout, that helper is at `./Scripts/run-unquarantined.sh`.

## Screenshots

### Quick Switcher (`⌘K`)

![Quick Switcher](docs/screenshots/quick-switcher.png)

### Settings

![Settings](docs/screenshots/settings.png)

### Player HUD

![Player HUD](docs/screenshots/player-hud.png)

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
