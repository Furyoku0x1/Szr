// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { PoolModifyLiquidityTest } from "v4-core/test/PoolModifyLiquidityTest.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { TestAsset } from "./TestAsset.sol";
import { WrappingAsset } from "./ArbitrageNative.sol";
import { MockMetricFactory, MockMetricPool } from "./metric/MockMetricPool.sol";
import { HookAuthority } from "../../src/HookAuthority.sol";
import { IndexPool } from "../../src/index/IndexPool.sol";
import { IndexPoolFactory } from "../../src/index/IndexPoolFactory.sol";
import { IMetricFactory } from "../../src/interfaces/metric/IMetricFactory.sol";
import { ISzrLiquidity } from "../../src/interfaces/ISzrModules.sol";
import { RemoteTreasury } from "../../src/treasury/RemoteTreasury.sol";
import { TreasuryRoutes } from "../../src/treasury/TreasuryRoutes.sol";

/// @dev A chain without SZR: a real pool manager, a WETH that wraps, a `HookAuthority` whose
/// manager is this contract, and a remote treasury over them. The treasury is built from its
/// artifact because it carries the whole index pool factory in its creation code.
abstract contract RemoteWorld is Test {
    uint256 internal constant FAR = type(uint256).max;
    uint256 internal constant HOME_CHAIN = 4663;

    IPoolManager internal manager;
    WrappingAsset internal weth;
    HookAuthority internal authority;
    MockMetricFactory internal metricFactory;
    RemoteTreasury internal treasury;
    IndexPoolFactory internal indexFactory;
    PoolModifyLiquidityTest internal provider;
    TestAsset internal coin;
    TestAsset internal usdg;
    address internal home = address(0x4663);
    address internal alice = address(0xA11CE);

    receive() external payable { }

    function setUp() public virtual {
        manager =
            IPoolManager(deployCode("PoolManager.sol:PoolManager", abi.encode(address(this))));
        weth = new WrappingAsset();
        vm.deal(address(weth), 1_000_000e18);
        vm.deal(address(this), 1_000_000e18);
        authority = new HookAuthority(address(manager), address(weth), address(this));
        metricFactory = new MockMetricFactory();
        treasury = _remote(IMetricFactory(address(metricFactory)));
        indexFactory = treasury.indexFactory();
        provider = new PoolModifyLiquidityTest(manager);
        coin = new TestAsset();
        usdg = new TestAsset();
        _approveAll(weth);
        _approveAll(coin);
        _approveAll(usdg);
    }

    function _remote(IMetricFactory factory) internal returns (RemoteTreasury) {
        return RemoteTreasury(
            payable(deployCode(
                    "RemoteTreasury.sol:RemoteTreasury",
                    abi.encode(
                        ISzrLiquidity(address(authority)),
                        manager,
                        address(weth),
                        factory,
                        home,
                        HOME_CHAIN
                    )
                ))
        );
    }

    function _approveAll(TestAsset asset) internal {
        asset.mint(address(this), 100_000_000e18);
        asset.approve(address(provider), type(uint256).max);
    }

    function _sorted(address one, address two) internal pure returns (address, address) {
        return one < two ? (one, two) : (two, one);
    }

    /// A hookless v4 pool at price one, deep enough that a trade only costs the fee.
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

    function _metricPool(address one, address two) internal returns (MockMetricPool pool) {
        (address low, address high) = _sorted(one, two);
        pool = new MockMetricPool(address(metricFactory), low, high, 1, 1, uint128(1 << 64));
        metricFactory.register(address(pool));
        TestAsset(low).mint(address(pool), 1_000_000e18);
        TestAsset(high).mint(address(pool), 1_000_000e18);
    }

    /// A started index pool of two equal-weight tokens, made by the treasury's factory.
    function _indexPool(address one, address two) internal returns (IndexPool pool) {
        (address low, address high) = _sorted(one, two);
        address[] memory list = new address[](2);
        list[0] = low;
        list[1] = high;
        uint256[] memory weights = new uint256[](2);
        weights[0] = 0.5e18;
        weights[1] = 0.5e18;
        pool = IndexPool(indexFactory.create("T", "T", list, weights, 3e15, address(0), 0));
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 100_000e18;
        amounts[1] = 100_000e18;
        for (uint256 index; index < 2; index++) {
            TestAsset(list[index]).mint(address(this), 100_000e18);
            TestAsset(list[index]).approve(address(pool), type(uint256).max);
        }
        pool.start(amounts, 1e24, FAR);
    }

    function _hop(TreasuryRoutes.Venue venue, PoolKey memory key, address pool, address out)
        internal
        pure
        returns (TreasuryRoutes.Hop[] memory route)
    {
        route = new TreasuryRoutes.Hop[](1);
        route[0] = TreasuryRoutes.Hop(venue, key, pool, out);
    }

    function _v4Route(PoolKey memory key, address out)
        internal
        pure
        returns (TreasuryRoutes.Hop[] memory)
    {
        return _hop(TreasuryRoutes.Venue.V4, key, address(0), out);
    }

    function _indexRoute(address pool, address out)
        internal
        pure
        returns (TreasuryRoutes.Hop[] memory)
    {
        PoolKey memory none;
        return _hop(TreasuryRoutes.Venue.INDEX, none, pool, out);
    }

    function _metricRoute(address pool, address out)
        internal
        pure
        returns (TreasuryRoutes.Hop[] memory)
    {
        PoolKey memory none;
        return _hop(TreasuryRoutes.Venue.METRIC, none, pool, out);
    }

    function _empty() internal pure returns (TreasuryRoutes.Hop[] memory) {
        return new TreasuryRoutes.Hop[](0);
    }
}
