// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {IKaskadPriceOracle, KaskadRouter} from "./KaskadRouter.sol";

interface IKaskadSupplyPool {
    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode) external;
}

/// @title KaskadSupplyHelper
/// @notice Pushes signed prices, then supplies the caller's tokens to the pool for
///         `onBehalfOf` in the same call, so the rewards hook in the aToken mint can
///         sync eligibility. A price that fails to push is skipped with an event.
contract KaskadSupplyHelper is ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    IKaskadPriceOracle public immutable ORACLE;
    IKaskadSupplyPool public immutable POOL;

    /// @param reason Raw revert data of `updatePrice`; empty for a bare revert or out-of-gas.
    event PriceUpdateSkipped(bytes32 indexed assetId, bytes reason);

    error ZeroAmount();
    error InvalidOnBehalfOf(address onBehalfOf);
    error MissingCode(address target);

    constructor(address _oracle, address _pool) {
        if (_oracle.code.length == 0) revert MissingCode(_oracle);
        if (_pool.code.length == 0) revert MissingCode(_pool);
        ORACLE = IKaskadPriceOracle(_oracle);
        POOL = IKaskadSupplyPool(_pool);
    }

    /// @notice Pull `amount` of `asset` from the caller and supply it for `onBehalfOf`.
    ///         Requires asset.approve(helper, amount); leaves no tokens or allowance behind.
    function supplyWithPrices(
        KaskadRouter.PriceUpdate[] calldata prices,
        address asset,
        uint256 amount,
        address onBehalfOf,
        uint16 referralCode
    ) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        // The pool accepts both, and aTokens minted there are unrecoverable.
        if (onBehalfOf == address(0) || onBehalfOf == address(this)) revert InvalidOnBehalfOf(onBehalfOf);

        _pushPrices(prices);

        IERC20(asset).safeTransferFrom(msg.sender, address(this), amount);
        IERC20(asset).forceApprove(address(POOL), amount);
        POOL.supply(asset, amount, onBehalfOf, referralCode);
    }

    function _pushPrices(KaskadRouter.PriceUpdate[] calldata prices) private {
        for (uint256 i; i < prices.length; ++i) {
            KaskadRouter.PriceUpdate calldata p = prices[i];
            try ORACLE.updatePrice(p.assetId, p.price, p.timestamp, p.numSources, p.sourcesHash, p.signature) {}
            catch (bytes memory reason) {
                emit PriceUpdateSkipped(p.assetId, reason);
            }
        }
    }
}
