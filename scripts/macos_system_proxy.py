#!/usr/bin/env python3
"""Manage macOS system HTTP/HTTPS proxy settings for BPB.

This helper is intended to be called by the macOS app's privileged operation
(the app must obtain administrator approval before invoking it). It changes
network services with networksetup and keeps a JSON backup so restore is
idempotent and does not overwrite the original settings on repeated Set calls.
"""
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Callable

Runner = Callable[..., subprocess.CompletedProcess[str]]


def run(args: list[str], runner: Runner = subprocess.run) -> str:
    result = runner(args, check=False, text=True, capture_output=True)
    if result.returncode:
        detail = (result.stderr or result.stdout or "").strip()
        raise RuntimeError(detail or f"Command failed: {' '.join(args)}")
    return result.stdout.strip()


def services(runner: Runner = subprocess.run) -> list[str]:
    output = run(["/usr/sbin/networksetup", "-listallnetworkservices"], runner)
    result = []
    for line in output.splitlines()[1:]:
        name = line.strip()
        if name and not name.startswith("*"):
            result.append(name)
    return result


def read_proxy(service: str, kind: str, runner: Runner) -> dict:
    output = run(["/usr/sbin/networksetup", f"-get{kind}proxy", service], runner)
    values = {}
    for line in output.splitlines():
        if ":" in line:
            key, value = line.split(":", 1)
            values[key.strip().lower()] = value.strip()
    return {
        "enabled": values.get("enabled", "no").lower() == "yes",
        "server": values.get("server", ""),
        "port": int(values.get("port", "0") or 0),
    }


def atomic_json(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, temp_name = tempfile.mkstemp(prefix=path.name + ".", dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            json.dump(data, stream, indent=2)
            stream.write("\n")
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temp_name, path)
    finally:
        if os.path.exists(temp_name):
            os.unlink(temp_name)


def set_proxy(port: int, backup: Path, runner: Runner = subprocess.run) -> None:
    if not 1 <= port <= 65535:
        raise ValueError("Proxy port must be between 1 and 65535.")
    if not backup.exists():
        snapshot = {
            service: {
                kind: read_proxy(service, kind, runner)
                for kind in ("web", "secureweb")
            }
            for service in services(runner)
        }
        atomic_json(backup, snapshot)

    for service in services(runner):
        run(["/usr/sbin/networksetup", "-setwebproxy", service, "127.0.0.1", str(port)], runner)
        run(["/usr/sbin/networksetup", "-setwebproxystate", service, "on"], runner)
        run(["/usr/sbin/networksetup", "-setsecurewebproxy", service, "127.0.0.1", str(port)], runner)
        run(["/usr/sbin/networksetup", "-setsecurewebproxystate", service, "on"], runner)


def restore_proxy(backup: Path, runner: Runner = subprocess.run) -> None:
    if not backup.is_file():
        return
    snapshot = json.loads(backup.read_text(encoding="utf-8"))
    if not isinstance(snapshot, dict):
        raise ValueError("Invalid BPB system proxy backup.")
    for service, settings in snapshot.items():
        if not isinstance(settings, dict):
            continue
        for kind in ("web", "secureweb"):
            item = settings.get(kind, {})
            if not isinstance(item, dict):
                continue
            prefix = "web" if kind == "web" else "secureweb"
            if item.get("server") and int(item.get("port", 0)) > 0:
                run(["/usr/sbin/networksetup", f"-set{prefix}proxy", service,
                     str(item["server"]), str(int(item["port"]))], runner)
            run(["/usr/sbin/networksetup", f"-set{prefix}proxystate", service,
                 "on" if item.get("enabled") else "off"], runner)
    backup.unlink(missing_ok=True)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("set", "restore"))
    parser.add_argument("--backup", type=Path, required=True)
    parser.add_argument("--port", type=int)
    args = parser.parse_args()
    try:
        if args.action == "set":
            if args.port is None:
                parser.error("--port is required for set")
            set_proxy(args.port, args.backup)
        else:
            restore_proxy(args.backup)
    except (OSError, RuntimeError, ValueError, json.JSONDecodeError) as exc:
        print(f"BPB system proxy: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
