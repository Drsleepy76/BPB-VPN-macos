#!/usr/bin/env python3

from pathlib import Path
from urllib.request import urlretrieve

BASE = "https://github.com/Chocolate4U/Iran-v2ray-rules/releases/latest/download"
ASSETS = Path(__file__).resolve().parent.parent / "android/app/src/main/assets"

ASSETS.mkdir(parents=True, exist_ok=True)

for filename in ("geoip.dat", "geosite.dat"):
    urlretrieve(f"{BASE}/{filename}", ASSETS / filename)
    print(f"Downloaded {filename}")
