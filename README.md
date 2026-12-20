# AppDowngrader

A macOS app for downgrading iOS apps to older versions. It provides a GUI for browsing installed apps on your iOS device, viewing available historical versions, and installing any previous version.

[![Demo Video](screenshot.png)](https://www.youtube.com/watch?v=ZYa1Teq-5kI)

## Features

- Browse installed apps on connected iOS devices
- View all available historical versions for each app
- Download and install any previous version with one click
- Apple ID authentication with 2FA support
- Bundled tools (ipatool + go-ios) — no manual dependency installation

## Requirements

- macOS 14.0+
- An iOS device connected via USB or Wi-Fi (see [Connecting Over Wi-Fi](#connecting-over-wi-fi))
- An Apple ID (for downloading apps from the App Store)

## Install

**Homebrew (recommended):**

```bash
brew install --cask rxliuli/tap/app-downgrader
```

**Manual:** Download the latest `.dmg` from [Releases](https://github.com/rxliuli/AppDowngrader/releases), open it, and drag AppDowngrader to Applications.

## First Run: macOS Keychain Prompt

On first use, macOS may show a system dialog asking to allow **ipatool** to access your Keychain:

> "ipatool wants to use your confidential information stored in your keychain. To allow this, enter the \"login\" keychain password."

This is normal and safe:

- The password it asks for is your **Mac login (user account) password** — *not* your Apple ID password.
- It is macOS asking permission for ipatool to securely read the Apple ID credentials stored in your Keychain, so you don't have to type them every time.
- Select **Always Allow** so you only see it once. If you pick **Allow**, macOS may ask again on the next operation — simply pick **Always Allow**.

## Connecting Over Wi-Fi

AppDowngrader supports wireless connections through macOS's Finder Wi-Fi sync (`usbmuxd`). To enable it:

1. Connect your iPhone to your Mac via USB and trust this computer if prompted.
2. Open **Finder**, select your iPhone in the sidebar, and scroll down to **Options** under the **General** tab.
3. Check **Show this iPhone when on Wi-Fi** and click **Apply**.

After that, you can unplug the USB cable and AppDowngrader will automatically detect your iPhone whenever both devices are on the same Wi-Fi network. Note that this Finder option is required even if Xcode or iPhone Mirroring can already see your device wirelessly.

## Build from Source

```bash
# Bundle the third-party tools (ipatool, go-ios). They are not committed: this downloads
# them from the pinned urls in scripts/binaries.json and verifies each sha256. Re-running
# is a cache hit, and a version bump is a manifest edit.
bash scripts/fetch-bin.sh

# Run in development
swift run
```

Release builds (Developer ID archive → notarized DMG → Homebrew cask) run in CI:
`.github/workflows/release.yml` archives with xcodegen + `rxliuli/apple-release/dmg`, which
needs the signing secrets from the `release-macOS` environment.

Or open `AppDowngrader.xcodeproj` in Xcode for Archive and notarization.

Without `scripts/fetch-bin.sh` the app refuses to run either tool (it used to fall back to
whatever was on `PATH`, which silently picked a stale Homebrew build), so a source build
without that step lands on the "Missing Bundled Tools" screen.

## Limitations

- Some apps may fail to list versions due to Apple API restrictions
- Paid apps require a prior purchase on the same Apple ID
- Apple may change or restrict the APIs this tool depends on

## Support

If you find this tool useful, consider [sponsoring me on GitHub](https://github.com/sponsors/rxliuli).

## License

[GPL-3.0](./LICENSE)
