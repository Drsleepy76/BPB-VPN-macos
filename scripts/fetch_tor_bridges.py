#!/usr/bin/env python3

import json
import re
from datetime import datetime, timezone
from pathlib import Path
from urllib.request import Request, urlopen

COUNTRY = "ir"
URL = "https://bridges.torproject.org/moat/circumvention/settings"
OUT = Path(__file__).resolve().parent.parent / "assets/tor/bridges.json"

request = Request(
    URL,
    data=json.dumps({
        "country": COUNTRY,
        "transports": ["webtunnel", "obfs4", "snowflake"],
    }).encode(),
    headers={"Content-Type": "application/vnd.api+json"},
    method="POST",
)

with urlopen(request, timeout=60) as response:
    data = response.read().decode()

bridges = sorted(set(re.findall(
    r'"((?:webtunnel|obfs4|snowflake) [^"]+ [0-9A-F]{40}[^"]*)"',
    data,
)))

if not bridges:
    raise SystemExit("No bridges in Tor Project's answer")

OUT.parent.mkdir(parents=True, exist_ok=True)

OUT.write_text(json.dumps({
    "country": COUNTRY,
    "fetchedAt": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "bridges": bridges,
}, indent=2) + "\n", encoding="utf-8")

# Don't print bridge addresses or fingerprints in build logs.
print(f"Wrote {len(bridges)} bridges to {OUT}:")
for transport in sorted({bridge.split(" ", 1)[0] for bridge in bridges}):
    print(f"  {transport}: {sum(b.startswith(transport + ' ') for b in bridges)}")
