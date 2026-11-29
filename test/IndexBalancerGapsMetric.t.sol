// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { Cycle, IndexSizer } from "../src/index/IndexSizer.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";
import { MockBinPool } from "./utils/metric/MockBinPool.sol";

/// @dev Survivors of the mutation pass of `docs/specs/index-test-gaps.md` in the Metric
/// callback. With the fallback sizes rising, the losing-size tests of L-1 and Low-1 stand at
/// their first, smallest size and no longer reach a size that loses; here the walk is made
/// to answer the whole gap, which loses, so the callback's checks are what tell a losing
/// size from Metric refusing.
contract IndexBalancerGapsMetricTest is BalancerWorld {
    address internal unit;

    function setUp() public override {
        super.setUp();
        unit = address(new IndexToken(18));
        _readyToken(unit);
    }

    /// A Metric pool that asks to be paid and sends nothing is Metric refusing: it is
    /// dropped and the pair is balanced through the v4 venue beside it in the same call.
    function testAMetricPoolThatSendsNothingIsDropped() public {
        address coin = address(new IndexToken(18));
        _readyToken(coin);
        address[] memory list = new address[](2);
        (list[0], list[1]) = coin < unit ? (coin, unit) : (unit, coin);
        IndexPool pool = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
        MockBinPool metric = _metricVenue(coin, unit, 1.06e18, 2000e18, true);
        metric.setSendNothing(true);
        IndexBalancerState.Route[] memory both = new IndexBalancerState.Route[](2);
        both[0] = _routes(_venue(coin, unit, 1.04e18, DEEP, 3000))[0];
        both[1] = _metricRoutes(address(metric))[0];
        _attachRoutes(pool, unit, coin, both, 1e15, 0);
        (Cycle memory cycle,) = balancer.plan(address(pool), coin, unit);
        assertEq(cycle.sellPool, address(metric), "Metric is planned first");
        vm.recordLogs();
        assertGt(balancer.balance(address(pool), coin, unit), 0, "balanced on v4");
        _assertInvariants(pool);
    }

    /// L-1's world, a Metric bin deep enough to fill the whole gap but not to pay for it,
    /// with the walk answering the whole gap: that size loses inside Metric's callback, a
    /// smaller size stands, and the venue is neither dropped nor the pair set aside.
    function testALosingFirstSizeOnMetricIsAnOrdinaryFailedTry() public {
        address[] memory list = _two(18, 18);
        address coin = list[0];
        IndexPool pool = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
        MockBinPool metric = _metricVenue(coin, list[1], 1.03e18, 15e18, true);
        metric.setLength(60_000);
        _attachRoutes(pool, list[1], coin, _metricRoutes(address(metric)), 1e15, 0);
        address other = metric.token1();
        IndexToken(other).approve(address(pool), type(uint256).max);
        uint256 whole = _answerTheWhole(pool, coin, other);
        vm.recordLogs();
        _swap(pool, other, coin, 1e17, true);
        _assertSmallerStood(whole, pool, other, coin);
    }

    /// Low-1's reordered shape, a v4 trade first and Metric second, with the walk answering
    /// the whole gap: the index pool returns too little to pay Metric for that size, which
    /// loses, and a smaller size stands with nothing set aside.
    function testALosingFirstSizeInTheReorderedShapeIsAnOrdinaryFailedTry() public {
        address[] memory list = _two(18, 18);
        IndexPool pool = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
        MockBinPool metric = _metricVenue(list[0], unit, 1.03e18, 2000e18, true);
        _attachRoutes(pool, unit, list[0], _metricRoutes(address(metric)), 1e15, 0);
        PoolKey memory key = _venue(list[1], unit, 1e18, 3e20, 3000);
        _attachRoutes(pool, unit, list[1], _routes(key), 1e15, 0);
        IndexToken(list[1]).approve(address(pool), type(uint256).max);
        uint256 whole = _answerTheWhole(pool, list[0], list[1]);
        vm.recordLogs();
        _swap(pool, list[1], list[0], 1e17, true);
        _assertSmallerStood(whole, pool, list[1], list[0]);
    }

    /// Makes the walk answer the whole gap, predicting enough, for every candidate.
    function _answerTheWhole(IndexPool pool, address tokenA, address tokenB)
        internal
        returns (uint256 whole)
    {
        vm.mockCallRevert(
            address(balancer.sizer()), abi.encodeWithSelector(IndexSizer.size.selector), ""
        );
        (Cycle memory cycle,) = balancer.plan(address(pool), tokenA, tokenB);
        whole = balancer.whole(cycle);
        assertGt(whole, 0, "a gap");
        vm.mockCall(
            address(balancer.sizer()),
            abi.encodeWithSelector(IndexSizer.size.selector),
            abi.encode(whole, uint256(1e18), false)
        );
    }

    function _assertSmallerStood(uint256 whole, IndexPool pool, address pay, address take)
        internal
    {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 stood;
        uint256 tries;
        for (uint256 index; index < logs.length; index++) {
            bytes32 topic = logs[index].topics[0];
            if (topic == IndexBalancer.SetAside.selector) tries = type(uint256).max;
            if (topic != IndexBalancer.Balanced.selector) continue;
            if (stood == 0) (stood,) = abi.decode(logs[index].data, (uint256, uint256));
        }
        assertGt(stood, 0, "a size stood");
        assertLt(stood, whole, "smaller than the whole, which lost");
        assertEq(tries, 0, "nothing set aside");
        (uint64 until,) = balancer.benchedPair(address(pool), pay, take);
        assertEq(until, 0, "the pair not set aside");
    }
}
