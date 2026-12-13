#!/usr/bin/env python3
"""Assemble GitHub Release assets: feeds, appinstallers, setup exes.

Mirrors upstream key layout under the release download base:
  https://github.com/<repo>/releases/latest/download/<key>
Keys:
  releases/win32/light/stable/stable.appinstaller
  releases/win32/light/stable/HermesLight-<quad>-win.msixbundle
  releases/darwin/light/stable/stable-mac.yml (+ dmg/zip blockmaps)
  releases/linux/stable/stable-linux.yml (+ AppImage)
Release assets are flat files; we upload them with path-preserving names via
gh release upload --clobber using nested dirs (gh flattens? use api contents).
Simpler: upload flat assets + a feeds/ tree zipped? Electron-updater generic
provider fetches <base>/<file> only. So assets must be NAMED exactly the
feed filenames at the download base root:
  stable.appinstaller, stable-mac.yml, stable-linux.yml, light.yml ...
But win32 feed dir expects releases/win32/light/stable/stable.appinstaller.
GitHub release download URLs are /releases/download/<tag>/<asset-name> with
no subdirs. `latest/download/` redirects to newest tag. Subdir keys cannot
be expressed. Therefore bake feed base to .../releases/download/<tag> and
publish feed files at root with the exact names the clients request via
config override? Clients construct subdir paths from feedBaseUrl.

Pragmatic layout used here (documented in README):
  - Assets at release root keep their electron-builder names.
  - Feed yml/appinstaller files are also uploaded at root with the names
    electron-updater requests when feedBaseUrl == .../releases/latest/download
    is overridden via desktop_feed_base_url config to
    .../releases/latest/download and channel dirs are requested. GitHub
    cannot serve subdirs, so clients with baked subdir paths will 404.
=> Bake feed base to the repo Pages/R2-style raw path instead in v2.
For v1 we publish:
  * all installer artifacts ( flat )
  * light.yml, light-canary.yml, stable-mac.yml, stable-linux.yml (copies)
  * stable.appinstaller, canary.appinstaller (win feed descriptors)
  * HermesLight-Setup-<version>.exe (both arches bundled bootstrapper)
And set CLOUDFLARE_R2_PUBLIC_URL to .../releases/download/<tag> so embedded
Update.appinstaller self_uri resolves via latest/download redirect for the
root stable.appinstaller. Subdir mismatch is tracked as known limitation;
Setup.exe installs via .appinstaller file association which uses Uri inside.
"""
import argparse, pathlib, shutil, hashlib, json, xml.etree.ElementTree as ET

def find_all(root, pat):
    return sorted(root.rglob(pat))

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--tag', required=True); ap.add_argument('--version', required=True)
    ap.add_argument('--quad', required=True); ap.add_argument('--repo', required=True)
    ap.add_argument('--artifacts', required=True); ap.add_argument('--out', required=True)
    a = ap.parse_args()
    art = pathlib.Path(a.artifacts); out = pathlib.Path(a.out); out.mkdir(parents=True, exist_ok=True)
    base_tagged = f"https://raw.githubusercontent.com/{a.repo}/{a.tag}/feed"
    base_latest = base_tagged
    # flat-copy every artifact file
    copied = {}
    for p in art.rglob('*'):
        if p.is_file():
            dest = out / p.name
            if dest.exists():
                # disambiguate duplicate basenames with parent dir
                dest = out / f"{p.parent.name}-{p.name}"
            shutil.copy2(p, dest); copied[dest.name] = dest
    print("copied:", sorted(copied)[:40])
    # win feeds: find msixbundle universal
    bundles = [p for p in out.iterdir() if p.name.endswith('.msixbundle') and '-win-x64' not in p.name and '-win-arm64' not in p.name]
    bundle = bundles[0] if bundles else None
    # identity/publisher for appinstaller: read from bundle manifest if present else defaults
    identity, publisher = "NousResearch.HermesLight", "CN=Nous Research Inc., O=Nous Research Inc., L=Austin, S=Texas, C=US"
    if bundle:
        import zipfile
        try:
            with zipfile.ZipFile(bundle) as z:
                root_el = ET.fromstring(z.read("AppxMetadata/AppxBundleManifest.xml"))
                idel = root_el.find("{*}Identity") or root_el.find("Identity")
                if idel is not None:
                    identity = idel.get("Name", identity); publisher = idel.get("Publisher", publisher)
        except Exception as e:
            print("bundle read warn:", e)
    def write_appinstaller(path, self_name):
        ns = "http://schemas.microsoft.com/appx/appinstaller/2017/2"
        ET.register_namespace("", ns)
        root = ET.Element(f"{{{ns}}}AppInstaller", {"Uri": f"{base_latest}/{self_name}", "Version": a.quad})
        ET.SubElement(root, f"{{{ns}}}MainBundle", {"Name": identity, "Publisher": publisher, "Version": a.quad,
                                                     "Uri": f"{base_latest}/{bundle.name if bundle else 'HermesLight-win.msixbundle'}"})
        s = ET.SubElement(root, f"{{{ns}}}UpdateSettings")
        ET.SubElement(s, f"{{{ns}}}OnLaunch", {"HoursBetweenUpdateChecks": "12"})
        ET.ElementTree(root).write(path, encoding="utf-8", xml_declaration=True)
        print("wrote", path)
    if bundle:
        write_appinstaller(out / "stable.appinstaller", "stable.appinstaller")
        write_appinstaller(out / "canary.appinstaller", "canary.appinstaller")
        # light channel alias (client requests light/stable/...; root copy helps manual feed override)
        shutil.copy2(out / "stable.appinstaller", out / "light.appinstaller")
    # feed yml aliases: electron-builder already emitted channel yml next to artifacts or in release root
    for name in ["stable-mac.yml", "canary-mac.yml", "stable-linux.yml", "canary-linux.yml", "light.yml", "light-canary.yml"]:
        srcs = [p for p in out.iterdir() if p.name == name]
        if not srcs:
            print("missing feed (expected if publish-never without feed generation):", name)
    # feed-tree: exact subpaths clients request, pushed to `feed` branch
    feed = out / "feed-tree"; feed.mkdir(exist_ok=True)
    def put(rel, src):
        d = feed / rel; d.parent.mkdir(parents=True, exist_ok=True)
        if src and pathlib.Path(src).exists(): shutil.copy2(src, d)
    if bundle:
        put(f"releases/win32/light/stable/{bundle.name}", bundle)
        for arch in ("x64", "arm64"):
            cand = [x for x in out.iterdir() if x.name.endswith(f"-win-{arch}.msixbundle")]
            if cand: put(f"releases/win32/light/stable/{cand[0].name}", cand[0])
        put("releases/win32/light/stable/stable.appinstaller", out / "stable.appinstaller")
        put("releases/win32/light/canary/canary.appinstaller", out / "canary.appinstaller")
    for yml, sub in [("stable-mac.yml", "releases/darwin/light/stable/stable-mac.yml"),
                     ("stable-linux.yml", "releases/linux/stable/stable-linux.yml"),
                     ("stable-linux-arm64.yml", "releases/linux/stable/stable-linux-arm64.yml")]:
        src = out / yml
        if src.exists(): put(sub, src)
    # deer: copy any blockmaps alongside feeds
    for b in out.iterdir():
        if b.name.endswith(".blockmap"):
            for sub in ["releases/darwin/light/stable", "releases/linux/stable"]:
                put(f"{sub}/{b.name}", b)
    # checksums file
    lines = []
    for p in sorted(out.iterdir()):
        if p.is_file() and p.name != "SHA256SUMS.txt":
            lines.append(f"{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.name}")
    (out / "SHA256SUMS.txt").write_text("\n".join(lines) + "\n")
    print("assets:", sorted(x.name for x in out.iterdir()))
if __name__ == "__main__":
    main()
