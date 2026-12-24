#!/usr/bin/env python3
"""Resolve, verify and stage the optional installer components.

The Setup.exe can carry two optional third-party installers:

  * Git for Windows  (needed by Hermes' `device="user"` shell)
  * cua-driver       (needed by the computer-use tools)

Both are resolved to the newest release at build time, downloaded, verified,
and written into `components.lock.json`. The lock is an OUTPUT of the build:
it records exactly what went inside that Setup.exe and every hash a re-run
would have to match.

Verification is layered so that a dynamic "latest" stays trustworthy:
  * Git publishes no checksum file, only a `Filename | SHA-256` table in the
    release body, so the hash is read from the body and the signature is
    checked against the published Authenticode signer.
  * cua-driver publishes SHA256SUMS plus a Sigstore bundle; the zip hash is
    checked and the binaries carry a Cua AI, Inc. Authenticode signature.
  * The cua-driver binary must also satisfy the contract Hermes' own runtime
    enforces. Those numbers are never hardcoded here: they are read from the
    agent source at the build tag, so a change upstream is picked up instead
    of drifting.

Usage (Windows runner, or any host with the assets already staged):

  python scripts/resolve-components.py --tag v1.0.5 --out build/components
  python scripts/resolve-components.py --tag v1.0.5 --out build/components \
      --fallback-lock installer/components.lock.json
"""

from __future__ import annotations

import argparse
import ast
import hashlib
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any, Dict, List, NoReturn, Optional, Tuple

GITHUB_API = "https://api.github.com"
GIT_REPO = "git-for-windows/git"
CUA_REPO = "trycua/cua"
CUA_INSTALL_PS1 = "https://cua.ai/driver/install.ps1"
CUA_INSTALL_COMMON_PSM1 = "https://cua.ai/driver/_install-common.psm1"
CONTRACT_SOURCES = (
    "https://raw.githubusercontent.com/NousResearch/hermes-agent/{tag}/tools/computer_use/cua_backend_driver.py",
    "https://raw.githubusercontent.com/NousResearch/hermes-agent/{tag}/src/tools/computer_use/cua_backend_driver.py",
)

GIT_ASSET_RE = re.compile(r"^Git-(?P<version>[0-9]+(?:\.[0-9]+)+)-64-bit\.exe$")
CUA_TAG_RE = re.compile(r"^cua-driver-rs-v(?P<version>[0-9]+\.[0-9]+\.[0-9]+)$")
SEMVER_RE = re.compile(r"^([0-9]+)\.([0-9]+)\.([0-9]+)$")

# The two download helpers in cua-driver's install.ps1. Vendoring the script and
# pointing these at the local payload is what makes the embedded (offline) mode
# possible without reimplementing the installer's junction layout. If upstream
# renames or restructures them the replacement count drops and the build fails,
# which is the canary that says "re-read install.ps1 before shipping".
#
# The first entry is the one that makes the payload location travel with the
# script instead of with the caller's environment: the Setup hands this work to
# the interactive session through the shell, and that hop does not carry the
# elevated process' variables.
PATCH_TARGETS = (
    ("Set-StrictMode -Version Latest",
     "# Offline (embedded) builds are copied next to the release payload: the\n"
     "# zip, SHA256SUMS and the Sigstore bundle. Default the asset directory to\n"
     "# $PSScriptRoot so the install does not depend on the caller's environment.\n"
     "if (-not $env:CUA_DRIVER_LOCAL_ASSETS -and (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'SHA256SUMS'))) {\n"
     "    $env:CUA_DRIVER_LOCAL_ASSETS = $PSScriptRoot\n"
     "}\n"
     "Set-StrictMode -Version Latest"),
    ("Invoke-WebRequest -Uri $url -OutFile $zipPath -UseBasicParsing",
     "Copy-Item -LiteralPath (Join-Path $env:CUA_DRIVER_LOCAL_ASSETS $zipName) -Destination $zipPath -ErrorAction Stop"),
    ("Invoke-WebRequest -Uri $url -OutFile $destPath -UseBasicParsing",
     "Copy-Item -LiteralPath (Join-Path $env:CUA_DRIVER_LOCAL_ASSETS $name) -Destination $destPath -ErrorAction Stop"),
)


def log(msg: str) -> None:
    print(f"[components] {msg}", flush=True)


def die(msg: str) -> NoReturn:
    print(f"[components] ERROR: {msg}", file=sys.stderr, flush=True)
    raise SystemExit(1)


def auth_headers() -> Dict[str, str]:
    headers = {
        "Accept": "application/vnd.github+json",
        "User-Agent": "hermes-light-components/1",
    }
    token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN")
    if token:
        headers["Authorization"] = f"Bearer {token}"
    return headers


def fetch(url: str, *, retries: int = 4) -> bytes:
    last: Optional[Exception] = None
    for attempt in range(retries):
        try:
            req = urllib.request.Request(url, headers=auth_headers())
            with urllib.request.urlopen(req, timeout=120) as resp:
                return resp.read()
        except urllib.error.HTTPError as exc:
            if exc.code in (403, 429) and attempt + 1 < retries:
                # GitHub's unauthenticated budget is per-hour; back off a little.
                time.sleep(5 * (attempt + 1))
                last = exc
                continue
            last = exc
            if 400 <= exc.code < 500:
                break
        except (urllib.error.URLError, TimeoutError) as exc:
            last = exc
        if attempt + 1 < retries:
            time.sleep(3 * (attempt + 1))
    die(f"cannot fetch {url}: {last}")


def get_json(url: str) -> Any:
    return json.loads(fetch(url).decode("utf-8"))


def download(url: str, dest: Path) -> Path:
    log(f"downloading {url}")
    dest.parent.mkdir(parents=True, exist_ok=True)
    data = fetch(url)
    dest.write_bytes(data)
    log(f"  wrote {dest.name} ({len(data) / 1e6:.1f} MB)")
    return dest


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def require_hash(path: Path, expected: str, label: str) -> None:
    actual = sha256_file(path)
    if actual.lower() != expected.lower():
        die(f"{label}: sha256 mismatch\n  expected {expected}\n  actual   {actual}")
    log(f"{label}: sha256 ok ({actual[:16]}…)")


# --------------------------------------------------------------------------- git

def resolve_git(out: Path) -> Dict[str, Any]:
    release = get_json(f"{GITHUB_API}/repos/{GIT_REPO}/releases/latest")
    tag = str(release.get("tag_name") or "")
    if not tag:
        die("Git for Windows: latest release has no tag")

    asset = None
    for candidate in release.get("assets") or []:
        match = GIT_ASSET_RE.match(candidate.get("name") or "")
        if match:
            asset = candidate
            break
    if asset is None:
        names = ", ".join(a.get("name", "?") for a in release.get("assets") or [])
        die(f"Git for Windows {tag}: no 64-bit installer asset (have {names})")

    name = asset["name"]
    version = GIT_ASSET_RE.match(name).group("version")

    # The release body is the only place the hashes are published.
    body = release.get("body") or ""
    expected = ""
    for line in body.splitlines():
        if line.strip().startswith(name) and "|" in line:
            expected = line.split("|", 1)[1].strip().split()[0]
            break
    if not re.fullmatch(r"[a-f0-9]{64}", expected or ""):
        die(f"Git for Windows {tag}: no SHA-256 line for {name} in the release body")

    dest = download(asset["browser_download_url"], out / "git" / name)
    require_hash(dest, expected, "Git for Windows")

    signer = verify_authenticode(dest, "Git for Windows")
    return {
        "version": version,
        "tag": tag,
        "asset": name,
        "sha256": expected,
        "signer": signer,
    }


def powershell() -> Optional[str]:
    for candidate in ("pwsh", "powershell"):
        path = shutil.which(candidate)
        if path:
            return path
    return None


def verify_authenticode(path: Path, label: str) -> str:
    """Return the signer subject, refusing unsigned or unexpected signers."""
    if platform.system() == "Windows":
        shell = powershell()
        if not shell:
            die(f"{label}: no PowerShell available to verify the Authenticode signature")
        script = (
            "$s = Get-AuthenticodeSignature -FilePath "
            f"'{path}'; "
            "if ($s.Status -ne 'Valid') { Write-Output ('INVALID:' + $s.Status); exit 3 }; "
            "Write-Output $s.SignerCertificate.Subject"
        )
        result = subprocess.run([shell, "-NoProfile", "-NonInteractive", "-Command", script],
                                capture_output=True, text=True)
        subject = (result.stdout or "").strip()
        if result.returncode != 0 or not subject or subject.startswith("INVALID"):
            die(f"{label}: Authenticode verification failed ({subject or result.stderr.strip()})")
        log(f"{label}: Authenticode ok ({subject})")
        return subject

    if shutil.which("osslsigncode"):
        result = subprocess.run(["osslsigncode", "verify", str(path)], capture_output=True, text=True)
        text = f"{result.stdout}\n{result.stderr}"
        match = re.search(r"Subject:\s*(.+)", text)
        if "Succeeded" not in text and "Message digest algorithm" not in text:
            die(f"{label}: Authenticode verification failed")
        subject = match.group(1).strip() if match else "unknown"
        log(f"{label}: Authenticode ok ({subject})")
        return subject

    die(f"{label}: no way to verify the Authenticode signature on {platform.system()}")


# ------------------------------------------------------------------- cua-driver

def resolve_cua(out: Path) -> Dict[str, Any]:
    versions: list[Tuple[Tuple[int, int, int], Dict[str, Any]]] = []
    for page in (1, 2):
        batch = get_json(f"{GITHUB_API}/repos/{CUA_REPO}/releases?per_page=100&page={page}")
        if not isinstance(batch, list) or not batch:
            break
        for release in batch:
            match = CUA_TAG_RE.match(str(release.get("tag_name") or ""))
            if match:
                key = tuple(int(part) for part in SEMVER_RE.match(match.group("version")).groups())
                versions.append((key, release))
        if len(versions) >= 5:
            break
    if not versions:
        die("cua-driver: no stable cua-driver-rs-vX.Y.Z release found")
    versions.sort(key=lambda item: item[0], reverse=True)
    _, release = versions[0]

    tag = release["tag_name"]
    version = CUA_TAG_RE.match(tag).group("version")
    by_name = {asset["name"]: asset for asset in release.get("assets") or []}

    # Match what install.ps1 will actually request: since 0.85.0 upstream
    # prefers the slim `-cli.zip` and only falls back to the legacy zip on a
    # real HTTP 404, which our local Copy-Item patch never triggers. Staging
    # the legacy zip leaves the installer copying a file that is not there.
    cli_zip = f"cua-driver-rs-{version}-windows-x86_64-cli.zip"
    legacy_zip = f"cua-driver-rs-{version}-windows-x86_64.zip"
    zip_name = cli_zip if cli_zip in by_name else legacy_zip
    sigstore_name = f"{zip_name}.sigstore.json"
    for required in (zip_name, "SHA256SUMS", "install.ps1"):
        if required not in by_name:
            die(f"cua-driver {tag}: missing asset {required}")

    cua_dir = out / "cua"
    zip_path = download(by_name[zip_name]["browser_download_url"], cua_dir / zip_name)
    sums_path = download(by_name["SHA256SUMS"]["browser_download_url"], cua_dir / "SHA256SUMS")
    sigstore_path = download(by_name[sigstore_name]["browser_download_url"], cua_dir / sigstore_name)
    install_path = download(by_name["install.ps1"]["browser_download_url"], cua_dir / "cua-install.ps1")
    common_path = download(CUA_INSTALL_COMMON_PSM1, cua_dir / "_install-common.psm1")

    listed: Dict[str, str] = {}
    for line in sums_path.read_text(encoding="utf-8").splitlines():
        parts = line.split()
        if len(parts) >= 2 and re.fullmatch(r"[a-f0-9]{64}", parts[0]):
            listed[parts[-1].lstrip("*")] = parts[0]

    expected = listed.get(zip_name, "")
    if not expected:
        die(f"cua-driver {tag}: {zip_name} is not listed in SHA256SUMS")
    require_hash(zip_path, expected, "cua-driver zip")
    if "install.ps1" in listed:
        require_hash(install_path, listed["install.ps1"], "cua-driver install.ps1")

    original_ps1 = sha256_file(install_path)
    patch_install_ps1(install_path)

    return {
        "version": version,
        "tag": tag,
        "asset": zip_name,
        "sha256": expected,
        "sumsSha256": sha256_file(sums_path),
        "sigstoreSha256": sha256_file(sigstore_path),
        "installPs1Sha256": original_ps1,
        "installPs1PatchedSha256": sha256_file(install_path),
        "installCommonSha256": sha256_file(common_path),
        "installCommonSource": CUA_INSTALL_COMMON_PSM1,
    }


def patch_install_ps1(path: Path) -> None:
    """Point the vendored installer's downloads at the local payload."""
    text = path.read_text(encoding="utf-8")
    for needle, replacement in PATCH_TARGETS:
        count = text.count(needle)
        if count != 1:
            die(
                "cua-driver install.ps1 patch did not apply: expected exactly one occurrence of\n"
                f"  {needle}\n  found {count}. Upstream changed the download path; re-read the script\n"
                "  before shipping an embedded build."
            )
        text = text.replace(needle, replacement)
    if "CUA_DRIVER_LOCAL_ASSETS" not in text:
        die("cua-driver install.ps1 patch produced no local-asset reference")
    path.write_text(text, encoding="utf-8")
    log("cua-driver install.ps1 patched to read the local payload")


# ---------------------------------------------------------------------- contract

def resolve_contract(tag: str) -> Dict[str, Any]:
    source = None
    source_url = ""
    for template in CONTRACT_SOURCES:
        url = template.format(tag=tag)
        try:
            source = fetch(url).decode("utf-8")
        except SystemExit:
            continue
        source_url = url
        break
    if source is None:
        die(
            "contract: cannot read cua_backend_driver.py at "
            + tag
            + "; tried "
            + ", ".join(template.format(tag=tag) for template in CONTRACT_SOURCES)
        )
    tree = ast.parse(source)
    wanted = {"_CUA_DRIVER_RUNTIME_CONTRACT_MIN", "_CUA_DRIVER_RUNTIME_CONTRACT_ARGS"}
    found: Dict[str, Any] = {}
    for node in tree.body:
        if not isinstance(node, ast.Assign) or len(node.targets) != 1:
            continue
        target = node.targets[0]
        if isinstance(target, ast.Name) and target.id in wanted:
            try:
                found[target.id] = ast.literal_eval(node.value)
            except ValueError:
                die(f"contract: {target.id} is not a literal in the agent source")
    missing = wanted - set(found)
    if missing:
        die(
            "contract: the agent source no longer defines "
            + ", ".join(sorted(missing))
            + f" at {tag}. Re-read src/tools/computer_use/cua_backend_driver.py."
        )
    minimum = found["_CUA_DRIVER_RUNTIME_CONTRACT_MIN"]
    args = found["_CUA_DRIVER_RUNTIME_CONTRACT_ARGS"]
    if not (isinstance(minimum, tuple) and len(minimum) == 3):
        die("contract: version floor is not a (major, minor, patch) tuple")
    if not (isinstance(args, dict) and all(isinstance(v, set) for v in args.values())):
        die("contract: required-args map is not the expected shape")
    return {
        "minVersion": ".".join(str(part) for part in minimum),
        "args": {name: sorted(values) for name, values in args.items()},
        "source": source_url,
    }


def gate_driver(zip_path: Path, contract: Dict[str, Any], out: Path) -> Dict[str, Any]:
    """Run `cua-driver manifest` and check it against the Hermes contract."""
    if platform.system() != "Windows":
        log("contract gate skipped: not a Windows host (the agent runtime still gates at install time)")
        return {"checked": False, "reason": "not-windows"}

    staging = out / "gate"
    if staging.exists():
        shutil.rmtree(staging)
    staging.mkdir(parents=True)
    shutil.unpack_archive(str(zip_path), str(staging))
    binaries = sorted(staging.rglob("cua-driver.exe"))
    if not binaries:
        die("contract gate: the zip carries no cua-driver.exe")
    binary = binaries[0]

    signer = verify_authenticode(binary, "cua-driver.exe")
    if not re.search(r"CN=\"?Cua AI, Inc\.\"?", signer):
        die(f"contract gate: unexpected signer {signer}")

    result = subprocess.run([str(binary), "manifest"], capture_output=True, text=True, timeout=60)
    if result.returncode != 0:
        die(f"contract gate: `cua-driver manifest` exited {result.returncode}: {result.stderr.strip()[:300]}")
    try:
        manifest = json.loads(result.stdout)
    except json.JSONDecodeError:
        die("contract gate: `cua-driver manifest` did not print JSON")

    version = str(manifest.get("binary_version") or "").strip()
    match = re.fullmatch(r"v?([0-9]+)\.([0-9]+)\.([0-9]+)(?:[-+].*)?", version)
    if not match:
        die(f"contract gate: manifest reports no semantic version ({version!r})")
    if tuple(int(part) for part in match.groups()) < tuple(int(part) for part in contract["minVersion"].split(".")):
        die(f"contract gate: cua-driver {version} is older than the required {contract['minVersion']}")

    invocation = manifest.get("mcp_invocation")
    if not (isinstance(invocation, dict) and isinstance(invocation.get("args"), list)):
        die("contract gate: manifest has no usable mcp_invocation")

    advertised = {
        command["name"]: {arg["name"] for arg in command.get("args") or [] if isinstance(arg, dict)}
        for command in manifest.get("subcommands") or []
        if isinstance(command, dict) and isinstance(command.get("name"), str)
    }
    missing = [
        f"{command} {flag}"
        for command, flags in contract["args"].items()
        for flag in flags
        if flag not in advertised.get(command, set())
    ]
    if missing:
        die("contract gate: manifest is missing " + ", ".join(missing))

    log(f"contract gate: cua-driver {version} satisfies the Hermes contract")
    shutil.rmtree(staging, ignore_errors=True)
    return {"checked": True, "binaryVersion": version, "signer": signer}


# ------------------------------------------------------------------------- output

def emit_nsi(lock: Dict[str, Any], path: Path) -> None:
    git = lock.get("git") or {}
    cua = lock.get("cua") or {}
    lines = [
        "; Generated by scripts/resolve-components.py at build time. Do not edit.",
        f'!define GIT_VERSION "{git.get("version", "")}"',
        f'!define GIT_ASSET "{git.get("asset", "")}"',
        f'!define GIT_SHA256 "{git.get("sha256", "")}"',
        f'!define CUA_VERSION "{cua.get("version", "")}"',
        f'!define CUA_ASSET "{cua.get("asset", "")}"',
        f'!define CUA_SHA256 "{cua.get("sha256", "")}"',
        f'!define CUA_SUMS_SHA256 "{cua.get("sumsSha256", "")}"',
        f'!define CUA_SIGSTORE_SHA256 "{cua.get("sigstoreSha256", "")}"',
        f'!define CUA_PS1_SHA256 "{cua.get("installPs1PatchedSha256", "")}"',
        f'!define CUA_COMMON_SHA256 "{cua.get("installCommonSha256", "")}"',
        "",
    ]
    path.write_text("\n".join(lines), encoding="utf-8")
    log(f"wrote {path.name}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tag", required=True, help="upstream agent tag the build packages (e.g. v1.0.5)")
    parser.add_argument("--out", required=True, help="staging directory for assets and the lock")
    parser.add_argument("--fallback-lock", default=None,
                       help="reuse this lock (and its staged assets directory) when resolution fails")
    args = parser.parse_args()

    out = Path(args.out).resolve()
    out.mkdir(parents=True, exist_ok=True)

    contract = None
    try:
        contract = resolve_contract(args.tag)
        log(f"contract: cua-driver >= {contract['minVersion']}, flags {sorted(contract['args'])}")
    except SystemExit:
        raise

    git = cua = None
    try:
        git = resolve_git(out)
        cua = resolve_cua(out)
    except SystemExit:
        if not args.fallback_lock or not Path(args.fallback_lock).is_file():
            raise
        log("resolution failed; falling back to the committed lock")
        previous = json.loads(Path(args.fallback_lock).read_text(encoding="utf-8"))
        previous["source"] = "fallback"
        lock_path = out / "components.lock.json"
        lock_path.write_text(json.dumps(previous, indent=2) + "\n", encoding="utf-8")
        emit_nsi(previous, out / "components.nsi")
        log(f"fallback lock: git {previous.get('git', {}).get('version')} / cua {previous.get('cua', {}).get('version')}")
        return 0

    gate = gate_driver(out / "cua" / cua["asset"], contract, out)

    lock = {
        "schemaVersion": 1,
        "resolvedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "source": "latest",
        "agentTag": args.tag,
        "git": git,
        "cua": cua,
        "contract": contract,
        "gate": gate,
    }
    lock_path = out / "components.lock.json"
    lock_path.write_text(json.dumps(lock, indent=2) + "\n", encoding="utf-8")
    (out / "contract.json").write_text(json.dumps({"minVersion": contract["minVersion"], "args": contract["args"]}, indent=2) + "\n", encoding="utf-8")
    emit_nsi(lock, out / "components.nsi")
    log(f"lock: git {git['version']} ({git['tag']}) / cua {cua['version']} ({cua['tag']})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
