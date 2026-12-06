"""Helpers shared by the build scripts in this directory."""

import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def run(command, cwd, env=None):
    print("+", " ".join(command), flush=True)
    subprocess.run(command, cwd=cwd, env=env, check=True)


def exe(name):
    return name + ".exe" if os.name == "nt" else name


def latest_ndk(sdk):
    candidates = [path for path in (sdk / "ndk").glob("*") if path.is_dir()]
    if not candidates:
        sys.exit(f"No NDK in {sdk / 'ndk'}: install one or set ANDROID_NDK_HOME.")

    def version(path):
        return [int(part) if part.isdigit() else 0 for part in re.split(r"[.-]", path.name)]

    return max(candidates, key=version)


def android_env():
    """The environment with ANDROID_HOME and ANDROID_NDK_HOME set (the newest NDK if unset)."""
    sdk = os.environ.get("ANDROID_HOME") or os.environ.get("ANDROID_SDK_ROOT")
    if not sdk:
        sys.exit("Set ANDROID_HOME to the Android SDK.")
    env = dict(os.environ, ANDROID_HOME=sdk)
    if not env.get("ANDROID_NDK_HOME"):
        env["ANDROID_NDK_HOME"] = str(latest_ndk(Path(sdk)))
    return env
