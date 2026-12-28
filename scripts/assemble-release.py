#!/usr/bin/env python3
"""Assemble GitHub Release assets + update feeds for Hermes Light.

Layout served to clients (feed branch, via raw.githubusercontent):
  <feed_base>/releases/win32/light/stable/stable.appinstaller
  <feed_base>/releases/darwin/light/stable/stable-mac.yml
  <feed_base>/releases/linux/light/stable/stable-linux.yml
  <feed_base>/releases/linux/light/stable/stable-linux-arm64.yml

Installers live as release assets (immutable per tag):
  https://github.com/<repo>/releases/download/<tag>/<file>

electron-updater accepts absolute artifact URLs in a feed, so the yml files
point straight at the release assets and no binaries are committed to the
feed branch. The App Installer descriptor does the same for the MSIX bundle.
"""
import argparse
import base64
import datetime
import hashlib
import json
import pathlib
import shutil
import xml.etree.ElementTree as ET
import zipfile

STABLE = "stable"
FEED_PLACEHOLDER = "__FEED_BASE__"


def sha512_b64(path: pathlib.Path) -> str:
    h = hashlib.sha512()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return base64.b64encode(h.digest()).decode()


def pick(files, *needles):
    for f in files:
        low = f.name.lower()
        if all(n in low for n in needles):
            return f
    return None


def write_appinstaller(out, *, self_uri, version, identity, publisher, bundle_uri):
    ns = "http://schemas.microsoft.com/appx/appinstaller/2017/2"
    ET.register_namespace("", ns)
    root = ET.Element(f"{{{ns}}}AppInstaller", {"Uri": self_uri, "Version": version})
    ET.SubElement(root, f"{{{ns}}}MainBundle", {
        "Name": identity,
        "Publisher": publisher,
        "Version": version,
        "Uri": bundle_uri,
    })
    settings = ET.SubElement(root, f"{{{ns}}}UpdateSettings")
    ET.SubElement(settings, f"{{{ns}}}OnLaunch", {"HoursBetweenUpdateChecks": "12"})
    ET.ElementTree(root).write(out, encoding="utf-8", xml_declaration=True)


def write_feed_yml(out, *, version, entries):
    files = [{"url": url, "sha512": sha512_b64(p), "size": p.stat().st_size} for url, p in entries]
    primary = files[0]
    doc = {
        "version": version,
        "files": files,
        "path": primary["url"],
        "sha512": primary["sha512"],
        "releaseDate": "1970-01-01T00:00:00.000Z",
    }
    out.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tag", required=True)
    ap.add_argument("--version", required=True)
    ap.add_argument("--quad", required=True)
    ap.add_argument("--repo", required=True)
    ap.add_argument("--artifacts", required=True)
    ap.add_argument("--extra", action="append", default=[])
    ap.add_argument("--out", required=True)
    args = ap.parse_args()

    art = pathlib.Path(args.artifacts)
    out = pathlib.Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    asset_base = f"https://github.com/{args.repo}/releases/download/{args.tag}"

    KEEP = (".msix", ".msixbundle", ".dmg", ".zip", ".appimage", ".yml", ".blockmap")
    assets = {}
    for p in sorted(art.rglob("*")):
        if not p.is_file():
            continue
        if not p.suffix.lower() in KEEP:
            continue
        if p.name in ("builder-debug.yml", "builder-effective-config.yaml"):
            continue
        name = p.name
        if name in assets:
            name = f"{p.parent.name}-{name}"
        dest = out / name
        shutil.copy2(p, dest)
        assets[name] = dest
    for extra_dir in args.extra:
        for p in sorted(pathlib.Path(extra_dir).rglob("*")):
            if p.is_file() and p.name not in assets:
                dest = out / p.name
                shutil.copy2(p, dest)
                assets[p.name] = dest
    files = list(assets.values())
    print(f"assets: {len(files)}")
    for f in files:
        print("  ", f.name, f.stat().st_size)

    feed_root = out / "feed-tree"
    win_dir = feed_root / "releases/win32/light" / STABLE
    mac_dir = feed_root / "releases/darwin/light" / STABLE
    linux_dir = feed_root / "releases/linux/light" / STABLE
    for d in (win_dir, mac_dir, linux_dir):
        d.mkdir(parents=True, exist_ok=True)

    bundle = next((f for f in files
                   if f.name.endswith(".msixbundle")
                   and "-win-x64" not in f.name and "-win-arm64" not in f.name), None)
    if bundle is None:
        print("WARN: no universal .msixbundle found")
    else:
        identity = "NousResearch.HermesLight"
        publisher = "CN=Nous Research Inc., O=Nous Research Inc., L=Austin, S=Texas, C=US"
        try:
            with zipfile.ZipFile(bundle) as z:
                root = ET.fromstring(z.read("AppxMetadata/AppxBundleManifest.xml").decode())
                ident = next(e for e in root.iter() if e.tag.endswith("Identity"))
                identity = ident.get("Name", identity)
                publisher = ident.get("Publisher", publisher)
        except Exception as exc:
            print(f"WARN bundle manifest read: {exc}")
        write_appinstaller(
            win_dir / "stable.appinstaller",
            self_uri=f"{FEED_PLACEHOLDER}/releases/win32/light/stable/stable.appinstaller",
            version=args.quad,
            identity=identity,
            publisher=publisher,
            bundle_uri=f"{asset_base}/{bundle.name}",
        )
        # The app reads this to decide whether an update exists: the descriptor
        # carries only the native MSIX version, and the changelog needs the tag.
        # Same directory as the descriptor, so one base URL serves both.
        version_doc = {
            "version": args.version,
            "quad": args.quad,
            "tag": args.tag,
            "releasedAt": datetime.datetime.now(datetime.timezone.utc)
            .replace(microsecond=0)
            .isoformat()
            .replace("+00:00", "Z"),
        }
        (win_dir / "version.json").write_text(json.dumps(version_doc, indent=2) + "\n", encoding="utf-8")
        print(f"version feed -> {version_doc}")
        print(f"windows feed -> {bundle.name}")

    dmg = pick(files, "mac-arm64", ".dmg") or pick(files, ".dmg")
    zipf = pick(files, "mac-arm64", ".zip") or pick(files, ".zip")
    if dmg:
        entries = [(f"{asset_base}/{p.name}", p) for p in (dmg, zipf) if p]
        write_feed_yml(mac_dir / "stable-mac.yml", version=args.version, entries=entries)
        print("mac feed ->", [e[0].rsplit("/", 1)[-1] for e in entries])
    else:
        print("WARN: no macOS dmg found")

    for arch_suffix, yml_name in (("arm64", "stable-linux-arm64.yml"), ("x64", "stable-linux.yml")):
        img = None
        for f in files:
            low = f.name.lower()
            if not low.endswith(".appimage"):
                continue
            if arch_suffix == "arm64" and "arm64" in low:
                img = f
                break
            if arch_suffix == "x64" and "arm64" not in low:
                img = f
                break
        if img is None:
            print(f"WARN: no linux {arch_suffix} AppImage")
            continue
        write_feed_yml(linux_dir / yml_name, version=args.version,
                       entries=[(f"{asset_base}/{img.name}", img)])
        print(f"linux feed {yml_name} -> {img.name}")

    base_file = out / "feed-base.txt"
    if base_file.exists():
        base = base_file.read_text().strip()
        for p in feed_root.rglob("*"):
            if p.is_file():
                p.write_text(p.read_text().replace(FEED_PLACEHOLDER, base), encoding="utf-8")

    lines = []
    for p in sorted(out.iterdir()):
        if p.is_file() and p.name not in ("SHA256SUMS.txt", "feed-base.txt"):
            lines.append(f"{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.name}")
    (out / "SHA256SUMS.txt").write_text("\n".join(lines) + "\n", encoding="utf-8")

    print("feed tree:")
    for p in sorted(feed_root.rglob("*")):
        if p.is_file():
            print("  ", p.relative_to(feed_root), p.stat().st_size)


if __name__ == "__main__":
    main()
