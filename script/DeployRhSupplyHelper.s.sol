// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {KaskadRouter} from "../src/KaskadRouter.sol";
import {KaskadSupplyHelper} from "../src/KaskadSupplyHelper.sol";

/// @notice Deploys KaskadSupplyHelper on Robinhood Chain mainnet against the price consumer
///         and pool the live KaskadRouter uses. Broadcast with --private-key or --account.
contract DeployRhSupplyHelper is Script {
    uint256 internal constant RH_MAINNET = 4663;
    address internal constant PRICE_CONSUMER = 0xB4922b744cc395E05Cc962d55FA63FBab0599ec2;
    address internal constant POOL = 0x91D1D9294a5e735746FA3e68BF88286cA6c485d5;
    address internal constant ROUTER = 0x75cbB7B191307F869f54479897D87B3a7C20bb0F;

    error WrongChain(uint256 chainid);
    error MissingCode(address target);
    error RouterMismatch(address oracle, address pool);

    function run() external returns (KaskadSupplyHelper helper) {
        if (block.chainid != RH_MAINNET) revert WrongChain(block.chainid);
        if (ROUTER.code.length == 0) revert MissingCode(ROUTER);
        address oracle = address(KaskadRouter(payable(ROUTER)).oracle());
        address pool = address(KaskadRouter(payable(ROUTER)).pool());
        if (oracle != PRICE_CONSUMER || pool != POOL) revert RouterMismatch(oracle, pool);

        vm.startBroadcast();
        helper = new KaskadSupplyHelper(PRICE_CONSUMER, POOL);
        vm.stopBroadcast();

        console.log("KaskadSupplyHelper", address(helper));
    }
}
