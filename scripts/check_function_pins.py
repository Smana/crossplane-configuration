#!/usr/bin/env python3
"""Fail when functions.yaml differs from the functions the host cluster runs.

A function release can change what a module renders: function-kcl v0.12.3 broke the
preload command while this repository still tested v0.12.2.

Usage: check_function_pins.py [path-or-url of the host's functions.yaml]
"""
import pathlib
import sys
import urllib.request

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[1]
HOST = ("https://raw.githubusercontent.com/Smana/cloud-native-ref/main/"
        "infrastructure/base/crossplane/functions/functions.yaml")


def pins(text: str) -> dict[str, str]:
    return {d["metadata"]["name"]: d["spec"]["package"]
            for d in yaml.safe_load_all(text) if d and d.get("kind") == "Function"}


def main() -> int:
    source = sys.argv[1] if len(sys.argv) > 1 else HOST
    if source.startswith("https://"):
        with urllib.request.urlopen(source, timeout=30) as response:
            host = pins(response.read().decode())
    else:
        host = pins(pathlib.Path(source).read_text())
    ours = pins((ROOT / "functions.yaml").read_text())
    drift = sorted(n for n in ours.keys() | host.keys() if ours.get(n) != host.get(n))
    for name in drift:
        print(f"DRIFT {name}: here {ours.get(name)}, host {host.get(name)}", file=sys.stderr)
    if not drift:
        print(f"{len(ours)} function pins match the host")
    return 1 if drift else 0


if __name__ == "__main__":
    sys.exit(main())
