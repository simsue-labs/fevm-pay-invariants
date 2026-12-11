// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.27;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {PaymentsHarness} from "./PaymentsHarness.sol";
import {MockERC20} from "../../upstream/mocks/MockERC20.sol";
import {FilecoinPayV1} from "../../src/FilecoinPayV1.sol";

/// @title Rate-change segments: the schedule is paid end to end, once per epoch
/// @notice A rail's rate can change while epochs are still unsettled; the contract queues the
///         previous rate with the epoch it applies through (`untilEpoch`) and settles segment
///         by segment. Nothing in the stateful suite pins that: INV-3 and INV-9 look at rates
///         and the split, not at whether two segments leave a gap or an overlap. These
///         properties do, by reading the queue the contract itself wrote and requiring the
///         payment to be exactly the area under that schedule.
contract RateSegmentsTest is Test {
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
        pay.setOperatorApproval(IERC20(address(token)), operator, true, 1e24, 1e30, 5_000);
        token.mint(payer, 1e30);
        vm.startPrank(payer);
        token.approve(address(pay), 1e30);
        pay.deposit(IERC20(address(token)), payer, 1e30);
        vm.stopPrank();
    }

    function _openRail(uint256 rate) internal returns (uint256 id) {
        vm.prank(operator);
        id = pay.createRail(IERC20(address(token)), payer, payee, address(0), 0, address(0));
        vm.prank(operator);
        pay.modifyRailLockup(id, 500, 0);
        vm.prank(operator);
        pay.modifyRailPayment(id, rate, 0);
    }

    /// The boundary epochs the contract recorded for this rail, oldest first.
    function _boundaries(uint256 id) internal view returns (uint256[] memory untils, uint256 count) {
        FilecoinPayV1.Rail memory rail = pay.railOf(id);
        count = rail.rateChangeQueue.changes.length - rail.rateChangeQueue.head;
        untils = new uint256[](count);
        for (uint256 i = 0; i < count; i++) {
            untils[i] = rail.rateChangeQueue.changes[rail.rateChangeQueue.head + i].untilEpoch;
        }
    }

    /// The area under the queued schedule, from `start` to `finalEpoch`, using the rates the
    /// contract stored: every queued rate applies through its `untilEpoch` (inclusive), and the
    /// rail's current rate applies after the last boundary.
    function _expected(uint256 id, uint256 start, uint256 finalEpoch) internal view returns (uint256 total) {
        FilecoinPayV1.Rail memory rail = pay.railOf(id);
        uint256 cursor = start;
        for (uint256 i = rail.rateChangeQueue.head; i < rail.rateChangeQueue.changes.length; i++) {
            (uint256 rate, uint256 until) = (rail.rateChangeQueue.changes[i].rate, rail.rateChangeQueue.changes[i].untilEpoch);
            if (until <= cursor) continue;
            total += rate * (until - cursor);
            cursor = until;
        }
        if (finalEpoch > cursor) total += rail.paymentRate * (finalEpoch - cursor);
    }

    /// R-1: settle a rail that has two queued changes and require the payment to be the area
    ///      under the schedule the contract recorded — no epoch skipped, none counted twice.
    function testFuzz_twoChangesArePricedEndToEnd(uint256 r1, uint256 r2, uint256 r3, uint256 gap) public {
        r1 = bound(r1, 1, 1e12);
        r2 = bound(r2, 1, 1e12);
        r3 = bound(r3, 1, 1e12);
        gap = bound(gap, 2, 400);

        uint256 id = _openRail(r1);
        uint256 start = pay.railOf(id).settledUpTo;

        // Roll with a local counter, not `block.number + n`: a second roll computed from a
        // `block.number` read in the same frame is silently ignored by the cheatcode.
        uint256 blk = block.number;
        blk += gap;
        vm.roll(blk);
        vm.prank(payer);
        pay.deposit(IERC20(address(token)), payer, 0);
        vm.prank(operator);
        pay.modifyRailPayment(id, r2, 0);

        blk += gap;
        vm.roll(blk);
        vm.prank(payer);
        pay.deposit(IERC20(address(token)), payer, 0);
        vm.prank(operator);
        pay.modifyRailPayment(id, r3, 0);

        blk += gap;
        vm.roll(blk);
        vm.prank(payer);
        pay.deposit(IERC20(address(token)), payer, 0);

        uint256 expected = _expected(id, start, block.number);
        (uint256 gross,,, uint256 fee, uint256 finalEpoch,) = pay.settleRail(id, block.number);

        assertEq(gross, expected, "the payment is the area under the queued schedule");
        assertEq(finalEpoch, block.number, "the whole requested range settles");
        assertGt(gross, 0, "a rail with a rate pays something");
        assertLe(fee, gross, "the fee comes out of the payment");
        assertEq(pay.rateChangeQueueSizeOf(id), 0, "settling past every boundary drains the queue");
    }

    /// R-2: a settlement that stops exactly at a boundary pays only the first segment, and the
    ///      boundary epoch is billed at the *old* rate (the queue's `untilEpoch` is inclusive).
    function testFuzz_settlementAtTheBoundaryPaysTheFirstSegmentOnly(uint256 r1, uint256 r2, uint256 gap) public {
        r1 = bound(r1, 1, 1e12);
        r2 = bound(r2, 1, 1e12);
        if (r2 == r1) r2 = r1 + 1; // an unchanged rate queues nothing
        gap = bound(gap, 2, 400);

        uint256 id = _openRail(r1);
        uint256 start = pay.railOf(id).settledUpTo;

        uint256 blk = block.number;
        blk += gap;
        vm.roll(blk);
        vm.prank(payer);
        pay.deposit(IERC20(address(token)), payer, 0);
        vm.prank(operator);
        pay.modifyRailPayment(id, r2, 0);

        (uint256[] memory untils, uint256 count) = _boundaries(id);
        assertEq(count, 1, "one change was queued");
        uint256 boundary = untils[0];
        assertEq(boundary, block.number, "the queued boundary is the block the change landed in");

        (uint256 gross,,,, uint256 finalEpoch,) = pay.settleRail(id, boundary);

        assertEq(finalEpoch, boundary, "settlement stops at the boundary");
        assertEq(gross, r1 * (boundary - start), "every epoch through the boundary is billed at the old rate");
        assertEq(pay.rateChangeQueueSizeOf(id), 0, "the boundary is consumed");
        assertEq(pay.railOf(id).paymentRate, r2, "the rail carries the new rate for what comes next");
        assertEq(pay.railOf(id).settledUpTo, boundary, "settledUpTo is the boundary");
    }

    /// R-3: two settlements that meet at a boundary pay the same total as one settlement across
    ///      it — a crank that settles often cannot pay more (or less) than one that settles once.
    function testFuzz_splittingASettlementAtTheBoundaryPaysTheSame(uint256 r1, uint256 r2, uint256 gap) public {
        r1 = bound(r1, 1, 1e12);
        r2 = bound(r2, 1, 1e12);
        if (r2 == r1) r2 = r1 + 1; // an unchanged rate queues nothing
        gap = bound(gap, 2, 400);

        uint256 id = _openRail(r1);
        uint256 start = pay.railOf(id).settledUpTo;

        uint256 blk = block.number;
        blk += gap;
        vm.roll(blk);
        vm.prank(payer);
        pay.deposit(IERC20(address(token)), payer, 0);
        vm.prank(operator);
        pay.modifyRailPayment(id, r2, 0);

        (uint256[] memory untils, ) = _boundaries(id);
        uint256 boundary = untils[0];
        uint256 end = boundary + gap;
        vm.roll(end); // absolute value, not block.number + n
        vm.prank(payer);
        pay.deposit(IERC20(address(token)), payer, 0);

        (uint256 first,,,,,) = pay.settleRail(id, boundary);
        (uint256 second,,,, uint256 finalEpoch,) = pay.settleRail(id, end);

        uint256 once = r1 * (boundary - start) + r2 * (end - boundary);
        assertEq(first + second, once, "two cranks pay the same as one");
        assertEq(finalEpoch, end, "the second settlement reaches the end");
    }
}
