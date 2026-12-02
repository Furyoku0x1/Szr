// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { console } from "forge-std/console.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { Cycle, IndexSizer } from "../src/index/IndexSizer.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";
import { MockBinPool } from "./utils/metric/MockBinPool.sol";

/// What one call did: its cycles and its set-asides.
struct Outcome {
    uint256 cycles;
    uint256 asides;
}

/// @dev A Metric venue whose reading gives no whole unit at any size, listed before a
/// healthy v4 venue of the same token (`docs/specs/index-balancer-fixes.md`, 2): the v4
/// venue captures in the same call, before a swap, after one and in a keeper's call. The
/// cycle sells the first token on Metric and buys the second on v4, the shape whose units
/// are read from the Metric reading before any trade (`_metricLast`).
contract IndexBalancerZeroUnitsTest is BalancerWorld {
    uint256 internal constant BEFORE = 0;
    uint256 internal constant AFTER = 1;
    uint256 internal constant KEEPER = 2;

    address internal first;
    address internal second;
    address internal unit;
    IndexPool internal pool;
    MockBinPool internal dead;

    /// The pool at 1.00 between two 18-decimal tokens; the first token on a Metric venue
    /// at 1.10 holding one wei a side, then on a deep v4 venue at 1.05; the second on a deep
    /// v4 venue at 1.00.
    function setUp() public override {
        super.setUp();
        address[] memory list = _two(18, 18);
        (first, second) = (list[0], list[1]);
        unit = address(new IndexToken(18));
        _readyToken(unit);
        pool = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
        dead = _metricVenue(first, unit, 1.1e18, 1, true);
        IndexBalancerState.Route[] memory both = new IndexBalancerState.Route[](2);
        both[0] = _metricRoutes(address(dead))[0];
        both[1] = _routes(_venue(first, unit, 1.05e18, DEEP, 3000))[0];
        _attachRoutes(pool, unit, first, both, 1e15, 0);
        _attachRoutes(
            pool, unit, second, _routes(_venue(second, unit, 1e18, DEEP, 3000)), 1e15, 0
        );
    }

    /// The reading gives nothing at every size up to a million tokens, so the walk sees
    /// nothing in it: the plan is the v4 venue's, with a first size.
    function testTheDeadVenueIsNeverChosen() public {
        uint256[5] memory book = balancer.metric().read(address(dead), _low(first, unit));
        IndexSizer sizer = balancer.sizer();
        for (uint256 size = 1e9; size <= 1e24; size *= 10) {
            assertEq(sizer.metricOut(book, first < unit, size), 0, "no whole unit");
        }
        (Cycle memory cycle,, uint256 size_,) = balancer.planned(address(pool), first, second);
        assertEq(cycle.take, first, "the first token taken");
        assertEq(cycle.sellPool, address(0), "sold on v4");
        assertGt(size_, 0, "with a first size");
    }

    function testTheV4VenueCapturesBeforeASwap() public {
        _assertCaptured(_call(BEFORE));
    }

    function testTheV4VenueCapturesAfterASwap() public {
        _assertCaptured(_call(AFTER));
    }

    function testTheV4VenueCapturesInAKeepersCall() public {
        _assertCaptured(_call(KEEPER));
    }

    /// The branch in which the dead venue is chosen: no candidate's walk finishes, so the
    /// plan falls back on the widest quoted gap, the dead venue's. Today its first size
    /// reads as the venue's failure, it is dropped and the v4 venue captures in the same call.
    function testWithNoWalkTheV4VenueStillCapturesInTheSameCall() public {
        vm.mockCallRevert(
            address(balancer.sizer()), abi.encodeWithSelector(IndexSizer.size.selector), "no"
        );
        (Cycle memory cycle,, uint256 size_,) = balancer.planned(address(pool), first, second);
        assertEq(cycle.sellPool, address(dead), "the dead venue planned");
        assertEq(size_, 0, "with no first size");
        Outcome memory before = _call(BEFORE);
        Outcome memory later = _call(AFTER);
        Outcome memory keeper = _call(KEEPER);
        console.log("cycles, set-asides: before", before.cycles, before.asides);
        console.log("cycles, set-asides: after", later.cycles, later.asides);
        console.log("cycles, set-asides: keeper", keeper.cycles, keeper.asides);
        _assertCaptured(before);
        _assertCaptured(later);
        _assertCaptured(keeper);
    }

    function _assertCaptured(Outcome memory seen) internal pure {
        assertGe(seen.cycles, 1, "captured through v4 in the same call");
    }

    /// One call of `kind` from the state now, undone after.
    function _call(uint256 kind) internal returns (Outcome memory seen) {
        uint256 snapshot = vm.snapshotState();
        vm.recordLogs();
        if (kind == KEEPER) balancer.balance(address(pool), first, second);
        vm.startPrank(address(pool));
        if (kind == BEFORE) balancer.beforeSwap(address(this), second, first);
        if (kind == AFTER) balancer.afterSwap(address(this), second, first, 0, 0);
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].emitter != address(balancer)) continue;
            bytes32 topic = logs[index].topics[0];
            if (topic == IndexBalancer.Balanced.selector) seen.cycles++;
            if (topic == IndexBalancer.SetAside.selector) seen.asides++;
        }
        vm.revertToState(snapshot);
    }

    function _low(address a, address b) internal pure returns (address) {
        return a < b ? a : b;
    }
}
