// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { PoolKey } from "v4-core/types/PoolKey.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { Cycle } from "../src/index/IndexSizer.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";

/// @dev Survivors of the mutation pass of `docs/specs/index-test-gaps.md` at the pair's own
/// bench as `_worthTrying` reads it, and at the balancer's self-only `carry`.
contract IndexBalancerGapsBenchTest is BalancerWorld {
    address internal token;
    address internal unit;
    IndexPool internal pool;

    function setUp() public override {
        super.setUp();
        address[] memory list = _two(18, 18);
        (token, unit) = (list[0], list[1]);
        pool = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
        PoolKey memory venue = _venue(token, unit, 1.05e18, DEEP, 3000);
        _attach(pool, unit, token, venue, 1e15, 0);
    }

    /// A pair bench lasts until its time and not a second longer: at `until` the pair is
    /// tried, whatever gap it was set aside at.
    function testPairBenchEndsAtItsTime() public {
        (Cycle memory cycle,,,) = balancer.planned(address(pool), token, unit);
        uint64 now_ = uint64(block.timestamp);
        balancer.benchPair(address(pool), cycle.pay, cycle.take, now_, type(uint192).max);
        assertGt(balancer.balance(address(pool), token, unit), 0, "tried at its time");
    }

    /// A gap exactly twice the one the pair was set aside at escapes the bench; one wei less
    /// does not.
    function testPairBenchIsEscapedAtTwiceTheGap() public {
        (Cycle memory cycle, uint256 width,,) = balancer.planned(address(pool), token, unit);
        uint64 later = uint64(block.timestamp + 1 hours);
        uint256 snapshot = vm.snapshotState();
        uint192 half = uint192(width / balancer.BENCH_ESCAPE());
        balancer.benchPair(address(pool), cycle.pay, cycle.take, later, half + 1);
        assertEq(balancer.balance(address(pool), token, unit), 0, "still set aside");
        vm.revertToState(snapshot);
        balancer.benchPair(address(pool), cycle.pay, cycle.take, later, half);
        assertGt(balancer.balance(address(pool), token, unit), 0, "escaped");
    }

    /// The rest of a Metric-first cycle runs only in the balancer's call to itself.
    function testCarryIsOnlyForTheBalancer() public {
        (Cycle memory cycle,,,) = balancer.planned(address(pool), token, unit);
        vm.expectRevert(IndexBalancerState.NotSelf.selector);
        balancer.carry(cycle, 1e18);
    }
}
