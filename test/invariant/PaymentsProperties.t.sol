// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.27;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {PaymentsHarness} from "./PaymentsHarness.sol";
import {MockERC20} from "../../upstream/mocks/MockERC20.sol";
import {FilecoinPayV1} from "../../src/FilecoinPayV1.sol";

/// @title Stateless property tests
/// @notice Targeted fuzz properties for the edges the stateful suite cannot isolate:
///         value that must never move, limits that must never be exceeded, and inputs
///         that must always be rejected.
contract PaymentsPropertiesTest is Test {
    PaymentsHarness internal pay;
    MockERC20 internal token;

    address internal payer = address(0xA11CE);
    address internal payee = address(0xCAFE);
    address internal operator = address(0x0FE2A70);
    address internal feeRecipient = address(0xFEE5);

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

    /// P-1: a withdrawal can never take more than the unlocked balance, for any amount.
    function testFuzz_withdrawNeverTouchesLocked(uint256 rate, uint256 period, uint256 locked, uint256 amount) public {
        rate = bound(rate, 1, 1e15);
        period = bound(period, 1, 100);
        locked = bound(locked, 1e18, 1e21);
        amount = bound(amount, 1, 1e24);

        _fund(locked + 1e20);
        _openRail(rate, period, locked);

        FilecoinPayV1.Account memory before = pay.accountOf(IERC20(address(token)), payer);
        uint256 unlocked = before.funds - before.lockupCurrent;

        vm.prank(payer);
        if (amount > unlocked) {
            vm.expectRevert();
            pay.withdraw(IERC20(address(token)), amount);
        } else {
            pay.withdraw(IERC20(address(token)), amount);
            FilecoinPayV1.Account memory afterAcc = pay.accountOf(IERC20(address(token)), payer);
            assertEq(afterAcc.funds, before.funds - amount);
            assertGe(afterAcc.lockupCurrent, before.lockupCurrent, "lockup must not shrink on withdraw");
        }
    }

    /// P-2: settlement can never be requested for an epoch in the future.
    function testFuzz_settleRejectsFutureEpoch(uint256 epoch) public {
        epoch = bound(epoch, 1, 1e6);
        _fund(1e22);
        _openRail(1e12, 10, 1e18);
        vm.roll(block.number + 2);

        uint256 future = block.number + epoch;
        vm.expectRevert();
        pay.settleRail(1, future);
    }

    /// P-3: an operator can never raise a rail rate past the payer's rate allowance.
    function testFuzz_operatorCannotExceedRateAllowance(uint256 allowanceSeed, uint256 extra) public {
        uint256 allowance = bound(allowanceSeed, 1, 1e15);
        extra = bound(extra, 1, 1e15);
        _fund(1e22);

        vm.prank(payer);
        pay.setOperatorApproval(IERC20(address(token)), operator, true, allowance, 1e24, 5_000);

        vm.prank(operator);
        uint256 id = pay.createRail(IERC20(address(token)), payer, payee, address(0), 0, address(0));
        vm.prank(operator);
        pay.modifyRailLockup(id, 10, 0);
        vm.prank(operator);
        pay.modifyRailPayment(id, allowance, 0);

        vm.prank(operator);
        vm.expectRevert();
        pay.modifyRailPayment(id, allowance + extra, 0);
    }

    /// P-4: a one-time payment larger than the rail's fixed lockup is always rejected.
    function testFuzz_oneTimePaymentBoundedByFixedLockup(uint256 fixedLock, uint256 extra) public {
        fixedLock = bound(fixedLock, 0, 1e20);
        extra = bound(extra, 1, 1e20);
        _fund(1e22);
        uint256 id = _openRail(1e12, 10, fixedLock);

        vm.prank(operator);
        vm.expectRevert();
        pay.modifyRailPayment(id, 1e12, fixedLock + extra);
    }

    /// P-5: commission above 100% is rejected at rail creation.
    function testFuzz_commissionIsCapped(uint256 bps) public {
        bps = bound(bps, 10_001, type(uint128).max);
        vm.prank(operator);
        vm.expectRevert();
        pay.createRail(IERC20(address(token)), payer, payee, address(0), bps, feeRecipient);
    }

    /// P-6: a settlement always pays the payee the exact remainder after fee + commission,
    ///     for any rate, elapsed epochs and commission.
    function testFuzz_settlementSplit(uint256 rate, uint256 epochs, uint256 bps) public {
        rate = bound(rate, 1, 1e14);
        epochs = bound(epochs, 1, 500);
        bps = bound(bps, 0, 10_000);
        _fund(1e24);

        vm.prank(operator);
        uint256 id = pay.createRail(IERC20(address(token)), payer, payee, address(0), bps, feeRecipient);
        vm.prank(operator);
        pay.modifyRailLockup(id, epochs + 10, 0);
        vm.prank(operator);
        pay.modifyRailPayment(id, rate, 0);

        vm.roll(block.number + epochs);
        // Bring the payer's lockup up to date so settlement can run.
        vm.prank(payer);
        pay.deposit(IERC20(address(token)), payer, 0);

        (uint256 gross, uint256 net, uint256 comm, uint256 fee,,) = pay.settleRail(id, block.number);
        assertEq(gross, rate * epochs, "gross must be rate x elapsed epochs");
        assertEq(fee, (gross + 199) / 200, "network fee must be 0.5% ceil");
        assertEq(comm, ((gross - fee) * bps) / 10_000, "commission must be bps of post-fee amount");
        assertEq(net, gross - fee - comm, "net must be the remainder");
        assertEq(pay.accountOf(IERC20(address(token)), payee).funds, net, "payee balance must equal net");
    }
}
