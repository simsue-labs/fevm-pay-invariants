# Reachability: what the campaign actually exercised

`python3 scripts/reachability.py` regenerates this file from `evidence/reachability.json`, which `test/invariant/Reachability.t.sol` writes when it runs a fixed sequence through the same handler the invariant campaign uses. CI runs both and fails on a diff, so a counter cannot be typed.

**Why this exists.** An invariant that never reaches the state it describes is green and empty: this repository already found one (INV-11 could not fail until the handler gained an action that settles a future epoch). The evidence that the invariants mean something is therefore not "fourteen invariants exist" but "here is a run, and here is what it did".

| entry point | what it does | calls in the fixed sequence |
| --- | --- | --- |
| `deposit` | funding a payer | 5 |
| `withdraw` | taking unlocked funds back | 1 |
| `approveOperator` | granting an operator allowance | 2 |
| `createRail` | opening a rail | 2 |
| `modifyPayment` | changing a rate or a one-time payment | 2 |
| `modifyLockup` | changing the lockup period | 1 |
| `settleRail` | settling a live rail | 3 |
| `terminate` | terminating a rail | 2 |
| `modifyPayment(oneTime)` | a one-time payment beside the rate | 1 |
| `settleTerminatedRailWithoutValidation` | the payer escape hatch | 0 |
| **total** | | **19** |

Refused calls: **2** — the sequence includes two calls that must be refused (a settlement into the future, and a hatch settlement before the terminated rail's end epoch), and a refusal that was silently swallowed would make the reachability claims weaker, not stronger.

## The one action this sequence does not drive

The payer escape hatch (`settleTerminatedRailWithoutValidation`) is exercised in its own suite, `test/invariant/EscapeHatch.t.sol` (five properties: caller, live rail, end-epoch boundary, payment through a broken validator, no replay), because by the time this sequence has terminated both rails the estate it would settle is finalized. driven in EscapeHatch.t.sol, not in this fixed sequence.

Reporting that zero here is the point: a table that shows every action non-zero because it counts something adjacent would be worse than one that names the exception.

## What each action makes reachable

* `deposit` / `withdraw` — INV-1, INV-2, INV-8 (ledger, lockup, supply).
* `approveOperator` — INV-4, INV-10 (allowance and operator usage).
* `createRail` / `modifyPayment` / `modifyLockup` — INV-3, INV-12 (the rate sum and the per-rail bound), and the rate-change segment properties.
* `settleRail` — INV-5, INV-7, INV-11, INV-13 (monotonicity, split, no future, fee account).
* `terminate` — INV-6, INV-14 (finalization, a stable end epoch), and the termination-lag properties.
* `settleTerminatedRailWithoutValidation` — P-9 … P-13 in `EscapeHatch.t.sol`.

## Reproduce

```
bash setup.sh
forge test --match-contract Reachability   # rewrites evidence/reachability.json
python3 scripts/reachability.py            # rewrites this report
```
