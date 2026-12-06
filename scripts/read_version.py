
#!/usr/bin/env python3

import os
import re
import sys
from pathlib import Path


def main():
    pubspec = Path(__file__).resolve().parent.parent / "pubspec.yaml"

    if not pubspec.is_file():
        sys.exit(f"Error: {pubspec} not found")

    content = pubspec.read_text(encoding="utf-8")

    match = re.search(
        r"^version:\s*([0-9]+\.[0-9]+\.[0-9]+)(?:\+\d+)?\s*$",
        content,
        re.MULTILINE,
    )

    if not match:
        sys.exit("Error: Could not extract version from pubspec.yaml")

    version = match.group(1)

    # Export as a GitHub Actions step output.
    github_output = os.getenv("GITHUB_OUTPUT")
    if github_output:
        with open(github_output, "a", encoding="utf-8") as f:
            f.write(f"version={version}\n")

    print(version)


if __name__ == "__main__":
    main()
