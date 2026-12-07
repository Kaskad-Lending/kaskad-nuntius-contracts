// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.24;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {IKaskadPriceOracle, KaskadRouter} from "../src/KaskadRouter.sol";
import {KaskadSupplyHelper} from "../src/KaskadSupplyHelper.sol";
import {MockAToken} from "./KaskadRouterEth.t.sol";
import {MockAsset} from "./HemiKaskadRouter.t.sol";

/// Tolerant price push plus supply on behalf of another account, as a bridge executor calls it.
contract KaskadSupplyHelperTest is Test {
    KaskadSupplyHelper internal helper;
    MockPushOracle internal oracle;
    MockSupplyPool internal pool;
    MockAToken internal aToken;
    MockAsset internal token;

    bytes32 internal constant PONS = keccak256("PONS/USD");
    bytes32 internal constant HOOD = keccak256("HOOD/USD");
    bytes32 internal constant WMT = keccak256("WMT/USD");

    uint256 internal constant AMOUNT = 150e6;
    uint256 internal constant FUNDED = 1_000e6;
    uint16 internal constant REFERRAL = 7;
    uint256 internal constant AMOUNT_AT = 68;
    string internal constant SIGNATURE =
        "supplyWithPrices((bytes32,uint256,uint256,uint8,bytes32,bytes)[],address,uint256,address,uint16)";

    address internal executor = makeAddr("executor");
    address internal user = makeAddr("user");

    function setUp() public {
        oracle = new MockPushOracle();
        aToken = new MockAToken();
        token = new MockAsset();
        pool = new MockSupplyPool(address(aToken), address(oracle));
        helper = new KaskadSupplyHelper(address(oracle), address(pool));
        oracle.arm(helper, address(token));

        token.mint(executor, FUNDED);
        vm.prank(executor);
        token.approve(address(helper), AMOUNT);
    }

    function _price(bytes32 id) internal pure returns (KaskadRouter.PriceUpdate memory) {
        return KaskadRouter.PriceUpdate({
            assetId: id, price: 1e8, timestamp: 2, numSources: 3, sourcesHash: bytes32(0), signature: ""
        });
    }

    function _none() internal pure returns (KaskadRouter.PriceUpdate[] memory) {
        return new KaskadRouter.PriceUpdate[](0);
    }

    function _one(bytes32 id) internal pure returns (KaskadRouter.PriceUpdate[] memory p) {
        p = new KaskadRouter.PriceUpdate[](1);
        p[0] = _price(id);
    }

    function _three() internal pure returns (KaskadRouter.PriceUpdate[] memory p) {
        p = new KaskadRouter.PriceUpdate[](3);
        p[0] = _price(PONS);
        p[1] = _price(HOOD);
        p[2] = _price(WMT);
    }

    function _supply(KaskadRouter.PriceUpdate[] memory prices) internal {
        vm.prank(executor);
        helper.supplyWithPrices(prices, address(token), AMOUNT, user, REFERRAL);
    }

    function _assertSupplied() internal view {
        assertEq(aToken.balanceOf(user), AMOUNT, "aTokens go to onBehalfOf");
        assertEq(aToken.balanceOf(executor), 0, "executor gets no aTokens");
        assertEq(token.balanceOf(executor), FUNDED - AMOUNT, "executor pays");
        assertEq(token.balanceOf(address(aToken)), AMOUNT, "pool received the underlying");
        assertEq(pool.lastOnBehalfOf(), user);
        assertEq(pool.lastReferralCode(), REFERRAL);
        _assertNothingLeft();
    }

    function _assertNothingLeft() internal view {
        assertEq(token.balanceOf(address(helper)), 0, "no tokens on the helper");
        assertEq(token.allowance(address(helper), address(pool)), 0, "no allowance to the pool");
        assertEq(address(helper).balance, 0, "no ether on the helper");
    }

    function _skipCount(Vm.Log[] memory logs) internal view returns (uint256 n) {
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(helper)
                    && logs[i].topics[0] == KaskadSupplyHelper.PriceUpdateSkipped.selector
            ) {
                ++n;
            }
        }
    }

    function _assertFailureIsSkipped(MockPushOracle.Failure failure, bytes memory reason) internal {
        oracle.setFailure(PONS, failure);
        vm.expectEmit(address(helper));
        emit KaskadSupplyHelper.PriceUpdateSkipped(PONS, reason);
        _supply(_one(PONS));
        assertEq(oracle.pushes(), 0);
        _assertSupplied();
    }

    // ── success path ─────────────────────────────────────────────────────

    function test_pushes_every_price_then_supplies_for_onBehalfOf() public {
        vm.recordLogs();
        _supply(_three());

        assertEq(oracle.pushes(), 3);
        assertEq(pool.pushesSeenAtSupply(), 3, "prices land before the supply");
        assertEq(pool.lastAsset(), address(token));
        assertEq(pool.lastAmount(), AMOUNT);
        assertEq(pool.lastCaller(), address(helper));
        assertEq(_skipCount(vm.getRecordedLogs()), 0);
        _assertSupplied();
    }

    function test_empty_price_list_supplies_without_calling_the_oracle() public {
        vm.expectCall(address(oracle), abi.encodePacked(MockPushOracle.updatePrice.selector), 0);
        vm.recordLogs();
        _supply(_none());

        assertEq(_skipCount(vm.getRecordedLogs()), 0);
        _assertSupplied();
    }

    // ── tolerant push ────────────────────────────────────────────────────

    function test_custom_error_is_skipped_with_its_revert_data() public {
        _assertFailureIsSkipped(
            MockPushOracle.Failure.StalePrice, abi.encodeWithSelector(IKaskadPriceOracle.StalePrice.selector, 1, 2)
        );
    }

    function test_string_error_is_skipped_with_its_revert_data() public {
        _assertFailureIsSkipped(
            MockPushOracle.Failure.ErrorString, abi.encodeWithSignature("Error(string)", "signer not registered")
        );
    }

    function test_panic_is_skipped_with_its_revert_data() public {
        _assertFailureIsSkipped(MockPushOracle.Failure.Panic, abi.encodeWithSignature("Panic(uint256)", 0x01));
    }

    function test_bare_revert_is_skipped_with_empty_reason() public {
        _assertFailureIsSkipped(MockPushOracle.Failure.EmptyRevert, "");
    }

    function test_oracle_out_of_gas_is_skipped_and_the_supply_runs_on_the_rest() public {
        oracle.setFailure(PONS, MockPushOracle.Failure.OutOfGas);
        vm.expectEmit(address(helper));
        emit KaskadSupplyHelper.PriceUpdateSkipped(PONS, "");
        vm.prank(executor);
        helper.supplyWithPrices{gas: 30_000_000}(_one(PONS), address(token), AMOUNT, user, REFERRAL);
        _assertSupplied();
    }

    function test_mixed_list_pushes_the_good_prices_and_reports_the_bad_one() public {
        oracle.setFailure(HOOD, MockPushOracle.Failure.StalePrice);
        vm.recordLogs();
        _supply(_three());

        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(oracle.pushes(), 2);
        assertEq(pool.pushesSeenAtSupply(), 2);
        assertEq(_skipCount(logs), 1);
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == KaskadSupplyHelper.PriceUpdateSkipped.selector) {
                assertEq(logs[i].topics[1], HOOD);
            }
        }
        _assertSupplied();
    }

    // ── reentrancy ───────────────────────────────────────────────────────

    function test_reentry_from_the_oracle_is_refused_and_reported() public {
        _assertFailureIsSkipped(
            MockPushOracle.Failure.Reenter,
            abi.encodeWithSelector(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector)
        );
    }

    function test_reentry_from_the_token_reverts_the_call() public {
        MockReentrantAsset evil = new MockReentrantAsset(helper);
        evil.mint(executor, AMOUNT);
        vm.startPrank(executor);
        evil.approve(address(helper), AMOUNT);
        vm.expectRevert(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        helper.supplyWithPrices(_none(), address(evil), AMOUNT, user, 0);
        vm.stopPrank();
        assertEq(evil.balanceOf(executor), AMOUNT);
    }

    function test_reentry_from_the_pool_reverts_the_call() public {
        pool.setBehaviour(MockSupplyPool.Behaviour.Reenter);
        vm.expectRevert(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        _supply(_one(PONS));
        assertEq(token.balanceOf(executor), FUNDED);
    }

    // ── rollback and input checks ────────────────────────────────────────

    function test_pool_revert_rolls_back_the_pushes_and_the_transfer() public {
        pool.setBehaviour(MockSupplyPool.Behaviour.Revert);
        vm.expectRevert(MockSupplyPool.SupplyRejected.selector);
        _supply(_three());

        assertEq(oracle.pushes(), 0, "pushes rolled back");
        assertEq(token.balanceOf(executor), FUNDED, "executor keeps its tokens");
        assertEq(token.allowance(executor, address(helper)), AMOUNT, "executor allowance untouched");
        assertEq(aToken.balanceOf(user), 0);
        _assertNothingLeft();
    }

    function test_zero_amount_reverts_before_any_push() public {
        vm.expectCall(address(oracle), abi.encodePacked(MockPushOracle.updatePrice.selector), 0);
        vm.expectRevert(KaskadSupplyHelper.ZeroAmount.selector);
        vm.prank(executor);
        helper.supplyWithPrices(_one(PONS), address(token), 0, user, 0);
    }

    function test_zero_onBehalfOf_reverts() public {
        vm.expectRevert(abi.encodeWithSelector(KaskadSupplyHelper.InvalidOnBehalfOf.selector, address(0)));
        vm.prank(executor);
        helper.supplyWithPrices(_one(PONS), address(token), AMOUNT, address(0), 0);
    }

    function test_helper_as_onBehalfOf_reverts() public {
        vm.expectRevert(abi.encodeWithSelector(KaskadSupplyHelper.InvalidOnBehalfOf.selector, address(helper)));
        vm.prank(executor);
        helper.supplyWithPrices(_one(PONS), address(token), AMOUNT, address(helper), 0);
    }

    function test_usdt_style_token_with_leftover_pool_allowance_supplies_and_clears_it() public {
        MockUsdtStyleAsset usdt = new MockUsdtStyleAsset();
        usdt.mint(executor, AMOUNT);
        vm.startPrank(address(helper));
        usdt.approve(address(pool), 1);
        vm.expectRevert(MockUsdtStyleAsset.NonZeroToNonZero.selector);
        usdt.approve(address(pool), AMOUNT);
        vm.stopPrank();

        vm.startPrank(executor);
        usdt.approve(address(helper), AMOUNT);
        helper.supplyWithPrices(_none(), address(usdt), AMOUNT, user, REFERRAL);
        vm.stopPrank();

        assertEq(aToken.balanceOf(user), AMOUNT, "aTokens go to onBehalfOf");
        assertEq(usdt.balanceOf(address(aToken)), AMOUNT, "pool received the underlying");
        assertEq(usdt.balanceOf(address(helper)), 0, "no tokens on the helper");
        assertEq(usdt.allowance(address(helper), address(pool)), 0, "no allowance to the pool");
    }

    function test_missing_allowance_reverts_with_the_token_error() public {
        address stranger = makeAddr("stranger");
        token.mint(stranger, AMOUNT);
        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, address(helper), 0, AMOUNT)
        );
        vm.prank(stranger);
        helper.supplyWithPrices(_one(PONS), address(token), AMOUNT, user, 0);
    }

    function test_rejects_ether() public {
        vm.deal(executor, 1 ether);
        vm.startPrank(executor);
        (bool plain,) = address(helper).call{value: 1}("");
        (bool withSupply,) = address(helper).call{value: 1}(
            abi.encodeCall(KaskadSupplyHelper.supplyWithPrices, (_none(), address(token), AMOUNT, user, 0))
        );
        vm.stopPrank();
        assertFalse(plain, "plain transfer rejected");
        assertFalse(withSupply, "supplyWithPrices is not payable");
        assertEq(address(helper).balance, 0);
    }

    function test_constructor_rejects_an_oracle_without_code() public {
        address eoa = makeAddr("eoa");
        vm.expectRevert(abi.encodeWithSelector(KaskadSupplyHelper.MissingCode.selector, eoa));
        new KaskadSupplyHelper(eoa, address(pool));
    }

    function test_constructor_rejects_a_pool_without_code() public {
        address eoa = makeAddr("eoa");
        vm.expectRevert(abi.encodeWithSelector(KaskadSupplyHelper.MissingCode.selector, eoa));
        new KaskadSupplyHelper(address(oracle), eoa);
    }

    // ── executor calldata contract ───────────────────────────────────────

    function test_selector_matches_the_whitelisted_signature() public pure {
        assertEq(KaskadSupplyHelper.supplyWithPrices.selector, bytes4(keccak256(bytes(SIGNATURE))));
        assertEq(KaskadSupplyHelper.supplyWithPrices.selector, bytes4(0xd230c77b));
    }

    function testFuzz_amount_word_sits_at_byte_68(uint8 count, uint256 amount) public pure {
        KaskadRouter.PriceUpdate[] memory prices = new KaskadRouter.PriceUpdate[](bound(count, 0, 8));
        for (uint256 i; i < prices.length; ++i) {
            prices[i] = _price(PONS);
        }
        bytes memory data =
            abi.encodeCall(KaskadSupplyHelper.supplyWithPrices, (prices, address(0xA55E7), amount, address(1), 0));
        uint256 word;
        uint256 at = AMOUNT_AT + 32;
        assembly ("memory-safe") {
            word := mload(add(data, at))
        }
        assertEq(word, amount);
    }

    function test_amount_written_at_byte_68_is_the_amount_supplied() public {
        bytes memory data =
            abi.encodeCall(KaskadSupplyHelper.supplyWithPrices, (_one(PONS), address(token), 0, user, REFERRAL));
        uint256 amount = AMOUNT;
        uint256 at = AMOUNT_AT + 32;
        assembly ("memory-safe") {
            mstore(add(data, at), amount)
        }
        vm.prank(executor);
        (bool ok, bytes memory ret) = address(helper).call(data);
        assertTrue(ok, vm.toString(ret));
        _assertSupplied();
    }
}

// ── mocks ─────────────────────────────────────────────────────────────────

/// Fails `updatePrice` per asset id in the configured way.
contract MockPushOracle {
    enum Failure {
        None,
        StalePrice,
        ErrorString,
        Panic,
        EmptyRevert,
        OutOfGas,
        Reenter
    }

    mapping(bytes32 => Failure) public failureOf;
    uint256 public pushes;
    KaskadSupplyHelper internal helper;
    address internal asset;

    function arm(KaskadSupplyHelper h, address a) external {
        helper = h;
        asset = a;
    }

    function setFailure(bytes32 id, Failure f) external {
        failureOf[id] = f;
    }

    function updatePrice(bytes32 id, uint256, uint256, uint8, bytes32, bytes calldata) external {
        Failure f = failureOf[id];
        if (f == Failure.StalePrice) revert IKaskadPriceOracle.StalePrice(1, 2);
        if (f == Failure.ErrorString) revert("signer not registered");
        if (f == Failure.Panic) assert(false);
        if (f == Failure.EmptyRevert) revert();
        if (f == Failure.OutOfGas) {
            while (true) {}
        }
        if (f == Failure.Reenter) {
            helper.supplyWithPrices(new KaskadRouter.PriceUpdate[](0), asset, 1, address(this), 0);
        }
        ++pushes;
    }
}

/// Aave-like supply: pulls the underlying into the aToken and mints to `onBehalfOf`.
contract MockSupplyPool {
    using SafeERC20 for IERC20;

    enum Behaviour {
        Supply,
        Revert,
        Reenter
    }

    error SupplyRejected();

    MockAToken internal immutable A_TOKEN;
    MockPushOracle internal immutable ORACLE;
    Behaviour public behaviour;

    address public lastCaller;
    address public lastAsset;
    uint256 public lastAmount;
    address public lastOnBehalfOf;
    uint16 public lastReferralCode;
    uint256 public pushesSeenAtSupply;

    constructor(address aToken, address oracle) {
        A_TOKEN = MockAToken(aToken);
        ORACLE = MockPushOracle(oracle);
    }

    function setBehaviour(Behaviour b) external {
        behaviour = b;
    }

    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode) external {
        if (behaviour == Behaviour.Revert) revert SupplyRejected();
        if (behaviour == Behaviour.Reenter) {
            KaskadSupplyHelper(msg.sender)
                .supplyWithPrices(new KaskadRouter.PriceUpdate[](0), asset, amount, onBehalfOf, referralCode);
        }
        lastCaller = msg.sender;
        lastAsset = asset;
        lastAmount = amount;
        lastOnBehalfOf = onBehalfOf;
        lastReferralCode = referralCode;
        pushesSeenAtSupply = ORACLE.pushes();
        IERC20(asset).safeTransferFrom(msg.sender, address(A_TOKEN), amount);
        A_TOKEN.mint(onBehalfOf, amount);
    }
}

/// USDT-style token: no return values, and `approve` refuses to move one non-zero allowance to another.
contract MockUsdtStyleAsset {
    error NonZeroToNonZero();

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 value) external {
        balanceOf[to] += value;
    }

    function approve(address spender, uint256 value) external {
        if (value != 0 && allowance[msg.sender][spender] != 0) revert NonZeroToNonZero();
        allowance[msg.sender][spender] = value;
    }

    function transfer(address to, uint256 value) external {
        _move(msg.sender, to, value);
    }

    function transferFrom(address from, address to, uint256 value) external {
        allowance[from][msg.sender] -= value;
        _move(from, to, value);
    }

    function _move(address from, address to, uint256 value) private {
        balanceOf[from] -= value;
        balanceOf[to] += value;
    }
}

/// Re-enters the helper from `transferFrom`.
contract MockReentrantAsset is MockAsset {
    KaskadSupplyHelper internal immutable HELPER;

    constructor(KaskadSupplyHelper h) {
        HELPER = h;
    }

    function transferFrom(address from, address to, uint256 value) public override returns (bool) {
        HELPER.supplyWithPrices(new KaskadRouter.PriceUpdate[](0), address(this), value, from, 0);
        return super.transferFrom(from, to, value);
    }
}
