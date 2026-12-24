#!/usr/bin/env python3
"""Stage the pinned PortableGit payload for upstream Light Windows builds.

Upstream's before-build hook (apps/desktop/scripts/before-build.mjs, assertLightGit)
requires apps/desktop/build/portable-git.sfx to match the SHA-256 pinned in
pm/lock.json for the target. The upstream bundle pipeline does this; our CI
runs electron-builder directly, so stage it here.
"""
import argparse
import hashlib
import json
import pathlib
import sys
import urllib.request


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--source", required=True, help="upstream checkout root")
    ap.add_argument("--target", required=True, choices=("win32-x64", "win32-arm64"))
    args = ap.parse_args()

    source = pathlib.Path(args.source)
    lock = json.loads((source / "pm/lock.json").read_text(encoding="utf-8"))
    artifact = lock["packages"]["git"]["artifacts"][args.target]
    url, sha = artifact["url"], artifact["sha256"]

    dest = source / "apps/desktop/build/portable-git.sfx"
    dest.parent.mkdir(parents=True, exist_ok=True)

    print(f"downloading {url}")
    digest = hashlib.sha256()
    with urllib.request.urlopen(url) as resp, dest.open("wb") as out:
        while True:
            chunk = resp.read(1 << 20)
            if not chunk:
                break
            digest.update(chunk)
            out.write(chunk)

    if digest.hexdigest() != sha:
        dest.unlink(missing_ok=True)
        print(f"sha256 mismatch for {dest}: got {digest.hexdigest()}, want {sha}", file=sys.stderr)
        return 1

    print(f"staged {dest} ({dest.stat().st_size} bytes, sha256 ok)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
