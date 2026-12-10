// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.27;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {PaymentsHarness} from "./PaymentsHarness.sol";
import {MockERC20} from "../../upstream/mocks/MockERC20.sol";
import {FilecoinPayV1} from "../../src/FilecoinPayV1.sol";

/// @title FEVM epoch edges
/// @notice Filecoin Pay measures time in filecoin epochs (block.number), which are
///         orders of magnitude larger than EVM block heights and are int64 in FVM.
///         These tests pin down that every epoch-dependent value behaves identically
///         at ordinary heights, at 1e9, and near the int64 ceiling, and that the one
///         arithmetic that can overflow reverts instead of wrapping.
contract FevmEpochEdgesTest is Test {
    PaymentsHarness internal pay;
    MockERC20 internal token;

    address internal payer = address(0xA11CE);
    address internal payee = address(0xCAFE);
    address internal operator = address(0x0FE2A70);
    address internal feeRecipient = address(0xFEE5);

    /// FVM epochs are int64; the last representable epoch.
    uint256 internal constant INT64_MAX = 9_223_372_036_854_775_807;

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

    function _openRail(uint256 rate, uint256 period, uint256 fixedLockup) internal returns (uint256 id) {
        vm.prank(operator);
        id = pay.createRail(IERC20(address(token)), payer, payee, address(0), 0, address(0));
        vm.prank(operator);
        pay.modifyRailLockup(id, period, fixedLockup);
        vm.prank(operator);
        pay.modifyRailPayment(id, rate, 0);
    }

    /// E-1: a rail created at any epoch, including near the int64 ceiling, records
    ///      settledUpTo = block.number and has nothing to settle at that instant.
    function testFuzz_createRailStampsCurrentEpoch(uint256 epochOffset) public {
        epochOffset = bound(epochOffset, 0, INT64_MAX - 2_000);
        vm.roll(INT64_MAX - epochOffset);

        _fund(1e24);
        // Assert straight after createRail: modifyRailPayment re-stamps the cursor when the
        // rate changes, so the creation stamp is only observable at creation time.
        vm.prank(operator);
        uint256 id = pay.createRail(IERC20(address(token)), payer, payee, address(0), 0, address(0));
        assertEq(pay.railOf(id).settledUpTo, block.number, "settledUpTo must be the creation epoch");

        vm.prank(operator);
        pay.modifyRailLockup(id, 10, 1e18);
        vm.prank(operator);
        pay.modifyRailPayment(id, 1e12, 0);

        assertEq(pay.railOf(id).settledUpTo, block.number, "settledUpTo must still be the creation epoch");

        uint256 payeeBefore = pay.accountOf(IERC20(address(token)), payee).funds;
        vm.prank(operator);
        (uint256 gross,,,, uint256 finalEpoch,) = pay.settleRail(id, block.number);
        assertEq(gross, 0, "no epoch has elapsed, nothing may be owed");
        assertEq(finalEpoch, block.number, "settlement must not move the cursor past the creation epoch");
        assertEq(pay.accountOf(IERC20(address(token)), payee).funds, payeeBefore, "payee must not be credited");
    }

    /// E-2: settlement is exact over any epoch gap, from 1 epoch to 1e9 epochs.
    ///      gross == rate * delta, and gross == net + commission + network fee.
    function testFuzz_settlementExactAcrossLargeEpochGap(uint256 rate, uint256 delta) public {
        rate = bound(rate, 1, 1e12);
        delta = bound(delta, 1, 1e9);

        // Enough funds that the payer lockup can advance all the way to block.number.
        _fund(rate * (delta + 10) + 1e18);
        uint256 id = _openRail(rate, 10, 1e18);

        uint256 startEpoch = pay.railOf(id).settledUpTo;
        vm.roll(startEpoch + delta);

        uint256 payeeBefore = pay.accountOf(IERC20(address(token)), payee).funds;
        vm.prank(operator);
        (uint256 gross, uint256 net, uint256 commission, uint256 fee, uint256 finalEpoch,) =
            pay.settleRail(id, block.number);

        assertEq(finalEpoch, startEpoch + delta, "settlement must reach the requested epoch");
        assertEq(gross, rate * delta, "gross must be exactly rate * elapsed epochs");
        assertEq(gross, net + commission + fee, "value must be fully apportioned");
        assertEq(pay.accountOf(IERC20(address(token)), payee).funds, payeeBefore + net, "payee credited net only");
    }

    /// E-3: the same settlement at an ordinary height and near the int64 ceiling
    ///      produces the same numbers; nothing in the accounting assumes small epochs.
    function testFuzz_epochNearInt64MaxIsOrdinary(uint256 rate, uint256 delta) public {
        rate = bound(rate, 1, 1e12);
        delta = bound(delta, 1, 1e6);

        uint256 base = INT64_MAX - 1_000_000;
        vm.roll(base);
        _fund(rate * (delta + 10) + 1e18);
        uint256 id = _openRail(rate, 10, 1e18);

        vm.roll(base + delta);
        vm.prank(operator);
        (uint256 gross,,,, uint256 finalEpoch,) = pay.settleRail(id, block.number);

        assertEq(finalEpoch, base + delta, "cursor must reach the epoch near int64 max");
        assertEq(gross, rate * delta, "gross must not depend on the absolute epoch");
    }

    /// E-4: the one multiplication that can overflow (lockupRate * elapsed epochs)
    ///      reverts the call instead of wrapping. Filecoin epochs are int64, so this
    ///      bound is unreachable in production; the test records that the failure is loud.
    function testFuzz_lockupMultiplicationOverflowReverts(uint256 delta) public {
        // 1e18 is the operator rate allowance set in setUp, and 1e18 * 10 stays inside
        // the lockup allowance and the deposited funds, so the rail opens normally.
        uint256 rate = 1e18;
        delta = bound(delta, 1e60, 1e70); // rate * delta >= 1e78 > 2^256

        _fund(1e24);
        uint256 id = _openRail(rate, 10, 0);
        vm.roll(block.number + delta);

        vm.prank(operator);
        vm.expectRevert();
        pay.settleRail(id, block.number);
    }
}
