// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {KaskadRouter} from "../../src/KaskadRouter.sol";
import {KaskadSupplyHelper} from "../../src/KaskadSupplyHelper.sol";

interface IRhPool {
    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode) external;
}

interface IRhPriceConsumer {
    function latestPrices(bytes32 assetId)
        external
        view
        returns (uint256, uint256, uint256 signedTimestamp, uint8, bytes32, uint80);
}

interface IRhStrategy {
    function userEpochState(address user)
        external
        view
        returns (uint256, uint256 supplierBase, uint256, uint64 supplierEligibleSince, uint64, uint64, bool, bool);
    function supplierDepositMinUsd() external view returns (uint256);
    function isEligibleSupplier(address user, uint256 epoch) external view returns (bool);
}

interface IRhDataProvider {
    function getUserReserveData(address asset, address user)
        external
        view
        returns (uint256, uint256, uint256, uint256, uint256, uint256, uint256, uint40, bool usageAsCollateralEnabled);
}

interface IAcrossMulticallHandler {
    struct Call {
        address target;
        bytes callData;
        uint256 value;
    }

    struct Replacement {
        address token;
        uint256 offset;
    }

    struct Instructions {
        Call[] calls;
        address fallbackRecipient;
    }

    function handleV3AcrossMessage(address token, uint256 amount, address relayer, bytes memory message) external;
    function drainLeftoverTokens(address token, address payable destination) external;
    function makeCallWithBalance(address target, bytes memory callData, uint256 value, Replacement[] calldata) external;
}

/// Supply helper against an RH mainnet (4663) fork with signed nuntius prices.
/// Run: RH_SUPPLY_HELPER_FORK_TESTS=true RH_RPC_URL=<rpc> RH_PRICES_JSON="$(curl -s https://nuntius.kaskad.live/prices)" forge test --match-path 'test/rh/*'
contract KaskadSupplyHelperForkTest is Test {
    address private constant POOL = 0x91D1D9294a5e735746FA3e68BF88286cA6c485d5;
    address private constant PRICE_CONSUMER = 0xB4922b744cc395E05Cc962d55FA63FBab0599ec2;
    address private constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address private constant A_USDG = 0x297b91f20DB44c9063133C5bD27B42F24b1872fF;
    address private constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address private constant A_WETH = 0x6cE05A90f0A9266fB98e4DB271f11675C889f3C8;
    address private constant STRATEGY = 0xe1ed26Ef7c64737453227646d05D6Ea863D4331f;
    address private constant TRACKER = 0xcD9931eCB2EC00741Ea83823952a78688A743203;
    address private constant DATA_PROVIDER = 0x9ff935c295925540077416042E3A0e1bE5276401;
    address private constant MULTICALL_HANDLER = 0xa8aD2e87E2043711d8BeC77e8BC3E2683C0ab6BD;
    address private constant SPOKE_POOL = 0xD29C85F15DF544bA632C9E25829fd29d767d7978;

    bytes32 private constant PARTICIPATION_SYNCED = keccak256("ParticipationSynced(address,uint256,uint256,uint256)");
    bytes32 private constant ELIGIBILITY_SYNC_SKIPPED = keccak256("EligibilitySyncSkipped(address,bytes)");
    bytes32 private constant HOOK_FAILED = keccak256("ActivityTrackerHookFailed(address,bytes)");
    bytes32 private constant SUPPLY = keccak256("Supply(address,address,address,uint256,uint16)");
    bytes32 private constant UNREGISTERED_FEED = keccak256("NOT-A-FEED/USD");

    uint256 private constant MAX_OBSERVATION_AGE = 3600;
    uint256 private constant SIGNED_FEEDS = 6;
    uint256 private constant EPOCH_2_END = 1800446400;
    uint256 private constant AMOUNT = 150e6;
    uint16 private constant REFERRAL = 0;

    KaskadSupplyHelper private helper;
    KaskadRouter.PriceUpdate[] private signed;
    address private executor;

    function setUp() public {
        if (!vm.envOr("RH_SUPPLY_HELPER_FORK_TESTS", false)) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(vm.envString("RH_RPC_URL"));
        assertEq(block.chainid, 4663);
        helper = new KaskadSupplyHelper(PRICE_CONSUMER, POOL);
        executor = makeAddr("rh-bridge-executor");
        _loadSignedPrices(vm.envString("RH_PRICES_JSON"));
    }

    function test_executor_supplies_150_usdg_with_six_prices_and_syncs_eligibility() public {
        address user = _freshUser("rh-user-150");
        Vm.Log[] memory logs = _supply(signed, USDG, AMOUNT, user);

        _assertSynced(logs, user);
        assertEq(_skipped(logs).length, 0, "every signed price landed");
        (uint256 base, uint64 since, bool eligible) = _state(user);
        assertEq(since, block.timestamp, "supplierEligibleSince");
        assertTrue(eligible);
        assertGe(base, IRhStrategy(STRATEGY).supplierDepositMinUsd());
        _assertSupplied(logs, USDG, A_USDG, AMOUNT, user);
        assertEq(IERC20(USDG).balanceOf(executor), 0, "executor paid the full amount");
        assertEq(IERC20(USDG).allowance(executor, address(helper)), 0, "executor allowance consumed");

        vm.warp(EPOCH_2_END - 60);
        assertTrue(IRhStrategy(STRATEGY).isEligibleSupplier(user, 2), "eligible at the end of epoch 2");
    }

    function test_reverting_extra_prices_are_skipped_and_eligibility_still_syncs() public {
        KaskadRouter.PriceUpdate[] memory prices = new KaskadRouter.PriceUpdate[](SIGNED_FEEDS + 3);
        prices[0] = signed[0];
        prices[0].price += 1;
        prices[1] = signed[0];
        prices[1].assetId = UNREGISTERED_FEED;
        for (uint256 i; i < SIGNED_FEEDS; ++i) {
            prices[i + 2] = signed[i];
        }
        prices[SIGNED_FEEDS + 2] = signed[1];

        address user = _freshUser("rh-user-extra");
        Vm.Log[] memory logs = _supply(prices, USDG, AMOUNT, user);

        Vm.Log[] memory skips = _skipped(logs);
        assertEq(skips.length, 3, "three skipped updates");
        _assertSkip(skips[0], signed[0].assetId, abi.encodeWithSignature("InvalidSignature()"));
        _assertSkip(
            skips[1], UNREGISTERED_FEED, abi.encodeWithSignature("AssetNotRegistered(bytes32)", UNREGISTERED_FEED)
        );
        _assertSkip(
            skips[2],
            signed[1].assetId,
            abi.encodeWithSignature("StalePrice(uint256,uint256)", signed[1].timestamp, signed[1].timestamp)
        );

        _assertSynced(logs, user);
        (, uint64 since, bool eligible) = _state(user);
        assertEq(since, block.timestamp, "supplierEligibleSince");
        assertTrue(eligible);
        _assertSupplied(logs, USDG, A_USDG, AMOUNT, user);
    }

    function test_supply_without_prices_on_stale_feeds_supplies_but_skips_the_sync() public {
        _ageOnChainFeeds();
        address user = _freshUser("rh-user-noprice");
        Vm.Log[] memory logs = _supply(new KaskadRouter.PriceUpdate[](0), USDG, AMOUNT, user);

        assertEq(_count(logs, STRATEGY, PARTICIPATION_SYNCED, user), 0, "no ParticipationSynced");
        assertEq(_eligibilitySkipReason(logs, user), abi.encodeWithSignature("StaleObservation()"));
        (, uint64 since, bool eligible) = _state(user);
        assertEq(since, 0, "supplierEligibleSince");
        assertFalse(eligible);
        _assertSupplied(logs, USDG, A_USDG, AMOUNT, user);
    }

    function test_weth_above_the_threshold_syncs_eligibility() public {
        address user = _freshUser("rh-user-weth");
        Vm.Log[] memory logs = _supply(signed, WETH, 0.1 ether, user);

        _assertSynced(logs, user);
        (uint256 base, uint64 since, bool eligible) = _state(user);
        assertGe(base, IRhStrategy(STRATEGY).supplierDepositMinUsd(), "0.1 WETH clears the deposit threshold");
        assertEq(since, block.timestamp, "supplierEligibleSince");
        assertTrue(eligible);
        _assertSupplied(logs, WETH, A_WETH, 0.1 ether, user);
    }

    function test_five_usdg_syncs_but_stays_below_the_threshold() public {
        address user = _freshUser("rh-user-5");
        Vm.Log[] memory logs = _supply(signed, USDG, 5e6, user);

        _assertSynced(logs, user);
        (uint256 base, uint64 since, bool eligible) = _state(user);
        assertGt(base, 0, "collateral priced");
        assertLt(base, IRhStrategy(STRATEGY).supplierDepositMinUsd());
        assertEq(since, 0, "supplierEligibleSince");
        assertFalse(eligible);
        _assertSupplied(logs, USDG, A_USDG, 5e6, user);
    }

    function test_across_multicall_handler_runs_the_ravn_call_shape() public {
        address user = _freshUser("rh-user-ravn");
        uint256 leftover = 661;
        deal(USDG, MULTICALL_HANDLER, AMOUNT + leftover);
        KaskadRouter.PriceUpdate[] memory prices = signed;

        IAcrossMulticallHandler.Call[] memory calls = new IAcrossMulticallHandler.Call[](4);
        calls[0] = _call(USDG, abi.encodeCall(IERC20.approve, (address(helper), AMOUNT)));
        calls[1] = _call(
            address(helper), abi.encodeCall(KaskadSupplyHelper.supplyWithPrices, (prices, USDG, AMOUNT, user, REFERRAL))
        );
        calls[2] = _call(USDG, abi.encodeCall(IERC20.approve, (address(helper), 0)));
        calls[3] = _call(
            MULTICALL_HANDLER, abi.encodeCall(IAcrossMulticallHandler.drainLeftoverTokens, (USDG, payable(user)))
        );
        Vm.Log[] memory logs = _handle(calls, AMOUNT + leftover);

        _assertSynced(logs, user);
        (, uint64 since, bool eligible) = _state(user);
        assertEq(since, block.timestamp, "supplierEligibleSince");
        assertTrue(eligible);
        _assertSupplied(logs, USDG, A_USDG, AMOUNT, user);
        assertEq(IERC20(USDG).balanceOf(user), leftover, "leftover drained to the user");
        assertEq(IERC20(USDG).balanceOf(MULTICALL_HANDLER), 0, "handler drained");
        assertEq(IERC20(USDG).allowance(MULTICALL_HANDLER, address(helper)), 0, "handler allowance reset");
    }

    function test_multicall_handler_balance_replacement_at_byte_68_sets_the_amount() public {
        address user = _freshUser("rh-user-replace");
        deal(USDG, MULTICALL_HANDLER, AMOUNT);
        KaskadRouter.PriceUpdate[] memory prices = signed;

        IAcrossMulticallHandler.Call[] memory calls = new IAcrossMulticallHandler.Call[](3);
        calls[0] = _withBalanceAt(USDG, abi.encodeCall(IERC20.approve, (address(helper), 0)), 36);
        calls[1] = _withBalanceAt(
            address(helper), abi.encodeCall(KaskadSupplyHelper.supplyWithPrices, (prices, USDG, 0, user, REFERRAL)), 68
        );
        calls[2] = _call(USDG, abi.encodeCall(IERC20.approve, (address(helper), 0)));
        Vm.Log[] memory logs = _handle(calls, AMOUNT);

        _assertSynced(logs, user);
        _assertSupplied(logs, USDG, A_USDG, AMOUNT, user);
        assertEq(IERC20(USDG).balanceOf(MULTICALL_HANDLER), 0, "handler balance supplied");
        assertEq(IERC20(USDG).allowance(MULTICALL_HANDLER, address(helper)), 0, "handler allowance reset");
    }

    function test_pool_itself_accepts_unrecoverable_onBehalfOf_targets() public {
        _directSupply(address(0));
        _directSupply(address(helper));
    }

    function test_pool_itself_rejects_a_zero_amount() public {
        vm.expectRevert(bytes("26"));
        vm.prank(executor);
        IRhPool(POOL).supply(USDG, 0, makeAddr("rh-user-zero"), 0);
    }

    // ── helpers ──────────────────────────────────────────────────────────

    function _supply(KaskadRouter.PriceUpdate[] memory prices, address asset, uint256 amount, address user)
        private
        returns (Vm.Log[] memory)
    {
        deal(asset, executor, amount);
        vm.prank(executor);
        IERC20(asset).approve(address(helper), amount);
        vm.recordLogs();
        vm.prank(executor);
        helper.supplyWithPrices(prices, asset, amount, user, REFERRAL);
        return vm.getRecordedLogs();
    }

    function _handle(IAcrossMulticallHandler.Call[] memory calls, uint256 amount) private returns (Vm.Log[] memory) {
        bytes memory message =
            abi.encode(IAcrossMulticallHandler.Instructions({calls: calls, fallbackRecipient: address(0)}));
        vm.recordLogs();
        vm.prank(SPOKE_POOL);
        IAcrossMulticallHandler(MULTICALL_HANDLER).handleV3AcrossMessage(USDG, amount, makeAddr("rh-relayer"), message);
        return vm.getRecordedLogs();
    }

    function _directSupply(address onBehalfOf) private {
        uint256 before = IERC20(A_USDG).balanceOf(onBehalfOf);
        deal(USDG, executor, 1e6);
        vm.startPrank(executor);
        IERC20(USDG).approve(POOL, 1e6);
        IRhPool(POOL).supply(USDG, 1e6, onBehalfOf, 0);
        vm.stopPrank();
        assertGe(IERC20(A_USDG).balanceOf(onBehalfOf), before + 1e6 - 1, "pool minted to the target");
    }

    function _call(address target, bytes memory data) private pure returns (IAcrossMulticallHandler.Call memory) {
        return IAcrossMulticallHandler.Call({target: target, callData: data, value: 0});
    }

    function _withBalanceAt(address target, bytes memory data, uint256 offset)
        private
        pure
        returns (IAcrossMulticallHandler.Call memory)
    {
        IAcrossMulticallHandler.Replacement[] memory r = new IAcrossMulticallHandler.Replacement[](1);
        r[0] = IAcrossMulticallHandler.Replacement({token: USDG, offset: offset});
        return
            _call(MULTICALL_HANDLER, abi.encodeCall(IAcrossMulticallHandler.makeCallWithBalance, (target, data, 0, r)));
    }

    function _freshUser(string memory label) private returns (address user) {
        user = makeAddr(label);
        (uint256 base, uint64 since,) = _state(user);
        assertEq(base + since + IERC20(A_USDG).balanceOf(user) + IERC20(A_WETH).balanceOf(user), 0, "fresh user");
    }

    function _state(address user) private view returns (uint256 base, uint64 since, bool eligible) {
        (, base,, since,,, eligible,) = IRhStrategy(STRATEGY).userEpochState(user);
    }

    /// Moves time past the observation window of every on-chain signed feed.
    function _ageOnChainFeeds() private {
        uint256 newest;
        for (uint256 i; i < signed.length; ++i) {
            (,, uint256 signedAt,,,) = IRhPriceConsumer(PRICE_CONSUMER).latestPrices(signed[i].assetId);
            if (signedAt > newest) newest = signedAt;
        }
        if (block.timestamp <= newest + MAX_OBSERVATION_AGE) vm.warp(newest + MAX_OBSERVATION_AGE + 1);
    }

    function _assertSynced(Vm.Log[] memory logs, address user) private pure {
        assertEq(_count(logs, STRATEGY, PARTICIPATION_SYNCED, user), 1, "ParticipationSynced for the user");
        assertEq(_count(logs, TRACKER, ELIGIBILITY_SYNC_SKIPPED, user), 0, "no EligibilitySyncSkipped");
        assertEq(_count(logs, address(0), HOOK_FAILED, address(0)), 0, "no ActivityTrackerHookFailed");
    }

    function _assertSupplied(Vm.Log[] memory logs, address asset, address aToken, uint256 amount, address user)
        private
        view
    {
        assertGe(IERC20(aToken).balanceOf(user), amount - 1, "aTokens minted to the user");
        (,,,,,,,, bool collateral) = IRhDataProvider(DATA_PROVIDER).getUserReserveData(asset, user);
        assertTrue(collateral, "supply enabled as collateral");
        assertEq(IERC20(aToken).balanceOf(address(helper)), 0, "no aTokens on the helper");
        assertEq(IERC20(asset).balanceOf(address(helper)), 0, "no tokens on the helper");
        assertEq(IERC20(asset).allowance(address(helper), POOL), 0, "no helper allowance to the pool");

        uint256 found;
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory l = logs[i];
            if (l.emitter != POOL || l.topics[0] != SUPPLY) continue;
            ++found;
            assertEq(l.topics[1], bytes32(uint256(uint160(asset))), "Supply.reserve");
            assertEq(l.topics[2], bytes32(uint256(uint160(user))), "Supply.onBehalfOf");
            assertEq(uint256(l.topics[3]), REFERRAL, "Supply.referralCode");
            (address caller, uint256 supplied) = abi.decode(l.data, (address, uint256));
            assertEq(caller, address(helper), "Supply.user is the helper");
            assertEq(supplied, amount, "Supply.amount");
        }
        assertEq(found, 1, "one Supply event");
    }

    function _assertSkip(Vm.Log memory l, bytes32 assetId, bytes memory reason) private pure {
        assertEq(l.topics[1], assetId, "skipped assetId");
        assertEq(abi.decode(l.data, (bytes)), reason, "skip reason");
    }

    function _skipped(Vm.Log[] memory logs) private view returns (Vm.Log[] memory out) {
        out = new Vm.Log[](logs.length);
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(helper)
                    && logs[i].topics[0] == KaskadSupplyHelper.PriceUpdateSkipped.selector
            ) {
                out[n++] = logs[i];
            }
        }
        assembly ("memory-safe") {
            mstore(out, n)
        }
    }

    function _eligibilitySkipReason(Vm.Log[] memory logs, address user) private pure returns (bytes memory) {
        assertEq(_count(logs, TRACKER, ELIGIBILITY_SYNC_SKIPPED, user), 1, "one EligibilitySyncSkipped");
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory l = logs[i];
            if (l.emitter == TRACKER && l.topics[0] == ELIGIBILITY_SYNC_SKIPPED) return abi.decode(l.data, (bytes));
        }
        return "";
    }

    /// Counts logs by topic0; a zero `emitter` or `user` matches any, `user` is compared with topic1.
    function _count(Vm.Log[] memory logs, address emitter, bytes32 topic0, address user)
        private
        pure
        returns (uint256 n)
    {
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory l = logs[i];
            if (l.topics.length == 0 || l.topics[0] != topic0) continue;
            if (emitter != address(0) && l.emitter != emitter) continue;
            if (user != address(0) && (l.topics.length < 2 || l.topics[1] != bytes32(uint256(uint160(user))))) {
                continue;
            }
            ++n;
        }
    }

    /// Keeps the six signed-aggregator feeds and moves time to the newest signature.
    function _loadSignedPrices(string memory json) private {
        uint256 newest;
        for (uint256 i; vm.keyExistsJson(json, _at(i, "")); ++i) {
            bytes32 id = vm.parseJsonBytes32(json, _at(i, ".asset_id"));
            if (!_isSignedFeed(id)) continue;
            KaskadRouter.PriceUpdate memory p = KaskadRouter.PriceUpdate({
                assetId: id,
                price: vm.parseUint(vm.parseJsonString(json, _at(i, ".price"))),
                timestamp: vm.parseJsonUint(json, _at(i, ".timestamp")),
                numSources: SafeCast.toUint8(vm.parseJsonUint(json, _at(i, ".num_sources"))),
                sourcesHash: vm.parseJsonBytes32(json, _at(i, ".sources_hash")),
                signature: vm.parseJsonBytes(json, _at(i, ".signature"))
            });
            if (p.timestamp > newest) newest = p.timestamp;
            signed.push(p);
        }
        assertEq(signed.length, SIGNED_FEEDS, "a signed price per aggregator feed");
        // The aggregators reject an observation signed more than 300 s ahead of the block.
        if (newest > block.timestamp) vm.warp(newest);
        for (uint256 i; i < signed.length; ++i) {
            assertGt(signed[i].timestamp + MAX_OBSERVATION_AGE, block.timestamp, "signed price too old");
        }
    }

    function _isSignedFeed(bytes32 id) private pure returns (bool) {
        return id == keccak256("PONS/USD") || id == keccak256("WMT/USD") || id == keccak256("HOOD/USD")
            || id == keccak256("TIBBIR/USD") || id == keccak256("SGOV/USD") || id == keccak256("SPYM/USD");
    }

    function _at(uint256 i, string memory field) private pure returns (string memory) {
        return string.concat(".prices[", vm.toString(i), "]", field);
    }
}
