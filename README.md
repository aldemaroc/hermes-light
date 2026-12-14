# Hermes Light

Unofficial auto-built **Hermes Light** (remote-only desktop client, no embedded agent payload) from upstream [NousResearch/hermes-agent](https://github.com/NousResearch/hermes-agent) releases.

Every upstream stable tag gets a matching GitHub Release here with installers for Windows (x64 + ARM64), Linux (x64 + ARM64 AppImage) and macOS (ARM64), plus update feeds so the app updates itself from this repo.

## Differences from upstream

Only four local patches, applied at build time (see `patches/`):

1. Windows Copilot-key extension (`CopilotKeyProvider`) enabled for the Light variant, so **Hermes Light** appears in Settings > Personalization > Copilot key.
2. Sideload auto-update enabled for Light (`.appinstaller` embedded in the MSIX).
3. Update feeds point at this repo instead of Nous Research's R2.
4. The App Installer staging guard accepts a package on the descriptor repository's release assets, not only on the descriptor's own origin: our descriptor is served from a `raw.githubusercontent.com` branch and the bundle from `github.com/releases/download`, which upstream rejects as cross-origin.

## Install

Windows: download `HermesLight-Setup-<version>.exe` from the latest release and run it. It asks for elevation once, trusts the signing certificate on this machine, installs the MSIX and registers for automatic updates.

macOS: open the `.dmg`, drag Hermes Light to Applications. First launch may warn about an untrusted developer; right-click the app and choose Open once.

Linux: run the AppImage (`chmod +x` first).

## Updates

Desktop builds check this repository for newer versions (`light.yml` / `light-canary.yml` feeds, `.appinstaller` on Windows). No manual reinstall needed.

## How releases are produced

`.github/workflows/check-upstream.yml` polls upstream every 6 hours. New tag → `build-release.yml` checks out upstream at that tag, applies `patches/`, builds with `HERMES_DESKTOP_VARIANT=light`, signs the Windows MSIX with the stored certificate secret and publishes a GitHub Release with all installers and feeds.

License: GPL v3 (same as upstream desktop). Not affiliated with Nous Research.

## Update feeds

Windows and Linux builds poll this repository for new versions.

- Feed descriptors live on the `feed` branch, served via
  `raw.githubusercontent.com/aldemaroc/hermes-light/feed/`:
  - `releases/win32/light/stable/stable.appinstaller`
  - `releases/darwin/light/stable/stable-mac.yml`
  - `releases/linux/stable/stable-linux.yml`
  - `releases/linux/stable/stable-linux-arm64.yml`
- Installers are release assets under
  `github.com/aldemaroc/hermes-light/releases/download/<tag>/`, referenced
  absolutely from the feed files, so no binaries are committed to the branch.
- Windows installs bind to the feed through the `Update.appinstaller` the MSIX
  embeds (`uap13:AutoUpdate`), registered by the OS at install time.
- macOS in-app updates are disabled: the builds are unsigned, and
  electron-updater refuses to swap an unverified bundle.
