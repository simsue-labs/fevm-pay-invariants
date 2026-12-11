#!/usr/bin/env python3
"""The code the suite runs against is the code at the pinned commit, byte for byte.

`setup.sh` fetches FilOzone/filecoin-pay at the pinned commit and copies `src/`, `lib/` and
`test/mocks/` next to the tests. That copy step is the only place where "we tested the
maintainers' code" could quietly stop being true: a hand edit to a copied file, a stale
`.vendor` checkout, or a fetch that silently moved would all leave the suite green against
something else.

This script closes that gap the way the Gno deployment check closes it on a chain: it compares
each copied file with the blob the pinned commit records for it, using `git hash-object` against
the tree in `.vendor`. One line out, exit 0 or 1.

    python3 scripts/verify_upstream.py          # prints one PASS/FAIL line per tree
    python3 scripts/verify_upstream.py --verbose
"""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
VENDOR = ROOT / ".vendor" / "filecoin-pay"
PIN = "04ded6af6c15c4b5d98545f393dc656004d4aede"

# Where each upstream tree was copied to, relative to the repository root.
TREES = [
    ("src", "src"),
    ("lib", "lib"),
    ("test/mocks", "upstream/mocks"),
]

# `lib/` is submodules: the pinned tree records a commit per library, not blobs. A copied
# library is the right code when the checkout's HEAD for that submodule is that commit.


def git(*args: str, cwd: Path = VENDOR) -> str:
    return subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True,
                          check=True).stdout


def blob_of_ref() -> str:
    """The commit the checkout actually holds, which must be the pin."""
    return git("rev-parse", "HEAD").strip()


def tree_blobs(path: str) -> dict[str, str]:
    """path -> blob sha, as recorded by the pinned commit."""
    out = git("ls-tree", "-r", PIN, "--", path)
    blobs = {}
    for line in out.splitlines():
        meta, name = line.split("\t", 1)
        mode, kind, sha = meta.split()
        if kind == "blob":
            blobs[name] = sha
    return blobs


def submodule_commits(path: str) -> dict[str, str]:
    """submodule path -> commit sha, as recorded by the pinned commit."""
    out = git("ls-tree", PIN, path.rstrip("/") + "/")
    subs = {}
    for line in out.splitlines():
        meta, name = line.split("\t", 1)
        mode, kind, sha = meta.split()
        if kind == "commit":
            subs[name] = sha
    return subs


def check_submodules(path: str) -> tuple[int, int]:
    """(matched, total) for the libraries the pin records as submodules."""
    subs = submodule_commits(path)
    matched = 0
    for name, sha in subs.items():
        checkout = VENDOR / name
        if not (checkout / ".git").exists():
            continue
        head = subprocess.run(["git", "rev-parse", "HEAD"], cwd=checkout,
                              capture_output=True, text=True)
        if head.returncode == 0 and head.stdout.strip() == sha:
            matched += 1
    return matched, len(subs)


def local_blob(path: Path) -> str:
    return subprocess.run(["git", "hash-object", str(path)], cwd=ROOT,
                          capture_output=True, text=True, check=True).stdout.strip()


def main() -> int:
    verbose = "--verbose" in sys.argv
    if not VENDOR.exists():
        print("FAIL: .vendor/filecoin-pay is missing; run bash setup.sh first")
        return 2

    head = blob_of_ref()
    if head != PIN:
        print(f"FAIL: the checkout is at {head[:12]}, not the pinned {PIN[:12]}")
        return 1

    failures = 0
    for upstream_path, local_path in TREES:
        if upstream_path == "lib":
            matched, total = check_submodules(upstream_path)
            if total and matched == total:
                print(f"PASS: lib: {total}/{total} submodules are the commits the pin records")
            elif total:
                failures += 1
                print(f"FAIL: lib: {matched}/{total} submodules match the pin's commits")
            else:
                print("SKIP: lib: the pin records no submodules")
            continue
        blobs = tree_blobs(upstream_path)
        if not blobs:
            print(f"FAIL: {upstream_path} records no files at the pin")
            failures += 1
            continue
        mismatched, missing = [], []
        for name, sha in blobs.items():
            target = ROOT / local_path / name[len(upstream_path) + 1:]
            if not target.exists():
                missing.append(name)
                continue
            if local_blob(target) != sha:
                mismatched.append(name)
        total = len(blobs)
        if mismatched or missing:
            failures += 1
            print(f"FAIL: {upstream_path}: {total - len(mismatched) - len(missing)}/{total} match"
                  f" ({len(mismatched)} differ, {len(missing)} missing)")
            for name in (mismatched + missing)[:10 if not verbose else 100]:
                print(f"   - {local_path}/{name[len(upstream_path) + 1:]}")
        else:
            print(f"PASS: {upstream_path}: {total}/{total} files are the pinned commit's bytes")

    if failures:
        print(f"{failures} tree(s) do not match {PIN[:12]}")
        return 1
    print(f"PASS: every copied file is the blob {PIN[:12]} records")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
