// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.27;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {PaymentsHarness} from "./PaymentsHarness.sol";
import {MockERC20} from "../../upstream/mocks/MockERC20.sol";
import {FilecoinPayV1} from "../../src/FilecoinPayV1.sol";

/// @title Termination under a lagging lockup
/// @notice `terminateRail` derives `endEpoch` from the payer's `lockupLastSettledAt`, which can
///         sit behind the block the rail was opened at. These properties pin the derivation and
///         what follows from it: the window a terminated rail may still pay, the case where that
///         window is empty, and the guarantee that keeps the empty case harmless (a behind payer
///         cannot lengthen a rail's lockup period). Finding F-2 in docs/REVIEW.md is the
///         observation this suite makes measurable.
contract TerminationLagTest is Test {
    PaymentsHarness internal pay;
    MockERC20 internal token;

    address internal payer = address(0xA11CE);
    address internal payee = address(0xCAFE);
    address internal operator = address(0x0FE2A70);

    function setUp() public {
        vm.roll(1_000);
        pay = new PaymentsHarness();
        token = new MockERC20("Mock USD", "MUSD");
        vm.prank(payer);
        pay.setOperatorApproval(IERC20(address(token)), operator, true, 1e18, 1e24, 5_000);
    }

    function _fund(uint256 amount) internal {
        token.mint(payer, amount);
        vm.startPrank(payer);
        token.approve(address(pay), amount);
        pay.deposit(IERC20(address(token)), payer, amount);
        vm.stopPrank();
    }

    function _openRail(uint256 rate, uint256 period) internal returns (uint256 id) {
        vm.prank(operator);
        id = pay.createRail(IERC20(address(token)), payer, payee, address(0), 0, address(0));
        vm.prank(operator);
        pay.modifyRailLockup(id, period, 0);
        vm.prank(operator);
        pay.modifyRailPayment(id, rate, 0);
    }

    function _sync() internal {
        vm.prank(payer);
        pay.deposit(IERC20(address(token)), payer, 0);
    }

    /// Opens a rail, then lets `elapsed` epochs pass with only enough funds to settle part of
    /// them, so the payer's lockup ends up behind the block. Returns the rail and the epoch the
    /// lockup actually reached.
    function _railBehindItsBlock(uint256 rate, uint256 period, uint256 elapsed)
        internal
        returns (uint256 id, uint256 settledLockupEpoch)
    {
        // Two periods of headroom, plus a fraction of the elapsed window: enough to open the rail
        // and to settle some of the elapsed epochs, not enough to settle all of them.
        uint256 headroom = rate * period * 2 + rate * (elapsed / 2);
        _fund(headroom);
        id = _openRail(rate, period);
        vm.roll(block.number + elapsed);
        _sync();
        settledLockupEpoch = pay.accountOf(IERC20(address(token)), payer).lockupLastSettledAt;
    }

    /// T-1: termination stamps `endEpoch` as the payer's settled lockup epoch plus the rail's
    ///      lockup period — not the current block, not the rail's own `settledUpTo`.
    ///      This is the derivation F-2 says can land behind `settledUpTo`.
    function testFuzz_endEpochIsLaggingLockupPlusPeriod(uint256 rate, uint256 period, uint256 elapsed) public {
        rate = bound(rate, 1, 1e9);
        period = bound(period, 1, 400);
        elapsed = bound(elapsed, 1, 2_000);

        (uint256 id, uint256 lockupEpoch) = _railBehindItsBlock(rate, period, elapsed);

        vm.prank(operator);
        pay.terminateRail(id);
        FilecoinPayV1.Rail memory rail = pay.railOf(id);

        assertEq(rail.endEpoch, lockupEpoch + period, "endEpoch must follow the payer's settled lockup");
        assertGe(rail.endEpoch, rail.settledUpTo, "a rail with a period keeps a non-empty window");
        assertLe(rail.endEpoch, block.number + period, "endEpoch can never sit past the current block");
    }

    /// T-2: whatever a terminated rail pays, it never exceeds `rate x (endEpoch - settledUpTo)`
    ///      measured at termination — the lagging derivation can only shrink the window, never
    ///      grow it, so a termination cannot be used to owe the payee more than the rail's terms.
    function testFuzz_terminatedRailPaysInsideItsWindow(uint256 rate, uint256 period, uint256 elapsed, uint256 later)
        public
    {
        rate = bound(rate, 1, 1e9);
        period = bound(period, 1, 400);
        elapsed = bound(elapsed, 1, 2_000);
        later = bound(later, 1, 1_000);

        (uint256 id,) = _railBehindItsBlock(rate, period, elapsed);

        vm.prank(operator);
        pay.terminateRail(id);
        FilecoinPayV1.Rail memory atTermination = pay.railOf(id);
        uint256 start = atTermination.settledUpTo;
        uint256 endEpoch = atTermination.endEpoch;

        // The escape hatch waits until the window has closed; never roll backwards.
        uint256 target = endEpoch > block.number ? endEpoch : block.number;
        vm.roll(target + later);
        _sync();

        uint256 payeeBefore = pay.accountOf(IERC20(address(token)), payee).funds;
        uint256 payerBefore = pay.accountOf(IERC20(address(token)), payer).funds;
        vm.prank(payer);
        (uint256 gross, uint256 net, uint256 commission, uint256 fee, uint256 finalEpoch,) =
            pay.settleTerminatedRailWithoutValidation(id);

        uint256 window = endEpoch > start ? endEpoch - start : 0;
        assertLe(gross, rate * window, "a terminated rail pays at most its window");
        assertLe(finalEpoch, endEpoch, "settlement never passes the termination epoch");
        assertEq(gross, net + commission + fee, "what leaves the payer is what the split receives");
        assertEq(
            pay.accountOf(IERC20(address(token)), payee).funds - payeeBefore,
            net,
            "the payee receives exactly the net amount"
        );
        assertEq(payerBefore - pay.accountOf(IERC20(address(token)), payer).funds, gross, "payer pays the gross");
    }

    /// T-3: the empty window (F-2). A rail that carries neither a rate nor a period can be
    ///      opened while the payer is behind, and terminating it stamps `endEpoch` at or behind
    ///      the rail's `settledUpTo`. It has nothing to pay: the escape hatch finalizes it, pays
    ///      zero, moves no tokens, and leaves the payer's funds and the neighbouring rail alone.
    function testFuzz_emptyWindowRailPaysNothing(uint256 rate, uint256 period, uint256 elapsed, uint256 tail)
        public
    {
        rate = bound(rate, 1_000, 1e9);
        period = bound(period, 1, 300);
        elapsed = bound(elapsed, period + 2, 2_000);
        tail = bound(tail, 1, 1_000);

        (uint256 a,) = _railBehindItsBlock(rate, period, elapsed);

        // A rail with no rate and no period costs no lockup and changes nothing, so it can be
        // opened while the payer is behind — the only shape that reaches an empty window.
        uint256 b = _openRail(0, 0);
        FilecoinPayV1.Rail memory rb = pay.railOf(b);
        assertEq(rb.lockupPeriod, 0);
        assertEq(rb.endEpoch, 0);
        _sync();
        uint256 lockupEpoch = pay.accountOf(IERC20(address(token)), payer).lockupLastSettledAt;

        vm.prank(operator);
        pay.terminateRail(b);
        rb = pay.railOf(b);
        assertEq(rb.endEpoch, lockupEpoch, "a zero-period rail ends where the payer's lockup is");
        // Either strictly behind (the payer is still lagging) or exactly at the creation block
        // (the settle caught up before the rail opened): both leave a zero-length window.
        assertLe(rb.endEpoch, rb.settledUpTo, "the window is empty: endEpoch at or behind settledUpTo");

        uint256 fundsBefore = pay.accountOf(IERC20(address(token)), payer).funds;
        uint256 containerBefore = token.balanceOf(address(pay));
        vm.roll(block.number + tail);
        vm.prank(payer);
        (uint256 gross,,,, uint256 finalEpoch,) = pay.settleTerminatedRailWithoutValidation(b);

        assertEq(gross, 0, "an empty window pays nothing");
        assertLe(finalEpoch, rb.endEpoch, "final epoch stays inside the window");
        assertEq(pay.accountOf(IERC20(address(token)), payer).funds, fundsBefore, "payer funds untouched");
        assertEq(token.balanceOf(address(pay)), containerBefore, "no token moved");
        assertEq(uint160(address(pay.railOf(b).from)), 0, "the rail is finalized");

        // The neighbouring rail is untouched and keeps its own, non-empty window.
        FilecoinPayV1.Rail memory rl = pay.railOf(a);
        assertEq(rl.endEpoch, 0, "the neighbour stays live");
    }

    /// T-4: a behind payer can neither lengthen a rail's period nor raise its rate. That is what
    ///      keeps T-3 harmless: the empty window is only reachable for rails that never accrued a
    ///      period of value. If either guard ever goes, an empty window could strand locked funds.
    function testFuzz_behindPayerCannotChangePeriodOrRate(uint256 rate, uint256 period, uint256 elapsed, uint256 other)
        public
    {
        rate = bound(rate, 1_000, 1e9);
        period = bound(period, 1, 300);
        elapsed = bound(elapsed, period + 2, 2_000);
        other = bound(other, period + 1, 400);

        (uint256 id,) = _railBehindItsBlock(rate, period, elapsed);
        FilecoinPayV1.Account memory acc = pay.accountOf(IERC20(address(token)), payer);
        vm.assume(acc.lockupLastSettledAt < block.number); // the payer really is behind

        vm.prank(operator);
        vm.expectRevert();
        pay.modifyRailLockup(id, other, 0);

        vm.prank(operator);
        vm.expectRevert();
        pay.modifyRailPayment(id, rate * 2, 0);

        // The terms that were already there still stand, so nothing was half-applied.
        FilecoinPayV1.Rail memory r = pay.railOf(id);
        assertEq(r.lockupPeriod, period, "the refused period change leaves the rail untouched");
        assertEq(r.paymentRate, rate, "the refused rate change leaves the rail untouched");
    }

    /// T-5: after a lagging termination settles, the payer's funds still cover the lockup and the
    ///      container holds exactly the sum of the accounts' funds — the payment left as a
    ///      transfer, nothing was minted or stranded inside the contract by the derivation.
    function testFuzz_laggingTerminationKeepsBooksBalanced(uint256 rate, uint256 period, uint256 elapsed, uint256 later)
        public
    {
        rate = bound(rate, 1, 1e9);
        period = bound(period, 1, 300);
        elapsed = bound(elapsed, 1, 2_000);
        later = bound(later, 1, 800);

        (uint256 id,) = _railBehindItsBlock(rate, period, elapsed);
        uint256 depositTotal = pay.accountOf(IERC20(address(token)), payer).funds;

        vm.prank(operator);
        pay.terminateRail(id);
        uint256 endEpoch = pay.railOf(id).endEpoch;
        uint256 target = endEpoch > block.number ? endEpoch : block.number;
        vm.roll(target + later);
        _sync();
        vm.prank(payer);
        pay.settleTerminatedRailWithoutValidation(id);

        FilecoinPayV1.Account memory acc = pay.accountOf(IERC20(address(token)), payer);
        FilecoinPayV1.Account memory payeeAcc = pay.accountOf(IERC20(address(token)), payee);
        FilecoinPayV1.Account memory feeAcc = pay.accountOf(IERC20(address(token)), address(pay));
        assertLe(acc.lockupCurrent, acc.funds, "funds still cover the lockup");

        // Every claim the contract records is backed by a token it holds: the settlement moved
        // value between accounts, it did not invent or strand any.
        assertEq(
            token.balanceOf(address(pay)) - pay.accountOf(IERC20(address(token)), address(0)).funds,
            acc.funds + payeeAcc.funds + feeAcc.funds,
            "token balance equals the sum of the accounts' claims"
        );
        assertLe(payeeAcc.funds + feeAcc.funds, depositTotal, "no more left the payer than was deposited");
    }
}
