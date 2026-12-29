#!/usr/bin/env python3
"""Builds the BPB core (core/) for one target:

    python3 scripts/build_core.py android
    python3 scripts/build_core.py windows-x64
    python3 scripts/build_core.py windows-arm64
    python3 scripts/build_core.py macos-arm64
    python3 scripts/build_core.py macos-x64

Output goes to dist/core/ (or the directory given with --out):

    android        core.aar
    windows-<arch> windows-<arch>/bpb-core.exe, wintun.dll, wintun-LICENSE.txt
    macos-<arch>   macos-<arch>/bpb-core

For a local Android build use --out android/app/libs.

Android needs Go (the version in core/go.mod), the Android SDK (ANDROID_HOME or
ANDROID_SDK_ROOT), an NDK (ANDROID_NDK_HOME, else the newest in the SDK) and a JDK (JAVA_HOME,
or javac on PATH); gomobile is installed at the version pinned in core/go.mod. Windows and macOS need Go: the
executable is pure Go (CGO disabled), so either architecture builds on any OS. Windows also
needs network access for Wintun, which it loads at run time and which is downloaded and
checked against a pinned SHA-256. macOS has no Wintun equivalent to bundle: TUN mode there
uses the system's utun devices (see PORTING_MACOS.md).
"""

import argparse
import hashlib
import os
import sys
import urllib.request
import zipfile
from pathlib import Path

from buildutil import ROOT, android_env, exe, run

CORE = ROOT / "core"
DEFAULT_OUT = ROOT / "dist" / "core"
GO_ARCH = {"x64": "amd64", "arm64": "arm64"}
TARGETS = ["android"] + [f"{os_name}-{arch}" for os_name in ("windows", "macos") for arch in GO_ARCH]

WINTUN_VERSION = "0.14.1"
WINTUN_URL = f"https://www.wintun.net/builds/wintun-{WINTUN_VERSION}.zip"
WINTUN_SHA256 = "07c256185d6ee3652e09fa55c0b673e2624b565e02c4b9091c79ca7d2f24ef51"


def build_android(out_dir):
    env = android_env()

    # gomobile and gobind at go.mod's version, in a local bin directory; gomobile also runs javac.
    gobin = CORE / ".bin"
    env["GOBIN"] = str(gobin)
    path = [str(gobin)]
    if env.get("JAVA_HOME"):
        path.append(str(Path(env["JAVA_HOME"]) / "bin"))
    env["PATH"] = os.pathsep.join(path + [env.get("PATH", "")])
    gomobile = str(gobin / exe("gomobile"))

    aar = out_dir / "core.aar"
    run(["go", "install", "golang.org/x/mobile/cmd/gomobile", "golang.org/x/mobile/cmd/gobind"], CORE, env)
    run([gomobile, "init"], CORE, env)
    out_dir.mkdir(parents=True, exist_ok=True)
    # The core's own package is bound directly: Java gets api.Core (made with Core()), whose
    # invoke(String) is the whole interface. Its methods with Go-only types (Serve) are skipped.
    # -checklinkname=0: a dependency (wlynxg/anet) links into net internals, as in Psiphon's build.
    run(
        [
            gomobile, "bind", "-target=android", "-androidapi", "24", "-trimpath",
            "-ldflags", "-s -w -buildid= -checklinkname=0",
            "-o", str(aar), "./api",
        ],
        CORE,
        env,
    )
    (out_dir / "core-sources.jar").unlink(missing_ok=True)
    return [aar]


def fetch_wintun(arch, out_dir):
    """Puts wintun.dll for arch and Wintun's license in out_dir, from the pinned release."""
    archive = ROOT / "build" / f"wintun-{WINTUN_VERSION}.zip"
    if not archive.is_file():
        archive.parent.mkdir(parents=True, exist_ok=True)
        print(f"Downloading {WINTUN_URL}", flush=True)
        request = urllib.request.Request(WINTUN_URL, headers={"User-Agent": "bpb-build"})
        partial = archive.with_suffix(".part")
        with urllib.request.urlopen(request, timeout=60) as response:
            partial.write_bytes(response.read())
        partial.replace(archive)
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    if digest != WINTUN_SHA256:
        archive.unlink()
        sys.exit(f"Wintun archive checksum mismatch ({digest}); deleted {archive}.")
    files = [
        (f"wintun/bin/{GO_ARCH[arch]}/wintun.dll", "wintun.dll"),
        ("wintun/LICENSE.txt", "wintun-LICENSE.txt"),
    ]
    produced = []
    with zipfile.ZipFile(archive) as bundle:
        names = set(bundle.namelist())
        for source, name in files:
            if source not in names:
                sys.exit(f"Missing Wintun archive entry: {source}")
            target = out_dir / name
            target.write_bytes(bundle.read(source))
            produced.append(target)
    return produced


def build_desktop(os_name, arch, out_dir):
    """Builds bpb-core for a desktop OS ("windows" or "macos")."""
    package = out_dir / f"{os_name}-{arch}"
    package.mkdir(parents=True, exist_ok=True)
    core = package / ("bpb-core.exe" if os_name == "windows" else "bpb-core")
    goos = "windows" if os_name == "windows" else "darwin"
    env = dict(os.environ, CGO_ENABLED="0", GOOS=goos, GOARCH=GO_ARCH[arch])
    run(["go", "build", "-trimpath", "-ldflags", "-s -w -buildid=", "-o", str(core), "./cmd/bpb-core"], CORE, env)
    if os_name == "windows":
        return [core] + fetch_wintun(arch, package)
    core.chmod(0o755)
    return [core]


def main():
    parser = argparse.ArgumentParser(description="Builds the BPB core.")
    parser.add_argument("target", choices=TARGETS)
    parser.add_argument("--out", type=Path, default=DEFAULT_OUT,
                        help="output directory (default dist/core)")
    args = parser.parse_args()
    out_dir = args.out.resolve()

    if args.target == "android":
        produced = build_android(out_dir)
    else:
        os_name, arch = args.target.rsplit("-", 1)
        produced = build_desktop(os_name, arch, out_dir)
    run(["go", "version"], CORE)
    for path in produced:
        print(f"{path} ({path.stat().st_size:,} bytes)")


if __name__ == "__main__":
    main()
