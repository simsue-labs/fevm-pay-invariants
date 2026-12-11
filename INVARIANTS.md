# INVARIANTS.md — what each property means, and where it could break

The suite asserts properties of the *observable* contract state, not of individual
functions. Each invariant below is paired with the code path that could violate it, so a
failure points at a mechanism rather than at "something is wrong".

Upstream reference: `SPEC.md` (accounts, rails, lockup, validators, operators), pinned at
`04ded6a`.

## INV-1 — Exact solvency

```
token.balanceOf(address(payments)) == Σ funds over every account
```

Every credit path in `FilecoinPayV1` is internal: `deposit` moves tokens in and credits
`accounts[token][to].funds`; `withdraw` debits; settlements move value between accounts;
network fees are credited to `accounts[token][address(this)]`. Therefore the contract's
ERC-20 balance and the sum of internal balances must be **equal**, not merely ordered.

Where it breaks: a `transferIn`/`transferOut` path that credits the requested amount while
moving a different amount. `transferIn` measures the delta, which protects the fee-on-transfer
case; the invariant pins that behaviour for the plain-token case and would catch a future
optimisation that stops measuring.

## INV-2 — Lockup never exceeds balance

Guarded inside the contract (`performSettlementCheck`, `settleAccountLockup`,
`_settleSegmentGross`), so this invariant mostly proves the guards are reachable and
consistent under arbitrary sequences. It is the precondition for INV-1 to be meaningful:
a lockup larger than the balance would have to be backed by nothing.

## INV-3 — `lockupRate` equals the sum of live rail rates

`lockupRate` is not derived on read; it is incrementally adjusted by
`modifyRailPayment` (+new, −old), and reduced by `terminateRail`, and abandoned when a rail
is finalized. A single missed adjustment leaves the account over- or under-locked forever,
and — because `settleAccountLockup` consumes `lockupRate × elapsed` — it also changes how
much of the payer's balance the protocol treats as committed.

The invariant sums `paymentRate` over rails whose `from` matches and whose `endEpoch == 0`
(live). Terminated rails are excluded on purpose: termination removes the rate from the
account at the end of the grace period, so the sum must follow.

## INV-4 — Operator usage stays inside the allowance

`updateOperatorRateUsage` / `updateOperatorLockupUsage` enforce
`usage + increase <= allowance` on every increase and reduce usage on decreases. The only
way usage can legitimately exceed allowance is a payer lowering the allowance afterwards;
the handler records that downgrade and the invariant is asserted only before it.

The interesting direction is the *decrease* branch, where usage is clamped at zero rather
than subtracting the excess. A clamp silently forgets an offset, which is why the paired
question — "does usage still describe the rails that exist?" — is asserted as its own
invariant: **INV-10** (`invariant_operatorUsageMatchesLiveRails`) compares `rateUsage` with
the sum of the live rails the operator holds. INV-4 alone would let a clamped counter drift
upward forever without ever crossing the allowance.

## INV-5 — Settlement is monotone and bounded

`settledUpTo` is the rail's watermark. It must never decrease; a decrease would allow the
same epochs to be paid twice. For terminated rails the bound is
`max(endEpoch, settledUpTo at termination)` rather than `endEpoch` alone, because
`terminateRail` derives `endEpoch` from `lockupLastSettledAt + lockupPeriod`, and the
watermark can already sit ahead of that when the payer's lockup lags. The relation between
those two values is one of the disclosed observations, not asserted as an invariant.

## INV-6 — A finalized rail is empty

`_zeroOutRail` clears token, parties, operator, validator, rate, lockup, watermark and
`endEpoch`, which is what makes `validateRailActive` ( `from == 0` ) reject later calls.
The invariant proves no term survives finalization, in particular no residual `paymentRate`
that INV-3 would otherwise have to count.

## INV-7 — Settlement split is exact

`calculateAndPayFees` takes a ceiling 0.5% network fee, then a commission in basis points of
the post-fee amount, and leaves the remainder to the payee. INV-7 asserts
`gross == net + commission + fee` on the ghost ledger built from the handler's calls, so a
rounding change in any of the three terms fails the run instead of quietly shifting value.

## INV-8 — Supply conservation

Tokens only enter through `MockERC20.mint` in the handler and leave only through the tracked
holders. If any path sends tokens to an address outside the tracked set (a hard-coded sink,
a swap, a bridge), the equality breaks. This is the "no hidden sink" property.

## INV-10 — The operator's usage equals the rails it holds

`INV-3` pins the payer's side of the same sum: the account's `lockupRate` must equal the
payment rates of the payer's live rails. `INV-10` pins the operator's side:
`approval.rateUsage` must equal the sum of `paymentRate` over the live rails where
`from = payer` and `operator = the approved operator`. The allowance is enforced against
`rateUsage`, so a rate change that updates the rail and not the approval (or the reverse)
either leaves the operator unable to bill a rail it holds or lets it bill past the
allowance the payer granted.

Where it breaks: `modifyRailPayment` computing the usage delta from the new rate instead of
the difference, a termination that leaves the rate in `rateUsage`, or a rail created under
one operator and modified under another. None of those change any balance, so only a
relation between two records catches them.

## INV-11 — No settlement into the future

`rail.settledUpTo <= block.number` for every rail, at every point in a sequence.

INV-5 only orders a rail against itself (`settledUpTo` never decreases), so a settlement that
recorded an epoch which has not happened yet would still pass it. The contract checks the
request (`CannotSettleFutureEpochs`) and re-checks the validator's answer
(`ValidatorSettledBeyondSegmentEnd`); this invariant is the state-level version of both, and it
also covers the escape hatch, where the target epoch comes from `endEpoch` rather than from the
caller.

## INV-12 — A live rail never outruns its payer's lockup rate

For a rail that is neither finalized nor terminated, `paymentRate <= payer.lockupRate`.

INV-3 compares a sum to a sum, so two rails whose rates drifted in opposite directions would
still add up. This is the per-rail inequality underneath it: the payer's `lockupRate` includes
every live rail's rate, so no single rail can be larger. It fails if `modifyRailPayment` adds
the new rate to the payer's lockup rate instead of the difference.

## INV-13 — The fee account holds exactly the fees charged

`accounts[token][address(this)].funds` equals the sum of the fees every settlement reported.

The contract credits the network fee to its own account and starts a fee auction with it; the
auction is not exercised by this harness, and nobody deposits to that account on purpose, so the
balance is a running total of the fees the settlements charged. INV-7 checks that each split
adds up; INV-13 checks that the fee part actually arrived in the account it was credited to.

## INV-14 — A terminated rail's end epoch never moves

Once `terminateRail` stamps `endEpoch`, the value stays for the life of the rail.

The handler already refuses a second termination inside the call and records the epoch it saw;
this reads it back after arbitrary sequences, so a path that rewrites `endEpoch` later — a
settlement, a lockup change on a terminated rail, a rate change before the end epoch — is
caught even when nothing in the balance changes.

## INV-9 — The handler never observes a violation (differential)

INV-1 to INV-8 read the contract's state from outside. INV-9 reads the *handler's* own
expectations: before each call the handler computes what the contract should do — gross to
net, commission, network fee, direction of every balance move — and after the call compares
it with the effect it actually measured. The first disagreement is stored as a string and
INV-9 asserts that string is empty.

That is a different kind of test from the others, and it exists because they can all pass
while a path is still wrong: a settlement that moves the right total between the right
accounts but splits it differently from the declared commission rate leaves INV-1 (solvency)
and INV-7 (split conserved) intact only if the split is conserved *with itself*. INV-9 pins
the split to the contract's own inputs, so a change in `commissionRateBps` handling or in
the post-fee base fails here even when every total still adds up.

Where it breaks: `_settleSegmentGross` computing the commission on the gross instead of the
post-fee amount, a one-time payment crediting the payee's net twice, or a settlement whose
reported epoch disagrees with the range it actually paid. Those are exactly the paths the
unit tests reach in isolation, and the sequences here reach them in combination.


## Timing properties (P-5 … P-8) — `test/invariant/SettlementTiming.t.sol`

The stateful suite proves balances add up; it cannot easily isolate *how many times* the
same epoch may be paid, which is the double-payment risk a settlement crank creates when it
is retried. These four properties pin the timing path:

| id | property | mechanism it protects |
| --- | --- | --- |
| P-5 | settling the same `untilEpoch` twice pays zero the second time, moves no balance and charges no fee | `settleRailInternal`'s `startEpoch >= maxSettlementEpoch` early return — the only thing between a retried crank and a double payment |
| P-6 | a settlement cannot be rewound: asking for an earlier epoch pays zero and leaves `settledUpTo` where it was | the same guard, read as monotonicity of `settledUpTo` |
| P-7 | a terminated rail pays only the railed range, never past `endEpoch`, and a second call reverts rather than silently paying again | `maxSettlementEpoch = min(untilEpoch, endEpoch)` + `finalizeTerminatedRail` |
| P-8 | `lockupCurrent <= funds` and the contract's token balance is unchanged across a settle replay | the precondition INV-1 needs, held for the timing path |

Measured (2026-12-11, local): all four pass at 256 fuzz runs each. Removing the
`startEpoch >= maxSettlementEpoch` guard turns **three of the four** red
(`NoProgressInSettlement`, an arithmetic underflow, and the replay assertions), so the
properties bite where it matters; P-7 stays green because the terminated path reaches the
same guarantee through `endEpoch` rather than through the guard, which is why both exist.

## Escape-hatch properties (P-9 … P-13) — `test/invariant/EscapeHatch.t.sol`

`settleTerminatedRailWithoutValidation` skips the validator *by design* — it is the way a
rail whose validator cannot answer still gets paid. Skipping validation is therefore not a
bug to test; the guards around it are the whole safety argument, and these five properties
pin them.

| id | property | mechanism it protects |
| --- | --- | --- |
| P-9 | only the rail's payer may call it; payee, operator and a stranger all revert `OnlyRailClientAllowed` | `onlyRailClient(railId)` — without it any address could drain a terminated rail in full |
| P-10 | a live rail cannot use it: the call reverts `RailNotTerminated` | `validateRailTerminated` — the hatch is not a way to bypass validation on a running rail |
| P-11 | it reverts `CannotSettleTerminatedRailBeforeMaxEpoch` at `endEpoch` and settles exactly to `endEpoch` after | the `block.number > maxSettleEpoch` require — the hatch cannot pay ahead of the termination schedule |
| P-12 | a validator that reverts on every `validatePayment` stops `settleRail` but not the hatch, which pays `rate x (endEpoch - start)` with `net + commission + fee = gross` and finalises the rail | the point of the hatch, and that skipping validation does not skip the fee split or the ledger |
| P-13 | the hatch cannot be replayed: a second call reverts and moves no balance | `finalizeTerminatedRail` zeroing the rail |

Ledger detail the tests make explicit: settlement moves *accounted* funds, not tokens. The
payer is charged the gross, the payee credited net, the fee account holds the fee, and the
contract's token balance is unchanged until somebody withdraws — so a reviewer looking for
a token transfer at settlement time is looking in the wrong place.

Measured (2026-12-11, local): all five pass at 256 fuzz runs each. Two mutants were added
for them — removing `onlyRailClient` and neutralising the end-epoch require.

The mutation campaign now covers thirteen separate ways to break the contract, one per
relation rather than one per test file: the fee deducted but not credited (INV-1), the
epoch cursor stamped at zero (INV-5), the network fee not deducted from a split (INV-7),
the replay guard removed (P-5/P-6/P-8), a settlement allowed into the future (INV-11), the
escape hatch opened to any caller and allowed to pay past `endEpoch` (P-9, P-11), the
payer's `lockupRate` keeping the rate of a terminated rail and inflated by a rate change
(INV-3), the operator's `rateUsage` never coming back down and walking past its allowance
(INV-10, INV-4), a second termination re-stamping `endEpoch` (INV-14) and a finalized rail
keeping its rate (INV-6). One declared-equivalent mutant remains: removing the withdrawal's
lockup check is caught anyway by the post-call lockup assertion.

`scripts/check_docs.py` counts the rows in `scripts/mutants.py` and fails if the tally in
this sentence disagrees with them (13 caught, 1 equivalent overall), so this number cannot
go stale the way a typed one does.

## Deliberate non-invariants

- **`lockupCurrent == Σ (lockupFixed + paymentRate × lockupPeriod)`** — false by design:
  `lockupCurrent` accrues with time through `settleAccountLockup` while the per-rail formula
  describes the target lockup; they differ between settlements.
- **`rateUsage == Σ live rail rates` — formerly here, now INV-10.** The decrease branch
  clamps rather than subtracts, and that clamp is exactly why the relation is asserted:
  INV-4 (usage ≤ allowance) cannot see a counter that drifts upward while staying under the
  allowance, and INV-10 can.
- **`endEpoch >= settledUpTo`** — false at termination when the payer's lockup lags, see
  INV-5 and `TerminationLag.t.sol`, which pins the derivation and the zero-length window it
  can produce.
