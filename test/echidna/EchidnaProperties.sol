// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.27;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {PaymentsHarness} from "../invariant/PaymentsHarness.sol";
import {MockERC20} from "../../upstream/mocks/MockERC20.sol";
import {FilecoinPayV1} from "../../src/FilecoinPayV1.sol";

/// @notice The client side of the pair. `FilecoinPayV1` identifies a client by `msg.sender`,
///         and Echidna has no cheatcodes, so the client has to be a contract that calls the
///         payment contract as itself.
contract ClientBot {
    PaymentsHarness public immutable pay;
    IERC20 public immutable token;

    constructor(PaymentsHarness pay_, IERC20 token_) {
        pay = pay_;
        token = token_;
    }

    function approveOperator(address operator, uint256 rateAllowance, uint256 lockupAllowance) external {
        pay.setOperatorApproval(token, operator, true, rateAllowance, lockupAllowance, 5_000);
    }

    function deposit(uint256 amount) external {
        token.approve(address(pay), amount);
        pay.deposit(token, address(this), amount);
    }

    function withdraw(uint256 amount) external {
        pay.withdraw(token, amount);
    }

    function settleTerminated(uint256 railId) external {
        pay.settleTerminatedRailWithoutValidation(railId);
    }
}

/// @notice The operator side: opens and modifies the rail, so `msg.sender == rail.operator`.
contract OperatorBot {
    PaymentsHarness public immutable pay;
    IERC20 public immutable token;

    constructor(PaymentsHarness pay_, IERC20 token_) {
        pay = pay_;
        token = token_;
    }

    function open(address client, address payee) external returns (uint256 id) {
        id = pay.createRail(token, client, payee, address(0), 0, address(0));
    }

    function setLockup(uint256 railId, uint256 period) external {
        pay.modifyRailLockup(railId, period, 0);
    }

    function setRate(uint256 railId, uint256 rate) external {
        pay.modifyRailPayment(railId, rate, 0);
    }

    function terminate(uint256 railId) external {
        pay.terminateRail(railId);
    }
}

/// @title Echidna entry point for the Filecoin Pay invariants
/// @notice The Foundry suite proves its invariants over a handler it drives itself. Echidna
///         drives this contract instead: it calls the handlers below in an arbitrary order with
///         random arguments and asks the `echidna_*` predicates after every sequence, so the
///         same claims are checked by a second engine with a different search strategy.
///
///         Deliberate differences from the Foundry handler: no cheatcodes (block progression
///         comes from Echidna's `testMode`), one rail per sequence (the properties are
///         per-account and per-rail), and every handler swallows the payment contract's own
///         reverts — a refused call is a legal outcome, not a property violation.
///
///         Run: `make echidna` (see `echidna.yaml` for the configuration and `evidence/echidna.md`
///         for the last recorded run).
contract EchidnaProperties {
    PaymentsHarness internal pay;
    MockERC20 internal token;
    ClientBot internal client;
    OperatorBot internal operatorBot;

    address internal payee = address(0xCAFE);

    uint256 public railId;
    uint256 public refusals;

    constructor() {
        pay = new PaymentsHarness();
        token = new MockERC20("Mock USD", "MUSD");
        client = new ClientBot(pay, IERC20(address(token)));
        OperatorBot op = new OperatorBot(pay, IERC20(address(token)));
        operatorBot = op;

        token.mint(address(client), 1e30);
        client.approveOperator(address(op), 1e24, 1e30);
        client.deposit(1e18);
    }

    // ------------------------------------------------------------------------------- handlers

    function deposit(uint256 amount) public {
        amount = amount % 1e24;
        if (amount == 0) return;
        try client.deposit(amount) {} catch { refusals++; }
        _assertAll();
    }

    function withdraw(uint256 amount) public {
        amount = amount % 1e24;
        if (amount == 0) return;
        try client.withdraw(amount) {} catch { refusals++; }
        _assertAll();
    }

    /// Opens the rail this contract tracks, with a rate and a lockup period. One live rail at a
    /// time: `usage == rate` is only a property while the operator holds a single rail, and a
    /// second rail would make the predicate about the sum, not about either rail.
    function openRail(uint256 rate, uint256 period) public {
        if (railId != 0 && pay.railOf(railId).from != address(0)) return;
        rate = rate % 1e15;
        period = period % 500;
        try operatorBot.open(address(client), payee) returns (uint256 id) {
            railId = id;
            try operatorBot.setLockup(id, period) {} catch { refusals++; }
            try operatorBot.setRate(id, rate) {} catch { refusals++; }
        } catch {
            refusals++;
        }
        _assertAll();
    }

    function changeRate(uint256 rate) public {
        if (railId == 0) return;
        rate = rate % 1e15;
        try operatorBot.setRate(railId, rate) {} catch { refusals++; }
        _assertAll();
    }

    function changeLockup(uint256 period) public {
        if (railId == 0) return;
        period = period % 500;
        try operatorBot.setLockup(railId, period) {} catch { refusals++; }
        _assertAll();
    }

    function settle(uint256 untilEpoch) public {
        if (railId == 0) return;
        if (untilEpoch > block.number) untilEpoch = block.number;
        try pay.settleRail(railId, untilEpoch) {} catch { refusals++; }
        _assertAll();
    }

    function terminate() public {
        if (railId == 0) return;
        try operatorBot.terminate(railId) {} catch { refusals++; }
        _assertAll();
    }

    function settleTerminated() public {
        if (railId == 0) return;
        try client.settleTerminated(railId) {} catch { refusals++; }
        _assertAll();
    }

    function changeApproval(uint256 rateAllowance, uint256 lockupAllowance) public {
        rateAllowance = rateAllowance % 1e24;
        lockupAllowance = lockupAllowance % 1e30;
        try client.approveOperator(address(operatorBot), rateAllowance, lockupAllowance) {} catch { refusals++; }
        _assertAll();
    }

    // ------------------------------------------------------------------- assertion harness
    //
    // Echidna in property mode asks the `echidna_*` predicates after every sequence. Medusa 1.5
    // does not evaluate a bool-returning function that way in this configuration — it runs it as
    // an assertion test, which only fails on a revert — so every handler re-checks the same four
    // claims with `assert`. That way the tool's own search is what is checking them in both
    // engines, and a broken invariant fails either way.

    function _assertAll() internal view {
        assert(echidna_solvency());
        assert(echidna_lockup_is_backed());
        assert(echidna_settlement_within_end());
        assert(echidna_usage_matches_the_live_rail());
    }

    // ----------------------------------------------------------------------------- properties

    /// INV-1: every claim the contract records is backed by a token it holds.
    function echidna_solvency() public view returns (bool) {
        IERC20 t = IERC20(address(token));
        uint256 claims = pay.accountOf(t, address(client)).funds + pay.accountOf(t, payee).funds
            + pay.accountOf(t, address(pay)).funds;
        return token.balanceOf(address(pay)) == claims;
    }

    /// INV-2: the client's lockup never exceeds the funds it holds.
    function echidna_lockup_is_backed() public view returns (bool) {
        FilecoinPayV1.Account memory acc = pay.accountOf(IERC20(address(token)), address(client));
        return acc.lockupCurrent <= acc.funds;
    }

    /// INV-5: a terminated rail can never settle past its end epoch — with the one exception the
    /// Foundry handler also carries: `endEpoch` is derived from the payer's *settled lockup*, so a
    /// rail with no lockup period can be terminated at an epoch behind its own `settledUpTo`
    /// (finding F-2). Such a rail owes nothing, and the exception is stated rather than hidden:
    /// Echidna found this shape on its first run, which is the point of a second engine.
    function echidna_settlement_within_end() public view returns (bool) {
        if (railId == 0) return true;
        FilecoinPayV1.Rail memory rail = pay.railOf(railId);
        if (rail.from == address(0)) return true; // finalized
        if (rail.endEpoch == 0) return true; // never terminated
        if (rail.lockupPeriod == 0) return true; // the empty window F-2 describes
        return rail.settledUpTo <= rail.endEpoch;
    }

    /// INV-10: with one rail, the operator's usage is that rail's rate while the rail is live.
    function echidna_usage_matches_the_live_rail() public view returns (bool) {
        if (railId == 0) return true;
        FilecoinPayV1.Rail memory rail = pay.railOf(railId);
        if (rail.from == address(0) || rail.endEpoch != 0) return true;
        return pay.approvalOf(IERC20(address(token)), address(client), address(operatorBot)).rateUsage
            == rail.paymentRate;
    }
}
