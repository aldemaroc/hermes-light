# Windows update check for the Light variant

Status: implemented in the v1.0.3 rebuild (patched `0001-hermes-light.patch`,
`scripts/assemble-release.py`, `build-release.yml`, `installer/install.ps1`).
Acceptance still has to be proven on a real Windows box.

## Symptom

Hermes Light on Windows shows "Couldn't check for updates / Windows couldn't
check for updates right now" in the updates dialog.

## Root cause

The Light build has no bundled Python payload, but the patched build stamp
declares `updateMechanism: app-installer` for `light` on win32 (upstream
deliberately declares `external` for that combination "because it has no bundled
Python checker"). The app-installer strategy runs
`hermes_cli/windows_appinstaller_update.py` through a Python interpreter to ask
the OS, and the patch supplies the literal string `python`, resolved from the
machine's PATH:

    python: payload ? payload.storePython : 'python'
    PYTHONPATH=<resources>/hermes-light-checker
    args: -P -m hermes_cli.windows_appinstaller_update

The shipped `.msix` contains neither `python.exe` nor the `winrt` projection, so
on a machine without Python 3.11+ and `python-winrt` the child never produces the
JSON contract. `parseCheckOutput` then returns `available: null` with an error,
and the UI renders the app-installer "unknown" card
(`checkUnknownTitleAppInstaller`). Any of these ends in the same card:

- no `python` on PATH, or only the Microsoft Store alias stub (exit 9009);
- Python older than 3.11, which rejects `-P`;
- `ImportError: winrt` (the vendored checker imports
  `winrt.windows.applicationmodel`);
- no App Installer source registered for the package, so
  `GetAppInstallerInfo()` returns null. Documented: `CheckUpdateAvailabilityAsync`
  only works for packages installed from an `.appinstaller` file.

There is no log to read: the checker's stderr goes to `console.error` in a
packaged app with no console, and nothing writes it to disk.

## What is already correct (verified against the v1.0.3 release artifact)

- `app/resources/Update.appinstaller` exists, `Uri` points at
  `https://raw.githubusercontent.com/aldemaroc/hermes-light/feed/releases/win32/light/stable/stable.appinstaller`,
  `MainBundle.Uri` points at the release asset, `OnLaunch HoursBetweenUpdateChecks="12"`.
- `AppxManifest.xml` carries `uap13:AutoUpdate/uap13:AppInstaller` and
  `MaxVersionTested=10.0.26100.0` (the embedded-descriptor feature needs
  >= 10.0.21300.0), so the OS registers the update source at install.
- The feed descriptor and the bundle asset both answer 200.
- The apply path needs no Python: staging spawns `POWERSHELL_PATH`
  (`stage-msix-update.ps1`, `StagePackageByUriAsync`) and the relaunch waiter is
  detached native code.

## Cross-origin descriptor: the origin mismatch card

Symptom, after the Python fix shipped:

```
Downloading and staging the Hermes update.
App Installer MainBundle URI origin mismatch
(@url:`https://github.com` !== @url:`https://raw.githubusercontent.com`)
```

The message is ours, not Windows': `checkAppInstallerMainEntry`
(`apps/desktop/electron/updater/msix-stage.ts`) refuses a `MainBundle.Uri` whose
origin differs from the descriptor's, and WinRT is never reached, so the stager
never runs. Our layout is cross-origin by construction: the descriptor lives on
`raw.githubusercontent.com/<repo>/feed/…` and the package is a release asset on
`github.com/<repo>/releases/download/…`.

Fixed by patching that guard: a package URI is accepted when it is on the feed's
origin **or** on the release assets of the repository serving the descriptor
(`descriptorReleaseAssetBase` derives the prefix from the raw URL
`/<owner>/<repo>/…`). Anything else, including another repository's release
assets, a sibling path such as `/raw/`, or a foreign host, is still rejected, and
`Name`/`Publisher`/quad are still checked. Tests:
`msix-stage.test.ts`, "accepts a release asset of the repository that serves the
descriptor from raw".

Two consequences worth knowing:

- The in-app apply now stages from `github.com`, which 302s to
  `release-assets.githubusercontent.com`. `StagePackageByUriAsync` takes a
  package URI directly, no descriptor, so App Installer's own HTTP rules do not
  apply on this path.
- The OS `OnLaunch` path still reads the cross-origin descriptor, and
  `raw.githubusercontent.com` serves it as `text/plain; charset=utf-8` while
  Microsoft requires `application/appinstaller` plus a correct `Content-Length`.
  Silent OS updates remain unproven until a real cycle shows up clean in
  `Microsoft-Windows-AppXDeploymentServer/Operational`. Hosting descriptor and
  package on one origin we configure (`feed.<domain>`, e.g. R2) settles both.

## Planned change

Implemented as follows (the feed now also carries `version.json` beside the
descriptor, `{version, quad, tag, releasedAt}`).

1. Stamp at build time, in `install-stamp.json`: the MSIX quad (already computed
   by `prepare`/`quad.py`) as `packageVersion`, and the feed base URL
   (`<CLOUDFLARE_R2_PUBLIC_URL>/releases`, the segment the app composes
   `<base>/win32/<variant><channel>/…` against). Today `app.getVersion()` is the
   human version (`1.0.3`), not the quad, and `feedBaseUrl` only comes from
   `updates.desktop_feed_base_url` in `config.yaml`, which is empty by default.
2. The checker process is replaced by an in-process Node check
   (`electron/updater/light-feed-check.ts`): GET the feed's `version.json`,
   validate the quad, compare it with the stamped one using
   `newerWindowsVersion`. No child process, no PATH dependency, no `winrt`. It
   answers the same JSON contract the Python checker answers, so
   `app-installer.ts` keeps a single code path.
3. `latestTag` rides on the status when a newer version exists, so the dialog
   names the release instead of falling back to `/releases/latest`.
4. Honesty kept: network failure or an unusable feed stays `available: null`
   with an error, never a fake "up to date".
5. `resolveAppInstallerUrl()`: with a stamped feed base it no longer needs the
   checker's `sourceUri`, and `apply()` stops falling into the manual card when
   a check fails.

## Changelog source

`src/lib/update-notes.ts` fetches notes from `api.github.com` with
`REPOSITORY = 'NousResearch/hermes-agent'` hardcoded, by `latestTag`: the
release body, `Highlights` bullets first. Two consequences:

- our tags mirror upstream tags, so the upstream release body is the honest
  changelog for that version with zero extra work;
- the "more info" link points at the upstream release page, not ours, and with
  `latestTag` empty the dialog reads upstream `/releases/latest`, which can be
  newer than the package this repo serves.

Decision to make when implementing: keep upstream notes (set `latestTag` and
leave `REPOSITORY` alone), or point `REPOSITORY` at `aldemaroc/hermes-light` and
add a `Highlights` bullet list to the release body in `build-release.yml`. The
extractor only reads bullets; the current body (install instructions only)
yields an empty list and the dialog falls back to a commit changelog that a
packaged build does not have.

## Which repo the update comes from

The client `.msix` updates from this repository: the embedded
`Update.appinstaller` names our raw feed, and its `MainBundle.Uri` names our
release asset. Nothing in the package points at NousResearch.

Two things do come from upstream, by design:

- the release notes text (`src/lib/update-notes.ts`, hardcoded repo), covered
  above;
- the **connected backend**, which is a separate update target. In remote mode a
  generic "Update Hermes" command acts on the backend, not on this app
  (`updateTargetFor` in `src/store/cloud-updates.ts` returns `backend` whenever
  the connection is remote and Hermes Cloud does not own it). That backend is a
  git checkout whose origin is the upstream Agent repo, so its update is the
  official channel. Light is remote-only, so this path is always live.

Identity note: the package reuses `NousResearch.HermesLight` and the Nous
Research publisher string with our self-signed certificate. Upstream does not
publish a `light` variant, so nothing collides today, but two packages claiming
the same family name from different signers cannot update each other.

## Setup.exe is not the update channel

`installer/HermesLight-Setup.nsi` is an admin NSIS wrapper that extracts the
certificate, the `.msixbundle` and `install.ps1`, imports the cert into
`LocalMachine\Root`, removes the previous package and runs `Add-AppxPackage` on
the bundle. It is a first-install and manual-reinstall tool. It is never
downloaded or executed by the app: the in-app path stages the MSIX bundle and
hands off to App Installer.

Risk noted for later: `install.ps1` removes the package before installing the
new one, so a failed `Add-AppxPackage` leaves the user without the app. Prefer
`Add-AppxPackage` over the existing install (same identity and publisher, higher
`Version`) and drop the removal step.

## Acceptance test

On a Windows box with no Python installed:

1. install `HermesLight-Setup-<version>.exe`;
2. confirm the dialog reports a version, not the unknown card;
3. with the feed the same version as installed, expect "up to date";
4. bump the feed to a higher quad and expect an update offer, then a successful
   apply through App Installer without elevation.
