#!/usr/bin/env python3
"""Fetches Tor Project's official expert bundles for Android, Windows or macOS."""

import argparse
import shutil
import sys
import tarfile
import tempfile
from pathlib import Path
from urllib.request import urlretrieve

VERSION = "16.0.4"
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

# Same layout as the Windows bundle, without the .exe suffixes.
MACOS_REQUIRED_FILES = tuple(
    name.removesuffix(".exe") for name in WINDOWS_REQUIRED_FILES
)


def extract_tar_gz(archive: Path, dest: Path) -> None:
    with tarfile.open(archive, "r:gz") as tar:
        tar.extractall(dest)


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


def fetch_desktop(platform: str, arch: str) -> None:
    if platform == "windows":
        # Tor does not publish a Windows ARM64 expert bundle; Windows 11 ARM64 can run this
        # x64 bundle.
        bundle_arch = "x86_64"
        required = WINDOWS_REQUIRED_FILES
    else:
        bundle_arch = {"arm64": "aarch64", "x64": "x86_64"}[arch]
        required = MACOS_REQUIRED_FILES
    filename = f"tor-expert-bundle-{platform}-{bundle_arch}-{VERSION}.tar.gz"
    build = ROOT / "build" / platform / arch
    tor_dir = build / "dependencies/tor-expert"
    archive = build / filename

    tor_dir.mkdir(parents=True, exist_ok=True)
    if not archive.is_file():
        print(f"Fetching {filename}")
        urlretrieve(f"{BASE}/{filename}", archive)

    extract_tar_gz(archive, tor_dir)

    for rel in required:
        if not (tor_dir / rel).is_file():
            sys.exit(f"Missing Tor bundle file: {rel}")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("platform", choices=("android", "windows", "macos"))
    parser.add_argument("arch", nargs="?", choices=("x64", "arm64"), help="Windows and macOS only")

    args = parser.parse_args()
    if args.platform == "android":
        fetch_android()
    elif args.arch:
        fetch_desktop(args.platform, args.arch)
    else:
        parser.error(f"{args.platform} requires an arch: x64 or arm64")


if __name__ == "__main__":
    main()