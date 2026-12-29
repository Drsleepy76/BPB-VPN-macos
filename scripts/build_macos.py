#!/usr/bin/env python3
"""Stages, ad-hoc signs and packages the macOS release app.

Run after `flutter build macos --release` (or let this script run it):

    python3 scripts/build_core.py macos-arm64
    python3 scripts/build_psiphon.py macos-arm64
    python3 scripts/fetch_tor.py macos arm64
    python3 scripts/fetch_geo.py
    python3 scripts/build_macos.py --arch arm64 --version 1.4.1

The core, Psiphon, Tor and the geo files are staged into
BPB.app/Contents/MacOS, next to the app executable, where the Dart desktop
layer looks for them (the same layout as the Windows portable folder).

Signing is ad-hoc (`codesign --sign -`): Apple Silicon refuses to run
unsigned arm64 code, but an ad-hoc signature is enough to run locally. It is
not a Developer ID signature and the app is not notarized, so Gatekeeper
quarantines a downloaded copy until the user opens it with right-click ->
Open or clears the quarantine attribute. See PORTING_MACOS.md.
"""

import argparse
import os
import shutil
import sys
from pathlib import Path

from buildutil import ROOT, run

CORE_FILES = ("bpb-core",)
ASSET_FILES = ("geoip.dat", "geosite.dat", "psiphon_config.json")
REQUIRED_ENTRIES = (
    "Contents/MacOS/BPB",
    "Contents/MacOS/bpb-core",
    "Contents/MacOS/bpb-psiphon",
    "Contents/MacOS/geoip.dat",
    "Contents/MacOS/geosite.dat",
    "Contents/MacOS/psiphon_config.json",
    "Contents/MacOS/tor-expert/tor/tor",
    "Contents/Info.plist",
)


def find_app() -> Path:
    products = ROOT / "build/macos/Build/Products/Release"
    apps = sorted(products.glob("*.app")) if products.is_dir() else []
    if len(apps) != 1:
        sys.exit(
            f"Expected one .app in {products}, found {[a.name for a in apps]}. "
            "Run: flutter build macos --release"
        )
    return apps[0]


def stage(arch: str, app: Path) -> Path:
    macos_dir = app / "Contents/MacOS"
    core = ROOT / "dist/core" / f"macos-{arch}"
    psiphon = ROOT / "dist/psiphon" / f"macos-{arch}/bpb-psiphon"
    assets = ROOT / "android/app/src/main/assets"
    tor_source = ROOT / "build/macos" / arch / "dependencies/tor-expert"

    for name in CORE_FILES:
        if not (core / name).is_file():
            sys.exit(
                f"Missing core file: {core / name}. "
                f"Run: python3 scripts/build_core.py macos-{arch}"
            )
    if not psiphon.is_file():
        sys.exit(
            f"Missing Psiphon: {psiphon}. "
            f"Run: python3 scripts/build_psiphon.py macos-{arch}"
        )
    for name in ASSET_FILES:
        if not (assets / name).is_file():
            sys.exit(
                f"Missing required asset: {assets / name}. "
                "Run: python3 scripts/fetch_geo.py"
            )
    if not tor_source.is_dir():
        sys.exit(
            "Missing macOS dependency: tor-expert. "
            f"Run: python3 scripts/fetch_tor.py macos {arch}"
        )

    for name in CORE_FILES:
        shutil.copy2(core / name, macos_dir / name)
    shutil.copy2(psiphon, macos_dir / psiphon.name)
    for name in ASSET_FILES:
        shutil.copy2(assets / name, macos_dir / name)
    shutil.copytree(tor_source, macos_dir / "tor-expert", dirs_exist_ok=True)
    shutil.copy2(ROOT / "LICENSE", app / "Contents/Resources/LICENSE")
    shutil.copy2(
        ROOT / "assets/licenses/third_party.txt",
        app / "Contents/Resources/THIRD_PARTY_LICENSES.txt",
    )
    for name in ("bpb-core", "bpb-psiphon"):
        (macos_dir / name).chmod(0o755)
    return app


def sign(app: Path) -> None:
    """Ad-hoc signs the nested binaries, then the bundle.

    Signing inside-out matters: `codesign --deep` alone does not reliably
    sign loose executables in Contents/MacOS, and arm64 macOS kills unsigned
    or invalidly signed code on launch.
    """
    if sys.platform != "darwin":
        print("Not on macOS: skipping codesign (the .app must be signed on a Mac).")
        return
    macos_dir = app / "Contents/MacOS"
    nested = [macos_dir / "bpb-core", macos_dir / "bpb-psiphon"]
    nested += sorted((macos_dir / "tor-expert").rglob("*"))
    for path in nested:
        if path.is_file() and os.access(path, os.X_OK):
            run(["codesign", "--force", "--sign", "-", str(path)], ROOT)
    run(["codesign", "--force", "--deep", "--sign", "-", str(app)], ROOT)
    run(["codesign", "--verify", "--deep", "--strict", str(app)], ROOT)


def package(arch: str, version: str, app: Path) -> list[Path]:
    for rel in REQUIRED_ENTRIES:
        if not (app / rel).exists():
            sys.exit(f"macOS release is missing required file: {rel}")

    dist = ROOT / "dist"
    dist.mkdir(parents=True, exist_ok=True)
    produced = []

    # ditto keeps the bundle's symlinks, permissions and signature intact;
    # a plain zip of a .app often does not.
    archive = dist / f"bpb-{version}-macos-{arch}.zip"
    archive.unlink(missing_ok=True)
    if sys.platform == "darwin":
        run(
            ["ditto", "-c", "-k", "--keepParent", str(app), str(archive)],
            ROOT,
        )
    else:
        shutil.make_archive(
            str(archive.with_suffix("")), "zip", app.parent, app.name
        )
    produced.append(archive)

    if sys.platform == "darwin":
        # Classic drag-to-Applications layout: the .app next to a symlink to
        # /Applications, staged in a folder that becomes the DMG volume.
        dmg = dist / f"bpb-{version}-macos-{arch}.dmg"
        dmg.unlink(missing_ok=True)
        staging = ROOT / "build/macos/dmg-staging"
        shutil.rmtree(staging, ignore_errors=True)
        staging.mkdir(parents=True)
        run(["ditto", str(app), str(staging / app.name)], ROOT)
        (staging / "Applications").symlink_to("/Applications")
        run(
            [
                "hdiutil", "create", "-volname", "BPB",
                "-srcfolder", str(staging), "-ov", "-format", "UDZO", str(dmg),
            ],
            ROOT,
        )
        shutil.rmtree(staging, ignore_errors=True)
        produced.append(dmg)

    for path in produced:
        print(f"Created {path}")
    return produced


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=("x64", "arm64"), default="arm64")
    parser.add_argument("--version", default=os.getenv("VERSION"))
    parser.add_argument(
        "--stage-only",
        action="store_true",
        help="Skip the Flutter build and packaging: only stage files into the .app",
    )
    parser.add_argument(
        "--skip-flutter-build",
        action="store_true",
        help="Stage, sign and package the already-built .app",
    )
    args = parser.parse_args()

    if not args.stage_only and not args.skip_flutter_build:
        flutter = shutil.which("flutter") or sys.exit("flutter is not on PATH")
        run([flutter, "build", "macos", "--release", "--no-pub"], ROOT)

    app = stage(args.arch, find_app())
    sign(app)
    if not args.stage_only:
        if not args.version:
            sys.exit("--version (or VERSION env var) is required when packaging")
        package(args.arch, args.version, app)


if __name__ == "__main__":
    main()
