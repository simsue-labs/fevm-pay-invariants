#!/usr/bin/env python3
"""Documents may only cite what is in this repository.

`INVARIANTS.md`, `README.md` and `docs/REVIEW.md` name files and tests as
evidence: a reviewer opens them before reading the argument. A citation that does
not resolve makes the sentence next to it prose, and this repository's documents
have already been overtaken once (the campaign numbers were typed).

The same rule runs as a test in the sibling Python repositories (RFP 3, 4, 5);
this is the Foundry-side version, kept to the standard library so it can run as a
CI step without installing anything.

    python3 scripts/check_docs.py          # exit 1 and list the dead citations
"""

from __future__ import annotations

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
SKIP_DIRS = {".git", "out", "cache", "lib", "node_modules", ".vendor"}
CODE_SUFFIX = {".sol", ".py", ".sh", ".toml", ".yml", ".jsonl"}
DOC_SUFFIX = {".md"}

# A line that names another repository is naming *its* files, not ours.
EXTERNAL = ("FilOzone", "checkout", "upstream", "github.com", "filecoin-pay",
            "sibling", "sra-orchestrators", "f02-auto-streams", "ucan-varsig")

TEST_NAME = re.compile(r"`((?:invariant_|test[A-Za-z0-9_]*_)[A-Za-z0-9_]+)`")
FILE_NAME = re.compile(r"`([A-Za-z0-9_./-]+\.(?:sol|py|sh|md|toml|yml|jsonl|json|csv))`")


def files(suffixes: set[str], root: pathlib.Path = ROOT):
    for path in root.rglob("*"):
        if not path.is_file() or path.suffix not in suffixes:
            continue
        if SKIP_DIRS & set(path.parts):
            continue
        yield path


def check(root: pathlib.Path = ROOT) -> list[str]:
    code = "\n".join(p.read_text(errors="ignore") for p in files(CODE_SUFFIX, root))
    docs = sorted(files(DOC_SUFFIX, root))
    stems = {p.name for p in root.rglob("*") if p.is_file()}

    dead: list[str] = []
    for doc in docs:
        for para in doc.read_text(errors="ignore").split("\n\n"):
            if any(marker in para for marker in EXTERNAL):
                continue
            for name in TEST_NAME.findall(para):
                if name not in code and f"{name}.sol" not in stems:
                    dead.append(f"{doc.relative_to(root)} -> test {name}")
            for rel in FILE_NAME.findall(para):
                if "://" in rel:
                    continue
                rel = rel.split(":")[0]           # tolerate `file.sol:91`
                candidates = [root / rel, doc.parent / rel]
                by_name = "/" not in rel and rel in stems
                if not by_name and not any(c.exists() for c in candidates):
                    dead.append(f"{doc.relative_to(root)} -> file {rel}")
    return dead


def selftest() -> int:
    """The guard must fail on a dead citation, or it is decoration."""
    import tempfile
    with tempfile.TemporaryDirectory() as tmp:
        root = pathlib.Path(tmp)
        (root / "test" / "invariant").mkdir(parents=True)
        (root / "test" / "invariant" / "A.t.sol").write_text("contract A { function invariant_ok() public {} }")
        (root / "README.md").write_text(
            "`test/invariant/A.t.sol` exists.\n\n"
            "`invariant_ok` exists.\n\n"
            "`invariant_missing` does not.\n")
        dead = check(root)
        if len(dead) == 1 and "invariant_missing" in dead[0]:
            print("selftest: the guard reports exactly the dead citation")
            return 0
        print("selftest FAILED:", dead)
        return 1


def main() -> int:
    if "--selftest" in sys.argv:
        return selftest()
    dead = check()
    docs = sorted(files(DOC_SUFFIX))
    if dead:
        print(f"{len(dead)} dead citation(s):")
        for item in dead:
            print("  " + item)
        return 1
    print(f"{len(docs)} documents, no dead citation")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
