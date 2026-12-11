// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.27;

import {Test} from "forge-std/Test.sol";
import {console2} from "forge-std/console2.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {PaymentsHarness} from "./PaymentsHarness.sol";
import {PaymentsHandler} from "./PaymentsHandler.sol";
import {MockERC20} from "../../upstream/mocks/MockERC20.sol";
import {MockValidator} from "../../upstream/mocks/MockValidator.sol";
import {FilecoinPayV1} from "../../src/FilecoinPayV1.sol";

/// @title FilecoinPayV1 stateful invariants
/// @notice Properties that must hold after *any* sequence of public calls:
///   INV-1  exact solvency: the contract's token balance equals the sum of every
///          internal account balance (no funds minted or lost by the ledger),
///   INV-2  a payer's lockup never exceeds their internal balance,
///   INV-3  a payer's lockupRate equals the sum of payment rates of its live rails,
///   INV-4  operator rate/lockup usage never exceeds the allowance the payer set,
///   INV-5  settlement is monotone (settledUpTo never decreases, never exceeds endEpoch),
///   INV-6  a finalized rail holds no terms and no rate,
///   INV-7  every settlement splits gross into payee + commission + network fee exactly,
///   INV-8  no value leaves the system: total supply is conserved across holders,
///   INV-9  the handler's own expected split matches what the contract did (differential),
///   INV-10 the operator's rate usage equals the live rails it holds,
///   INV-11 no rail is ever settled into the future,
///   INV-12 a live rail's rate never exceeds its payer's lockup rate,
///   INV-13 the fee account holds exactly the fees the settlements charged,
///   INV-14 a terminated rail's end epoch never moves afterwards.
contract PaymentsInvariantsTest is Test {
    PaymentsHarness internal pay;
    MockERC20 internal token;
    MockValidator internal validator;
    PaymentsHandler internal handler;

    address[2] internal payers;
    address internal payee;
    address internal operator;
    address internal feeRecipient;

    function setUp() public {
        vm.roll(1_000);
        pay = new PaymentsHarness();
        token = new MockERC20("Mock USD", "MUSD");
        validator = new MockValidator(MockValidator.ValidatorMode.STANDARD);
        handler = new PaymentsHandler(pay, token, validator);

        payers[0] = handler.payers(0);
        payers[1] = handler.payers(1);
        payee = handler.payee();
        operator = handler.operator();
        feeRecipient = handler.feeRecipient();

        // Start from a realistic state: both payers have approved the operator with
        // allowances large enough that the fuzzer can explore increases, decreases and
        // exhaustion without being stuck at zero.
        for (uint256 i = 0; i < 2; i++) {
            vm.prank(payers[i]);
            pay.setOperatorApproval(
                IERC20(address(token)), operator, true, 1e15, 1e21, 2_000
            );
        }

        targetContract(address(handler));
    }

    // ------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------

    function _holders() internal view returns (address[7] memory h) {
        h[0] = payers[0];
        h[1] = payers[1];
        h[2] = payee;
        h[3] = operator;
        h[4] = feeRecipient;
        h[5] = address(pay);
        h[6] = address(0); // never holds, kept for an explicit zero check
    }

    function _railsOf(address payer) internal view returns (uint256 expectedRate) {
        uint256 last = handler.lastRailId();
        for (uint256 id = 1; id <= last; id++) {
            FilecoinPayV1.Rail memory r = pay.railOf(id);
            if (r.from == payer && r.endEpoch == 0) {
                expectedRate += r.paymentRate;
            }
        }
    }

    // ------------------------------------------------------------------
    // Invariants
    // ------------------------------------------------------------------

    /// INV-1
    function invariant_solvency() public view {
        address[7] memory h = _holders();
        uint256 sum;
        for (uint256 i = 0; i < h.length; i++) {
            sum += pay.accountOf(IERC20(address(token)), h[i]).funds;
        }
        assertEq(token.balanceOf(address(pay)), sum, "INV-1: contract balance != sum of internal accounts");
    }

    /// INV-2
    function invariant_lockupWithinFunds() public view {
        address[7] memory h = _holders();
        for (uint256 i = 0; i < h.length; i++) {
            FilecoinPayV1.Account memory a = pay.accountOf(IERC20(address(token)), h[i]);
            assertLe(a.lockupCurrent, a.funds, "INV-2: lockup exceeds funds");
        }
    }

    /// INV-3
    function invariant_lockupRateMatchesLiveRails() public view {
        for (uint256 i = 0; i < 2; i++) {
            FilecoinPayV1.Account memory a = pay.accountOf(IERC20(address(token)), payers[i]);
            uint256 expected = _railsOf(payers[i]);
            assertEq(a.lockupRate, expected, "INV-3: payer lockupRate != sum of live rail rates");
        }
    }

    /// INV-4
    /// A payer can deliberately lower an allowance below the usage already granted to
    /// live rails (the rails keep running). Before any such downgrade, usage must never
    /// exceed the payer's cap.
    function invariant_operatorUsageWithinAllowance() public view {
        for (uint256 i = 0; i < 2; i++) {
            FilecoinPayV1.OperatorApproval memory ap =
                pay.approvalOf(IERC20(address(token)), payers[i], operator);
            if (!ap.isApproved || handler.allowanceLowered(payers[i])) continue;
            assertLe(ap.rateUsage, ap.rateAllowance, "INV-4: rateUsage above rateAllowance");
            assertLe(ap.lockupUsage, ap.lockupAllowance, "INV-4: lockupUsage above lockupAllowance");
        }
    }

    /// INV-10
    /// The operator's own accounting: `rateUsage` must equal the sum of the payment
    /// rates of the live rails that operator holds for that payer. INV-3 pins the
    /// payer's side of the same sum; this pins the operator side, which is what the
    /// allowance is enforced against. A rate change that updates one and not the
    /// other leaves the operator either unable to bill a rail it holds or able to
    /// bill past the allowance the payer granted.
    function invariant_operatorUsageMatchesLiveRails() public view {
        for (uint256 i = 0; i < 2; i++) {
            address who = payers[i];
            FilecoinPayV1.OperatorApproval memory ap =
                pay.approvalOf(IERC20(address(token)), who, operator);
            uint256 last = handler.lastRailId();
            uint256 expected;
            for (uint256 id = 1; id <= last; id++) {
                FilecoinPayV1.Rail memory r = pay.railOf(id);
                if (r.from == who && r.operator == operator && r.endEpoch == 0) {
                    expected += r.paymentRate;
                }
            }
            assertEq(ap.rateUsage, expected, "INV-10: operator rateUsage != sum of live rail rates");
        }
    }

    /// INV-5
    function invariant_settlementMonotone() public view {
        uint256 last = handler.lastRailId();
        for (uint256 id = 1; id <= last; id++) {
            FilecoinPayV1.Rail memory r = pay.railOf(id);
            if (r.from == address(0)) continue; // finalized: terms are zeroed
            assertGe(r.settledUpTo, handler.ghostLast(id), "INV-5: settledUpTo moved backwards");
            if (r.endEpoch != 0) {
                // Termination sets endEpoch from the payer's (possibly lagging) settled
                // lockup, so endEpoch can sit behind the rail's settledUpTo. Settlement
                // must never advance past whichever of the two is later.
                PaymentsHandler.Ghost memory g = handler.ghostOf(id);
                uint256 boundEpoch =
                    r.endEpoch > g.settledUpToAtTermination ? r.endEpoch : g.settledUpToAtTermination;
                assertLe(r.settledUpTo, boundEpoch, "INV-5: settled past the rail's end");
            }
        }
    }

    /// INV-6
    function invariant_finalizedRailIsEmpty() public view {
        uint256 last = handler.lastRailId();
        for (uint256 id = 1; id <= last; id++) {
            FilecoinPayV1.Rail memory r = pay.railOf(id);
            if (!handler.ghostCreated(id)) continue;
            if (r.from != address(0)) continue;
            assertEq(r.paymentRate, 0, "INV-6: finalized rail keeps a payment rate");
            assertEq(r.lockupFixed, 0, "INV-6: finalized rail keeps fixed lockup");
            assertEq(r.settledUpTo, 0, "INV-6: finalized rail keeps settledUpTo");
            assertEq(r.endEpoch, 0, "INV-6: finalized rail keeps endEpoch");
        }
    }

    /// INV-7 (ghost-accumulated, per rail)
    function invariant_settlementSplitConserved() public view {
        uint256 last = handler.lastRailId();
        for (uint256 id = 1; id <= last; id++) {
            PaymentsHandler.Ghost memory g = handler.ghostOf(id);
            if (!g.created) continue;
            assertEq(g.gross, g.net + g.commission + g.fee, "INV-7: gross != net + commission + fee");
        }
    }

    /// INV-8
    function invariant_supplyConserved() public view {
        address[7] memory h = _holders();
        uint256 sum;
        for (uint256 i = 0; i < 6; i++) {
            sum += token.balanceOf(h[i]);
        }
        assertEq(token.totalSupply(), sum, "INV-8: tokens left the tracked holder set");
    }

    /// Coverage breadcrumb: prints the per-action success counts for the run.
    function afterInvariant() public view {
        console2.log("rails created     ", handler.createdRails());
        console2.log("deposits ok       ", handler.depositsOk());
        console2.log("withdrawals ok    ", handler.withdrawalsOk());
        console2.log("approvals ok      ", handler.approvalsOk());
        console2.log("rate changes ok   ", handler.rateChangesOk());
        console2.log("lockup changes ok ", handler.lockupChangesOk());
        console2.log("settles ok        ", handler.settlesOk());
        console2.log("one-time pays ok  ", handler.oneTimePaymentsOk());
        console2.log("terminations ok   ", handler.terminationsOk());
        console2.log("escape-hatch ok   ", handler.escapeHatchSettlesOk());
        console2.log("caught reverts    ", handler.reverts());
    }

    /// Handler-observed violations (split, direction, credit mismatches)
    function invariant_noObservedViolation() public view {
        assertEq(handler.violation(), "", "handler observed a settlement invariant violation");
    }

    /// INV-11
    /// A settlement may ask for any epoch; the contract must refuse to record one that has not
    /// happened yet. Nothing else in the suite looks at the clock: INV-5 only checks the rail's
    /// own ordering, so a settlement that ran ahead of `block.number` would still be monotone.
    function invariant_neverSettlesTheFuture() public view {
        uint256 last = handler.lastRailId();
        for (uint256 id = 1; id <= last; id++) {
            FilecoinPayV1.Rail memory r = pay.railOf(id);
            assertLe(r.settledUpTo, block.number, "INV-11: a rail settled past the current block");
        }
    }

    /// INV-12
    /// The payer's lockup rate is the sum over its live rails (INV-3), which only holds if no
    /// single rail can carry more than the sum — i.e. a live rail's rate never exceeds the
    /// payer's rate. A rate change that updated the rail and not the payer would break this
    /// before it broke INV-3, because INV-3 compares a sum to a sum.
    function invariant_liveRailRateWithinPayerLockupRate() public view {
        uint256 last = handler.lastRailId();
        for (uint256 id = 1; id <= last; id++) {
            FilecoinPayV1.Rail memory r = pay.railOf(id);
            if (r.from == address(0) || r.endEpoch != 0) continue; // finalized or terminated
            FilecoinPayV1.Account memory a = pay.accountOf(IERC20(address(token)), r.from);
            assertLe(r.paymentRate, a.lockupRate, "INV-12: a live rail outruns its payer's lockup rate");
        }
    }

    /// INV-13
    /// Every settlement charges a network fee into `accounts[token][address(this)]`. That account
    /// is not a normal holder — nobody deposits to it on purpose in this harness, and the fee
    /// auction is not exercised — so its balance must equal the fees the settlements reported.
    /// INV-7 checks each split adds up; this checks the fees actually arrived.
    function invariant_feeAccountHoldsTheFees() public view {
        uint256 last = handler.lastRailId();
        uint256 expected;
        for (uint256 id = 1; id <= last; id++) {
            expected += handler.ghostOf(id).fee;
        }
        uint256 held = pay.accountOf(IERC20(address(token)), address(pay)).funds;
        assertEq(held, expected, "INV-13: the fee account does not hold the fees charged");
    }

    /// INV-14
    /// Termination stamps `endEpoch` once. A second call is refused and a later settlement must
    /// not move it, or a rail could be re-opened after the parties believed it was ending.
    function invariant_endEpochDoesNotMoveAfterTermination() public view {
        uint256 last = handler.lastRailId();
        for (uint256 id = 1; id <= last; id++) {
            PaymentsHandler.Ghost memory g = handler.ghostOf(id);
            if (g.endEpochAtTermination == 0) continue;
            FilecoinPayV1.Rail memory r = pay.railOf(id);
            if (r.from == address(0)) continue; // finalized: terms are zeroed
            assertEq(r.endEpoch, g.endEpochAtTermination, "INV-14: endEpoch moved after termination");
        }
    }
}
