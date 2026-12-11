# The second and third engines

Two things about this harness are worth checking with something other than Foundry's own
fuzzer: that the invariants hold when the call sequence is chosen by a different search, and
that the properties are sensitive — a broken invariant must fail. Both tools below run the
same contract, `test/echidna/EchidnaProperties.sol`, which drives the payment contract through
a client bot and an operator bot (neither tool has cheatcodes, so each role is a contract that
calls the payment contract as itself).

Reproduce: `bash setup.sh`, then `make echidna` and `make medusa` (each target downloads its
tool; see `echidna.yaml` and `medusa.json` for the compilation settings, which pin solc 0.8.30
and the same via-ir optimiser run `forge` uses).

## Echidna 2.4.0

```
echidna test/echidna/EchidnaProperties.sol --contract EchidnaProperties --config echidna.yaml
```

```
echidna_solvency: passing
echidna_usage_matches_the_live_rail: passing
echidna_settlement_within_end: passing
echidna_lockup_is_backed: passing
Unique instructions: 13759
Seed: 6777276951107183878
Total calls: 50250
```

Echidna advances the block number between transactions, which is what gives the settlement and
termination properties anything to settle. Sensitivity: the first recorded run falsified
`echidna_settlement_within_end` — a rail with no lockup period can be terminated at an epoch
behind its own `settledUpTo` (finding F-2) — and the property now carries that exception
explicitly instead of the engine being tuned until it agreed.

## Medusa 1.5.1

```
medusa fuzz --config medusa.json
```

```
⇾ Test summary: 15 test(s) passed, 0 test(s) failed
```

Medusa 1.5.1 does not evaluate a bool-returning `echidna_*` function as a property in this
configuration; it runs it as an assertion test, which only fails on a revert. So every handler
in the contract re-checks the same four claims with `assert`, and Medusa's own search is what
checks them. Sensitivity: with `echidna_solvency()` forced to return false, Medusa reported
`[FAILED] Assertion Test: EchidnaProperties.withdraw(uint256)`; with the real predicate it
reports 15 passed and 0 failed.

## What this does not claim

Neither tool replaces the Foundry campaign: both see one rail at a time and a smaller set of
claims, and a search result is not a proof. They answer one question the Foundry suite cannot
answer about itself — does it pass only because of the way its own handler drives the contract?
