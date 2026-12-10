# Filecoin Pay — independent invariant & property test suite

**One line:** an independent Foundry invariant and property suite for Filecoin Pay's settlement contract, pinned to an upstream commit and reproducible from a clean checkout.

**60-second start** (Foundry + git): `bash setup.sh && forge test` → `20 tests pass`; the deep campaign is `make deep`. (`bash setup.sh`, not `./setup.sh`: the file arrives without its exec bit from the API upload.)

**Read next:** [INVARIANTS.md](INVARIANTS.md) (each invariant, the mechanism it protects, and what it does not) · [evidence/campaign-2026-12-11.txt](evidence/campaign-2026-12-11.txt) · [scripts/mutants.py](scripts/mutants.py) (the bugs the suite is proven to catch).

A standalone, reproducible fuzzing harness for the Filecoin Pay contracts, written to
complement (not duplicate) the maintainers' unit tests. It targets **FilecoinPayV1**
(`FilOzone/filecoin-pay`, pinned to commit [`04ded6a`](https://github.com/FilOzone/filecoin-pay/commit/04ded6af6c15c4b5d98545f393dc656004d4aede)),
the payment-rail contract behind Filecoin Onchain Cloud, and is the first artefact of a
complementary security-testing effort aimed at the FEVM deployments named in
[Filecoin PGF RFP 1](https://www.filpgf.io/rnd/).

The repository contains **tests only**. No production code is modified, forked or vendored
into version control: `setup.sh` checks out the pinned upstream commit and copies `src/`
and `lib/` next to the tests at run time.

Scope, coverage and the disclosure log are mapped to the RFP in
[`docs/REVIEW.md`](docs/REVIEW.md).

## What the suite checks

| ID | Invariant | Why it matters |
|----|-----------|----------------|
| INV-1 | `token.balanceOf(payments) == Σ accounts[token][*].funds` | The ledger is the only claim on the pool. Any drift means funds are stranded or double-counted. |
| INV-2 | For every account, `lockupCurrent <= funds` | A payer must never be locked for more than they hold. |
| INV-3 | For every payer, `lockupRate == Σ paymentRate` of its live (non-terminated) rails | The aggregate rate is what the account settlement uses; drift silently over- or under-locks funds. |
| INV-4 | Operator `rateUsage`/`lockupUsage` never exceed the allowance, unless the payer deliberately lowers the allowance below live usage | The allowance is the only bound on what an operator can commit on a payer's behalf. |
| INV-5 | `settledUpTo` never decreases; a terminated rail never settles past `max(endEpoch, settledUpToAtTermination)` | Settlement must be monotone; a rewind would allow double payment. |
| INV-6 | A finalized rail carries no token, parties, rate, lockup or epoch | Zeroing is what prevents a settled rail from being re-entered. |
| INV-7 | For every settlement, `gross == netPayee + operatorCommission + networkFee` | Value must be fully apportioned; rounding must not create or destroy tokens. |
| INV-8 | Total supply is conserved across the tracked holders | Deposits are internal credits; no path may mint. |

FEVM epoch properties (`test/invariant/FevmEpochEdges.t.sol`) pin the other direction — that the
accounting does not assume EVM-sized block heights: `createRail` records the current epoch as
`settledUpTo` at any height up to the int64 ceiling, settlement is exact (`gross == rate * elapsed`)
over gaps from one epoch to one billion, and the single multiplication that can overflow
(`lockupRate * elapsed`) reverts instead of wrapping.

Stateless properties (`test/invariant/PaymentsProperties.t.sol`) cover the individual edges:
withdrawals cannot touch locked funds, settlement cannot target a future epoch, an operator
cannot push a rate past the payer's allowance, a one-time payment cannot exceed the rail's
fixed lockup, commission is capped at 100% of the post-fee amount, and the settlement split
is exact for any rate/epoch/commission combination.

The stateful handler drives the public API only: `deposit`, `withdraw`,
`setOperatorApproval`, `createRail`, `modifyRailLockup`, `modifyRailPayment`, `settleRail`,
`terminateRail`, and the payer escape hatch `settleTerminatedRailWithoutValidation`, with
`vm.roll` advancing epochs. Reverting calls are caught and counted so sequences keep
exploring reachable states.

## Results (2026-12-11, local)

```
FOUNDRY_INVARIANT_RUNS=300 FOUNDRY_INVARIANT_DEPTH=150 \
FOUNDRY_INVARIANT_FAIL_ON_REVERT=true forge test --match-contract PaymentsInvariantsTest

PaymentsInvariantsTest invariants (runs: 300, calls: 45000, reverts: 0)
 → 8/8 invariants hold
  rails created 72 · settles 36 · terminations · escape-hatch settles all exercised

forge test --match-contract PaymentsPropertiesTest
 → 6/6 properties hold (256 fuzz runs each)

forge test --match-contract SettlementTimingTest
 → 4/4 timing properties hold (256 fuzz runs each; removing the replay guard fails 3 of 4)

forge test --match-contract EscapeHatchTest
 → 5/5 escape-hatch properties hold (256 fuzz runs each; removing the caller check or the
   end-epoch guard each fail it)
```

The full log is in [`evidence/campaign-2026-12-11.txt`](evidence/campaign-2026-12-11.txt).

Two behaviours surfaced by the campaign were reproduced deterministically and are **not**
described here: they have been held for responsible disclosure to the maintainers first.
The suite itself ships without the reproductions so that this repository can stay public.

## Run it

Requires [Foundry](https://getfoundry.sh) (`forge`, solc 0.8.30 auto-installed) and `git`.

```bash
bash setup.sh              # clone filecoin-pay at the pinned commit, copy src/ and lib/
forge test                 # invariants (64 runs / 60 depth) + properties
```

For a deeper campaign:

```bash
make deep                  # 300 runs x 150 depth, fail-on-revert on
make properties            # stateless properties only
```

`setup.sh` is idempotent; delete `.vendor/` to re-fetch.

## Repository layout

```
setup.sh                       fetch + pin upstream sources
foundry.toml                   solc 0.8.30, via-ir (same as upstream), invariant defaults
test/invariant/PaymentsHarness.sol    read-only subclass exposing internal storage
test/invariant/PaymentsHandler.sol    stateful handler, ghost accounting, coverage counters
test/invariant/PaymentsInvariants.t.sol   INV-1 … INV-8
test/invariant/PaymentsProperties.t.sol   stateless fuzz properties
```

## Scope and limits

- **In scope:** FilecoinPayV1 on a standard EVM. FEVM-specific execution (actor model,
  `FVMPay` native FIL path, the fee auction's `block.timestamp` behaviour, precompiles) is
  covered by unit-level reasoning in the follow-up milestones, not by this harness; a
  Calibration-fork suite is the next step.
- **Out of scope:** USDFC (Liquity-style CDP) and Solstice; those need their own handlers
  because their state machines are unrelated to payment rails.
- The harness tests the code at the pinned commit. It is not a substitute for an audit and
  makes no claim about deployment configuration.

## Responsible disclosure

If you maintain Filecoin Pay and want the two reproductions, or if you are a reviewer who
needs them for evaluation, open an issue and we will share them privately. Please do not
publish details derived from this suite until the maintainers have had a chance to triage.

## License

MIT (tests only; upstream Filecoin Pay is dual-licensed MIT + Apache-2.0).
