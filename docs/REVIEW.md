# Reviewer map — RFP 1 scope, coverage, and what is not covered

The RFP asks for "new tests in the gaps" against Solstice, USDFC and Filecoin
Pay, with responsible disclosure before public reporting. This file states what
this repository actually covers today, so a reviewer can judge the gap between
the artefact and the promise without reading the whole suite.

## What exists

| RFP asks for | Status | Where |
| --- | --- | --- |
| Invariant/property fuzzing with Foundry | **done** for FilecoinPayV1 | `test/invariant/PaymentsInvariants.t.sol`, `PaymentsProperties.t.sol` |
| Coverage of Filecoin Pay v1 | **done**, pinned `04ded6a` | `setup.sh` |
| FEVM-specific edge cases | **epoch semantics done**, other cases partial: `test/invariant/FevmEpochEdges.t.sol` pins the creation epoch, exact settlement over gaps up to 1e9 epochs, identical behaviour near the int64 ceiling, and a loud revert when epoch arithmetic would overflow; no precompile or actor-model case yet | `FevmEpochEdges.t.sol`, `PaymentsHandler.sol` |
| Targets: Solstice and USDFC | **not yet** — the campaign is planned as milestone 2 | — |
| Echidna / Medusa | **not yet** — Foundry invariant only | — |
| Settlement timing and the payer's escape hatch | **done** — the two paths a settlement crank and a stuck rail actually use | `SettlementTiming.t.sol`, `EscapeHatch.t.sol` |
| Responsible disclosure of findings | **done** for two observations | §Disclosure |

## The campaign, as run

* 8 invariants, 300 runs × 150 depth = **45,000 calls**, zero undetected
  reverts (`evidence/campaign-2026-12-11.txt`).
* 6 stateless properties at 256 fuzz runs each.
* 4 FEVM epoch properties at 256 fuzz runs each (`FevmEpochEdges.t.sol`).
* 4 settlement-timing properties at 256 runs each (`SettlementTiming.t.sol`): an epoch
  settles once, a replay pays zero, settlement never rewinds, and a terminated rail stops
  at `endEpoch`.
* 5 escape-hatch properties at 256 runs each (`EscapeHatch.t.sol`): only the payer, only a
  terminated rail, only after `endEpoch`, paid in full through a validator that reverts, and
  not replayable.
* Mutation check: 6 mutants caught, 1 documented as equivalent (`scripts/mutants.py`).
* A clean checkout reproduces both with `bash setup.sh && forge test`.

## Disclosure

Two observations were found by targeted reading after the campaign, not by the
invariants themselves:

* **F-1 (Low)** — the final `settleRail` call on an already-terminated rail
  returns `finalSettledEpoch = 0` instead of the epoch it settled to, because
  `finalizeTerminatedRail` zeroes the struct before the return tuple is
  evaluated.
* **F-2 (Informational)** — `createRail` stamps `settledUpTo = block.number`
  even when the payer's lockup lags, so a rail can be terminated with
  `endEpoch < settledUpTo` and has no settleable segment.

Both were reproduced against the pinned commit **and** against upstream `main`
on 2026-12-11 (both still present), then disclosed by email to `security@fil.org`
with `contact@filoz.org` copied, with the reproduction attached and a request to
keep the report private until coordinated. The reproduction is deliberately not
in this public repository; it is available to the maintainers on request.

## What this does **not** claim

* It is not a full audit; it is one independent view of the gaps the
  maintainers' own unit tests do not reach.
* Solstice and USDFC are not covered here yet. Any reviewer should read the
  milestone plan, not this table, for when they will be.
* The invariants found no violations in Filecoin Pay. That is a statement about
  the invariants chosen, not a proof of correctness.

## Reproduce

```bash
bash setup.sh       # fetches FilOzone/filecoin-pay at 04ded6a
forge test          # 8 invariants + 6 properties
```
