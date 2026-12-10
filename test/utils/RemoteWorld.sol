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
import { IIndexPools } from "./IndexPoolsWorld.sol";
import { HookAuthority } from "../../src/HookAuthority.sol";
import { IndexCustodianFees } from "../../src/index/periphery/IndexCustodianFees.sol";
import { IMetricFactory } from "../../src/interfaces/metric/IMetricFactory.sol";
import { ISzrLiquidity } from "../../src/interfaces/ISzrModules.sol";
import { RemoteTreasury } from "../../src/treasury/RemoteTreasury.sol";
import {
    ITreasuryPools,
    TreasuryPoolsRoutes
} from "../../src/treasury/TreasuryPoolsRoutes.sol";

/// @dev Deploys remote treasuries with `new`, so constructor reverts bubble up unchanged while
/// keeping creation bytecode out of test contracts.
contract RemoteTreasuryMaker {
    function make(
        ISzrLiquidity authority,
        IPoolManager poolManager,
        address weth,
        IMetricFactory metricFactory,
        ITreasuryPools pools,
        address homeTreasury,
        uint256 homeChainId
    ) external returns (RemoteTreasury) {
        return new RemoteTreasury(
            authority, poolManager, weth, metricFactory, pools, homeTreasury, homeChainId
        );
    }
}

/// @dev A chain without SZR: a real pool manager, a WETH that wraps, a `HookAuthority` whose
/// manager is this contract, a shared `IndexPools` singleton, and a remote treasury over them.
abstract contract RemoteWorld is Test {
    uint256 internal constant FAR = type(uint256).max;
    uint256 internal constant HOME_CHAIN = 4663;
    uint256 internal constant FEE = 3e15;

    IPoolManager internal manager;
    WrappingAsset internal weth;
    HookAuthority internal authority;
    MockMetricFactory internal metricFactory;
    RemoteTreasuryMaker internal maker;
    IndexCustodianFees internal custodianFees;
    IIndexPools internal pools;
    RemoteTreasury internal treasury;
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
        maker = RemoteTreasuryMaker(deployCode("RemoteWorld.sol:RemoteTreasuryMaker"));
        (treasury, pools, custodianFees) = _remote(IMetricFactory(address(metricFactory)));
        provider = new PoolModifyLiquidityTest(manager);
        coin = new TestAsset();
        usdg = new TestAsset();
        _approveAll(weth);
        _approveAll(coin);
        _approveAll(usdg);
    }

    function _remote(IMetricFactory factory)
        internal
        returns (RemoteTreasury made, IIndexPools madePools, IndexCustodianFees madeFees)
    {
        address[] memory custodians = new address[](1);
        custodians[0] = address(manager);
        address predicted = vm.computeCreateAddress(address(maker), vm.getNonce(address(maker)));
        address aux = deployCode(
            "IndexPoolsAux.sol:IndexPoolsAux",
            abi.encode(ISzrLiquidity(address(authority)), predicted, custodians)
        );
        madeFees = new IndexCustodianFees();
        address[] memory collectors = new address[](1);
        collectors[0] = address(madeFees);
        address deployed = deployCode(
            "IndexPools.sol:IndexPools",
            abi.encode(
                ISzrLiquidity(address(authority)), predicted, aux, custodians, collectors
            )
        );
        madeFees.setPools(deployed);
        madePools = IIndexPools(deployed);
        made = maker.make(
            ISzrLiquidity(address(authority)),
            manager,
            address(weth),
            factory,
            ITreasuryPools(deployed),
            home,
            HOME_CHAIN
        );
        assertEq(address(made), predicted, "predicted remote treasury");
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

    /// A started index pool of two equal-weight tokens on `on`.
    function _indexPoolOn(IIndexPools on, address one, address two)
        internal
        returns (uint256 id, address share)
    {
        (address low, address high) = _sorted(one, two);
        address[] memory list = new address[](2);
        list[0] = low;
        list[1] = high;
        uint256[] memory weights = new uint256[](2);
        weights[0] = 0.5e18;
        weights[1] = 0.5e18;
        id = on.create("T", "T", list, weights, FEE, address(0));
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 100_000e18;
        amounts[1] = 100_000e18;
        for (uint256 index; index < 2; index++) {
            TestAsset(list[index]).mint(address(this), 100_000e18);
            TestAsset(list[index]).approve(address(on), type(uint256).max);
        }
        on.start(id, amounts, 1e24, FAR);
        share = on.pool(id).share;
    }

    function _indexPool(address one, address two) internal returns (uint256 id, address share) {
        return _indexPoolOn(pools, one, two);
    }

    function _hop(
        TreasuryPoolsRoutes.Venue venue,
        PoolKey memory key,
        address pool,
        address out
    ) internal pure returns (TreasuryPoolsRoutes.Hop[] memory route) {
        route = new TreasuryPoolsRoutes.Hop[](1);
        route[0] = TreasuryPoolsRoutes.Hop(venue, key, pool, out);
    }

    function _v4Route(PoolKey memory key, address out)
        internal
        pure
        returns (TreasuryPoolsRoutes.Hop[] memory)
    {
        return _hop(TreasuryPoolsRoutes.Venue.V4, key, address(0), out);
    }

    function _indexRoute(address share, address out)
        internal
        pure
        returns (TreasuryPoolsRoutes.Hop[] memory)
    {
        PoolKey memory none;
        return _hop(TreasuryPoolsRoutes.Venue.INDEX, none, share, out);
    }

    function _metricRoute(address pool, address out)
        internal
        pure
        returns (TreasuryPoolsRoutes.Hop[] memory)
    {
        PoolKey memory none;
        return _hop(TreasuryPoolsRoutes.Venue.METRIC, none, pool, out);
    }

    function _empty() internal pure returns (TreasuryPoolsRoutes.Hop[] memory) {
        return new TreasuryPoolsRoutes.Hop[](0);
    }
}
