#!/usr/bin/env python3
"""Writes assets/licenses/third_party.txt: the licenses of everything shipped that Flutter's
license registry doesn't know about (the Go modules of core/ and psiphon/, and the bundled
binaries and data). Run it after changing Go dependencies or a bundled component.

Needs Go, the Windows Wintun and Tor files (build_core.py, fetch_tor.py) and network access.
"""

import os
import subprocess
import sys
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "assets/licenses/third_party.txt"
TARGETS = (("windows", "amd64"), ("windows", "arm64"), ("android", "arm64"))
LICENSE_NAMES = ("license", "licence", "copying", "notice")
GEO_URL = "https://raw.githubusercontent.com/Chocolate4U/Iran-v2ray-rules/HEAD/LICENSE"


def go(args, cwd, **env):
    result = subprocess.run(
        ["go", *args], cwd=cwd, env=dict(os.environ, **env),
        check=True, capture_output=True, encoding="utf-8",
    )
    return result.stdout


def read(path):
    if not path.is_file():
        sys.exit(f"Missing {path}")
    return path.read_text(encoding="utf-8", errors="replace").strip()


def go_modules():
    """{(path, version): directory} of the modules linked into any target."""
    modules = {}
    template = "{{with .Module}}{{if not .Main}}{{.Path}}|{{.Version}}|{{with .Replace}}{{.Dir}}{{else}}{{.Dir}}{{end}}{{end}}{{end}}"
    for folder in ("core", "psiphon"):
        for goos, goarch in TARGETS:
            out = go(["list", "-deps", "-f", template, "./..."], ROOT / folder,
                     GOOS=goos, GOARCH=goarch, CGO_ENABLED="0")
            for line in out.splitlines():
                if line:
                    path, version, directory = line.split("|")
                    modules[path, version] = Path(directory)
    return modules


def entries():
    yield "Go", read(Path(go(["env", "GOROOT"], ROOT).strip()) / "LICENSE")

    modules = go_modules()
    missing = []
    for (path, version), directory in sorted(modules.items()):
        files = sorted(
            f for f in directory.iterdir()
            if f.is_file() and f.name.lower().startswith(LICENSE_NAMES)
            and f.suffix.lower() != ".go"
        )
        if not files:
            missing.append(path)
            continue
        yield path, f"{path} {version}\n\n" + "\n\n".join(read(f) for f in files)
    if missing:
        print("No license file, check by hand:", *missing, sep="\n  ")

    sing_box = next(d for (p, _), d in modules.items() if p == "github.com/sagernet/sing-box")
    yield "WinDivert", read(sing_box / "common/windivert/assets/LICENSE.txt")
    yield "Wintun", read(ROOT / "dist/core/windows-x64/wintun-LICENSE.txt")
    docs = ROOT / "build/windows/x64/dependencies/tor-expert/docs"
    if not docs.is_dir():
        sys.exit("Missing Tor files. Run: python scripts/fetch_tor.py windows x64")
    for doc in sorted(docs.glob("*.txt")):
        yield f"Tor bundle: {doc.stem}", read(doc)
    with urllib.request.urlopen(GEO_URL, timeout=60) as response:
        yield "Iran-v2ray-rules (geoip.dat, geosite.dat)", response.read().decode().strip()
    yield "Baloo 2 font", read(ROOT / "assets/fonts/OFL.txt")


def main():
    # Each entry is a "@@@ name" line followed by its text.
    text = "".join(f"@@@ {name}\n{body}\n" for name, body in entries())
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(text, encoding="utf-8", newline="\n")
    print(f"Wrote {OUT} ({len(text):,} characters)")


if __name__ == "__main__":
    main()
