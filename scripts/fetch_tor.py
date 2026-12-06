#!/usr/bin/env python3
"""Fetches Tor Project's official expert bundles for Android or Windows."""

import argparse
import shutil
import sys
import tarfile
import tempfile
from pathlib import Path
from urllib.request import urlretrieve

VERSION = "16.0.3"
BASE = f"https://dist.torproject.org/torbrowser/{VERSION}"
ROOT = Path(__file__).resolve().parent.parent

ANDROID_ABIS = {
    "aarch64": "arm64-v8a",
    "armv7": "armeabi-v7a",
    "x86_64": "x86_64",
}

WINDOWS_REQUIRED_FILES = (
    "tor/tor.exe",
    "tor/pluggable_transports/lyrebird.exe",
    "tor/pluggable_transports/pt_config.json",
    "data/geoip",
    "data/geoip6",
    "docs/tor.txt",
    "docs/lyrebird.txt",
)


def extract_tar_gz(archive: Path, dest: Path) -> None:
    kwargs = {"filter": "data"} if sys.version_info >= (3, 12) else {}
    with tarfile.open(archive, "r:gz") as tar:
        tar.extractall(dest, **kwargs)


def fetch_android() -> None:
    jni = ROOT / "android/app/src/main/jniLibs"
    assets = ROOT / "android/app/src/main/assets"
    assets.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory() as tmp_name:
        tmp = Path(tmp_name)
        for arch, abi in ANDROID_ABIS.items():
            filename = f"tor-expert-bundle-android-{arch}-{VERSION}.tar.gz"
            archive = tmp / filename
            print(f"Fetching {filename}")
            urlretrieve(f"{BASE}/{filename}", archive)

            extracted = tmp / arch
            extract_tar_gz(archive, extracted)

            abi_dir = jni / abi
            abi_dir.mkdir(parents=True, exist_ok=True)
            shutil.copy2(extracted / "tor/libTor.so", abi_dir / "libtor.so")
            shutil.copy2(
                extracted / "tor/pluggable_transports/lyrebird",
                abi_dir / "liblyrebird.so",
            )

        base = tmp / "aarch64"
        shutil.copy2(base / "data/geoip", assets / "tor_geoip")
        shutil.copy2(base / "data/geoip6", assets / "tor_geoip6")
        shutil.copy2(
            base / "tor/pluggable_transports/pt_config.json",
            assets / "tor_pt_config.json",
        )


def fetch_windows(arch: str) -> None:
    # Tor does not publish a Windows ARM64 expert bundle; Windows 11 ARM64 can run this x64 bundle.
    bundle_arch = "x86_64"
    filename = f"tor-expert-bundle-windows-{bundle_arch}-{VERSION}.tar.gz"
    build = ROOT / "build/windows" / arch
    tor_dir = build / "dependencies/tor-expert"
    archive = build / filename

    tor_dir.mkdir(parents=True, exist_ok=True)
    if not archive.is_file():
        print(f"Fetching {filename}")
        urlretrieve(f"{BASE}/{filename}", archive)

    extract_tar_gz(archive, tor_dir)

    for rel in WINDOWS_REQUIRED_FILES:
        if not (tor_dir / rel).is_file():
            sys.exit(f"Missing Tor bundle file: {rel}")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="platform", required=True)

    subparsers.add_parser("android", help="Fetch Android expert bundles")
    win = subparsers.add_parser("windows", help="Fetch Windows expert bundle")
    win.add_argument("--arch", choices=("x64", "arm64"), required=True)

    args = parser.parse_args()
    if args.platform == "android":
        fetch_android()
    else:
        fetch_windows(args.arch)


if __name__ == "__main__":
    main()
