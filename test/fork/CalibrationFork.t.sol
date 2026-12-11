// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.27;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {PaymentsHarness} from "../invariant/PaymentsHarness.sol";
import {MockERC20} from "../../upstream/mocks/MockERC20.sol";

/// @title Calibration-fork mode
/// @notice The rest of the suite runs on a fresh EVM chain: `block.number` starts at 1,000 and
///         every account is empty. Filecoin's Calibration network does not look like that — its
///         height is in the millions, gas is priced by an actor, and the EVM sits behind the
///         Filecoin runtime. This file runs the same payment contract on a fork of that chain.
///
///         What it establishes: the contract deploys and settles at Calibration's epoch scale,
///         with the same arithmetic the unit suite asserts (`settleRail` pays rate × epochs),
///         and `terminateRail` derives `endEpoch` from the chain's own height. What it does not
///         establish: that Filecoin Pay itself is deployed there, or anything about the native
///         FIL path (`FVMPay`), which needs the contract to be deployed by an account holding
///         tFIL — that is what the grant's milestone 3 work adds.
///
///         Runs only with `CALIBNET_RPC_URL` set:
///           CALIBNET_RPC_URL=https://api.calibration.node.glif.io/rpc/v1 \
///             forge test --match-path 'test/fork/*'
contract CalibrationForkTest is Test {
    PaymentsHarness internal pay;
    MockERC20 internal token;

    address internal payer = address(0xA11CE);
    address internal payee = address(0xCAFE);
    address internal operator = address(0x0FE2A70);

    uint256 internal heightAtStart;

    function setUp() public {
        string memory rpc = vm.envOr("CALIBNET_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true, "set CALIBNET_RPC_URL to run the Calibration fork");
        }
        vm.createSelectFork(rpc);
        heightAtStart = block.number;

        pay = new PaymentsHarness();
        token = new MockERC20("Mock USD", "MUSD");
        token.mint(payer, 1e24);
        vm.startPrank(payer);
        token.approve(address(pay), 1e24);
        pay.deposit(IERC20(address(token)), payer, 1e18);
        pay.setOperatorApproval(IERC20(address(token)), operator, true, 1e15, 1e21, 2_000);
        vm.stopPrank();
    }

    /// The fork is a real Calibration head, not a fresh chain.
    function test_theForkCarriesCalibrationsHeight() public view {
        assertGt(block.number, 1_000_000, "a Calibration head is far past the unit suite's 1,000");
        assertEq(block.chainid, 314_159, "chain id 314159 is Calibration");
    }

    /// The same settlement arithmetic, at that height.
    function test_aRailSettlesAtCalibrationsEpochScale() public {
        vm.prank(operator);
        uint256 id = pay.createRail(IERC20(address(token)), payer, payee, address(0), 0, address(0));
        vm.prank(operator);
        pay.modifyRailLockup(id, 100, 0);
        vm.prank(operator);
        pay.modifyRailPayment(id, 1_000, 0);

        uint256 start = pay.railOf(id).settledUpTo;
        assertEq(start, heightAtStart, "a rail opens at the chain's height");

        vm.roll(block.number + 50);
        vm.prank(payer);
        pay.deposit(IERC20(address(token)), payer, 0);

        (uint256 gross,,, uint256 fee, uint256 settledUpTo,) = pay.settleRail(id, block.number);
        assertEq(gross, 1_000 * (settledUpTo - start), "rate x elapsed epochs, at 4M+");
        assertLe(fee, gross, "the network fee comes out of the payment");
    }

    /// Termination at that height: `endEpoch` is the settled lockup epoch plus the period — the
    /// derivation the unit suite pins, here against a chain whose height is not a small number.
    function test_terminationUsesCalibrationsHeight() public {
        vm.prank(operator);
        uint256 id = pay.createRail(IERC20(address(token)), payer, payee, address(0), 0, address(0));
        vm.prank(operator);
        pay.modifyRailLockup(id, 30, 0);
        vm.prank(operator);
        pay.modifyRailPayment(id, 1_000, 0);

        vm.roll(block.number + 10);
        vm.prank(payer);
        pay.deposit(IERC20(address(token)), payer, 0);
        uint256 lockupEpoch = pay.accountOf(IERC20(address(token)), payer).lockupLastSettledAt;

        vm.prank(operator);
        pay.terminateRail(id);
        assertEq(pay.railOf(id).endEpoch, lockupEpoch + 30, "endEpoch = settled lockup + period");
    }
}
