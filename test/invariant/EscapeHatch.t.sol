// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.27;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {PaymentsHarness} from "./PaymentsHarness.sol";
import {MockERC20} from "../../upstream/mocks/MockERC20.sol";
import {FilecoinPayV1, IValidator} from "../../src/FilecoinPayV1.sol";
import {Errors} from "../../src/Errors.sol";

/// @notice A validator that accepts termination but fails validation, the failure the
///         escape hatch exists for: a rail whose validator cannot answer still has to pay.
contract BreakingValidator is IValidator {
    function validatePayment(uint256, uint256, uint256, uint256, uint256)
        external
        pure
        returns (ValidationResult memory)
    {
        revert("validator is broken");
    }

    function railTerminated(uint256, address, uint256) external {}
}

/// @title The escape hatch: `settleTerminatedRailWithoutValidation`
/// @notice The function skips the validator by design, which is exactly why its *other*
///         guards carry all the weight. These five properties pin them: only the payer may
///         call it, only a terminated rail, only after the termination epoch, it pays the
///         railed range in full (net + commission + fee = gross) even when the validator
///         reverts, and it cannot be replayed for a second payment.
contract EscapeHatchTest is Test {
    PaymentsHarness internal pay;
    MockERC20 internal token;

    address internal payer = address(0xA11CE);
    address internal payee = address(0xCAFE);
    address internal operator = address(0x0FE2A70);
    address internal stranger = address(0xBAD);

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

    function _openRail(address validator, uint256 rate, uint256 period) internal returns (uint256 id) {
        vm.prank(operator);
        id = pay.createRail(IERC20(address(token)), payer, payee, validator, 0, address(0));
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

    function _terminatedRail(uint256 rate, uint256 period) internal returns (uint256 id, uint256 endEpoch) {
        id = _openRail(address(0), rate, period);
        vm.roll(block.number + period);
        _sync();
        vm.prank(operator);
        pay.terminateRail(id);
        endEpoch = pay.railOf(id).endEpoch;
        assertGt(endEpoch, 0, "termination records the epoch it stops at");
    }

    /// P-9: the escape hatch is the payer's, and nobody else's.
    function testFuzz_onlyThePayerMayUseTheEscapeHatch(uint256 rate, uint256 period, uint256 who) public {
        rate = bound(rate, 1, 1e13);
        period = bound(period, 1, 500);
        _fund(1e24);
        (uint256 id, uint256 endEpoch) = _terminatedRail(rate, period);
        vm.roll(endEpoch + 1);
        _sync();

        address[3] memory callers = [payee, operator, stranger];
        address caller = callers[bound(who, 0, 2)];
        vm.prank(caller);
        vm.expectRevert(abi.encodeWithSelector(Errors.OnlyRailClientAllowed.selector, payer, caller));
        pay.settleTerminatedRailWithoutValidation(id);
    }

    /// P-10: it cannot be used as a validator bypass on a live rail.
    function testFuzz_aLiveRailCannotUseTheEscapeHatch(uint256 rate) public {
        rate = bound(rate, 1, 1e13);
        _fund(1e24);
        uint256 id = _openRail(address(0), rate, 100);
        _sync();

        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(Errors.RailNotTerminated.selector, id));
        pay.settleTerminatedRailWithoutValidation(id);
    }

    /// P-11: it waits for the termination epoch, then settles exactly to it.
    function testFuzz_theEscapeHatchWaitsForTheEndEpoch(uint256 rate, uint256 period) public {
        rate = bound(rate, 1, 1e13);
        period = bound(period, 1, 500);
        _fund(1e24);
        (uint256 id, uint256 endEpoch) = _terminatedRail(rate, period);

        // At the end epoch itself there is nothing past it to settle: the hatch refuses.
        vm.roll(endEpoch);
        _sync();
        vm.prank(payer);
        vm.expectRevert(
            abi.encodeWithSelector(
                Errors.CannotSettleTerminatedRailBeforeMaxEpoch.selector, id, endEpoch + 1, block.number
            )
        );
        pay.settleTerminatedRailWithoutValidation(id);

        vm.roll(endEpoch + 1);
        _sync();
        vm.prank(payer);
        (,,, , uint256 finalEpoch,) = pay.settleTerminatedRailWithoutValidation(id);
        assertEq(finalEpoch, endEpoch, "the hatch settles to the termination epoch, not past it");
    }

    /// P-12: the point of the hatch — a broken validator cannot stop the rail from paying,
    ///       and skipping validation does not skip the fee split or the ledger.
    function testFuzz_theEscapeHatchPaysInFullThroughABrokenValidator(uint256 rate, uint256 period) public {
        rate = bound(rate, 1, 1e13);
        period = bound(period, 1, 500);
        _fund(1e24);

        BreakingValidator broke = new BreakingValidator();
        uint256 id = _openRail(address(broke), rate, period);
        uint256 start = pay.railOf(id).settledUpTo;
        vm.roll(block.number + period);
        _sync();
        vm.prank(operator);
        pay.terminateRail(id);
        uint256 endEpoch = pay.railOf(id).endEpoch;
        vm.roll(endEpoch + 1);
        _sync();

        // The ordinary path cannot settle: the validator reverts on every validation.
        vm.prank(payer);
        vm.expectRevert();
        pay.settleRail(id, endEpoch);

        uint256 payeeBefore = pay.accountOf(IERC20(address(token)), payee).funds;
        uint256 payerBefore = pay.accountOf(IERC20(address(token)), payer).funds;
        uint256 heldBefore = token.balanceOf(address(pay));

        vm.prank(payer);
        (uint256 gross, uint256 net, uint256 commission, uint256 fee, uint256 finalEpoch, string memory note) =
            pay.settleTerminatedRailWithoutValidation(id);

        assertEq(finalEpoch, endEpoch, "settled to the termination epoch");
        assertEq(gross, rate * (endEpoch - start), "the railed range is paid in full");
        assertEq(net + commission + fee, gross, "every unit is split, none invented");
        assertEq(pay.accountOf(IERC20(address(token)), payee).funds, payeeBefore + net, "payee credited exactly net");
        // Settlement moves *accounted* funds, not tokens: the payer pays the gross, the payee
        // is credited net, the fee account holds the fee, and no token leaves the contract
        // until somebody withdraws (which is the behaviour `withdraw` is tested for).
        assertEq(pay.accountOf(IERC20(address(token)), payer).funds, payerBefore - gross,
                 "the payer is charged exactly the gross");
        assertGe(pay.accountOf(IERC20(address(token)), address(pay)).funds, fee, "the fee is accounted, not lost");
        assertEq(token.balanceOf(address(pay)), heldBefore, "no token moves at settlement time");
        assertEq(bytes(note).length > 0, true, "a finalised rail says so");
        assertEq(pay.railOf(id).from, address(0), "the rail is finalised, not left half-open");
    }

    /// P-13: a finalised rail cannot be replayed through the hatch for a second payment.
    function testFuzz_theEscapeHatchCannotBeReplayed(uint256 rate, uint256 period) public {
        rate = bound(rate, 1, 1e13);
        period = bound(period, 1, 500);
        _fund(1e24);
        (uint256 id, uint256 endEpoch) = _terminatedRail(rate, period);
        vm.roll(endEpoch + 1);
        _sync();

        vm.prank(payer);
        pay.settleTerminatedRailWithoutValidation(id);

        uint256 payeeAfter = pay.accountOf(IERC20(address(token)), payee).funds;
        uint256 payerAfter = pay.accountOf(IERC20(address(token)), payer).funds;
        uint256 heldAfter = token.balanceOf(address(pay));

        vm.prank(payer);
        vm.expectRevert();
        pay.settleTerminatedRailWithoutValidation(id);

        assertEq(pay.accountOf(IERC20(address(token)), payee).funds, payeeAfter, "payee untouched");
        assertEq(pay.accountOf(IERC20(address(token)), payer).funds, payerAfter, "payer untouched");
        assertEq(token.balanceOf(address(pay)), heldAfter, "no second payout left the contract");
    }
}
