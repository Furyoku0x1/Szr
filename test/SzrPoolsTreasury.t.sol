// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FakePools, PoolsTreasuryWorld } from "./utils/PoolsTreasuryWorld.sol";
import { TestAsset } from "./utils/TestAsset.sol";
import { MockMetricPool } from "./utils/metric/MockMetricPool.sol";
import { SzrPoolsTreasury } from "../src/treasury/SzrPoolsTreasury.sol";
import { ITreasuryPools, TreasuryPoolsRoutes } from "../src/treasury/TreasuryPoolsRoutes.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { SzrCore } from "../src/SzrCore.sol";
import { IMetricFactory } from "../src/interfaces/metric/IMetricFactory.sol";
import { ISzrLiquidity } from "../src/interfaces/ISzrModules.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";

/// @dev The constructor, the manager gate, and the route checks, ported from
/// `SzrTreasury.t.sol` and `SzrTreasuryConstructor.t.sol`.
contract SzrPoolsTreasuryTest is PoolsTreasuryWorld {
    function test_constructorReadsCoreAndThePools() public view {
        assertEq(treasury.szr(), address(core.token()));
        assertEq(treasury.weth(), address(backing));
        assertEq(address(treasury.core()), address(core));
        assertEq(treasury.manager(), address(this));
        assertEq(address(treasury.pools()), address(pools));
        assertEq(pools.protocol(), address(treasury));
        assertEq(address(pools.liquidity()), address(locker));
        assertEq(address(treasury.metricFactory()), address(metricFactory));
        assertEq(address(treasury.poolManager()), address(manager));
    }

    function test_constructorRefusesZeroPools() public {
        vm.expectRevert(TreasuryPoolsRoutes.ZeroAddress.selector);
        _make(ITreasuryPools(address(0)));
    }

    function test_constructorRefusesPoolsThatPayAnotherProtocol() public {
        // The real pools pay the treasury of the world, not a new one.
        vm.expectRevert(TreasuryPoolsRoutes.WrongPools.selector);
        _make(ITreasuryPools(address(pools)));
        FakePools fake = new FakePools(ISzrLiquidity(address(locker)), address(0));
        fake.setProtocol(address(0xBEEF));
        vm.expectRevert(TreasuryPoolsRoutes.WrongPools.selector);
        _make(ITreasuryPools(address(fake)));
        // The same fake answering with the treasury being built is taken.
        fake.setProtocol(address(0));
        _make(ITreasuryPools(address(fake)));
    }

    function test_constructorRefusesPoolsOfAnotherLiquidity() public {
        FakePools fake = new FakePools(ISzrLiquidity(address(0xdead)), address(0));
        vm.expectRevert(TreasuryPoolsRoutes.WrongPools.selector);
        _make(ITreasuryPools(address(fake)));
    }

    function test_constructorRefusesZeroCoreOrPoolManagerOrMetricFactory() public {
        FakePools fake = new FakePools(ISzrLiquidity(address(locker)), address(0));
        ITreasuryPools with = ITreasuryPools(address(fake));
        IMetricFactory factory = IMetricFactory(address(metricFactory));
        vm.expectRevert(TreasuryPoolsRoutes.ZeroAddress.selector);
        maker.make(SzrCore(address(0)), manager, factory, with);
        vm.expectRevert(TreasuryPoolsRoutes.ZeroAddress.selector);
        maker.make(core, IPoolManager(address(0)), factory, with);
        vm.expectRevert(TreasuryPoolsRoutes.ZeroAddress.selector);
        maker.make(core, manager, IMetricFactory(address(0)), with);
    }

    function test_onlyTheManagerMayCall() public {
        backing.mint(address(treasury), 10e18);
        vm.startPrank(alice);
        vm.expectRevert(TreasuryPoolsRoutes.NotManager.selector);
        treasury.back(address(backing), 10e18, _empty(), 0, FAR);
        vm.expectRevert(TreasuryPoolsRoutes.NotManager.selector);
        treasury.retire(address(szrToken), 10e18, _empty(), 0, FAR);
        vm.expectRevert(TreasuryPoolsRoutes.NotManager.selector);
        treasury.exitIndex(1, 1, new uint256[](2), new address[](0), FAR);
        vm.stopPrank();
    }

    function test_aNewManagerTakesOverWithNoChangeHere() public {
        backing.mint(address(treasury), 10e18);
        locker.nominateManager(alice);
        vm.prank(alice);
        locker.acceptManager();
        vm.expectRevert(TreasuryPoolsRoutes.NotManager.selector);
        treasury.back(address(backing), 10e18, _empty(), 0, FAR);
        vm.prank(alice);
        treasury.back(address(backing), 10e18, _empty(), 0, FAR);
    }

    function test_backWithNoHopsSplitsHeldWeth() public {
        uint256 navBefore = core.NAV();
        (uint256 backed, uint256 fee) = _back(backing, 1_000e18, _empty());
        assertEq(fee, 330e18);
        assertEq(backed, 670e18);
        _assertBacked(backed, fee);
        assertGt(core.NAV(), navBefore, "nav rose");
    }

    function test_retireWithNoHopsReturnsSzrToTheSale() public {
        szrToken.transfer(address(treasury), 500e18);
        uint256 supply = core.activeSupply();
        uint256 inventory = core.unreleasedSupply();
        uint256 retired = treasury.retire(address(szrToken), 500e18, _empty(), 500e18, FAR);
        assertEq(retired, 500e18);
        assertEq(core.activeSupply(), supply - 500e18);
        assertEq(core.unreleasedSupply(), inventory + 500e18);
        assertEq(szrToken.balanceOf(address(treasury)), 0);
        assertEq(szrToken.allowance(address(treasury), address(core)), 0);
    }

    function test_routeChecks() public {
        coin.mint(address(treasury), 10);
        usdg.mint(address(treasury), 10);
        TreasuryPoolsRoutes.Hop[] memory five = new TreasuryPoolsRoutes.Hop[](5);
        vm.expectRevert(TreasuryPoolsRoutes.TooManyHops.selector);
        treasury.back(address(coin), 1, five, 0, FAR);
        vm.expectRevert(TreasuryPoolsRoutes.ZeroAmount.selector);
        treasury.back(address(coin), 0, _empty(), 0, FAR);
        vm.expectRevert(TreasuryPoolsRoutes.BadRoute.selector);
        treasury.back(address(coin), 1, _empty(), 0, FAR);
        vm.expectRevert(TreasuryPoolsRoutes.BadRoute.selector);
        treasury.retire(address(coin), 1, _empty(), 0, FAR);
        vm.expectRevert(TreasuryPoolsRoutes.BadRoute.selector);
        treasury.back(address(0), 1, _empty(), 0, FAR);
        PoolKey memory pool = _v4Pool(address(backing), address(coin));
        vm.expectRevert(TreasuryPoolsRoutes.BadRoute.selector);
        treasury.retire(address(coin), 1, _route(_v4Hop(pool, address(backing))), 0, FAR);
        vm.expectRevert(TreasuryPoolsRoutes.BadRoute.selector);
        treasury.back(address(usdg), 1, _route(_v4Hop(pool, address(backing))), 0, FAR);
        vm.expectRevert(TreasuryPoolsRoutes.BadRoute.selector);
        treasury.back(address(backing), 1, _route(_v4Hop(pool, address(backing))), 0, FAR);
        address metric = address(_metricPool(address(usdg), address(backing)));
        vm.expectRevert(TreasuryPoolsRoutes.BadRoute.selector);
        treasury.back(address(coin), 1, _route(_metricHop(metric, address(backing))), 0, FAR);
        // An index hop to a token the pool does not hold: the pools contract says no.
        (, address share) = _indexPool(address(usdg), address(backing));
        vm.expectRevert(IndexPoolsState.UnknownToken.selector);
        treasury.back(address(usdg), 1, _route(_indexHop(share, address(coin))), 0, FAR);
        vm.expectRevert(TreasuryPoolsRoutes.BadRoute.selector);
        treasury.back(address(usdg), 1, _route(_metricHop(metric, address(0))), 0, FAR);
    }

    function test_minimumAndDeadline() public {
        PoolKey memory pool = _v4Pool(address(backing), address(coin));
        coin.mint(address(treasury), 100e18);
        TreasuryPoolsRoutes.Hop[] memory route = _route(_v4Hop(pool, address(backing)));
        vm.expectRevert(TreasuryPoolsRoutes.BelowMinimum.selector);
        treasury.back(address(coin), 100e18, route, 100e18, FAR);
        assertEq(coin.balanceOf(address(treasury)), 100e18, "input kept");
        vm.expectRevert(TreasuryPoolsRoutes.DeadlinePassed.selector);
        treasury.back(address(coin), 100e18, route, 1, block.timestamp - 1);
        vm.expectRevert(TreasuryPoolsRoutes.DeadlinePassed.selector);
        treasury.retire(address(coin), 100e18, route, 1, block.timestamp - 1);
        vm.expectRevert(TreasuryPoolsRoutes.DeadlinePassed.selector);
        treasury.exitIndex(1, 1, new uint256[](2), new address[](0), block.timestamp - 1);
    }

    function test_callsFromStrangersToTheCallbacksRevert() public {
        vm.expectRevert(TreasuryPoolsRoutes.NotPool.selector);
        treasury.unlockCallback("");
        vm.expectRevert(TreasuryPoolsRoutes.NotPool.selector);
        treasury.metricOmmSwapCallback(1, 0, "");
    }
}

/// @dev Routes over every venue, ported from `SzrTreasuryRoutes.t.sol`, with INDEX hops on
/// the shared pools contract.
/// The allowance checks here pass with or without the reset to zero, since the real pools
/// spend the whole approval; a missing reset is caught only by the tests whose pools pull
/// less than approved (`SzrPoolsTreasuryHostile.t.sol`, `SzrPoolsTreasuryFuzz.t.sol`).
contract SzrPoolsTreasuryRoutesTest is PoolsTreasuryWorld {
    function _assertDone(uint256 backed, uint256 fee, uint256 inAmount) internal view {
        _assertBacked(backed, fee);
        assertGt(backed + fee, inAmount * 98 / 100, "close to the input");
        assertLe(backed + fee, inAmount, "no more than the input");
    }

    function test_backThroughV4() public {
        PoolKey memory pool = _v4Pool(address(backing), address(coin));
        (uint256 backed, uint256 fee) =
            _back(coin, 100e18, _route(_v4Hop(pool, address(backing))));
        _assertDone(backed, fee, 100e18);
    }

    function test_backThroughMetricInBothDirections() public {
        MockMetricPool pool = _metricPool(address(coin), address(backing));
        (uint256 backed, uint256 fee) =
            _back(coin, 100e18, _route(_metricHop(address(pool), address(backing))));
        assertEq(backed + fee, 100e18, "price one");
        _assertBacked(backed, fee);
        _mark();
        backing.mint(address(treasury), 50e18);
        TreasuryPoolsRoutes.Hop[] memory route = _route(
            _metricHop(address(pool), address(coin)),
            _metricHop(address(pool), address(backing))
        );
        (backed, fee) = treasury.back(address(backing), 50e18, route, 50e18, FAR);
        _assertBacked(backed, fee);
        assertEq(backed + fee, 50e18);
    }

    function test_backThroughAnIndexPoolAndTheApprovalIsReset() public {
        (, address share) = _indexPool(address(usdg), address(backing));
        uint256 before = usdg.balanceOf(address(pools));
        (uint256 backed, uint256 fee) =
            _back(usdg, 100e18, _route(_indexHop(share, address(backing))));
        _assertDone(backed, fee, 100e18);
        assertEq(usdg.allowance(address(treasury), address(pools)), 0, "approval");
        assertEq(usdg.balanceOf(address(treasury)), 0);
        assertEq(usdg.balanceOf(address(pools)), before + 100e18, "exactly the input");
    }

    function test_retireThroughAnIndexPool() public {
        address share = _szrPool();
        usdg.mint(address(treasury), 100e18);
        uint256 inventory = core.unreleasedSupply();
        uint256 retired = treasury.retire(
            address(usdg), 100e18, _route(_indexHop(share, address(szrToken))), 1, FAR
        );
        assertGt(retired, 98e18);
        assertEq(core.unreleasedSupply(), inventory + retired);
        assertEq(usdg.allowance(address(treasury), address(pools)), 0, "approval");
        assertEq(szrToken.balanceOf(address(treasury)), 0);
    }

    /// A pool of usdg and SZR, 10,000 of each, started from this contract's SZR.
    function _szrPool() internal returns (address share) {
        (address low, address high) = _sorted(address(usdg), address(szrToken));
        szrToken.approve(address(pools), type(uint256).max);
        uint256 id = pools.create("S", "S", _list(low, high), _halves(), FEE, address(0));
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 10_000e18;
        amounts[1] = 10_000e18;
        pools.start(id, amounts, 1e24, FAR);
        share = pools.pool(id).share;
    }

    function test_mixedMultihopIndexThenMetric() public {
        (, address share) = _indexPool(address(coin), address(usdg));
        MockMetricPool metric = _metricPool(address(usdg), address(backing));
        TreasuryPoolsRoutes.Hop[] memory route = _route(
            _indexHop(share, address(usdg)), _metricHop(address(metric), address(backing))
        );
        (uint256 backed, uint256 fee) = _back(coin, 100e18, route);
        _assertDone(backed, fee, 100e18);
        assertEq(coin.allowance(address(treasury), address(pools)), 0, "approval");
    }

    function test_mixedMultihopV4ThenIndexAndIndexThenV4() public {
        PoolKey memory v4 = _v4Pool(address(coin), address(usdg));
        (, address share) = _indexPool(address(usdg), address(backing));
        (uint256 backed, uint256 fee) = _back(
            coin, 100e18, _route(_v4Hop(v4, address(usdg)), _indexHop(share, address(backing)))
        );
        assertGt(backed + fee, 99e18 * 98 / 100);
        _assertBacked(backed, fee);
        assertEq(usdg.allowance(address(treasury), address(pools)), 0, "approval");
        PoolKey memory out = _v4Pool(address(usdg), address(backing));
        (, address coinShare) = _indexPool(address(coin), address(usdg));
        (backed, fee) = _back(
            coin,
            100e18,
            _route(_indexHop(coinShare, address(usdg)), _v4Hop(out, address(backing)))
        );
        assertGt(backed + fee, 99e18 * 98 / 100);
        _assertBacked(backed, fee);
        assertEq(coin.allowance(address(treasury), address(pools)), 0, "approval");
    }

    function test_aRouteMayEndInNativeEthWhichIsWrapped() public {
        PoolKey memory pool = _v4Pool(address(0), address(coin));
        (uint256 backed, uint256 fee) = _back(coin, 100e18, _route(_v4Hop(pool, address(0))));
        _assertDone(backed, fee, 100e18);
    }

    function test_aRouteMayStartFromWethThroughNativeEth() public {
        PoolKey memory native = _v4Pool(address(0), address(coin));
        PoolKey memory erc20 = _v4Pool(address(backing), address(coin));
        TreasuryPoolsRoutes.Hop[] memory route =
            _route(_v4Hop(native, address(coin)), _v4Hop(erc20, address(backing)));
        (uint256 backed, uint256 fee) = _back(backing, 100e18, route);
        assertGt(backed + fee, 95e18, "two fees");
        assertLt(backed + fee, 100e18);
        _assertBacked(backed, fee);
    }

    function test_aPartialMetricFillLeavesTheRestAndTheNextIndexHopSpendsOnlyWhatCameIn()
        public
    {
        MockMetricPool metric = _metricPool(address(coin), address(usdg));
        metric.setMaxFill(40e18);
        (, address share) = _indexPool(address(usdg), address(backing));
        uint256 poolUsdg = usdg.balanceOf(address(pools));
        TreasuryPoolsRoutes.Hop[] memory route = _route(
            _metricHop(address(metric), address(usdg)), _indexHop(share, address(backing))
        );
        (uint256 backed, uint256 fee) = _back(coin, 100e18, route);
        assertEq(coin.balanceOf(address(treasury)), 60e18, "unfilled input waits");
        assertEq(usdg.balanceOf(address(pools)), poolUsdg + 40e18, "only what came in");
        assertEq(usdg.balanceOf(address(treasury)), 0);
        assertGt(backed + fee, 39e18 * 98 / 100);
        assertLt(backed + fee, 40e18);
    }

    function test_thePoolsCutReachesCoreAsBacking() public {
        (uint256 id,) = _indexPool(address(coin), address(backing));
        for (uint256 index; index < 4; index++) {
            _swap(id, address(coin), address(backing), 1_000e18);
            _swap(id, address(backing), address(coin), 1_000e18);
        }
        assertGt(pools.owed(address(coin)), 0);
        uint256 cutCoin = pools.payProtocol(address(coin));
        uint256 cutWeth = pools.payProtocol(address(backing));
        _mark();
        assertEq(coin.balanceOf(address(treasury)), cutCoin);
        assertEq(backing.balanceOf(address(treasury)), cutWeth);
        address share = pools.pool(id).share;
        (uint256 backed, uint256 fee) = treasury.back(
            address(coin), cutCoin, _route(_indexHop(share, address(backing))), 1, FAR
        );
        (uint256 more, uint256 moreFee) =
            treasury.back(address(backing), cutWeth, _empty(), cutWeth, FAR);
        assertEq(more + moreFee, cutWeth, "the cut in weth needs no hop");
        _assertBacked(backed + more, fee + moreFee);
        assertEq(coin.balanceOf(address(treasury)), 0);
    }

    function _swap(uint256 id, address tokenIn, address tokenOut, uint256 amount) internal {
        IndexPools.Step[] memory steps = new IndexPools.Step[](1);
        steps[0] = IndexPools.Step(id, tokenIn, tokenOut, amount, true, 0);
        pools.swap(steps, address(this), FAR);
    }

    function test_unknownShareAddressRevertsUnknownPoolBeforeAnySwap() public {
        coin.mint(address(treasury), 10e18);
        bytes memory swapCall = abi.encodeWithSelector(IndexPools.swap.selector);
        vm.expectCall(address(pools), swapCall, 0);
        vm.expectRevert(TreasuryPoolsRoutes.UnknownPool.selector);
        treasury.back(
            address(coin), 10e18, _route(_indexHop(address(usdg), address(backing))), 0, FAR
        );
        // The pools contract itself is not a share either.
        vm.expectRevert(TreasuryPoolsRoutes.UnknownPool.selector);
        treasury.back(
            address(coin), 10e18, _route(_indexHop(address(pools), address(backing))), 0, FAR
        );
        assertEq(coin.balanceOf(address(treasury)), 10e18);
    }

    function test_aShareAsTheInputOfAV4OrMetricHopRevertsShareInput() public {
        (, address share,, address shareA) = _nested();
        TestAsset(share).transfer(address(treasury), 10e18);
        TestAsset(share).approve(address(provider), type(uint256).max);
        PoolKey memory v4 = _v4Pool(share, address(backing));
        vm.expectRevert(TreasuryPoolsRoutes.ShareInput.selector);
        treasury.back(share, 10e18, _route(_v4Hop(v4, address(backing))), 0, FAR);
        MockMetricPool metric = _shareMetric(share);
        vm.expectRevert(TreasuryPoolsRoutes.ShareInput.selector);
        treasury.back(
            share, 10e18, _route(_metricHop(address(metric), address(backing))), 0, FAR
        );
        // A share bought by an earlier hop is refused the same way.
        backing.mint(address(treasury), 10e18);
        vm.expectRevert(TreasuryPoolsRoutes.ShareInput.selector);
        treasury.back(
            address(backing),
            10e18,
            _route(_indexHop(shareA, share), _v4Hop(v4, address(backing))),
            0,
            FAR
        );
        assertEq(TestAsset(share).balanceOf(address(treasury)), 10e18, "shares stay");
    }

    /// A Metric pool listing a share, holding nothing: the refusal comes before any call.
    function _shareMetric(address share) internal returns (MockMetricPool pool) {
        (address low, address high) = _sorted(share, address(backing));
        pool = new MockMetricPool(address(metricFactory), low, high, 1, 1, uint128(1 << 64));
        metricFactory.register(address(pool));
    }
}
