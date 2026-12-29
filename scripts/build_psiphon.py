#!/usr/bin/env python3
"""Builds the Psiphon exit binary (psiphon/) for one target:

    python3 scripts/build_psiphon.py android-arm64-v8a
    python3 scripts/build_psiphon.py android-armeabi-v7a
    python3 scripts/build_psiphon.py android-x86_64
    python3 scripts/build_psiphon.py android          (all three ABIs)
    python3 scripts/build_psiphon.py windows-x64
    python3 scripts/build_psiphon.py windows-arm64
    python3 scripts/build_psiphon.py macos-arm64
    python3 scripts/build_psiphon.py macos-x64

Output goes to dist/psiphon/ (or the directory given with --out):

    android-<abi>  <abi>/libpsiphon.so, named so Android installs it next to the app's native
                   libraries, where it may be executed
    windows-<arch> windows-<arch>/bpb-psiphon.exe
    macos-<arch>   macos-<arch>/bpb-psiphon

For a local Android build use --out android/app/src/main/jniLibs.

Android needs the Android SDK (ANDROID_HOME or ANDROID_SDK_ROOT) and an NDK (ANDROID_NDK_HOME,
else the newest in the SDK). Psiphon's TLS fork needs Go 1.26 (the toolchain line in
psiphon/go.mod), which `go` downloads itself.
"""

import argparse
import os
from pathlib import Path

from buildutil import ROOT, android_env, run

PSIPHON = ROOT / "psiphon"
DEFAULT_OUT = ROOT / "dist" / "psiphon"

# Psiphon's TLS fork only works with the Go version it targets; go.mod's toolchain line alone
# doesn't downgrade a newer local Go, so force it. Keep in step with psiphon/go.mod.
GO_TOOLCHAIN = "go1.26.10"
ANDROID_API = 24
# abi: (GOARCH, clang target, GOARM)
ANDROID_ABIS = {
    "arm64-v8a": ("arm64", "aarch64-linux-android", ""),
    "armeabi-v7a": ("arm", "armv7a-linux-androideabi", "7"),
    "x86_64": ("amd64", "x86_64-linux-android", ""),
}
GO_ARCH = {"x64": "amd64", "arm64": "arm64"}
TARGETS = (
    ["android"]
    + [f"android-{abi}" for abi in ANDROID_ABIS]
    + [f"{os_name}-{arch}" for os_name in ("windows", "macos") for arch in GO_ARCH]
)

# -checklinkname=0: a pion dependency (wlynxg/anet) links into net internals, as in Psiphon's own
# MobileLibrary/Android/make.bash.
BUILD = ["go", "build", "-trimpath", "-buildvcs=false", "-ldflags", "-s -w -buildid= -checklinkname=0"]


def build_android(abis, out_dir):
    env = android_env()
    prebuilt = Path(env["ANDROID_NDK_HOME"]) / "toolchains" / "llvm" / "prebuilt"
    host = sorted(path.name for path in prebuilt.iterdir())[0]
    bin_dir = prebuilt / host / "bin"
    extension = ".cmd" if host.startswith("windows") else ""

    produced = []
    for abi in abis:
        goarch, clang_target, goarm = ANDROID_ABIS[abi]
        target_env = dict(
            env,
            CGO_ENABLED="1",
            GOOS="android",
            GOARCH=goarch,
            GOTOOLCHAIN=GO_TOOLCHAIN,
            CC=str(bin_dir / f"{clang_target}{ANDROID_API}-clang{extension}"),
        )
        if goarm:
            target_env["GOARM"] = goarm
        output = out_dir / abi / "libpsiphon.so"
        output.parent.mkdir(parents=True, exist_ok=True)
        run(BUILD + ["-o", str(output), "."], PSIPHON, target_env)
        produced.append(output)
    return produced


def build_desktop(os_name, arch, out_dir):
    """Builds bpb-psiphon for a desktop OS ("windows" or "macos")."""
    name = "bpb-psiphon.exe" if os_name == "windows" else "bpb-psiphon"
    output = out_dir / f"{os_name}-{arch}" / name
    output.parent.mkdir(parents=True, exist_ok=True)
    goos = "windows" if os_name == "windows" else "darwin"
    env = dict(os.environ, CGO_ENABLED="0", GOOS=goos, GOARCH=GO_ARCH[arch], GOTOOLCHAIN=GO_TOOLCHAIN)
    run(BUILD + ["-o", str(output), "."], PSIPHON, env)
    if os_name == "macos":
        output.chmod(0o755)
    return [output]


def main():
    parser = argparse.ArgumentParser(description="Builds the Psiphon exit binary.")
    parser.add_argument("target", choices=TARGETS)
    parser.add_argument("--out", type=Path, default=DEFAULT_OUT,
                        help="output directory (default dist/psiphon)")
    args = parser.parse_args()
    out_dir = args.out.resolve()

    if args.target == "android":
        produced = build_android(list(ANDROID_ABIS), out_dir)
    elif args.target.startswith("android-"):
        produced = build_android([args.target.removeprefix("android-")], out_dir)
    else:
        os_name, arch = args.target.rsplit("-", 1)
        produced = build_desktop(os_name, arch, out_dir)
    run(["go", "version"], PSIPHON, dict(os.environ, GOTOOLCHAIN=GO_TOOLCHAIN))
    for path in produced:
        print(f"{path} ({path.stat().st_size:,} bytes)")


if __name__ == "__main__":
    main()
