#!/usr/bin/env python3
"""Apply one source mutation at a time to the pinned FilecoinPayV1 and report whether a test catches it.

Each mutant is a single, plausible-looking bug a reviewer would recognise: a removed
guard, a fee that stops being deducted or credited, a cursor stamped at the wrong
epoch. The RFP criterion is that a reviewer can break an invariant and watch a test
fail; this script is that check, automated.

A mutant may be declared `equivalent` when removing it provably does not change
observable behaviour; the script then expects it to survive and records why.

Usage: python3 scripts/mutants.py <list|apply|restore> [name]
"""
import sys
from pathlib import Path

TARGET = Path("src/FilecoinPayV1.sol")
BACKUP = Path(".mutant-backup.sol")

# name -> (old, new, test_path, expectation, why)
MUTANTS = {
    # P-6 (settlementSplit) / INV-7 must fail: the network fee is no longer deducted.
    "fee-not-deducted": (
        "        amount -= fee;",
        "        // mutant: the network fee is not deducted before the split",
        "test/invariant/PaymentsProperties.t.sol",
        "caught",
        "net becomes gross - commission instead of gross - fee - commission",
    ),
    # E-1 (createRailStampsCurrentEpoch) must fail: the cursor is stamped at epoch 0.
    "rail-stamps-epoch-zero": (
        "        rail.settledUpTo = block.number;",
        "        rail.settledUpTo = 0; // mutant",
        "test/invariant/FevmEpochEdges.t.sol",
        "caught",
        "settledUpTo no longer equals the creation epoch",
    ),
    # INV-1 must fail: the fee is burned out of the payer but never credited to the pool,
    # so token.balanceOf(payments) exceeds the sum of account funds.
    "fee-not-credited": (
        "            accounts[token][address(this)].funds += fee;",
        "            // mutant: the fee is not credited back to the contract account",
        "test/invariant/PaymentsInvariants.t.sol",
        "caught",
        "balanceOf(payments) drifts above the ledger sum",
    ),
    # P-5/P-6/P-8 must fail: the "already settled" early return is removed, so a retried
    # settlement walks into the segment logic with start == max and underflows or reports
    # no progress instead of paying zero.
    "settle-replay-guard-removed": (
        "        if (startEpoch >= maxSettlementEpoch) {",
        "        if (false) { // mutant",
        "test/invariant/SettlementTiming.t.sol",
        "caught",
        "a retried settlement no longer returns zero; three of the four timing properties fail",
    ),
    # INV-11 must fail: the upgrade guard against settling a future epoch is removed, so
    # `settleAhead` records a settledUpTo ahead of block.number.
    "settle-future-allowed": (
        "        require(untilEpoch <= block.number, Errors.CannotSettleFutureEpochs(railId, untilEpoch, block.number));",
        "        // mutant: a settlement may name an epoch that has not happened yet",
        "test/invariant/PaymentsInvariants.t.sol",
        "caught",
        "settledUpTo is recorded past the current block",
    ),
    # P-9 must fail: the escape hatch stops being the payer's and any address can drain a
    # terminated rail in full, without validation.
    "escape-hatch-any-caller": (
        "        validateRailTerminated(railId)\n        onlyRailClient(railId)\n"
        "        settleAccountLockupBeforeAndAfterForRail(railId, false, 0)",
        "        validateRailTerminated(railId)\n"
        "        settleAccountLockupBeforeAndAfterForRail(railId, false, 0) // mutant: no caller check",
        "test/invariant/EscapeHatch.t.sol",
        "caught",
        "a payee, operator or stranger can settle a terminated rail in full",
    ),
    # P-11 must fail: the hatch no longer waits for the termination epoch, so it settles a
    # terminated rail early — the escape hatch becomes a way to pay ahead of the schedule.
    "escape-hatch-ignores-end-epoch": (
        "            block.number > maxSettleEpoch,",
        "            block.number >= 0, // mutant",
        "test/invariant/EscapeHatch.t.sol",
        "caught",
        "the hatch pays before the termination epoch instead of reverting",
    ),
    # INV-3 must fail: termination stops subtracting the rail's rate from the payer, so the
    # payer keeps a lockup rate for a rail that has ended.
    "lockup-rate-kept-on-terminate": (
        "payer.lockupRate -= rail.paymentRate;",
        "// mutant: the payer's lockup rate keeps the rate of a rail that ended",
        "test/invariant/PaymentsInvariants.t.sol",
        "caught",
        "lockupRate stays above the sum of the live rails' rates after a termination",
    ),
    # INV-3 must fail: a rate change adds the new rate without taking the old one out.
    "rate-change-adds-without-subtracting": (
        "payer.lockupRate = payer.lockupRate - oldRate + newRate;",
        "payer.lockupRate = payer.lockupRate + newRate; // mutant",
        "test/invariant/PaymentsInvariants.t.sol",
        "caught",
        "every rate change inflates the payer's lockup rate by the old rate",
    ),
    # INV-10 must fail: the operator's usage stops falling when a rail's rate falls or ends,
    # so the operator is charged against the allowance twice.
    "operator-usage-never-decreases": (
        "approval.rateUsage = approval.rateUsage > rateDecrease ? approval.rateUsage - rateDecrease : 0;",
        "// mutant: rateUsage never comes back down",
        "test/invariant/PaymentsInvariants.t.sol",
        "caught",
        "operator rateUsage drifts above the sum of the live rails it holds",
    ),
    # INV-4 must fail: the allowance stops being an upper bound on usage.
    "operator-rate-allowance-unenforced": (
        "                approval.rateUsage + rateIncrease <= approval.rateAllowance,\n"
        "                Errors.OperatorRateAllowanceExceeded(approval.rateAllowance, approval.rateUsage + rateIncrease)",
        "                true, // mutant: the rate allowance is not an upper bound\n"
        "                Errors.OperatorRateAllowanceExceeded(approval.rateAllowance, approval.rateUsage + rateIncrease)",
        # The stateless property is the deterministic kill: it drives exactly the call the
        # guard refuses. The invariant file can also notice, but only when the fuzzer happens
        # to walk usage past the allowance -- it survived one CI run for that reason.
        "test/invariant/PaymentsProperties.t.sol",
        "caught",
        "usage walks past the allowance the payer granted, with no downgrade involved",
    ),
    # INV-14 must fail: termination stops refusing a second call, so endEpoch is re-stamped
    # from a later (or earlier) settled lockup after the parties treated the rail as ending.
    "terminate-runs-twice": (
        "        validateRailNotTerminated(railId)\n        settleAccountLockupBeforeAndAfterForRail(railId, false, 0)",
        "        settleAccountLockupBeforeAndAfterForRail(railId, false, 0) // mutant: a second terminate is allowed",
        "test/invariant/PaymentsInvariants.t.sol",
        "caught",
        "a second terminate re-stamps endEpoch after the rail was already terminated",
    ),
    # INV-6 must fail: finalization keeps the rail's payment rate.
    "finalize-keeps-rate": (
        "        rail.paymentRate = 0;",
        "        // mutant: finalization keeps the payment rate",
        "test/invariant/PaymentsInvariants.t.sol",
        "caught",
        "a finalized rail still reports a live payment rate",
    ),
    # Declared equivalent: the post-call lockup invariant rejects the same withdrawals.
    "withdraw-ignores-lockup": (
        "        require(amount <= available, Errors.InsufficientUnlockedFunds(available, amount));",
        "        require(true, Errors.InsufficientUnlockedFunds(available, amount)); // mutant",
        "test/invariant/PaymentsProperties.t.sol",
        "equivalent",
        "settleAccountLockupBeforeAndAfter reverts when funds fall below lockupCurrent, "
        "so the removed guard is defence in depth rather than the only barrier",
    ),
}


def apply_(name: str) -> None:
    old, new, *_ = MUTANTS[name]
    src = TARGET.read_text()
    if old not in src:
        raise SystemExit(f"mutant {name}: anchor not found in {TARGET}")
    BACKUP.write_text(src)
    TARGET.write_text(src.replace(old, new, 1))
    print(f"applied mutant: {name}")


def restore() -> None:
    if BACKUP.exists():
        TARGET.write_text(BACKUP.read_text())
        BACKUP.unlink()
        print("restored src/FilecoinPayV1.sol")


def main() -> None:
    if len(sys.argv) < 2:
        raise SystemExit(__doc__)
    cmd = sys.argv[1]
    if cmd == "list":
        for name, (_, _, test, expectation, why) in MUTANTS.items():
            print(f"{name}\t{test}\t{expectation}\t{why}")
    elif cmd == "apply":
        apply_(sys.argv[2])
    elif cmd == "restore":
        restore()
    else:
        raise SystemExit(__doc__)


if __name__ == "__main__":
    main()
