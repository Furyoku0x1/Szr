// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IMetricPool } from "../src/interfaces/metric/IMetricPool.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { IndexSizer } from "../src/index/IndexSizer.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";
import { MockBinPool } from "./utils/metric/MockBinPool.sol";

/// @dev A Metric venue that quotes and will not trade, beside a v4 venue
/// (`docs/specs/index-balancer-lean.md`, 4): its candidate is set aside on its first refusal
/// in a hooked call, so the swaps after it neither size nor try it; never the v4 candidate,
/// never on a refusal whose try was given under a full try's gas or used half of it, never
/// on a keeper's call.
contract IndexBalancerMetricAsideTest is BalancerWorld {
    address internal token;
    address internal unit;
    IndexPool internal pool;
    MockBinPool internal metric;

    /// The pool at 1.00, the token's v4 venue at 1.04 first, its Metric venue at 1.06
    /// second, refusing every swap.
    function setUp() public override {
        super.setUp();
        address[] memory list = _two(18, 18);
        (token, unit) = (list[0], list[1]);
        pool = _hookedAt(FULL_HOOK_GAS, list, _equal(2), _amounts(1000e18, 1000e18));
        metric = _metricVenue(token, unit, 1.06e18, 2000e18, true);
        IndexBalancerState.Route[] memory both = new IndexBalancerState.Route[](2);
        both[0] = _routes(_venue(token, unit, 1.04e18, DEEP, 3000))[0];
        both[1] = _metricRoutes(address(metric))[0];
        _attachRoutes(pool, unit, token, both, 1e15, 0);
        metric.setSwitches(0, false, true, false);
    }

    /// The first hooked swap: the Metric venue refuses, its candidate alone is set aside and
    /// the v4 venue closes the gap.
    function testSetAsideOnItsFirstRefusal() public {
        vm.recordLogs();
        _swap(pool, unit, token, 1e18, true);
        (uint256 balanced, uint256 asides) = _count();
        assertGe(balanced, 1, "closed through v4");
        assertEq(asides, 1, "one set-aside");
        _assertOnlyRefusingAside(pool, unit, token, 1);
        (uint64 until,) = balancer.benchedPair(address(pool), token, unit);
        assertEq(until, 0, "nothing set aside the other way");
        _assertInvariants(pool);
    }

    /// The swaps after it, while its gap is still open, neither size nor try it.
    function testLaterSwapsNeitherSizeNorTryIt() public {
        _swap(pool, unit, token, 1e18, true);
        vm.expectCall(
            address(balancer.sizer()), abi.encodeWithSelector(IndexSizer.size.selector), 0
        );
        vm.expectCall(address(metric), abi.encodeWithSelector(IMetricPool.swap.selector), 0);
        for (uint256 index; index < 4; index++) {
            (address tokenIn, address tokenOut) = index % 2 == 0 ? (token, unit) : (unit, token);
            _swap(pool, tokenIn, tokenOut, 1e18, true);
        }
        assertGt(_poolPrice(pool, token, unit), 1.03e18, "the Metric gap is still open");
    }

    /// A refusal that used nearly all of its try's gas may have been for want of gas:
    /// nothing is set aside, and the v4 venue still closes the gap.
    function testRefusalThatUsedItsStipendSetsNothingAside() public {
        metric.setSwapBurn(100);
        vm.recordLogs();
        _swap(pool, unit, token, 1e18, true);
        (uint256 balanced, uint256 asides) = _count();
        assertGe(balanced, 1, "closed through v4");
        assertEq(asides, 0, "nothing set aside");
        (uint64 until,) = balancer.benchedPair(address(pool), unit, token);
        assertEq(until, 0, "nothing set aside");
    }

    /// A refusal that used more than half its try's gas may have run out of gas several
    /// frames down, each keeping back a 64th: nothing is set aside.
    function testRefusalThatUsedMostOfItsStipendSetsNothingAside() public {
        metric.setSwapBurn(60);
        vm.recordLogs();
        _swap(pool, unit, token, 1e18, true);
        (uint256 balanced, uint256 asides) = _count();
        assertGe(balanced, 1, "closed through v4");
        assertEq(asides, 0, "nothing set aside");
    }

    /// A refusal that used a small part of its try's gas is the venue's own: set aside.
    function testRefusalThatUsedLittleOfItsStipendSetsItAside() public {
        metric.setSwapBurn(10);
        vm.recordLogs();
        _swap(pool, unit, token, 1e18, true);
        (, uint256 asides) = _count();
        assertEq(asides, 1, "set aside");
        _assertOnlyRefusingAside(pool, unit, token, 1);
    }

    /// A keeper's call sets nothing aside: its gas is its own to choose.
    function testKeeperRefusalSetsNothingAside() public {
        vm.recordLogs();
        assertGt(balancer.balance(address(pool), token, unit), 0, "closed through v4");
        (, uint256 asides) = _count();
        assertEq(asides, 0, "nothing set aside");
        (uint64 until,) = balancer.benchedPair(address(pool), unit, token);
        assertEq(until, 0, "nothing set aside");
    }

    /// Once `BENCH_TIME` has passed it is tried again, and refusing again is set aside again.
    function testTriedAgainAfterTheBench() public {
        _swap(pool, unit, token, 1e18, true);
        (uint64 until,) = balancer.benchedPair(address(pool), unit, token);
        assertEq(until, block.timestamp + balancer.BENCH_TIME(), "set aside for its time");
        vm.warp(until);
        vm.expectCall(address(metric), abi.encodeWithSelector(IMetricPool.swap.selector));
        vm.recordLogs();
        _swap(pool, token, unit, 1e18, true);
        (, uint256 asides) = _count();
        assertEq(asides, 1, "set aside again");
        _assertOnlyRefusingAside(pool, unit, token, 1);
    }

    /// Within its bench, a gap at least `BENCH_ESCAPE` times the one it refused at is tried.
    function testTriedAgainWhenTheGapDoubles() public {
        _swap(pool, unit, token, 1e18, true);
        (, uint192 gap) = balancer.benchedPair(address(pool), unit, token);
        assertGt(gap, 0, "set aside on its first refusal");
        // The Metric venue now bids far more than twice its old gap above the pool.
        metric.setMid(FixedPointMathLib.fullMulDiv(1.3e18, 1 << 64, 1e18));
        vm.expectCall(address(metric), abi.encodeWithSelector(IMetricPool.swap.selector));
        _swap(pool, token, unit, 1e18, true);
        (, uint192 wider) = balancer.benchedPair(address(pool), unit, token);
        assertGe(wider, 2 * gap, "set aside again at the wider gap");
    }

    /// A failure whose revert names a Metric pool that is not one of the cycle's venues is a
    /// try that failed like any other (`docs/specs/index-balancer-fixes.md`, 4): here the
    /// index pool's donation, in a v4 cycle, reverts with the Metric venue's name. The balancer
    /// did not see the size lose, so nothing is set aside, the pair no more than the
    /// candidate: each swap pays the v4 candidate's failed tries again.
    function testANameNotTheCyclesIsAnOrdinaryFailure() public {
        metric.setSwitches(0, false, false, false);
        // The Metric venue now bids under the v4 one, so the cycle is on v4 alone.
        metric.setMid(FixedPointMathLib.fullMulDiv(1.01e18, 1 << 64, 1e18));
        vm.mockCallRevert(
            address(pool),
            abi.encodeWithSelector(IndexPool.donate.selector),
            abi.encodeWithSelector(IndexBalancerState.MetricFailed.selector, address(metric))
        );
        _swap(pool, unit, token, 1e18, true);
        (uint64 until,) = balancer.benchedCandidate(address(pool), unit, token, 0, 0);
        assertEq(until, 0, "a failure the balancer did not see sets nothing aside");
        (,, bool pairAside) = balancer.candidatesAside(address(pool), unit, token, 1);
        assertFalse(pairAside, "nor the pair");
    }

    function _count() internal returns (uint256 balanced, uint256 asides) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].emitter != address(balancer)) continue;
            bytes32 topic = logs[index].topics[0];
            if (topic == IndexBalancer.Balanced.selector) balanced++;
            if (topic == IndexBalancer.SetAside.selector) asides++;
        }
    }
}
