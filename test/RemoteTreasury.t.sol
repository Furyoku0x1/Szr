// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { RemoteWorld } from "./utils/RemoteWorld.sol";
import { TestAsset } from "./utils/TestAsset.sol";
import { MockMetricPool } from "./utils/metric/MockMetricPool.sol";
import { IIndexPools } from "./utils/IndexPoolsWorld.sol";
import { HostileMetric } from "./SzrTreasuryRoutes.t.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { RemoteTreasury } from "../src/treasury/RemoteTreasury.sol";
import { TreasuryPoolsRoutes } from "../src/treasury/TreasuryPoolsRoutes.sol";
import { IMetricFactory } from "../src/interfaces/metric/IMetricFactory.sol";

contract RemoteTreasuryTest is RemoteWorld {
    event EtherWrapped(uint256 amount);
    event AdapterSet(address indexed adapter, bool allowed);
    event Converted(
        address indexed tokenIn, uint256 amountIn, address tokenOut, uint256 received
    );

    function _bridgeable() internal returns (address adapter) {
        adapter = address(new Marker());
        treasury.setAdapter(adapter, true);
    }

    function test_constructorState() public view {
        assertEq(address(treasury.authority()), address(authority));
        assertEq(treasury.homeTreasury(), home);
        assertEq(treasury.homeChainId(), HOME_CHAIN);
        assertEq(address(treasury.poolManager()), address(manager));
        assertEq(treasury.weth(), address(weth));
        assertEq(address(treasury.pools()), address(pools));
        assertEq(treasury.manager(), address(this));
        assertEq(pools.protocol(), address(treasury), "pools pays the treasury");
        assertEq(address(pools.liquidity()), address(authority), "pools manager");
    }

    function test_onlyTheManagerMayCall() public {
        address adapter = _bridgeable();
        vm.startPrank(alice);
        vm.expectRevert(TreasuryPoolsRoutes.NotManager.selector);
        treasury.setAdapter(adapter, false);
        vm.expectRevert(TreasuryPoolsRoutes.NotManager.selector);
        treasury.convert(address(coin), 1, _empty(), 0, FAR);
        vm.expectRevert(TreasuryPoolsRoutes.NotManager.selector);
        treasury.bridge(adapter, address(coin), 1, 0, "", FAR);
        vm.expectRevert(TreasuryPoolsRoutes.NotManager.selector);
        treasury.exitIndex(1, 1, new uint256[](2), new address[](0), FAR);
        vm.stopPrank();
    }

    function test_aNewManagerTakesOverWithNoChangeHere() public {
        authority.nominateManager(alice);
        vm.prank(alice);
        authority.acceptManager();
        assertEq(treasury.manager(), alice);
        vm.expectRevert(TreasuryPoolsRoutes.NotManager.selector);
        treasury.setAdapter(address(this), true);
        address adapter = address(new Marker());
        vm.prank(alice);
        treasury.setAdapter(adapter, true);
    }

    function test_setAdapterNeedsCodeAndRemovalStopsBridge() public {
        vm.expectRevert(RemoteTreasury.MissingCode.selector);
        treasury.setAdapter(address(0xdead), true);
        address adapter = address(new Marker());
        vm.expectEmit(true, false, false, true);
        emit AdapterSet(adapter, true);
        treasury.setAdapter(adapter, true);
        assertTrue(treasury.isAdapter(adapter));
        coin.mint(address(treasury), 10);
        treasury.bridge(adapter, address(coin), 10, 0, "", FAR);
        treasury.setAdapter(adapter, false);
        assertFalse(treasury.isAdapter(adapter));
        coin.mint(address(treasury), 10);
        vm.expectRevert(RemoteTreasury.NotAdapter.selector);
        treasury.bridge(adapter, address(coin), 10, 0, "", FAR);
    }

    // ----- convert -----

    function test_convertThroughV4() public {
        PoolKey memory pool = _v4Pool(address(weth), address(coin));
        coin.mint(address(treasury), 100e18);
        vm.expectEmit(true, false, false, false);
        emit Converted(address(coin), 100e18, address(weth), 0);
        uint256 got =
            treasury.convert(address(coin), 100e18, _v4Route(pool, address(weth)), 95e18, FAR);
        assertGt(got, 95e18);
        assertEq(weth.balanceOf(address(treasury)), got, "the output stays here");
        assertEq(coin.balanceOf(address(treasury)), 0);
    }

    function test_convertThroughAnIndexPoolToAnyToken() public {
        (, address share) = _indexPool(address(usdg), address(coin));
        coin.mint(address(treasury), 100e18);
        uint256 got = treasury.convert(
            address(coin), 100e18, _indexRoute(share, address(usdg)), 95e18, FAR
        );
        assertGt(got, 95e18);
        assertEq(usdg.balanceOf(address(treasury)), got, "the last token is not WETH");
        assertEq(coin.allowance(address(treasury), address(pools)), 0, "approval reset");
    }

    function test_convertThroughMetric() public {
        MockMetricPool pool = _metricPool(address(usdg), address(coin));
        coin.mint(address(treasury), 100e18);
        uint256 got = treasury.convert(
            address(coin), 100e18, _metricRoute(address(pool), address(usdg)), 100e18, FAR
        );
        assertEq(got, 100e18);
    }

    function test_aRouteEndingInNativeEthLeavesWeth() public {
        PoolKey memory pool = _v4Pool(address(0), address(coin));
        coin.mint(address(treasury), 100e18);
        uint256 got =
            treasury.convert(address(coin), 100e18, _v4Route(pool, address(0)), 1, FAR);
        assertEq(weth.balanceOf(address(treasury)), got);
        assertEq(address(treasury).balance, 0);
    }

    function test_convertWithNoRouteReverts() public {
        coin.mint(address(treasury), 10);
        vm.expectRevert(TreasuryPoolsRoutes.BadRoute.selector);
        treasury.convert(address(coin), 10, _empty(), 0, FAR);
    }

    function test_convertChecks() public {
        (, address share) = _indexPool(address(usdg), address(coin));
        coin.mint(address(treasury), 100e18);
        TreasuryPoolsRoutes.Hop[] memory route = _indexRoute(share, address(usdg));
        vm.expectRevert(TreasuryPoolsRoutes.BelowMinimum.selector);
        treasury.convert(address(coin), 100e18, route, 100e18, FAR);
        vm.warp(1000);
        vm.expectRevert(TreasuryPoolsRoutes.DeadlinePassed.selector);
        treasury.convert(address(coin), 100e18, route, 0, 999);
        vm.expectRevert(TreasuryPoolsRoutes.ZeroAmount.selector);
        treasury.convert(address(coin), 0, route, 0, FAR);
        vm.expectRevert(TreasuryPoolsRoutes.TooManyHops.selector);
        treasury.convert(address(coin), 1, new TreasuryPoolsRoutes.Hop[](5), 0, FAR);
        vm.expectRevert(TreasuryPoolsRoutes.BadRoute.selector);
        treasury.convert(address(0), 1, route, 0, FAR);
        // A hop that returns the token it was given.
        vm.expectRevert(TreasuryPoolsRoutes.BadRoute.selector);
        treasury.convert(address(coin), 1, _indexRoute(share, address(coin)), 0, FAR);
    }

    function test_withNoMetricFactoryAMetricHopRevertsUnknownPool() public {
        (RemoteTreasury bare, IIndexPools barePools,) = _remote(IMetricFactory(address(0)));
        MockMetricPool pool = _metricPool(address(usdg), address(coin));
        coin.mint(address(bare), 100e18);
        vm.expectRevert(TreasuryPoolsRoutes.UnknownPool.selector);
        bare.convert(address(coin), 1e18, _metricRoute(address(pool), address(usdg)), 0, FAR);
        // Index hops on its own pools singleton still work.
        (, address share) = _indexPoolOn(barePools, address(usdg), address(coin));
        uint256 got =
            bare.convert(address(coin), 1e18, _indexRoute(share, address(usdg)), 0, FAR);
        assertGt(got, 0);
    }

    function test_hopGuaranteesHoldHere() public {
        MockMetricPool pool = _metricPool(address(coin), address(usdg));
        pool.setMode(3, 1);
        coin.mint(address(treasury), 100e18);
        vm.expectRevert(TreasuryPoolsRoutes.Overspent.selector);
        treasury.convert(
            address(coin), 99e18, _metricRoute(address(pool), address(usdg)), 0, FAR
        );
        TreasuryPoolsRoutes.Hop[] memory fake = _indexRoute(address(0xBEEF), address(usdg));
        vm.expectRevert(TreasuryPoolsRoutes.UnknownPool.selector);
        treasury.convert(address(coin), 1e18, fake, 0, FAR);
    }

    function test_shareInputOnV4OrMetricReverts() public {
        (, address share) = _indexPool(address(usdg), address(coin));
        IndexShare(share).transfer(address(treasury), 10e18);
        IndexShare(share).approve(address(provider), type(uint256).max);
        PoolKey memory v4 = _v4Pool(share, address(weth));
        vm.expectRevert(TreasuryPoolsRoutes.ShareInput.selector);
        treasury.convert(share, 1e18, _v4Route(v4, address(weth)), 0, FAR);
        (address low, address high) = _sorted(share, address(usdg));
        MockMetricPool metric =
            new MockMetricPool(address(metricFactory), low, high, 1, 1, uint128(1 << 64));
        metricFactory.register(address(metric));
        vm.expectRevert(TreasuryPoolsRoutes.ShareInput.selector);
        treasury.convert(share, 1e18, _metricRoute(address(metric), address(usdg)), 0, FAR);
    }

    function test_collectExitAndClaimIndexWorkHere() public {
        (uint256 id, address share) = _indexPool(address(usdg), address(coin));
        IndexShare(share).transfer(address(treasury), 1e23);
        // Generate swap fees for the treasury's shares.
        IndexPools.Step[] memory steps = new IndexPools.Step[](1);
        steps[0] = IndexPools.Step(id, address(coin), address(usdg), 1_000e18, true, 0);
        coin.mint(address(this), 1_000e18);
        coin.approve(address(pools), type(uint256).max);
        pools.swap(steps, address(this), FAR);
        address[] memory list = new address[](1);
        list[0] = address(coin);
        vm.prank(alice);
        uint256[] memory collected = treasury.collectIndex(id, list);
        assertGt(collected[0], 0, "anyone may collect into the treasury");
        assertEq(coin.balanceOf(address(treasury)), collected[0]);
        // Manager exits half the shares, deferring `coin`, then anyone claims it.
        address[] memory defer = new address[](1);
        defer[0] = address(coin);
        treasury.exitIndex(id, 5e22, new uint256[](2), defer, FAR);
        assertGt(usdg.balanceOf(address(treasury)), 0, "non-deferred token arrived");
        vm.prank(alice);
        uint256 claimed = treasury.claimIndex(address(coin));
        assertGt(claimed, 0, "anyone may claim deferred exit tokens");
    }

    function test_aVenueThatReentersReverts() public {
        coin.mint(address(treasury), 10e18);
        address adapter = _bridgeable();
        HostileMetric hostile = new HostileMetric(address(coin), address(weth));
        metricFactory.register(address(hostile));
        bytes[4] memory calls = [
            abi.encodeCall(treasury.convert, (address(coin), 1, _empty(), 0, FAR)),
            abi.encodeCall(treasury.bridge, (adapter, address(coin), 1, 0, "", FAR)),
            abi.encodeCall(treasury.wrapEther, ()),
            abi.encodeCall(treasury.redeem, (address(coin)))
        ];
        for (uint256 index; index < 4; index++) {
            hostile.aim(address(treasury), calls[index]);
            vm.expectRevert(ReentrancyGuard.Reentrancy.selector);
            treasury.convert(
                address(coin), 10e18, _metricRoute(address(hostile), address(weth)), 0, FAR
            );
        }
    }

    // ----- ether -----

    function test_etherFromAnyoneIsWrappedByAnyone() public {
        vm.deal(alice, 5e18);
        vm.prank(alice);
        (bool ok,) = address(treasury).call{ value: 3e18 }("");
        assertTrue(ok, "accepts ether");
        assertEq(address(treasury).balance, 3e18);
        vm.expectEmit(false, false, false, true);
        emit EtherWrapped(3e18);
        vm.prank(alice);
        treasury.wrapEther();
        assertEq(address(treasury).balance, 0);
        assertEq(weth.balanceOf(address(treasury)), 3e18);
    }
}

/// @dev The least an adapter can be: it passes everything on to a sink.
contract Marker {
    function bridge(address token, uint256 amount, address, uint256, address, bytes calldata)
        external
        payable
    {
        TestAsset(token).transfer(address(0xFEED), amount);
    }
}
