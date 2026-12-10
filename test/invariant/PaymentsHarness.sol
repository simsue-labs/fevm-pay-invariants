// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.27;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {RateChangeQueue} from "../../src/RateChangeQueue.sol";
import {FilecoinPayV1} from "../../src/FilecoinPayV1.sol";

/// @title PaymentsHarness
/// @notice Thin subclass of FilecoinPayV1 that only exposes internal storage for
///         invariant assertions. No production logic is changed or overridden.
contract PaymentsHarness is FilecoinPayV1 {
    using RateChangeQueue for RateChangeQueue.Queue;

    function accountOf(IERC20 token, address owner) external view returns (Account memory) {
        return accounts[token][owner];
    }

    function railOf(uint256 railId) external view returns (Rail memory) {
        return rails[railId];
    }

    function approvalOf(IERC20 token, address client, address operator)
        external
        view
        returns (OperatorApproval memory)
    {
        return operatorApprovals[token][client][operator];
    }

    function rateChangeQueueSizeOf(uint256 railId) external view returns (uint256) {
        return rails[railId].rateChangeQueue.size();
    }
}
