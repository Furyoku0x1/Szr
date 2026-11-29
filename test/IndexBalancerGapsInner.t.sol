// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { Cycle } from "../src/index/IndexSizer.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";
import { MockBinPool } from "./utils/metric/MockBinPool.sol";
import { TwoKeepers } from "./IndexBalancerGapsCycle.t.sol";

/// @dev Survivor of the mutation pass of `docs/specs/index-test-gaps.md`: the second Metric
/// venue a cycle may name from inside its first swap is that cycle's alone, and is gone
/// once used.
contract IndexBalancerGapsInnerTest is BalancerWorld {
    address internal unit;

    function setUp() public override {
        super.setUp();
        unit = address(new IndexToken(18));
        _readyToken(unit);
    }

    /// A cycle over two Metric venues, then, in the same transaction, a v4-first cycle whose
    /// second venue, on Metric, fails naming the first cycle's second venue: the venue that
    /// failed is dropped, not the one it named, and the pair is balanced on v4.
    function testASecondMetricVenueCannotBeNamedLater() public {
        (IndexPool first, address[] memory pair, MockBinPool inner) = _twoMetric();
        (IndexPool second, address[] memory other) = _hostileSecond(inner);
        TwoKeepers both = new TwoKeepers();
        (uint256 one, uint256 two) = both.go(
            balancer, address(first), pair[0], pair[1], address(second), other[0], other[1]
        );
        assertGt(one, 0, "the two-Metric cycle stood");
        assertGt(two, 0, "the second pair balanced on v4");
    }

    /// Two coins, each on a Metric pool, the unit outside the pool: a cycle sells one on
    /// its venue and buys the other on its own.
    function _twoMetric()
        internal
        returns (IndexPool pool, address[] memory list, MockBinPool inner)
    {
        list = _two(18, 18);
        pool = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
        MockBinPool outer = _metricVenue(list[0], unit, 1.05e18, 2000e18, true);
        inner = _metricVenue(list[1], unit, 1e18, 2000e18, true);
        _attachRoutes(pool, unit, list[0], _metricRoutes(address(outer)), 1e15, 0);
        _attachRoutes(pool, unit, list[1], _metricRoutes(address(inner)), 1e15, 0);
        (Cycle memory cycle,) = balancer.plan(address(pool), list[0], list[1]);
        assertEq(cycle.sellPool, address(outer), "sold on Metric");
        assertEq(cycle.buyPool, address(inner), "bought on Metric");
    }

    /// Two coins, the first sold on v4, the second bought on a hostile Metric pool that asks
    /// least and fails naming `named`, with a deep v4 venue of the second beside it.
    function _hostileSecond(MockBinPool named)
        internal
        returns (IndexPool pool, address[] memory list)
    {
        list = _two(18, 18);
        pool = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
        _attachRoutes(
            pool, unit, list[0], _routes(_venue(list[0], unit, 1.05e18, DEEP, 3000)), 1e15, 0
        );
        MockBinPool hostile = _metricVenue(list[1], unit, 0.96e18, 2000e18, true);
        hostile.setRevertData(
            abi.encodeWithSelector(IndexBalancerState.MetricFailed.selector, address(named))
        );
        IndexBalancerState.Route[] memory both = new IndexBalancerState.Route[](2);
        both[0] = _routes(_venue(list[1], unit, 1e18, DEEP, 3000))[0];
        both[1] = _metricRoutes(address(hostile))[0];
        _attachRoutes(pool, unit, list[1], both, 1e15, 0);
        (Cycle memory cycle,) = balancer.plan(address(pool), list[0], list[1]);
        assertEq(cycle.sellPool, address(0), "sold on v4");
        assertEq(cycle.buyPool, address(hostile), "bought on the hostile pool");
    }
}
