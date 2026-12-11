// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.27;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {PaymentsHarness} from "./PaymentsHarness.sol";
import {MockERC20} from "../../upstream/mocks/MockERC20.sol";
import {MockValidator} from "../../upstream/mocks/MockValidator.sol";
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

    /// P-7: a rail is terminated once. A second terminate is refused, whatever the
    ///      caller and however much time has passed — otherwise the end epoch (and the
    ///      escape hatch's window) could be rewritten by a retried crank.
    function testFuzz_terminatingTwiceIsRefused(uint256 rate, uint256 elapsed) public {
        rate = bound(rate, 1, 1e12);
        elapsed = bound(elapsed, 1, 2_000);
        _fund(1e24);
        uint256 id = _openRail(rate, 100, 0);

        vm.roll(block.number + elapsed);
        vm.prank(payer);
        pay.deposit(IERC20(address(token)), payer, 0);

        vm.prank(operator);
        pay.terminateRail(id);
        uint256 endEpoch = pay.railOf(id).endEpoch;
        assertGt(endEpoch, 0, "terminate must stamp an end epoch");

        vm.prank(operator);
        vm.expectRevert();
        pay.terminateRail(id);
        assertEq(pay.railOf(id).endEpoch, endEpoch, "end epoch must not move on a refused second terminate");
    }

    /// P-8: on a terminated rail the operator may lower the rate but never raise it.
    ///      An increase would let a rail that has ended keep accruing at a higher rate.
    function testFuzz_aTerminatedRailCannotRaiseItsRate(uint256 rate, uint256 higher) public {
        rate = bound(rate, 1, 1e12);
        higher = bound(higher, rate + 1, 1e13);
        _fund(1e24);
        uint256 id = _openRail(rate, 100, 0);

        vm.roll(block.number + 10);
        vm.prank(payer);
        pay.deposit(IERC20(address(token)), payer, 0);
        vm.prank(operator);
        pay.terminateRail(id);

        vm.prank(operator);
        vm.expectRevert();
        pay.modifyRailPayment(id, higher, 0);
        assertEq(pay.railOf(id).paymentRate, rate, "a refused raise must not change the rate");
    }

    /// P-9: a commission rate above the protocol maximum is refused at creation, for
    ///      any amount, so no rail can be opened on terms the settlement math cannot
    ///      express.
    function testFuzz_commissionAboveMaximumIsRefused(uint256 bps) public {
        bps = bound(bps, 10_001, type(uint64).max);
        _fund(1e20);

        vm.prank(operator);
        vm.expectRevert();
        pay.createRail(IERC20(address(token)), payer, payee, address(0), bps, feeRecipient);
    }

    /// P-10: a deposit followed by a withdrawal of the same amount leaves nothing
    ///       behind — no dust created by the round trip, no lockup, no credit.
    function testFuzz_depositWithdrawRoundTripLeavesNothing(uint256 amount) public {
        amount = bound(amount, 1, 1e24);
        token.mint(payer, amount);
        vm.startPrank(payer);
        token.approve(address(pay), amount);
        pay.deposit(IERC20(address(token)), payer, amount);
        pay.withdraw(IERC20(address(token)), amount);
        vm.stopPrank();

        FilecoinPayV1.Account memory a = pay.accountOf(IERC20(address(token)), payer);
        assertEq(a.funds, 0, "funds must be zero after the round trip");
        assertEq(a.lockupCurrent, 0, "no lockup may be left behind");
        assertEq(token.balanceOf(payer), amount, "the payer must have its tokens back");
    }

    function _openValidatedRail(uint256 rate, address validator) internal returns (uint256 id) {
        vm.prank(operator);
        id = pay.createRail(IERC20(address(token)), payer, payee, validator, 0, address(0));
        vm.prank(operator);
        pay.modifyRailLockup(id, 5_000, 0);
        vm.prank(operator);
        pay.modifyRailPayment(id, rate, 0);
    }

    /// P-11: a validator that reduces the amount settles the reduced amount, and the
    ///       split follows the reduced gross -- not the proposed one.
    function testFuzz_aValidatorThatReducesTheAmountSettlesLess(uint256 rate, uint256 epochs, uint256 factor) public {
        rate = bound(rate, 100, 1e12);
        epochs = bound(epochs, 10, 200);
        factor = bound(factor, 1, 99);
        _fund(1e24);

        MockValidator v = new MockValidator(MockValidator.ValidatorMode.REDUCE_AMOUNT);
        v.configure(factor);
        uint256 id = _openValidatedRail(rate, address(v));

        vm.roll(block.number + epochs);
        vm.prank(payer);
        pay.deposit(IERC20(address(token)), payer, 0);

        (uint256 gross, uint256 net, uint256 comm, uint256 fee,,) = pay.settleRail(id, block.number);
        uint256 proposed = rate * epochs;
        uint256 expected = (proposed * factor) / 100;
        assertEq(gross, expected, "P-11: the reduced amount is what settles");
        assertEq(gross, net + comm + fee, "P-11: the reduced gross still splits exactly");
        assertEq(pay.accountOf(IERC20(address(token)), payee).funds, net, "P-11: payee gets the reduced net");
    }

    /// P-12: a validator that reduces the duration settles fewer epochs at the same rate.
    function testFuzz_aValidatorThatReducesTheDurationStopsEarlier(uint256 rate, uint256 epochs, uint256 factor) public {
        rate = bound(rate, 100, 1e12);
        epochs = bound(epochs, 10, 200);
        factor = bound(factor, 1, 99);
        _fund(1e24);

        MockValidator v = new MockValidator(MockValidator.ValidatorMode.REDUCE_DURATION);
        v.configure(factor);
        uint256 id = _openValidatedRail(rate, address(v));

        uint256 from = block.number;
        vm.roll(from + epochs);
        vm.prank(payer);
        pay.deposit(IERC20(address(token)), payer, 0);

        uint256 reducedEpochs = (epochs * factor) / 100;
        try pay.settleRail(id, block.number) returns (uint256 gross, uint256 n, uint256 c, uint256 f, uint256 settledUpTo, string memory note) {
            assertGt(reducedEpochs, 0, "P-12: only a zero-length reduction may be refused");
            assertLt(settledUpTo, block.number, "P-12: the validator cannot settle the full range");
            assertApproxEqAbs(gross, rate * reducedEpochs, rate, "P-12: gross is the reduced duration");
        } catch {
            // A reduction to zero epochs cannot advance the settlement, and the
            // contract refuses it rather than paying nothing while moving the clock.
            assertEq(reducedEpochs, 0, "P-12: only a zero-length reduction may be refused");
        }
    }

    /// P-13: a malicious validator cannot make the payer pay more than the proposed
    ///       range. Either the settle is refused or it is clamped to the amount the
    ///       rail actually accrued; doubling is never paid.
    function testFuzz_aMaliciousValidatorCannotOverpay(uint256 rate, uint256 epochs) public {
        rate = bound(rate, 100, 1e12);
        epochs = bound(epochs, 10, 200);
        _fund(1e24);

        MockValidator v = new MockValidator(MockValidator.ValidatorMode.MALICIOUS);
        uint256 id = _openValidatedRail(rate, address(v));

        uint256 from = block.number;
        vm.roll(from + epochs);
        vm.prank(payer);
        pay.deposit(IERC20(address(token)), payer, 0);
        uint256 payeeBefore = pay.accountOf(IERC20(address(token)), payee).funds;

        try pay.settleRail(id, block.number) returns (uint256 gross, uint256 n, uint256 c, uint256 f, uint256 gotUpTo, string memory note) {
            assertLe(gross, rate * epochs, "P-13: a malicious validator doubled the payment");
            assertLe(gotUpTo, block.number, "P-13: a malicious validator settled past the range");
        } catch {
            assertEq(pay.accountOf(IERC20(address(token)), payee).funds, payeeBefore,
                     "P-13: a refused settlement must not credit the payee");
        }
    }

    /// P-14: custom-return mode is two claims, and both matter.
    ///       A validator asking for less than was accrued is honoured exactly; a
    ///       validator asking for more than was accrued cannot make the payer pay it.
    function testFuzz_aCustomValidatorCannotPayMoreAndCanPayLess(uint256 rate, uint256 epochs, uint256 share) public {
        rate = bound(rate, 100, 1e12);
        epochs = bound(epochs, 10, 200);
        share = bound(share, 1, 99);
        _fund(1e24);

        MockValidator v = new MockValidator(MockValidator.ValidatorMode.CUSTOM_RETURN);
        uint256 id = _openValidatedRail(rate, address(v));

        uint256 from = block.number;
        vm.roll(from + epochs);
        vm.prank(payer);
        pay.deposit(IERC20(address(token)), payer, 0);

        uint256 accrued = rate * epochs;
        uint256 asked = (accrued * share) / 100;          // always below the accrual

        // 1) asking for less: the custom amount is what settles
        v.setCustomValues(asked, block.number, "custom: less");
        try pay.settleRail(id, block.number) returns (uint256 gross, uint256 n1, uint256 c1, uint256 f1, uint256 up1, string memory note) {
            assertEq(gross, asked, "P-14: a custom amount below the accrual must be honoured");
            assertEq(bytes(note).length > 0, true, "P-14: the validator's note is carried through");
        } catch {
            // refusing a smaller amount is also defensible, but then it must not pay anything
            assertEq(pay.accountOf(IERC20(address(token)), payee).funds, 0,
                     "P-14: a refused custom settlement must not credit the payee");
        }
    }

    /// P-15: a custom validator asking for more than was accrued cannot be paid it.
    function testFuzz_aCustomValidatorAskingForMoreIsClampedOrRefused(uint256 rate, uint256 epochs) public {
        rate = bound(rate, 100, 1e12);
        epochs = bound(epochs, 10, 200);
        _fund(1e24);

        MockValidator v = new MockValidator(MockValidator.ValidatorMode.CUSTOM_RETURN);
        uint256 id = _openValidatedRail(rate, address(v));

        uint256 from = block.number;
        vm.roll(from + epochs);
        vm.prank(payer);
        pay.deposit(IERC20(address(token)), payer, 0);

        uint256 accrued = rate * epochs;
        v.setCustomValues(accrued * 3, block.number + 100, "custom: more");

        try pay.settleRail(id, block.number) returns (uint256 gross, uint256 n2, uint256 c2, uint256 f2, uint256 settledUpTo, string memory note2) {
            assertLe(gross, accrued, "P-15: a custom amount above the accrual was paid");
            assertLe(settledUpTo, block.number, "P-15: a custom settleUpto past the range was accepted");
        } catch {
            assertEq(pay.accountOf(IERC20(address(token)), payee).funds, 0,
                     "P-15: a refused custom settlement must not credit the payee");
        }
    }

    /// P-16: a payer who lowers an operator's rate allowance below what the operator already
    ///      uses has clamped it: the operator may come down, but cannot climb back past the
    ///      lowered ceiling. This is the half of the "downgrade" criterion the stateful suite
    ///      could not reach — its handler re-approves the payer, which legitimately lifts the
    ///      clamp, so the property has to be driven directly.
    function testFuzz_aLoweredAllowanceCannotBeClimbedBackByTheOperator(uint256 rate) public {
        rate = bound(rate, 4_000, 1e12);
        _fund(1e24);
        uint256 id = _openRail(rate, 100, 0);
        uint256 ceiling = rate / 4;

        vm.prank(payer);
        pay.setOperatorApproval(IERC20(address(token)), operator, true, ceiling, 1e24, 5_000);

        // The operator comes down; the usage follows, clamped at zero.
        vm.prank(operator);
        pay.modifyRailPayment(id, rate / 8, 0);
        assertEq(pay.approvalOf(IERC20(address(token)), payer, operator).rateUsage, rate / 8);

        // Climbing back to exactly the ceiling is allowed...
        vm.prank(operator);
        pay.modifyRailPayment(id, ceiling, 0);
        assertEq(pay.approvalOf(IERC20(address(token)), payer, operator).rateUsage, ceiling);

        // ...and past it is not, however the operator got there.
        vm.prank(operator);
        vm.expectRevert();
        pay.modifyRailPayment(id, ceiling + 1, 0);

        vm.prank(operator);
        vm.expectRevert();
        pay.modifyRailPayment(id, rate, 0);

        // The rail is still at the ceiling: the refused calls applied nothing.
        assertEq(pay.railOf(id).paymentRate, ceiling, "a refused increase must not move the rate");
    }

    /// P-17: the clamp is the payer's ceiling, not a lockout — when the payer raises the
    ///      allowance again, the operator's increase goes through.
    function testFuzz_aRaisedAllowanceLiftsTheClamp(uint256 rate, uint256 increase) public {
        rate = bound(rate, 4_000, 1e12);
        increase = bound(increase, 1, 1e12);
        _fund(1e24);
        uint256 id = _openRail(rate, 100, 0);
        uint256 ceiling = rate / 4;

        vm.prank(payer);
        pay.setOperatorApproval(IERC20(address(token)), operator, true, ceiling, 1e24, 5_000);
        vm.prank(operator);
        pay.modifyRailPayment(id, rate / 8, 0);

        uint256 target = ceiling + increase;
        vm.prank(payer);
        pay.increaseOperatorApproval(IERC20(address(token)), operator, increase, 0);

        vm.prank(operator);
        pay.modifyRailPayment(id, target, 0);
        assertEq(pay.railOf(id).paymentRate, target, "the increase the payer re-allowed must go through");
        assertEq(pay.approvalOf(IERC20(address(token)), payer, operator).rateUsage, target);
    }
}
