// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { VmSafe } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { Cycle, IndexSizer } from "../src/index/IndexSizer.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";
import { MockBinPool } from "./utils/metric/MockBinPool.sol";

/// @dev Two keeper calls in one transaction.
contract TwoKeepers {
    function go(
        IndexBalancer balancer,
        address first,
        address firstA,
        address firstB,
        address second,
        address secondA,
        address secondB
    ) external returns (uint256, uint256) {
        uint256 one = balancer.balance(first, firstA, firstB);
        return (one, balancer.balance(second, secondA, secondB));
    }
}

/// @dev Survivors of the mutation pass of `docs/specs/index-test-gaps.md` in a cycle's
/// profit check and its Metric legs.
contract IndexBalancerGapsCycleTest is BalancerWorld {
    address internal unit;

    function setUp() public override {
        super.setUp();
        unit = address(new IndexToken(18));
        _readyToken(unit);
    }

    function _plain() internal returns (IndexPool pool, address coin) {
        coin = address(new IndexToken(18));
        _readyToken(coin);
        address[] memory list = new address[](2);
        (list[0], list[1]) = coin < unit ? (coin, unit) : (unit, coin);
        pool = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
    }

    /// A profit worth exactly `minimumProfit`, counted in units rounded down, stands; one
    /// worth a wei less does not.
    function testAProfitAtTheMinimumStands() public {
        (IndexPool pool, address coin) = _plain();
        _attachRoutes(pool, unit, coin, _routes(_venue(coin, unit, 1.05e18, DEEP, 3000)), 0, 0);
        (Cycle memory cycle,,,) = balancer.planned(address(pool), coin, unit);
        uint256 snapshot = vm.snapshotState();
        uint256 profit = balancer.balance(address(pool), coin, unit);
        vm.revertToState(snapshot);
        uint256 worth = FixedPointMathLib.fullMulDiv(
            FixedPointMathLib.fullMulDiv(profit, cycle.worth, Q96), cycle.worth, Q96
        );
        assertGt(worth, 0, "a profit");
        snapshot = vm.snapshotState();
        settings.setLimits(address(pool), 0, worth);
        _apply(pool, coin);
        assertEq(balancer.balance(address(pool), coin, unit), profit, "at the minimum");
        vm.revertToState(snapshot);
        settings.setLimits(address(pool), 0, worth + 1);
        _apply(pool, coin);
        assertEq(balancer.balance(address(pool), coin, unit), 0, "a wei under the minimum");
    }

    /// A Metric venue that refuses ends its candidate's rising tries at once: one try on
    /// Metric, then the v4 venue beside it, which pays. The walk is switched off.
    function testARefusalEndsRisingTries() public {
        (IndexPool pool, address coin) = _plain();
        MockBinPool metric = _metricVenue(coin, unit, 1.06e18, 2000e18, true);
        metric.setSwitches(0, false, true, false);
        IndexBalancerState.Route[] memory both = new IndexBalancerState.Route[](2);
        both[0] = _routes(_venue(coin, unit, 1.04e18, DEEP, 3000))[0];
        both[1] = _metricRoutes(address(metric))[0];
        _attachRoutes(pool, unit, coin, both, 1e15, 0);
        vm.mockCallRevert(
            address(balancer.sizer()), abi.encodeWithSelector(IndexSizer.size.selector), ""
        );
        (Cycle memory cycle,) = balancer.plan(address(pool), coin, unit);
        assertEq(cycle.sellPool, address(metric), "Metric planned first");
        vm.startStateDiffRecording();
        uint256 profit = balancer.balance(address(pool), coin, unit);
        assertEq(_attempts(), 2, "one refusal, one try on v4");
        assertGt(profit, 0, "balanced on v4");
    }

    /// A reordered-shape cycle (v4, then Metric) and then a Metric-first cycle in the same
    /// transaction: the second captures as it does alone, nothing of the first's Metric leg
    /// left behind.
    function testAMetricLegLeavesNothingForTheNext() public {
        (IndexPool first, address[] memory firstList) = _reordered();
        (IndexPool second, address coin, address other) = _metricFirst();
        uint256 snapshot = vm.snapshotState();
        uint256 alone = balancer.balance(address(second), coin, other);
        vm.revertToState(snapshot);
        TwoKeepers both = new TwoKeepers();
        (uint256 one, uint256 two) = both.go(
            balancer, address(first), firstList[0], firstList[1], address(second), coin, other
        );
        assertGt(one, 0, "the reordered shape captured");
        assertGt(alone, 0, "the Metric-first pool captures alone");
        assertEq(two, alone, "and the same after the other");
    }

    function _reordered() internal returns (IndexPool pool, address[] memory list) {
        list = _two(18, 18);
        pool = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
        MockBinPool metric = _metricVenue(list[0], unit, 1.03e18, 2000e18, true);
        _attachRoutes(pool, unit, list[0], _metricRoutes(address(metric)), 1e15, 0);
        PoolKey memory key = _venue(list[1], unit, 1e18, DEEP, 3000);
        _attachRoutes(pool, unit, list[1], _routes(key), 1e15, 0);
        (Cycle memory cycle,) = balancer.plan(address(pool), list[0], list[1]);
        assertTrue(cycle.sellPool != address(0), "Metric");
        assertEq(cycle.buyPool, address(0), "then v4");
    }

    function _metricFirst() internal returns (IndexPool pool, address coin, address other) {
        address[] memory list = _two(18, 18);
        coin = list[0];
        other = list[1];
        pool = _hooked(list, _equal(2), _amounts(4000e18, 4000e18));
        MockBinPool metric = _metricVenue(coin, other, 1.05e18, 20_000e18, true);
        _attachRoutes(pool, other, coin, _metricRoutes(address(metric)), 1e15, 0);
    }

    function _attempts() internal returns (uint256 count) {
        VmSafe.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        for (uint256 index; index < accesses.length; index++) {
            if (accesses[index].kind != VmSafe.AccountAccessKind.Call) continue;
            if (accesses[index].account != address(balancer)) continue;
            if (accesses[index].data.length < 4) continue;
            if (bytes4(accesses[index].data) == IndexBalancer.attempt.selector) count++;
        }
    }
}
