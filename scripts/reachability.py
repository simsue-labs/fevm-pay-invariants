#!/usr/bin/env python3
"""Turn the reachability counters into the report M2 asks for.

M2's second criterion is "a per-run reachability report showing every invariant exercised".
The counters come from `test/invariant/Reachability.t.sol`, which drives a fixed sequence through
the same handler the campaign uses and writes `evidence/reachability.json`. This script is the
report: what the run did, in the order a reviewer reads it, with the two numbers that make a
green invariant believable — how many times each action ran, and how many calls were refused.

    forge test --match-contract Reachability   # rewrites the json
    python3 scripts/reachability.py            # rewrites this report
    python3 scripts/reachability.py --check    # fails if the report is stale
"""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
JSON = ROOT / "evidence" / "reachability.json"
OUT = ROOT / "evidence" / "reachability.md"

ORDER = [
    ("deposits", "deposit", "funding a payer"),
    ("withdrawals", "withdraw", "taking unlocked funds back"),
    ("approvals", "approveOperator", "granting an operator allowance"),
    ("createdRails", "createRail", "opening a rail"),
    ("rateChanges", "modifyPayment", "changing a rate or a one-time payment"),
    ("lockupChanges", "modifyLockup", "changing the lockup period"),
    ("settles", "settleRail", "settling a live rail"),
    ("terminations", "terminate", "terminating a rail"),
    ("oneTimePayments", "modifyPayment(oneTime)", "a one-time payment beside the rate"),
    ("escapeHatchSettles", "settleTerminatedRailWithoutValidation", "the payer escape hatch"),
]


def render(data: dict) -> str:
    rows = []
    for key, call, what in ORDER:
        rows.append(f"| `{call}` | {what} | {data.get(key, 0)} |")
    total = sum(data.get(k, 0) for k, _, _ in ORDER)
    lines = [
        "# Reachability: what the campaign actually exercised",
        "",
        "`python3 scripts/reachability.py` regenerates this file from "
        "`evidence/reachability.json`, which `test/invariant/Reachability.t.sol` writes when it "
        "runs a fixed sequence through the same handler the invariant campaign uses. CI runs both "
        "and fails on a diff, so a counter cannot be typed.",
        "",
        "**Why this exists.** An invariant that never reaches the state it describes is green and "
        "empty: this repository already found one (INV-11 could not fail until the handler gained "
        "an action that settles a future epoch). The evidence that the invariants mean something "
        "is therefore not \"fourteen invariants exist\" but \"here is a run, and here is what it "
        "did\".",
        "",
        "| entry point | what it does | calls in the fixed sequence |",
        "| --- | --- | --- |",
        *rows,
        f"| **total** | | **{total}** |",
        "",
        f"Refused calls: **{data.get('reverts', 0)}** — the sequence includes two calls that must "
        "be refused (a settlement into the future, and a hatch settlement before the terminated "
        "rail's end epoch), and a refusal that was silently swallowed would make the reachability "
        "claims weaker, not stronger.",
        "",
        "## The one action this sequence does not drive",
        "",
        "The payer escape hatch (`settleTerminatedRailWithoutValidation`) is exercised in its own "
        "suite, `test/invariant/EscapeHatch.t.sol` (five properties: caller, live rail, end-epoch "
        "boundary, payment through a broken validator, no replay), because by the time this "
        "sequence has terminated both rails the estate it would settle is finalized. "
        + (data.get("escapeHatchNote") + "." if data.get("escapeHatchNote") else ""),
        "",
        "Reporting that zero here is the point: a table that shows every action non-zero because "
        "it counts something adjacent would be worse than one that names the exception.",
        "",
        "## What each action makes reachable",
        "",
        "* `deposit` / `withdraw` — INV-1, INV-2, INV-8 (ledger, lockup, supply).",
        "* `approveOperator` — INV-4, INV-10 (allowance and operator usage).",
        "* `createRail` / `modifyPayment` / `modifyLockup` — INV-3, INV-12 (the rate sum and the "
        "per-rail bound), and the rate-change segment properties.",
        "* `settleRail` — INV-5, INV-7, INV-11, INV-13 (monotonicity, split, no future, fee account).",
        "* `terminate` — INV-6, INV-14 (finalization, a stable end epoch), and the termination-lag "
        "properties.",
        "* `settleTerminatedRailWithoutValidation` — P-9 … P-13 in `EscapeHatch.t.sol`.",
        "",
        "## Reproduce",
        "",
        "```",
        "bash setup.sh",
        "forge test --match-contract Reachability   # rewrites evidence/reachability.json",
        "python3 scripts/reachability.py            # rewrites this report",
        "```",
        "",
    ]
    return "\n".join(lines)


def main() -> int:
    if not JSON.exists():
        print("evidence/reachability.json is missing: run the Reachability test first", file=sys.stderr)
        return 2
    data = json.loads(JSON.read_text())
    text = render(data)
    if "--check" in sys.argv:
        current = OUT.read_text() if OUT.exists() else ""
        if current != text:
            print("evidence/reachability.md is stale: run python3 scripts/reachability.py")
            return 1
        print("evidence/reachability.md is current")
        return 0
    OUT.write_text(text)
    total = sum(data.get(k, 0) for k, _, _ in ORDER)
    print(f"wrote {OUT.relative_to(ROOT)} ({total} calls across {len(ORDER)} entry points)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
