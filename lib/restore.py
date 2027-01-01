#!/usr/bin/env python3
"""Per-key restore for macfeel.

`defaults import` replaces a domain wholesale, which is wrong here: the global domain is
shared with every app, and importing an old export silently rolls back unrelated settings
some other app wrote in the meantime. This walks the tweak table instead and restores only
the keys macfeel owns — writing the snapshot value when the key was there, deleting it when
the snapshot did not have it.
"""
import plistlib
import re
import subprocess
import sys
from pathlib import Path
from xml.parsers.expat import ExpatError


def load_rows(conf: Path):
    rows = []
    for line in conf.read_text(encoding="utf-8").splitlines():
        if not line or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) != 8:
            continue
        tid, profiles, domain, key, typ, value, needs, desc = parts
        rows.append((tid, domain, key, typ, value))
    return rows


def load_snapshot(snap: Path, rows):
    # A missing file is not evidence that every key in the domain was absent.
    domains = {}
    for _, domain, key, _, _ in rows:
        if domain not in domains:
            name = "NSGlobalDomain" if domain == "-g" else domain
            path = snap / f"{name}.plist"
            with path.open("rb") as f:
                domains[domain] = plistlib.load(f)
            if not isinstance(domains[domain], dict):
                raise ValueError(f"expected a dictionary in {path}")
        data = domains[domain]
        if key in data and not isinstance(data[key], (bool, int, float, str)):
            raise ValueError(f"unsupported value for {domain} {key}")
    return domains


def delete_key(domain: str, key: str):
    """Return None only if defaults reports that the target was already absent."""
    result = subprocess.run(["defaults", "delete", domain, key], capture_output=True, text=True)
    if result.returncode and re.search(
        r"\b(?:does not exist|could not find key|domain \([^)]+\) not found)\b",
        result.stderr, re.IGNORECASE,
    ):
        return None
    return result


def main() -> int:
    if len(sys.argv) == 4 and sys.argv[1] == "--unset":
        result = delete_key(sys.argv[2], sys.argv[3])
        if result is not None and result.returncode:
            print(result.stderr.strip(), file=sys.stderr)
            return 1
        return 0
    check = sys.argv[1:2] == ["--check"]
    if len(sys.argv) != (4 if check else 3):
        print("usage: restore.py [--check] <snapshot-dir> <tweaks.conf>\n"
              "       restore.py --unset <domain> <key>", file=sys.stderr)
        return 2
    snap = Path(sys.argv[-2])
    try:
        rows = load_rows(Path(sys.argv[-1]))
        if not rows:
            raise ValueError("no tweaks to restore")
        domains = load_snapshot(snap, rows)
    except (OSError, ValueError, plistlib.InvalidFileException, ExpatError) as exc:
        print(f"invalid snapshot {snap}: {exc}", file=sys.stderr)
        return 1
    if check:
        return 0

    changed = 0
    failed = False
    for tid, domain, key, typ, value in rows:
        present = key in domains[domain]
        saved = domains[domain].get(key)
        if present:
            if isinstance(saved, bool):
                cmd = ["defaults", "write", domain, key, "-bool", "true" if saved else "false"]
            elif isinstance(saved, int):
                cmd = ["defaults", "write", domain, key, "-int", str(saved)]
            elif isinstance(saved, float):
                cmd = ["defaults", "write", domain, key, "-float", repr(saved)]
            else:
                cmd = ["defaults", "write", domain, key, "-string", str(saved)]
            res = subprocess.run(cmd, capture_output=True, text=True)
        else:
            res = delete_key(domain, key)
            if res is None:
                continue
        if res.returncode == 0:
            changed += 1
            what = "deleted" if not present else f"{key}={saved}"
            print(f"  restored {tid:<22} {what}")
        else:
            failed = True
            print(f"  FAILED   {tid:<22} {(res.stderr or '').strip()}", file=sys.stderr)
    print(f"restored {changed} keys from {snap}")
    return int(failed)


if __name__ == "__main__":
    raise SystemExit(main())
