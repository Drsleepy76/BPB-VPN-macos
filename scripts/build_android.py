#!/usr/bin/env python3
"""Builds and signs the Android release APKs."""

import argparse
import base64
import os
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ABIS = ("arm64-v8a", "armeabi-v7a", "x86_64")


def build_and_sign(version: str) -> None:
    keystore_b64 = os.getenv("KEYSTORE_BASE64", "")
    keystore_password = os.getenv("KEYSTORE_PASSWORD", "")
    key_alias = os.getenv("KEY_ALIAS", "")
    key_password = os.getenv("KEY_PASSWORD", "")

    if not all((keystore_b64, keystore_password, key_alias, key_password)):
        print(
            "::error::Release signing secrets are missing. "
            "Add KEYSTORE_BASE64, KEYSTORE_PASSWORD, KEY_ALIAS, and KEY_PASSWORD "
            "in GitHub Settings > Secrets and variables > Actions."
        )
        sys.exit(1)

    keystore_dir = ROOT / "android/keystore"
    keystore_dir.mkdir(parents=True, exist_ok=True)
    keystore_file = keystore_dir / "release.jks"
    key_props = ROOT / "android/key.properties"

    try:
        keystore_file.write_bytes(base64.b64decode(keystore_b64))
        subprocess.run(
            [
                "keytool",
                "-list",
                "-keystore",
                str(keystore_file),
                "-storepass",
                keystore_password,
                "-alias",
                key_alias,
            ],
            stdout=subprocess.DEVNULL,
            check=True,
        )
        key_props.write_text(
            f"storeFile=../keystore/release.jks\n"
            f"storePassword={keystore_password}\n"
            f"keyAlias={key_alias}\n"
            f"keyPassword={key_password}\n",
            encoding="utf-8",
        )

        dist = ROOT / "dist"
        dist.mkdir(parents=True, exist_ok=True)

        subprocess.run(
            ["flutter", "build", "apk", "--release", "--split-per-abi", "--no-pub"],
            cwd=ROOT,
            check=True,
        )
        for abi in ABIS:
            apk = ROOT / f"build/app/outputs/flutter-apk/app-{abi}-release.apk"
            if not apk.is_file() or apk.stat().st_size == 0:
                print(f"::error::Expected APK was not created: {apk}")
                sys.exit(1)
            shutil.copy2(apk, dist / f"bpb-{version}-android-{abi}.apk")

        subprocess.run(
            ["flutter", "build", "apk", "--release", "--no-pub"],
            cwd=ROOT,
            check=True,
        )
        universal = ROOT / "build/app/outputs/flutter-apk/app-release.apk"
        if not universal.is_file() or universal.stat().st_size == 0:
            print(f"::error::Expected universal APK was not created: {universal}")
            sys.exit(1)
        shutil.copy2(universal, dist / f"bpb-{version}-android-universal.apk")
    finally:
        key_props.unlink(missing_ok=True)
        keystore_file.unlink(missing_ok=True)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--version", default=os.getenv("VERSION"))
    args = parser.parse_args()

    if not args.version:
        sys.exit("--version (or VERSION env var) is required")

    build_and_sign(args.version)


if __name__ == "__main__":
    main()
