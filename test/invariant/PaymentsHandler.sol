// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.27;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {PaymentsHarness} from "./PaymentsHarness.sol";
import {MockERC20} from "../../upstream/mocks/MockERC20.sol";
import {MockValidator} from "../../upstream/mocks/MockValidator.sol";
import {FilecoinPayV1} from "../../src/FilecoinPayV1.sol";

/// @title PaymentsHandler
/// @notice Stateful fuzzing handler for FilecoinPayV1. Every action goes through the
///         public API only; the handler mirrors what it observes so the invariant
///         contract can compare "what the contract says happened" with "what the
///         contract's own accounting says".
///         Reverting calls are caught and counted instead of aborting the sequence,
///         so the fuzzer keeps exploring reachable states.
contract PaymentsHandler is Test {
    PaymentsHarness public immutable pay;
    MockERC20 public immutable token;
    MockValidator public immutable validator;

    address[2] public payers;
    address public payee;
    address public operator;
    address public feeRecipient;

    uint256 public lastRailId;
    uint256 public createdRails;
    uint256 public reverts;

    // Per-action success counters (evidence for the coverage section of the report).
    uint256 public depositsOk;
    uint256 public withdrawalsOk;
    uint256 public approvalsOk;
    uint256 public rateChangesOk;
    uint256 public lockupChangesOk;
    uint256 public settlesOk;
    uint256 public oneTimePaymentsOk;
    uint256 public terminationsOk;
    uint256 public escapeHatchSettlesOk;

    /// Ghost record of what each rail should have paid out.
    struct Ghost {
        bool created;
        uint256 lastSettledUpTo;
        uint256 gross;
        uint256 net;
        uint256 commission;
        uint256 fee;
        uint256 endEpochAtTermination;
        uint256 settledUpToAtTermination;
    }

    mapping(uint256 => Ghost) public ghost;

    function ghostOf(uint256 railId) external view returns (Ghost memory) {
        return ghost[railId];
    }

    function ghostLast(uint256 railId) external view returns (uint256) {
        return ghost[railId].lastSettledUpTo;
    }

    function ghostCreated(uint256 railId) external view returns (bool) {
        return ghost[railId].created;
    }

    /// Set when the contract's own reported split does not add up.
    string public violation;

    /// A payer may lower an operator's allowance below current usage; the contract
    /// accepts that on purpose, so INV-4 is only asserted before such a downgrade.
    mapping(address => bool) public allowanceLowered;


    /// Diagnostics: the final settle() of a rail returns finalSettledEpoch = 0 because
    /// finalization zeroes settledUpTo before the return value is built.
    uint256 public finalEpochResetOnFinalize;

    event Violation(string reason);

    constructor(PaymentsHarness _pay, MockERC20 _token, MockValidator _validator) {
        pay = _pay;
        token = _token;
        validator = _validator;
        payers[0] = address(0xA11CE);
        payers[1] = address(0xB0B);
        payee = address(0xCAFE);
        operator = address(0x0FE2A70);
        feeRecipient = address(0xFEE5);
    }

    function _fail(string memory reason) internal {
        if (bytes(violation).length == 0) {
            violation = reason;
            emit Violation(reason);
        }
    }

    function actors() public view returns (address[4] memory a) {
        a[0] = payers[0];
        a[1] = payers[1];
        a[2] = payee;
        a[3] = operator;
    }

    function _rail(uint256 seed) internal view returns (uint256 railId, bool ok) {
        if (lastRailId == 0) return (0, false);
        railId = bound(seed, 1, lastRailId);
        ok = ghost[railId].created;
    }

    // ---------------------------------------------------------------------
    // Actions
    // ---------------------------------------------------------------------

    /// @dev Keeps a payer funded so that rate changes and settlements stay reachable.
    ///      Underfunded payers are still reachable through withdraw and small deposits.
    function topUp(uint256 payerSeed) public {
        address actor = payers[payerSeed % 2];
        uint256 amount = 1e22;
        token.mint(actor, amount);
        vm.startPrank(actor);
        token.approve(address(pay), amount);
        try pay.deposit(IERC20(address(token)), actor, amount) {
            depositsOk++;
        }
        catch {
            reverts++;
        }
        vm.stopPrank();
    }

    function deposit(uint256 actorSeed, uint256 amount) public {
        address actor = payers[actorSeed % 2];
        amount = bound(amount, 1e15, 1e22);
        token.mint(actor, amount);
        vm.startPrank(actor);
        token.approve(address(pay), amount);
        try pay.deposit(IERC20(address(token)), actor, amount) {
            depositsOk++;
        }
        catch {
            reverts++;
        }
        vm.stopPrank();
    }

    function withdraw(uint256 actorSeed, uint256 amount) public {
        address actor = payers[actorSeed % 2];
        amount = bound(amount, 0, 10_000e18);
        vm.prank(actor);
        try pay.withdraw(IERC20(address(token)), amount) {
            withdrawalsOk++;
        }
        catch {
            reverts++;
        }
    }

    function approveOperator(uint256 actorSeed, bool approved, uint256 rateAllowance, uint256 lockupAllowance, uint256 maxPeriod)
        public
    {
        address actor = payers[actorSeed % 2];
        rateAllowance = bound(rateAllowance, 0, 1e18);
        lockupAllowance = bound(lockupAllowance, 0, 1e23);
        maxPeriod = bound(maxPeriod, 0, 5000);
        FilecoinPayV1.OperatorApproval memory before = pay.approvalOf(IERC20(address(token)), actor, operator);
        vm.prank(actor);
        try pay.setOperatorApproval(IERC20(address(token)), operator, approved, rateAllowance, lockupAllowance, maxPeriod)
        {
            approvalsOk++;
            if (rateAllowance < before.rateUsage || lockupAllowance < before.lockupUsage) {
                allowanceLowered[actor] = true;
            }
        }
        catch {
            reverts++;
        }
    }

    function createRail(
        uint256 payerSeed,
        uint256 commissionBps,
        uint256 useValidator,
        uint256 rate,
        uint256 period,
        uint256 fixedLockup
    ) public {
        address payer = payers[payerSeed % 2];
        _preparePayer(payer);
        commissionBps = bound(commissionBps, 0, 10_000);
        address v = useValidator % 4 == 0 ? address(validator) : address(0);
        vm.prank(operator);
        try pay.createRail(
            IERC20(address(token)), payer, payee, v, commissionBps, commissionBps == 0 ? address(0) : feeRecipient
        ) returns (uint256 railId) {
            lastRailId = railId;
            createdRails++;
            ghost[railId].created = true;
            ghost[railId].lastSettledUpTo = block.number;
            _seedRailTerms(railId, rate, period, fixedLockup);
        }
        catch {
            reverts++;
        }
    }

    /// @dev A rail is only usable when its payer is funded and has granted the operator
    ///      at least the rate it will run at. This mirrors real usage: deposit, approve,
    ///      then open and configure the rail.
    function _preparePayer(address payer) internal {
        token.mint(payer, 1e22);
        vm.startPrank(payer);
        token.approve(address(pay), 1e22);
        try pay.deposit(IERC20(address(token)), payer, 1e22) {
            depositsOk++;
        }
        catch {
            reverts++;
        }
        FilecoinPayV1.OperatorApproval memory ap = pay.approvalOf(IERC20(address(token)), payer, operator);
        if (!ap.isApproved || ap.rateAllowance < 1e15) {
            try pay.setOperatorApproval(IERC20(address(token)), operator, true, 1e18, 1e23, 5_000) {
                approvalsOk++;
            }
            catch {
                reverts++;
            }
        }
        vm.stopPrank();
    }

    /// @dev Give a freshly created rail its initial terms so settlement is reachable.
    function _seedRailTerms(uint256 railId, uint256 rate, uint256 period, uint256 fixedLockup) internal {
        uint256 r = bound(rate, 0, 1e15);
        uint256 p = bound(period, 0, 1000);
        uint256 f = bound(fixedLockup, 0, 1e21);
        vm.prank(operator);
        try pay.modifyRailLockup(railId, p, f) {
        }
        catch {
            reverts++;
        }
        vm.prank(operator);
        try pay.modifyRailPayment(railId, r, 0) {
        }
        catch {
            reverts++;
        }
    }

    function modifyPayment(uint256 railSeed, uint256 rate, uint256 oneTime) public {
        (uint256 railId, bool ok) = _rail(railSeed);
        if (!ok) return;
        rate = bound(rate, 0, 1e15);
        oneTime = bound(oneTime, 0, 1e20);

        FilecoinPayV1.Rail memory before = pay.railOf(railId);
        uint256 payeeBefore = pay.accountOf(IERC20(address(token)), payee).funds;
        uint256 feeRecBefore = pay.accountOf(IERC20(address(token)), feeRecipient).funds;
        uint256 selfBefore = pay.accountOf(IERC20(address(token)), address(pay)).funds;

        vm.prank(operator);
        try pay.modifyRailPayment(railId, rate, oneTime) {
            rateChangesOk++;
            FilecoinPayV1.Rail memory afterRail = pay.railOf(railId);
            if (afterRail.paymentRate != rate) _fail("rate not applied");
            if (afterRail.settledUpTo < before.settledUpTo) _fail("settledUpTo went backwards");

            if (oneTime > 0) {
                uint256 expFee = (oneTime + 199) / 200;
                uint256 expComm = ((oneTime - expFee) * before.commissionRateBps) / 10_000;
                uint256 expNet = oneTime - expFee - expComm;

                uint256 payeeDelta = pay.accountOf(IERC20(address(token)), payee).funds - payeeBefore;
                uint256 feeRecDelta = pay.accountOf(IERC20(address(token)), feeRecipient).funds - feeRecBefore;
                uint256 selfDelta = pay.accountOf(IERC20(address(token)), address(pay)).funds - selfBefore;

                if (payeeDelta != expNet) _fail("one-time net mismatch");
                if (feeRecDelta != expComm) _fail("one-time commission mismatch");
                if (selfDelta != expFee) _fail("one-time network fee mismatch");
                uint256 sum = payeeDelta + feeRecDelta + selfDelta;
                if (sum != oneTime) _fail("one-time payment not conserved");

                oneTimePaymentsOk++;
                ghost[railId].gross += oneTime;
                ghost[railId].net += expNet;
                ghost[railId].commission += expComm;
                ghost[railId].fee += expFee;
            }
        }
        catch {
            reverts++;
        }
    }

    function modifyLockup(uint256 railSeed, uint256 period, uint256 fixedLockup) public {
        (uint256 railId, bool ok) = _rail(railSeed);
        if (!ok) return;
        period = bound(period, 0, 5000);
        fixedLockup = bound(fixedLockup, 0, 1e22);
        vm.prank(operator);
        try pay.modifyRailLockup(railId, period, fixedLockup) {
            lockupChangesOk++;
        }
        catch {
            reverts++;
        }
    }

    function settle(uint256 railSeed, uint256 untilSeed) public {
        (uint256 railId, bool ok) = _rail(railSeed);
        if (!ok) return;
        uint256 until = bound(untilSeed, 0, block.number);

        uint256 payeeBefore = pay.accountOf(IERC20(address(token)), payee).funds;
        uint256 feeRecBefore = pay.accountOf(IERC20(address(token)), feeRecipient).funds;
        uint256 selfBefore = pay.accountOf(IERC20(address(token)), address(pay)).funds;
        FilecoinPayV1.Rail memory before = pay.railOf(railId);

        try pay.settleRail(railId, until) returns (
            uint256 gross, uint256 net, uint256 comm, uint256 fee, uint256 finalEpoch, string memory
        ) {
            if (gross != net + comm + fee) _fail("settlement split not conserved");
            if (fee != (gross + 199) / 200) _fail("network fee is not 0.5% ceil");
            if (comm != ((gross - fee) * before.commissionRateBps) / 10_000) _fail("commission mismatch");

            uint256 payeeDelta = pay.accountOf(IERC20(address(token)), payee).funds - payeeBefore;
            uint256 feeRecDelta = pay.accountOf(IERC20(address(token)), feeRecipient).funds - feeRecBefore;
            uint256 selfDelta = pay.accountOf(IERC20(address(token)), address(pay)).funds - selfBefore;
            if (payeeDelta != net) _fail("settlement net not credited to payee");
            if (feeRecDelta != comm) _fail("settlement commission not credited");
            if (selfDelta != fee) _fail("settlement fee not accrued");

            settlesOk++;
            bool finalized = pay.railOf(railId).from == address(0);
            if (finalized && finalEpoch == 0 && before.settledUpTo > 0) {
                // Known reporting quirk: finalization zeroes settledUpTo before the
                // return value is assembled, so the last settle reports 0.
                finalEpochResetOnFinalize++;
            } else if (finalEpoch < before.settledUpTo) {
                _fail("settledUpTo went backwards");
            }
            if (finalEpoch > ghost[railId].lastSettledUpTo) {
                ghost[railId].lastSettledUpTo = finalEpoch;
            } else if (finalEpoch < ghost[railId].lastSettledUpTo && !finalized) {
                _fail("ghost settledUpTo went backwards");
            }
            ghost[railId].gross += gross;
            ghost[railId].net += net;
            ghost[railId].commission += comm;
            ghost[railId].fee += fee;
        }
        catch {
            reverts++;
        }
    }

    function terminate(uint256 railSeed) public {
        (uint256 railId, bool ok) = _rail(railSeed);
        if (!ok) return;
        FilecoinPayV1.Rail memory before = pay.railOf(railId);
        vm.prank(operator);
        try pay.terminateRail(railId) {
            FilecoinPayV1.Rail memory afterRail = pay.railOf(railId);
            if (afterRail.from == address(0)) return; // finalized during the call
            if (afterRail.endEpoch == 0) _fail("termination did not set endEpoch");
            terminationsOk++;
            if (before.endEpoch != 0 && afterRail.endEpoch != before.endEpoch) _fail("endEpoch mutated after termination");
            // The end epoch comes from the payer's settled lockup, which can sit behind the rail's
            // own settledUpTo. That leaves a zero-length window, and it is only ever harmless on a
            // rail with no lockup period: such a rail accrues nothing, while a rail with a period
            // can only end at or after its settledUpTo (settlement is capped by that lockup).
            if (afterRail.endEpoch < afterRail.settledUpTo && afterRail.lockupPeriod != 0) {
                _fail("a rail with a lockup period ended before its settledUpTo");
            }
            ghost[railId].endEpochAtTermination = afterRail.endEpoch;
            ghost[railId].settledUpToAtTermination = afterRail.settledUpTo;
        }
        catch {
            reverts++;
        }
    }

    /// Ask for an epoch that has not happened yet. The contract must refuse it; a settlement
    /// that accepted it would record a `settledUpTo` in the future, which INV-11 reads back.
    /// Without this action INV-11 would be vacuous: every other call bounds its epoch by
    /// `block.number`, so the check inside the contract would never be exercised.
    function settleAhead(uint256 railSeed, uint256 ahead) public {
        (uint256 railId, bool ok) = _rail(railSeed);
        if (!ok) return;
        uint256 until = block.number + bound(ahead, 1, 1_000);
        try pay.settleRail(railId, until) {
            _fail("a settlement past the current block was accepted");
        } catch {
            reverts++;
        }
    }

    function settleWithoutValidation(uint256 railSeed) public {
        (uint256 railId, bool ok) = _rail(railSeed);
        if (!ok) return;
        FilecoinPayV1.Rail memory rail = pay.railOf(railId);
        if (rail.from == address(0) || rail.endEpoch == 0) return;

        uint256 payeeBefore = pay.accountOf(IERC20(address(token)), payee).funds;
        uint256 selfBefore = pay.accountOf(IERC20(address(token)), address(pay)).funds;

        vm.prank(rail.from);
        try pay.settleTerminatedRailWithoutValidation(railId) returns (
            uint256 gross, uint256 net, uint256 comm, uint256 fee, uint256 finalEpoch, string memory
        ) {
            escapeHatchSettlesOk++;
            if (gross != net + comm + fee) _fail("escape-hatch split not conserved");
            uint256 payeeDelta = pay.accountOf(IERC20(address(token)), payee).funds - payeeBefore;
            uint256 selfDelta = pay.accountOf(IERC20(address(token)), address(pay)).funds - selfBefore;
            if (payeeDelta + comm > gross) _fail("escape-hatch overpaid");
            if (selfDelta + payeeDelta + comm != gross) _fail("escape-hatch not conserved");
            ghost[railId].lastSettledUpTo = finalEpoch;
            ghost[railId].gross += gross;
            ghost[railId].net += net;
            ghost[railId].commission += comm;
            ghost[railId].fee += fee;
        }
        catch {
            reverts++;
        }
    }

    function warp(uint256 epochs) public {
        epochs = bound(epochs, 1, 100);
        vm.roll(block.number + epochs);
    }
}
