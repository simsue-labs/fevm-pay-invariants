// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.27;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {PaymentsHarness} from "./PaymentsHarness.sol";
import {MockERC20} from "../../upstream/mocks/MockERC20.sol";
import {FilecoinPayV1} from "../../src/FilecoinPayV1.sol";

/// @title Settlement timing properties: once per epoch, never backwards, never past termination
/// @notice The stateful suite proves balances add up under arbitrary sequences. It cannot
///         easily isolate *how many times* the same epoch may be paid, which is the
///         double-payment risk a settlement crank creates when it is retried. These four
///         properties pin that: an epoch settles once, a replay pays zero, a settlement
///         cannot be rewound, and a terminated rail accrues nothing past its `endEpoch`.
contract SettlementTimingTest is Test {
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
        // Any deposit runs settleAccountLockup, which advances lockupLastSettledAt so a
        // rail can settle up to the current block.
        vm.prank(payer);
        pay.deposit(IERC20(address(token)), payer, 0);
    }

    /// P-5: settling the same `untilEpoch` twice pays the second time zero and moves no balance.
    function testFuzz_anEpochIsSettledOnce(uint256 rate, uint256 elapsed) public {
        rate = bound(rate, 1, 1e14);
        elapsed = bound(elapsed, 1, 2_000);

        _fund(1e24);
        uint256 id = _openRail(rate, elapsed + 10);
        uint256 start = pay.railOf(id).settledUpTo;
        vm.roll(block.number + elapsed);
        _sync();

        (uint256 gross1,,, uint256 fee1, uint256 final1,) = pay.settleRail(id, block.number);
        uint256 payeeAfterFirst = pay.accountOf(IERC20(address(token)), payee).funds;
        uint256 payerFundsAfterFirst = pay.accountOf(IERC20(address(token)), payer).funds;

        (uint256 gross2,,, uint256 fee2, uint256 final2,) = pay.settleRail(id, block.number);

        assertEq(gross2, 0, "a retried settlement must pay nothing");
        assertEq(fee2, 0, "a retried settlement must take no fee");
        assertEq(final2, final1, "the settled epoch must not move on a retry");
        assertEq(pay.accountOf(IERC20(address(token)), payee).funds, payeeAfterFirst, "payee untouched");
        assertEq(pay.accountOf(IERC20(address(token)), payer).funds, payerFundsAfterFirst, "payer untouched");
        assertEq(gross1, rate * (final1 - start), "the first settlement is rate x elapsed epochs");
        assertGt(fee1, 0, "the network fee is charged once, on the settlement that paid");
    }

    /// P-6: settlement cannot be rewound — asking for an epoch before `settledUpTo` pays zero
    ///      and leaves `settledUpTo` where it was.
    function testFuzz_settlementNeverRewinds(uint256 rate, uint256 elapsed, uint256 back) public {
        rate = bound(rate, 1, 1e14);
        elapsed = bound(elapsed, 50, 2_000);
        back = bound(back, 1, elapsed);

        _fund(1e24);
        uint256 id = _openRail(rate, elapsed + 10);
        vm.roll(block.number + elapsed);
        _sync();

        (,,, , uint256 final1,) = pay.settleRail(id, block.number);
        uint256 payeeAfterFirst = pay.accountOf(IERC20(address(token)), payee).funds;

        (uint256 gross2,,, uint256 fee2, uint256 final2,) = pay.settleRail(id, block.number - back);

        assertEq(gross2, 0, "a rewound settlement must pay nothing");
        assertEq(fee2, 0);
        assertEq(final2, final1, "settledUpTo must not move backwards");
        assertEq(pay.accountOf(IERC20(address(token)), payee).funds, payeeAfterFirst);
    }

    /// P-7: a terminated rail accrues only up to `endEpoch`, pays that once, and finalises on
    ///      the next call without paying again.
    function testFuzz_terminatedRailAccruesNothingPastItsEnd(uint256 rate, uint256 period, uint256 after_) public {
        rate = bound(rate, 1, 1e13);
        period = bound(period, 1, 500);
        after_ = bound(after_, 1, 500);

        _fund(1e24);
        uint256 id = _openRail(rate, period);
        uint256 start = pay.railOf(id).settledUpTo;
        vm.roll(block.number + period);
        _sync();

        vm.prank(operator);
        pay.terminateRail(id);
        uint256 endEpoch = pay.railOf(id).endEpoch;
        assertGt(endEpoch, 0, "termination records the epoch it stops at");

        vm.roll(endEpoch + after_);
        _sync();
        vm.prank(payer);
        (uint256 gross,,, , uint256 final1,) = pay.settleTerminatedRailWithoutValidation(id);
        assertEq(gross, rate * (final1 - start), "pays exactly the railed range");
        assertLe(final1, endEpoch, "never settles past the termination epoch");

        uint256 payeeAfter = pay.accountOf(IERC20(address(token)), payee).funds;
        // A finalised rail is not silently idle: a second settlement attempt reverts,
        // so a crank cannot mistake "nothing to pay" for "the rail is gone".
        vm.prank(payer);
        vm.expectRevert();
        pay.settleTerminatedRailWithoutValidation(id);
        assertEq(pay.accountOf(IERC20(address(token)), payee).funds, payeeAfter, "no second payment");
    }

    /// P-8: the payer's `lockupCurrent` never exceeds `funds` across a settle replay — the
    ///      precondition INV-1 needs, held for the timing path specifically.
    function testFuzz_lockupStaysBackedAcrossReplays(uint256 rate, uint256 elapsed) public {
        rate = bound(rate, 1, 1e14);
        elapsed = bound(elapsed, 1, 1_000);

        _fund(1e24);
        uint256 id = _openRail(rate, elapsed + 20);
        vm.roll(block.number + elapsed);
        _sync();

        pay.settleRail(id, block.number);
        pay.settleRail(id, block.number);

        FilecoinPayV1.Account memory acc = pay.accountOf(IERC20(address(token)), payer);
        assertLe(acc.lockupCurrent, acc.funds, "lockup must stay backed after a replay");
        assertEq(token.balanceOf(address(pay)), 1e24, "no token moved in or out");
    }
}
