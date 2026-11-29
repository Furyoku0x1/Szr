// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { PoolKey } from "v4-core/types/PoolKey.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { IndexMetric } from "../src/index/IndexMetric.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";
import { MockBinPool } from "./utils/metric/MockBinPool.sol";

/// @dev Survivors of the mutation pass of `docs/specs/index-test-gaps.md` in the settings
/// module: every setting it takes or announces says so.
contract IndexBalancerGapsSettingsTest is BalancerWorld {
    address internal token;
    address internal unit;

    function setUp() public override {
        super.setUp();
        address[] memory list = _two(18, 18);
        (token, unit) = (list[0], list[1]);
    }

    function _pair() internal view returns (address[] memory list) {
        list = new address[](2);
        (list[0], list[1]) = (token, unit);
    }

    /// Before the pool has started, the unit, the limits and the routes apply at once, each
    /// with its event.
    function testSettingsBeforeTheStartAreAnnouncedAsSet() public {
        IndexPool pool = _create(_pair(), _equal(2), FEE, address(balancer), HOOK_GAS);
        address coin = address(new IndexToken(18));
        _readyToken(coin);
        vm.expectEmit(true, true, true, true, address(balancer));
        emit IndexBalancerState.UnitSet(address(pool), coin);
        settings.setUnit(address(pool), coin);
        vm.expectEmit(true, true, true, true, address(balancer));
        emit IndexBalancerState.LimitsSet(address(pool), 1e15, 7);
        settings.setLimits(address(pool), 1e15, 7);
        PoolKey memory venue = _venue(token, coin, 1.05e18, DEEP, 3000);
        vm.expectEmit(true, true, true, true, address(balancer));
        emit IndexBalancerState.RoutesSet(address(pool), token);
        settings.setRoutes(address(pool), token, _routes(venue));
    }

    /// Once the pool has started each setting is announced with when it is ready, then
    /// applied with the same event as before the start; a route removed says which.
    function testSettingsAfterTheStartAreAnnouncedThenApplied() public {
        IndexPool pool = _hooked(_pair(), _equal(2), _amounts(1000e18, 1000e18));
        address coin = address(new IndexToken(18));
        _readyToken(coin);
        uint256 ready = block.timestamp + 1 days;
        vm.expectEmit(true, true, true, true, address(balancer));
        emit IndexBalancerState.UnitAnnounced(address(pool), coin, ready);
        settings.setUnit(address(pool), coin);
        vm.expectEmit(true, true, true, true, address(balancer));
        emit IndexBalancerState.LimitsAnnounced(address(pool), 1e15, 7, ready);
        settings.setLimits(address(pool), 1e15, 7);
        vm.warp(ready);
        vm.expectEmit(true, true, true, true, address(balancer));
        emit IndexBalancerState.UnitSet(address(pool), coin);
        settings.applyChange(address(pool), address(pool));
        vm.expectEmit(true, true, true, true, address(balancer));
        emit IndexBalancerState.LimitsSet(address(pool), 1e15, 7);
        settings.applyChange(address(pool), address(0));
        PoolKey memory venue = _venue(token, coin, 1.05e18, DEEP, 3000);
        vm.expectEmit(true, true, true, true, address(balancer));
        emit IndexBalancerState.RoutesAnnounced(address(pool), token, block.timestamp + 1 days);
        settings.setRoutes(address(pool), token, _routes(venue));
        vm.warp(block.timestamp + 1 days);
        vm.expectEmit(true, true, true, true, address(balancer));
        emit IndexBalancerState.RoutesSet(address(pool), token);
        settings.applyChange(address(pool), token);
        vm.expectEmit(true, true, true, true, address(balancer));
        emit IndexBalancerState.RouteRemoved(address(pool), token, 0);
        settings.removeRoute(address(pool), token, 0);
    }

    /// A change applied leaves nothing pending: the unit, the limits and the routes.
    function testAnAppliedChangeLeavesNothingPending() public {
        IndexPool pool = _hooked(_pair(), _equal(2), _amounts(1000e18, 1000e18));
        address coin = address(new IndexToken(18));
        _readyToken(coin);
        settings.setUnit(address(pool), coin);
        settings.setLimits(address(pool), 1e15, 7);
        vm.warp(block.timestamp + 1 days);
        settings.applyChange(address(pool), address(pool));
        settings.applyChange(address(pool), address(0));
        settings.setRoutes(
            address(pool), token, _routes(_venue(token, coin, 1.05e18, DEEP, 3000))
        );
        vm.warp(block.timestamp + 1 days);
        settings.applyChange(address(pool), token);
        (address unitLeft, uint256 unitReady) = settings.pendingUnit(address(pool));
        assertEq(unitLeft, address(0), "no unit pending");
        assertEq(unitReady, 0, "no unit time");
        (uint128 gap, uint128 profit) = settings.pendingLimits(address(pool));
        assertEq(gap, 0, "no gap pending");
        assertEq(profit, 0, "no profit pending");
        (IndexBalancerState.Route[] memory routes, uint256 ready) =
            settings.pendingRoutes(address(pool), token);
        assertEq(routes.length, 0, "no routes pending");
        assertEq(ready, 0, "no routes time");
    }

    /// Limits cannot be applied when none are pending: nobody can apply zeros over them.
    function testLimitsWithNothingPendingCannotBeApplied() public {
        IndexPool pool = _hooked(_pair(), _equal(2), _amounts(1000e18, 1000e18));
        settings.setUnit(address(pool), unit);
        vm.warp(block.timestamp + 1 days);
        settings.applyChange(address(pool), address(pool));
        vm.expectRevert(IndexBalancerState.NothingPending.selector);
        vm.prank(makeAddr("anyone"));
        settings.applyChange(address(pool), address(0));
    }

    /// A route removed from the middle is replaced by the last, which stays live.
    function testRemovingARouteKeepsTheOthers() public {
        IndexPool pool = _create(_pair(), _equal(2), FEE, address(balancer), HOOK_GAS);
        address coin = address(new IndexToken(18));
        _readyToken(coin);
        settings.setUnit(address(pool), coin);
        IndexBalancerState.Route[] memory two = new IndexBalancerState.Route[](2);
        two[0] = _routes(_venue(token, coin, 1.05e18, DEEP, 3000))[0];
        two[1] = _routes(_venue(token, coin, 1.05e18, DEEP, 500))[0];
        settings.setRoutes(address(pool), token, two);
        settings.removeRoute(address(pool), token, 0);
        IndexBalancerState.Route[] memory left = settings.routesOf(address(pool), token);
        assertEq(left.length, 1, "one left");
        assertEq(left[0].venue.fee, 500, "the other one");
    }

    /// Limits up to the largest a `uint128` holds are taken; one more is too large.
    function testLimitsUpToAUint128AreTaken() public {
        IndexPool pool = _create(_pair(), _equal(2), FEE, address(balancer), HOOK_GAS);
        settings.setUnit(address(pool), unit);
        uint256 most = type(uint128).max;
        settings.setLimits(address(pool), most, most);
        (uint128 gap, uint128 profit) = settings.limitsOf(address(pool));
        assertEq(gap, most, "the largest gap");
        assertEq(profit, most, "the largest profit");
        vm.expectRevert(IndexBalancerState.TooLarge.selector);
        settings.setLimits(address(pool), most + 1, 0);
        vm.expectRevert(IndexBalancerState.TooLarge.selector);
        settings.setLimits(address(pool), 0, most + 1);
    }

    /// A Metric pool the factory knows but which names another factory is refused as a
    /// route, and so are scales past a `uint128`; the largest scale is taken.
    function testMetricRoutesAreCheckedAgainstTheFactory() public {
        IndexPool pool = _create(_pair(), _equal(2), FEE, address(balancer), HOOK_GAS);
        settings.setUnit(address(pool), unit);
        uint256 big = uint256(type(uint128).max);
        address elsewhere = address(_bin(makeAddr("other factory"), 1, 1));
        address wide0 = address(_bin(address(0), big + 1, 1));
        address wide1 = address(_bin(address(0), 1, big + 1));
        address widest = address(_bin(address(0), big, big));
        vm.expectRevert(IndexMetric.NotMetricPool.selector);
        settings.setRoutes(address(pool), token, _metricRoutes(elsewhere));
        vm.expectRevert(IndexMetric.WrongScale.selector);
        settings.setRoutes(address(pool), token, _metricRoutes(wide0));
        vm.expectRevert(IndexMetric.WrongScale.selector);
        settings.setRoutes(address(pool), token, _metricRoutes(wide1));
        settings.setRoutes(address(pool), token, _metricRoutes(widest));
        assertEq(settings.routesOf(address(pool), token).length, 1, "the largest scale taken");
    }

    /// A Metric pool of the token and the unit, registered with the factory, claiming
    /// `claimed` as its factory (zero for the real one) and the given scales.
    function _bin(address claimed, uint256 scale0, uint256 scale1)
        internal
        returns (MockBinPool bin)
    {
        address named = claimed == address(0) ? address(metricFactory) : claimed;
        bin = new MockBinPool(named, token, unit, scale0, scale1, 1 << 64, 1000, 1e18, 1e18);
        metricFactory.register(address(bin));
    }
}
