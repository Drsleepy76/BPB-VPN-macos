#!/usr/bin/env python3
"""Stages and packages the portable Windows release archive."""

import argparse
import os
import shutil
import sys
import zipfile
from pathlib import Path

from buildutil import run

ROOT = Path(__file__).resolve().parent.parent

CORE_FILES = ("bpb-core.exe", "wintun.dll", "wintun-LICENSE.txt")
ASSET_FILES = ("geoip.dat", "geosite.dat", "psiphon_config.json")
REQUIRED_RELEASE_ENTRIES = (
    "bpb.exe",
    "bpb-core.exe",
    "wintun.dll",
    "wintun-LICENSE.txt",
    "geoip.dat",
    "geosite.dat",
    "psiphon_config.json",
    "bpb-psiphon.exe",
    "tor-expert",
    "data",
    "flutter_windows.dll",
)


def stage(arch: str) -> Path:
    release = ROOT / "build/windows" / arch / "runner/Release"
    dependencies = ROOT / "build/windows" / arch / "dependencies"
    core = ROOT / "dist/core" / f"windows-{arch}"
    psiphon = ROOT / "dist/psiphon" / f"windows-{arch}/bpb-psiphon.exe"
    assets = ROOT / "android/app/src/main/assets"
    tor_source = dependencies / "tor-expert"

    if not release.is_dir():
        sys.exit(f"Flutter Windows release runner is missing: {release}")
    for name in CORE_FILES:
        if not (core / name).is_file():
            sys.exit(
                f"Missing core file: {core / name}. "
                f"Run: python scripts/build_core.py windows-{arch}"
            )
    if not psiphon.is_file():
        sys.exit(
            f"Missing Psiphon: {psiphon}. "
            f"Run: python scripts/build_psiphon.py windows-{arch}"
        )
    for name in ASSET_FILES:
        if not (assets / name).is_file():
            sys.exit(f"Missing required asset: {assets / name}")
    if not tor_source.is_dir():
        sys.exit(
            "Missing Windows dependency: tor-expert. "
            f"Run: python scripts/fetch_tor.py windows --arch {arch}"
        )

    for name in CORE_FILES:
        shutil.copy2(core / name, release / name)
    shutil.copy2(psiphon, release / psiphon.name)
    for name in ASSET_FILES:
        shutil.copy2(assets / name, release / name)
    shutil.copytree(tor_source, release / "tor-expert", dirs_exist_ok=True)
    return release


def package(arch: str, version: str, release: Path) -> Path:
    for name in REQUIRED_RELEASE_ENTRIES:
        if not (release / name).exists():
            sys.exit(f"Windows release is missing required file: {name}")

    shutil.copy2(ROOT / "LICENSE", release / "LICENSE")
    shutil.copy2(ROOT / "assets/licenses/third_party.txt", release / "THIRD_PARTY_LICENSES.txt")

    dist = ROOT / "dist"
    dist.mkdir(parents=True, exist_ok=True)
    archive = dist / f"bpb-{version}-windows-{arch}.zip"

    with zipfile.ZipFile(archive, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for path in sorted(release.rglob("*")):
            if path.is_file():
                zf.write(path, path.relative_to(release))

    print(f"Created {archive}")
    return archive


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=("x64", "arm64"), required=True)
    parser.add_argument("--version", default=os.getenv("VERSION"))
    parser.add_argument(
        "--stage-only",
        action="store_true",
        help="Skip the Flutter build and the zip: only stage files into runner/Release",
    )
    args = parser.parse_args()

    if not args.stage_only:
        # flutter is flutter.bat on Windows, which only a resolved path can launch without a shell
        flutter = shutil.which("flutter") or sys.exit("flutter is not on PATH")
        run([flutter, "build", "windows", "--release", "--no-pub"], ROOT)

    release = stage(args.arch)
    if not args.stage_only:
        if not args.version:
            sys.exit("--version (or VERSION env var) is required when packaging")
        package(args.arch, args.version, release)


if __name__ == "__main__":
    main()
