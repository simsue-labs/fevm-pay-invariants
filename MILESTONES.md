# Milestones, criterion by criterion

The application promises three milestones. This file states, for each acceptance
criterion, what exists today, where to check it, and what is honestly not done
yet. The point is not modesty: a reviewer who finds an unmet criterion described
here can trust the ones marked met, and a criterion met only in part says which
part.

Status as of 2026-12-11. Everything marked `met` reproduces from a clean
checkout; the commands are in the evidence column. Counts in this file are the
ones `evidence/campaign.md` carries, which CI regenerates and diffs.

## M1 — Filecoin Pay harness completed and published (due 2027-01-16, $8,000)

| criterion | status | evidence / command |
| --- | --- | --- |
| at least **14 invariants** green in CI at a pinned upstream commit | **met: 14** | `forge test --match-contract PaymentsInvariantsTest` → 14 predicates (INV-1 … INV-14 in `INVARIANTS.md`), all pass; the deep profile runs 300 × 150 = 45,000 calls with 0 reverts (`evidence/campaign.md`). INV-11 to INV-14 are the state-level forms of the milestone's own bullets: no settlement into the future, a live rail inside its payer's lockup rate, the fee account holding exactly the fees charged, and an end epoch that never moves after termination. |
| at least **10 stateless properties** green in CI | **met: 17** | `forge test --match-contract PaymentsPropertiesTest` → 17 properties, 256 fuzz runs each: split and cap, operator allowance, one-time payment against the fixed lockup, future-epoch refusal, single terminate, terminated rails cannot raise their rate, the commission maximum, deposit/withdraw round trip, a withdrawal that never touches locked funds, and five validator modes: reduce-amount settles the reduced amount, reduce-duration stops earlier (or is refused when the reduction rounds to zero), a malicious validator cannot double the payment, and a custom-return validator is honoured when it asks for less but never paid more than the accrual. |
| operator allowance accounting (downgrade, one-time payments, the decrease clamp) | **met: accounting + clamp** | `invariant_operatorUsageMatchesLiveRails` (INV-10) pins `rateUsage` to the sum of the live rails the operator holds; `invariant_operatorUsageWithinAllowance` (INV-4) checks usage against the allowance; `testFuzz_oneTimePaymentBoundedByFixedLockup` covers the one-time path; `testFuzz_aLoweredAllowanceCannotBeClimbedBackByTheOperator` drives the clamp directly — after the payer lowers the allowance below usage, the operator can come down to the new ceiling and no further, and `testFuzz_aRaisedAllowanceLiftsTheClamp` shows the clamp is the payer's ceiling, not a lockout. The stateful suite still cannot reach this shape (its handler re-approves the payer, which legitimately lifts the clamp), which is why it is a stateless property. |
| rate-change queue segments | **met: 3 properties** | `RateSegments.t.sol`: a rail with two queued changes settles for exactly the area under the schedule the contract recorded (no epoch skipped, none counted twice); a settlement that stops at a boundary bills every epoch through it at the old rate and consumes the boundary; and two settlements meeting at the boundary pay the same total as one settlement across it. |
| validated rails in every validator mode | **met: five modes** | standard mode is the default in every stateful run; `EscapeHatch.t.sol` drives a validator that reverts on every settle (`BreakingValidator`); `PaymentsPropertiesTest` covers reduce-amount, reduce-duration, custom-return (both directions: less is honoured, more is never paid) and malicious. The bounds the milestone names (`settleUpto`, `modifiedAmount`) are asserted in each. |
| termination with a lagging lockup, and finalization | **met: 5 properties + 1 handler check** | `TerminationLag.t.sol` pins the derivation (`endEpoch` = the payer's settled lockup epoch + the rail's period, never the current block), the window a terminated rail may still pay (`gross ≤ rate × (endEpoch − settledUpTo)`, measured at termination), the zero-length window that derivation can produce and that it pays nothing there, and the two guards (no period change, no rate change while the payer is behind) that keep that window harmless. `EscapeHatch.t.sol` (5 properties: caller, live rail, end-epoch boundary, full payment through a broken validator, no replay) covers the finalization itself, INV-6 pins that a finalized rail is empty, and the handler now fails any termination that ends a rail with a period before its `settledUpTo`. Finding **F-2** is the observation these properties make measurable. |
| a Calibration-fork mode | **met, with a stated scope** | `test/fork/CalibrationFork.t.sol` forks Calibration (`CALIBNET_RPC_URL=https://api.calibration.node.glif.io/rpc/v1`) and runs the harness there: the chain id and a height in the millions are asserted, a rail opens at that height, settles for rate × epochs, and terminates with `endEpoch` = settled lockup + period. What it does not cover: Filecoin Pay is not deployed on Calibration by us, and the native FIL path (`FVMPay`) needs a tFIL-funded deployer — that is M3's work. CI runs the fork suite in its own job. |
| Echidna and Medusa entry points | **met, in property and assertion mode** | `test/echidna/EchidnaProperties.sol` drives the payment contract through a client bot and an operator bot (neither engine has cheatcodes), and both engines run it: `make echidna` (2.4.0, property mode, 50,250 calls) and `make medusa` (1.5.1, assertion mode, 15 tests). `evidence/engines.md` records the runs and what each engine caught: Echidna's first run falsified the too-strict form of `echidna_settlement_within_end` (the F-2 empty window), and Medusa was shown to fail when a predicate was forced false. CI runs both. |
| every finding reproduced by a minimized test and reported privately | **met** | F-1 and F-2 in `docs/REVIEW.md` §Disclosure: reproduced at the pinned commit *and* upstream `main`, emailed to `security@fil.org` with `contact@filoz.org` copied, reproductions withheld from the public repository on purpose. |
| a public changelog listing each property and the code path it covers | **met** | `CHANGELOG.md` is generated by `scripts/changelog.py`: one row per property and invariant with the contract entry points its body calls; CI regenerates it and fails on a diff, so a row cannot be typed. `INVARIANTS.md` remains the place that says what each invariant *means* and where it could break. No per-property date is printed, and the file says why: the repository is written through the API, so each push is one commit and a history-derived column would differ between a local checkout and CI. |

## M2 — USDFC invariant suite (due 2027-02-16, $8,000)

| criterion | status | evidence / command |
| --- | --- | --- |
| at least 10 invariants at a pinned USDFC commit | **not started** | this milestone is the grant's work |
| a per-run reachability report showing every invariant exercised | **met, early** | `evidence/reachability.md`, generated from `evidence/reachability.json` by `scripts/reachability.py`: `test/invariant/Reachability.t.sol` drives a fixed sequence through the campaign's own handler (19 calls across 10 entry points), asserts every counter moved, and records the refused calls. One action — the payer escape hatch — is driven in its own suite instead, and the report says so rather than showing a zero silently. CI regenerates both files and fails on a diff. |
| each divergence fixed upstream or documented with a reproduction | **not started** | the disclosure process for F-1/F-2 is the pattern it would follow |
| a disclosure log entry for every finding, with maintainer acknowledgement before publication | **partial** | F-1 and F-2 have the private report; acknowledgement is pending, which is why they stay undisclosed |

## M3 — Solstice SWA/SRA invariants, FEVM edge cases, consolidated report (due 2027-03-16, $8,000)

| criterion | status | evidence / command |
| --- | --- | --- |
| at least 8 Solstice SWA/SRA invariants | **not started** | — |
| every FEVM checklist item covered by a test or a written reason | **partial: 4 of 4 checklist items have a test, none is complete** | `FevmEpochEdges.t.sol` (4 properties): `block.number` used as an epoch, epoch near `int64` max, settlement across a large gap, `settleRail` refusing a future epoch. Native FIL through `FVMPay`, the fee auction's `block.timestamp` behaviour and precompile/actor-call failure modes are not covered. |
| consolidated report with severity table, reproductions and disclosure log | **partial** | `docs/REVIEW.md` has the severity table (F-1, F-2) and the disclosure log; the reproductions are held privately, which the report says |
| a recorded 10-minute walkthrough | **not started** | — |

## What this table changes about the work

1. **The honest headline for a reviewer is "M1's ten criteria are met: 14 invariants, 38 fuzz
   properties (17 of them stateless), both external engines, a Calibration fork, the two
   findings disclosed, and a generated changelog".** The two rows that carry a stated scope
   (the fork and the engines) say what they do not cover in the same cell, so the sentence
   above cannot be read for more than it is.
2. **The four invariants that were missing are state predicates over models the handler
   already had** (allowance downgrade, rate-change segments, lagging-lockup termination,
   the fee account); adding them was a predicate, not a new driver.
3. **The two findings are the strongest thing here and they are not in the
   repository by design.** A grant reviewer should weigh them as delivered work
   with a private destination, which is what `docs/REVIEW.md` says and this table
   repeats so the two files cannot drift.

## Reproduce

```bash
bash setup.sh && forge test          # 39 tests: 14 invariants + 38 fuzz properties
python3 scripts/campaign.py --check  # evidence/campaign.md is what this checkout produces
python3 scripts/check_docs.py        # every file and test cited in the docs exists
```
