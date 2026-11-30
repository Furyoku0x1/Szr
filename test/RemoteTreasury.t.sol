// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { RemoteWorld } from "./utils/RemoteWorld.sol";
import { TestAsset } from "./utils/TestAsset.sol";
import { MockMetricPool } from "./utils/metric/MockMetricPool.sol";
import { HostileMetric } from "./SzrTreasuryRoutes.t.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { RemoteTreasury } from "../src/treasury/RemoteTreasury.sol";
import { TreasuryRoutes } from "../src/treasury/TreasuryRoutes.sol";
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
        assertEq(treasury.manager(), address(this));
        assertEq(indexFactory.protocol(), address(treasury), "factory pays the treasury");
        assertEq(address(indexFactory.liquidity()), address(authority), "factory manager");
    }

    function test_constructorRefusesZeroes() public {
        bytes[5] memory args = [
            abi.encode(address(0), manager, weth, metricFactory, home, HOME_CHAIN),
            abi.encode(authority, address(0), weth, metricFactory, home, HOME_CHAIN),
            abi.encode(authority, manager, address(0), metricFactory, home, HOME_CHAIN),
            abi.encode(authority, manager, weth, metricFactory, address(0), HOME_CHAIN),
            abi.encode(authority, manager, weth, metricFactory, home, 0)
        ];
        for (uint256 index; index < 5; index++) {
            vm.expectRevert();
            this.deployWith(args[index]);
        }
        // The same call with every argument good deploys.
        this.deployWith(abi.encode(authority, manager, weth, metricFactory, home, HOME_CHAIN));
    }

    /// An external call, so that `expectRevert` has a call to watch: a cheatcode is not one.
    function deployWith(bytes calldata args) external {
        vm.deployCode("RemoteTreasury.sol:RemoteTreasury", args);
    }

    function test_onlyTheManagerMayCall() public {
        address adapter = _bridgeable();
        vm.startPrank(alice);
        vm.expectRevert(TreasuryRoutes.NotManager.selector);
        treasury.setAdapter(adapter, false);
        vm.expectRevert(TreasuryRoutes.NotManager.selector);
        treasury.convert(address(coin), 1, _empty(), 0, FAR);
        vm.expectRevert(TreasuryRoutes.NotManager.selector);
        treasury.bridge(adapter, address(coin), 1, 0, "", FAR);
        vm.stopPrank();
    }

    function test_aNewManagerTakesOverWithNoChangeHere() public {
        authority.nominateManager(alice);
        vm.prank(alice);
        authority.acceptManager();
        assertEq(treasury.manager(), alice);
        vm.expectRevert(TreasuryRoutes.NotManager.selector);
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
        IndexPool pool = _indexPool(address(usdg), address(coin));
        coin.mint(address(treasury), 100e18);
        uint256 got = treasury.convert(
            address(coin), 100e18, _indexRoute(address(pool), address(usdg)), 95e18, FAR
        );
        assertGt(got, 95e18);
        assertEq(usdg.balanceOf(address(treasury)), got, "the last token is not WETH");
        assertEq(coin.allowance(address(treasury), address(pool)), 0, "approval reset");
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
        vm.expectRevert(TreasuryRoutes.BadRoute.selector);
        treasury.convert(address(coin), 10, _empty(), 0, FAR);
    }

    function test_convertChecks() public {
        IndexPool pool = _indexPool(address(usdg), address(coin));
        coin.mint(address(treasury), 100e18);
        TreasuryRoutes.Hop[] memory route = _indexRoute(address(pool), address(usdg));
        vm.expectRevert(TreasuryRoutes.BelowMinimum.selector);
        treasury.convert(address(coin), 100e18, route, 100e18, FAR);
        vm.warp(1000);
        vm.expectRevert(TreasuryRoutes.DeadlinePassed.selector);
        treasury.convert(address(coin), 100e18, route, 0, 999);
        vm.expectRevert(TreasuryRoutes.ZeroAmount.selector);
        treasury.convert(address(coin), 0, route, 0, FAR);
        vm.expectRevert(TreasuryRoutes.TooManyHops.selector);
        treasury.convert(address(coin), 1, new TreasuryRoutes.Hop[](5), 0, FAR);
        vm.expectRevert(TreasuryRoutes.BadRoute.selector);
        treasury.convert(address(0), 1, route, 0, FAR);
        // A hop that returns the token it was given.
        vm.expectRevert(TreasuryRoutes.BadRoute.selector);
        treasury.convert(address(coin), 1, _indexRoute(address(pool), address(coin)), 0, FAR);
    }

    function test_withNoMetricFactoryAMetricHopRevertsUnknownPool() public {
        RemoteTreasury bare = _remote(IMetricFactory(address(0)));
        MockMetricPool pool = _metricPool(address(usdg), address(coin));
        coin.mint(address(bare), 100e18);
        vm.expectRevert(TreasuryRoutes.UnknownPool.selector);
        bare.convert(address(coin), 1e18, _metricRoute(address(pool), address(usdg)), 0, FAR);
        // Index hops of its own factory still work.
        indexFactory = bare.indexFactory();
        IndexPool index = _indexPool(address(usdg), address(coin));
        uint256 got = bare.convert(
            address(coin), 1e18, _indexRoute(address(index), address(usdg)), 0, FAR
        );
        assertGt(got, 0);
    }

    function test_hopGuaranteesHoldHere() public {
        MockMetricPool pool = _metricPool(address(coin), address(usdg));
        pool.setMode(3, 1);
        coin.mint(address(treasury), 100e18);
        vm.expectRevert(TreasuryRoutes.Overspent.selector);
        treasury.convert(
            address(coin), 99e18, _metricRoute(address(pool), address(usdg)), 0, FAR
        );
        TreasuryRoutes.Hop[] memory fake = _indexRoute(address(0xBEEF), address(usdg));
        vm.expectRevert(TreasuryRoutes.UnknownPool.selector);
        treasury.convert(address(coin), 1e18, fake, 0, FAR);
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
