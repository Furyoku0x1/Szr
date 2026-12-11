// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { TestVenueAdapter, registerTestVenues } from "./TestVenueAdapter.sol";
import { SzrWorld } from "./SzrWorld.sol";
import { TestAsset } from "./TestAsset.sol";
import { WrappingAsset } from "./ArbitrageNative.sol";
import { MockMetricFactory, MockMetricPool } from "./metric/MockMetricPool.sol";
import { IIndexPools } from "./IndexPoolsWorld.sol";
import { SzrPoolsTreasury } from "../../src/treasury/SzrPoolsTreasury.sol";
import {
    ITreasuryPools,
    TreasuryPoolsRoutes
} from "../../src/treasury/TreasuryPoolsRoutes.sol";
import { IndexPools } from "../../src/index/pools/IndexPools.sol";
import { IIndexPoolsHook } from "../../src/interfaces/IIndexPoolsHook.sol";
import { SzrCore } from "../../src/SzrCore.sol";
import { IMetricFactory } from "../../src/interfaces/metric/IMetricFactory.sol";
import { ISzrLiquidity } from "../../src/interfaces/ISzrModules.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { PoolModifyLiquidityTest } from "v4-core/test/PoolModifyLiquidityTest.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { BeforeSwapDelta } from "v4-core/types/BeforeSwapDelta.sol";

/// @dev A pools contract that lies, given to a treasury's constructor. It answers
/// `protocol()` with its caller (the treasury being built) unless told otherwise, knows one
/// share as pool 1, and swaps by `mode`: 0 one for one; 1 takes the input, pays nothing and
/// says so; 2 pulls one more than approved; 3 calls `target` and passes its revert up; 4
/// pulls one less than approved; 5 takes the input, pays nothing and reports a full output.
/// `exit`, `claim` and `collect` do nothing but the mode 3 call.
contract FakePools {
    ISzrLiquidity public immutable liquidity;
    address public known;
    address internal fixedProtocol;
    uint8 public mode;
    address internal target;
    bytes internal data;

    constructor(ISzrLiquidity liquidity_, address known_) {
        liquidity = liquidity_;
        known = known_;
    }

    function setProtocol(address protocol_) external {
        fixedProtocol = protocol_;
    }

    function protocol() external view returns (address) {
        return fixedProtocol == address(0) ? msg.sender : fixedProtocol;
    }

    function aim(uint8 mode_, address target_, bytes calldata data_) external {
        mode = mode_;
        target = target_;
        data = data_;
    }

    function idOf(address share) external view returns (uint256) {
        return share == known ? 1 : 0;
    }

    function swap(IndexPools.Step[] calldata steps, address recipient, uint256)
        external
        returns (uint256[] memory amountsIn, uint256[] memory amountsOut)
    {
        _maybeCall();
        uint256 amount = steps[0].amount;
        uint256 pulled = mode == 2 ? amount + 1 : mode == 4 ? amount - 1 : amount;
        TestAsset(steps[0].tokenIn).transferFrom(msg.sender, address(this), pulled);
        amountsIn = new uint256[](1);
        amountsOut = new uint256[](1);
        amountsIn[0] = amount;
        if (mode == 1) return (amountsIn, amountsOut);
        amountsOut[0] = amount;
        if (mode != 5) TestAsset(steps[0].tokenOut).transfer(recipient, amount);
    }

    function exit(uint256, uint256, uint256[] calldata, address[] calldata, uint256) external {
        _maybeCall();
    }

    function claim(address) external returns (uint256) {
        _maybeCall();
        return 0;
    }

    function collect(uint256, address[] calldata) external returns (uint256[] memory) {
        _maybeCall();
        return new uint256[](0);
    }

    function _maybeCall() internal {
        if (mode != 3) return;
        (bool ok, bytes memory result) = target.call(data);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(result, 32), mload(result))
            }
        }
    }
}

/// @dev A pools hook that pays the treasury's pending cut of `token` before every swap, as
/// any code that runs during a hop could, since `payProtocol` is open to everyone.
contract PayoutPoolsHook is IIndexPoolsHook {
    IIndexPools internal immutable owing;
    address internal immutable token;

    constructor(IIndexPools owing_, address token_) {
        owing = owing_;
        token = token_;
    }

    function beforeSwap(uint256, address, address, address) external {
        owing.payProtocol(token);
    }

    function afterSwap(uint256, address, address, address, uint256, uint256) external { }
}

/// @dev The same for a v4 pool: a hook whose `beforeSwap` pays the cut.
contract PayoutPoolsV4Hook {
    IIndexPools internal immutable owing;
    address internal immutable token;

    constructor(IIndexPools owing_, address token_) {
        owing = owing_;
        token = token_;
    }

    function beforeSwap(
        address,
        PoolKey calldata,
        IPoolManager.SwapParams calldata,
        bytes calldata
    ) external returns (bytes4, BeforeSwapDelta, uint24) {
        owing.payProtocol(token);
        return (IHooks.beforeSwap.selector, BeforeSwapDelta.wrap(0), 0);
    }
}

/// @dev Deploys treasuries with `new`, so a constructor's revert reaches the test unchanged.
contract PoolsTreasuryMaker {
    function make(
        SzrCore core,
        IPoolManager poolManager,
        IMetricFactory metricFactory,
        ITreasuryPools with
    ) external returns (SzrPoolsTreasury) {
        return new SzrPoolsTreasury(core, poolManager, metricFactory, with);
    }
}

/// @dev The SZR test world with a shared pools contract whose `protocol` is the treasury,
/// deployed at the address predicted for it, and the v4 pool manager registered as a venue
/// through a test adapter. Builders for every venue, as in `TreasuryWorld`. This contract
/// is Liquidity's manager, so it approves the pools' hooks and runs the treasury.
abstract contract PoolsTreasuryWorld is SzrWorld {
    uint256 internal constant FAR = type(uint256).max;
    uint256 internal constant FEE = 3e15;

    PoolsTreasuryMaker internal maker;
    TestVenueAdapter internal venueAdapter;
    SzrPoolsTreasury internal treasury;
    IIndexPools internal pools;
    TestAsset internal coin;
    TestAsset internal usdg;
    TestAsset internal szrToken;
    PoolModifyLiquidityTest internal provider;
    MockMetricFactory internal metricFactory;
    uint256 internal reserveBefore;
    uint256 internal paidBefore;

    receive() external payable { }

    function setUp() public virtual override {
        super.setUp();
        vm.etch(address(backing), address(new WrappingAsset()).code);
        vm.deal(address(backing), 1_000_000e18);
        vm.deal(address(this), 1_000_000e18);
        metricFactory = new MockMetricFactory();
        (pools, treasury) = _deployPoolsAndTreasury();
        provider = new PoolModifyLiquidityTest(manager);
        szrToken = TestAsset(address(core.token()));
        coin = new TestAsset();
        usdg = new TestAsset();
        _approveAll(backing);
        _approveAll(coin);
        _approveAll(usdg);
    }

    /// Aux, then the pools contract, both naming the treasury's predicted address as
    /// `protocol`, then the treasury itself, which must land there.
    /// Built from artifacts through a maker, so that no test contract carries the creation
    /// code of all three and goes over the size limit; the maker passes reverts up.
    function _deployPoolsAndTreasury() internal returns (IIndexPools made, SzrPoolsTreasury t) {
        maker = PoolsTreasuryMaker(deployCode("PoolsTreasuryWorld.sol:PoolsTreasuryMaker"));
        address predicted = vm.computeCreateAddress(address(maker), vm.getNonce(address(maker)));
        address aux =
            deployCode("IndexPoolsAux.sol:IndexPoolsAux", abi.encode(locker, predicted));
        made = IIndexPools(
            deployCode(
                "IndexPools.sol:IndexPools",
                abi.encode(locker, predicted, aux, address(0), new address[](0))
            )
        );
        t = _make(ITreasuryPools(address(made)));
        assertEq(address(t), predicted, "predicted");
        // The v4 pool manager is the treasury's own venue, so shares paid out of it carry no
        // fees and are guarded, as the spec expects.
        address[] memory venues = new address[](1);
        venues[0] = address(manager);
        venueAdapter = registerTestVenues(address(made), venues);
    }

    function _make(ITreasuryPools with) internal returns (SzrPoolsTreasury) {
        return maker.make(core, manager, IMetricFactory(address(metricFactory)), with);
    }

    function _approveAll(TestAsset asset) internal {
        asset.mint(address(this), 100_000_000e18);
        asset.approve(address(provider), type(uint256).max);
        asset.approve(address(pools), type(uint256).max);
    }

    function _sorted(address one, address two) internal pure returns (address, address) {
        return one < two ? (one, two) : (two, one);
    }

    /// A hookless v4 pool at price one, deep enough that a trade only costs the fee. Either
    /// token may be zero for native ETH.
    function _v4Pool(address one, address two) internal returns (PoolKey memory key) {
        (address low, address high) = _sorted(one, two);
        key = PoolKey(Currency.wrap(low), Currency.wrap(high), 3_000, 60, IHooks(address(0)));
        manager.initialize(key, uint160(1 << 96));
        uint256 value = low == address(0) ? 20_000e18 : 0;
        provider.modifyLiquidity{ value: value }(
            key,
            IPoolManager.ModifyLiquidityParams(
                TickMath.minUsableTick(60), TickMath.maxUsableTick(60), int256(10_000e18), 0
            ),
            ""
        );
    }

    /// A Metric pool at price one holding plenty of both tokens.
    function _metricPool(address one, address two) internal returns (MockMetricPool pool) {
        (address low, address high) = _sorted(one, two);
        pool = new MockMetricPool(address(metricFactory), low, high, 1, 1, uint128(1 << 64));
        metricFactory.register(address(pool));
        TestAsset(low).mint(address(pool), 1_000_000e18);
        TestAsset(high).mint(address(pool), 1_000_000e18);
    }

    /// A started pool of two equal-weight test tokens, 100,000 of each, with `hook`.
    function _indexPool(address one, address two, address hook)
        internal
        returns (uint256 id, address share)
    {
        (address low, address high) = _sorted(one, two);
        address[] memory list = new address[](2);
        list[0] = low;
        list[1] = high;
        if (hook != address(0)) pools.setHookApproved(hook, true);
        id = pools.create("T", "T", list, _halves(), FEE, hook);
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 100_000e18;
        amounts[1] = 100_000e18;
        for (uint256 index; index < 2; index++) {
            TestAsset(list[index]).mint(address(this), 100_000e18);
            TestAsset(list[index]).approve(address(pools), type(uint256).max);
        }
        pools.start(id, amounts, 1e24, FAR);
        share = pools.pool(id).share;
    }

    function _indexPool(address one, address two) internal returns (uint256, address) {
        return _indexPool(one, two, address(0));
    }

    function _halves() internal pure returns (uint256[] memory weights) {
        weights = new uint256[](2);
        weights[0] = 0.5e18;
        weights[1] = 0.5e18;
    }

    function _v4Hop(PoolKey memory key, address out)
        internal
        pure
        returns (TreasuryPoolsRoutes.Hop memory)
    {
        return TreasuryPoolsRoutes.Hop(TreasuryPoolsRoutes.Venue.V4, key, address(0), out);
    }

    function _metricHop(address pool, address out)
        internal
        pure
        returns (TreasuryPoolsRoutes.Hop memory)
    {
        PoolKey memory none;
        return TreasuryPoolsRoutes.Hop(TreasuryPoolsRoutes.Venue.METRIC, none, pool, out);
    }

    /// `share` is the pool's share address, which names the pool.
    function _indexHop(address share, address out)
        internal
        pure
        returns (TreasuryPoolsRoutes.Hop memory)
    {
        PoolKey memory none;
        return TreasuryPoolsRoutes.Hop(TreasuryPoolsRoutes.Venue.INDEX, none, share, out);
    }

    function _route(TreasuryPoolsRoutes.Hop memory one)
        internal
        pure
        returns (TreasuryPoolsRoutes.Hop[] memory r)
    {
        r = new TreasuryPoolsRoutes.Hop[](1);
        r[0] = one;
    }

    function _route(TreasuryPoolsRoutes.Hop memory one, TreasuryPoolsRoutes.Hop memory two)
        internal
        pure
        returns (TreasuryPoolsRoutes.Hop[] memory r)
    {
        r = new TreasuryPoolsRoutes.Hop[](2);
        r[0] = one;
        r[1] = two;
    }

    function _empty() internal pure returns (TreasuryPoolsRoutes.Hop[] memory) {
        return new TreasuryPoolsRoutes.Hop[](0);
    }

    function _list(address one) internal pure returns (address[] memory list) {
        list = new address[](1);
        list[0] = one;
    }

    function _list(address one, address two) internal pure returns (address[] memory list) {
        list = new address[](2);
        list[0] = one;
        list[1] = two;
    }

    function _mark() internal {
        reserveBefore = core.reserveCash();
        paidBefore = backing.balanceOf(core.economics().beneficiary());
    }

    /// Funds the treasury with `amount` of `asset` and backs it along `route`.
    function _back(TestAsset asset, uint256 amount, TreasuryPoolsRoutes.Hop[] memory route)
        internal
        returns (uint256 backed, uint256 teamFee)
    {
        asset.mint(address(treasury), amount);
        _mark();
        return treasury.back(address(asset), amount, route, 1, FAR);
    }

    /// What `back` must have done: the team got Core's own share of what the route made,
    /// Core's reserves got the rest, and nothing stayed behind or went to `SzrEconomics`.
    function _assertBacked(uint256 backed, uint256 teamFee) internal view {
        assertEq(teamFee, core.economics().liquidityTeamFee(backed + teamFee), "team share");
        assertEq(core.reserveCash(), reserveBefore + backed, "reserves");
        assertEq(
            backing.balanceOf(core.economics().beneficiary()), paidBefore + teamFee, "paid"
        );
        assertEq(backing.balanceOf(address(treasury)), 0, "treasury weth");
        assertEq(backing.balanceOf(address(core.economics())), 0, "economics");
        assertEq(address(treasury).balance, 0, "treasury ether");
        assertEq(backing.allowance(address(treasury), address(core)), 0, "approval");
    }

    /// A nested pair: inner pool B of coin and usdg, outer pool A of B's share and WETH,
    /// 100,000 shares of B and 100,000 WETH in A. This contract keeps the rest of B's shares.
    function _nested()
        internal
        returns (uint256 idB, address shareB, uint256 idA, address shareA)
    {
        (idB, shareB) = _indexPool(address(coin), address(usdg));
        TestAsset(shareB).approve(address(pools), type(uint256).max);
        (address low, address high) = _sorted(shareB, address(backing));
        address[] memory list = _list(low, high);
        idA = pools.create("A", "A", list, _halves(), FEE, address(0));
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 100_000e18;
        amounts[1] = 100_000e18;
        pools.start(idA, amounts, 1e24, FAR);
        shareA = pools.pool(idA).share;
    }
}
