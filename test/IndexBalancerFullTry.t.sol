// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { Cycle, IndexCycle } from "../src/index/IndexSizer.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";
import { MockBinPool } from "./utils/metric/MockBinPool.sol";

/// @dev What sets a candidate aside (`docs/specs/index-balancer-amsterdam.md`, Tier C):
/// only what the balancer itself saw. A certain failure (`Unprofitable()`, `Incomplete()`)
/// counts at any gas; a Metric refusal only on a try given `FULL_TRY_GAS`; every other
/// failure, silent or named, speaks against. Under either rule set.
contract IndexBalancerFullTryTest is BalancerWorld {
    /// The balancer's `FULL_TRY_GAS`: a first-ever try costs 1.81M under EIP-8037.
    uint256 internal constant FULL_TRY_GAS = 2_300_000;
    /// The budget of a call is its allowance less the plan and the ends, and the first try
    /// gets half: under this allowance that half is below `FULL_TRY_GAS`.
    uint32 internal constant STARVED = 3_000_000;
    uint32 internal constant GIVEN = 5_200_000;

    address internal token;
    address internal unit;

    function setUp() public override {
        super.setUp();
        address[] memory list = _two(18, 18);
        (token, unit) = (list[0], list[1]);
    }

    function _pool(uint32 gas) internal returns (IndexPool pool) {
        address[] memory list = new address[](2);
        (list[0], list[1]) = token < unit ? (token, unit) : (unit, token);
        pool = _create(list, _equal(2), FEE, address(balancer), gas);
        IndexToken(token).approve(address(pool), type(uint256).max);
        IndexToken(unit).approve(address(pool), type(uint256).max);
        pool.start(_amounts(1000e18, 1000e18), 1e24, FAR);
    }

    function _asides() internal returns (uint256 count) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].emitter != address(balancer)) continue;
            if (logs[index].topics[0] == IndexBalancer.SetAside.selector) count++;
        }
    }

    /// A pool whose every try fails at the donation, with a v4 venue that shows a gap.
    function _failing(uint32 gas) internal returns (IndexPool pool) {
        pool = _pool(gas);
        _attach(pool, unit, token, _venue(token, unit, 1.05e18, DEEP, 3000), 1e15, 0);
        vm.mockCallRevert(
            address(pool), abi.encodeWithSelector(IndexPool.donate.selector), "no"
        );
    }

    /// The pool returns too little for what the balancer paid in, in every try: the size
    /// loses after its legs returned, which the balancer itself sees (`Unprofitable`).
    function _certain(IndexPool pool) internal {
        vm.mockCall(
            address(pool),
            abi.encodeWithSelector(IndexPool.swap.selector),
            abi.encode(uint256(1), uint256(1))
        );
    }

    /// One call before a swap given `gas`, as the pool makes it.
    function _before(IndexPool pool, uint256 gas) internal {
        vm.prank(address(pool));
        balancer.beforeSwap{ gas: gas }(address(this), unit, token);
    }

    /// A failure the balancer saw, the size losing, sets the candidate aside at any gas, a
    /// starved one included: it cannot be an out-of-gas.
    function testACertainFailureSetsTheCandidateAsideAtAnyGas() public {
        uint256[3] memory gases = [uint256(3_000_000), 4_200_000, 6_000_000];
        for (uint256 run; run < gases.length; run++) {
            uint256 snapshot = vm.snapshotState();
            IndexPool pool = _pool(uint32(gases[run]));
            _attach(pool, unit, token, _venue(token, unit, 1.05e18, DEEP, 3000), 1e15, 0);
            _certain(pool);
            vm.recordLogs();
            _before(pool, gases[run]);
            assertGe(_asides(), 1, "set aside");
            vm.revertToState(snapshot);
        }
    }

    /// A failure with no revert data at all, where an out-of-gas in a token or the pool
    /// manager arrives, never sets anything aside, at any gas.
    function testASilentFailureNeverSetsAnythingAside() public {
        uint256[3] memory gases = [uint256(3_000_000), 4_200_000, 6_000_000];
        for (uint256 run; run < gases.length; run++) {
            uint256 snapshot = vm.snapshotState();
            IndexPool pool = _pool(uint32(gases[run]));
            _attach(pool, unit, token, _venue(token, unit, 1.05e18, DEEP, 3000), 1e15, 0);
            vm.mockCallRevert(
                address(pool), abi.encodeWithSelector(IndexPool.donate.selector), ""
            );
            vm.recordLogs();
            _before(pool, gases[run]);
            assertEq(_asides(), 0, "nothing set aside");
            vm.revertToState(snapshot);
        }
    }

    /// A named failure sets nothing aside whatever gas its try had: a wrapper that did not
    /// look into what it called can name an out-of-gas, and the balancer has no list of
    /// wrappers.
    function testANamedFailureSetsNothingAsideEvenOnAFullTry() public {
        uint256[3] memory gases = [uint256(3_000_000), 6_000_000, 8_000_000];
        for (uint256 run; run < gases.length; run++) {
            uint256 snapshot = vm.snapshotState();
            IndexPool pool = _failing(uint32(gases[run]));
            vm.recordLogs();
            _swap(pool, unit, token, 1e18, true);
            assertEq(_asides(), 0, "nothing set aside");
            vm.revertToState(snapshot);
        }
    }

    /// The Phase 0 case with nothing mocked: a first cycle given 3M. Under EIP-8037 it costs
    /// 1.8M and runs out of gas deep down, its frames above handed their state gas back, so
    /// it reads cheap; under today's rules it pays. Neither sets anything aside.
    function testARealStarvedCycleSetsNothingAside() public {
        IndexPool pool = _pool(STARVED);
        _attach(pool, unit, token, _venue(token, unit, 1.05e18, DEEP, 3000), 1e15, 0);
        vm.recordLogs();
        _swap(pool, unit, token, 1e18, true);
        assertEq(_asides(), 0, "nothing set aside");
    }

    /// A keeper's call chooses its gas: it sets nothing aside, even on a certain failure.
    function testAKeeperCallNeverSetsAnythingAside() public {
        IndexPool pool = _pool(GIVEN);
        _attach(pool, unit, token, _venue(token, unit, 1.05e18, DEEP, 3000), 1e15, 0);
        _certain(pool);
        vm.recordLogs();
        balancer.balance{ gas: 30_000_000 }(address(pool), token, unit);
        assertEq(_asides(), 0, "nothing set aside");
    }

    /// A token that forges `Unprofitable()` from its `balanceOf`, read by the pool manager
    /// inside a try, reaches the balancer as exactly that, so it counts as certain: it can
    /// only get set aside the candidate of a cycle that trades itself, for the 3 minutes
    /// `BENCH_TIME` lasts, which every honest failure of that cycle with enough gas gets
    /// anyway. Not the pair.
    function testAForgedUnprofitableSetsOnlyItsOwnCandidateAside() public {
        IndexPool pool = _pool(GIVEN);
        _attach(pool, unit, token, _venue(token, unit, 1.05e18, DEEP, 3000), 1e15, 0);
        vm.mockCallRevert(
            token,
            abi.encodeWithSignature("balanceOf(address)", address(manager)),
            abi.encodeWithSelector(IndexBalancerState.Unprofitable.selector)
        );
        vm.recordLogs();
        _before(pool, GIVEN);
        assertGe(_asides(), 1, "its candidate is set aside");
        (uint64 until,) = balancer.benchedCandidate(address(pool), unit, token, 0, 0);
        assertGt(until, 0, "the candidate");
        (,, bool pairAside) = balancer.candidatesAside(address(pool), unit, token, 0);
        assertFalse(pairAside, "not the pair");
    }

    /// A healthy Metric-only venue is never set aside as a pair, whatever the hook's gas:
    /// a starved try is not a refusal.
    function testAHealthyMetricOnlyVenueIsNeverSetAside() public {
        for (uint256 gas = 600_000; gas <= 6_000_000; gas += 600_000) {
            uint256 snapshot = vm.snapshotState();
            IndexPool pool = _pool(uint32(gas));
            MockBinPool venue = _metricVenue(token, unit, 1.05e18, 2000e18, true);
            _attachRoutes(pool, unit, token, _metricRoutes(address(venue)), 1e15, 0);
            vm.recordLogs();
            _swap(pool, unit, token, 1e18, true);
            assertEq(_asides(), 0, "never set aside");
            (uint64 until,) = balancer.benchedPair(address(pool), unit, token);
            assertEq(until, 0, "nor as a pair");
            vm.revertToState(snapshot);
        }
    }

    /// A Metric venue that quotes and will not trade is dropped for the call either way, and
    /// set aside only when its refused try was given `FULL_TRY_GAS`.
    function testARefusalGivenLessIsDroppedAndNotSetAside() public {
        for (uint256 run; run < 2; run++) {
            uint256 snapshot = vm.snapshotState();
            IndexPool pool = _pool(run == 0 ? STARVED : GIVEN);
            MockBinPool venue = _metricVenue(token, unit, 1.05e18, 2000e18, true);
            venue.setSwitches(0, false, true, false);
            // A v4 venue beside it, so that the pair is not set aside for want of any venue.
            IndexBalancerState.Route[] memory routes = new IndexBalancerState.Route[](2);
            routes[0].metric = true;
            routes[0].pool = address(venue);
            routes[1] = IndexBalancerState.Route(
                false, _venue(token, unit, 1.04e18, DEEP, 3000), address(0)
            );
            _attachRoutes(pool, unit, token, routes, 1e15, 0);
            vm.recordLogs();
            _swap(pool, unit, token, 1e18, true);
            uint256 count = _asides();
            if (run == 0) assertEq(count, 0, "given less: not set aside");
            if (run == 1) assertGe(count, 1, "given a full try: set aside");
            vm.revertToState(snapshot);
        }
    }

    /// Three refusing Metric venues and no other: a pair with nothing left is set aside for
    /// want of any venue only if every refusal of the call was quick. Here the middle one
    /// burns most of its stipend before it refuses, so it may have been starved: the pair is
    /// not set aside, though the first and the last refused at once.
    function testARefusalThatWasNotQuickKeepsThePairFromBeingSetAside() public {
        IndexPool pool = _pool(6_000_000);
        IndexBalancerState.Route[] memory routes = new IndexBalancerState.Route[](3);
        uint256[3] memory prices = [uint256(1.07e18), 1.06e18, 1.05e18];
        for (uint256 index; index < 3; index++) {
            MockBinPool venue = _metricVenue(token, unit, prices[index], 2000e18, true);
            venue.setSwitches(0, false, true, false);
            if (index == 1) venue.setSwapBurn(60);
            routes[index].metric = true;
            routes[index].pool = address(venue);
        }
        _attachRoutes(pool, unit, token, routes, 1e15, 0);
        vm.recordLogs();
        _swap(pool, unit, token, 1e18, true);
        (,, bool pairAside) = balancer.candidatesAside(address(pool), unit, token, 0);
        assertFalse(pairAside, "the pair is not set aside");
    }

    /// The plan carries the limits the balancer reads (`cycle.most`, `cycle.gap`): they are
    /// the library's figures for that cycle, and are what `whole` is held to.
    function testThePlanCarriesTheLimitsTheLibraryFigures() public {
        IndexPool pool = _pool(GIVEN);
        _attach(pool, unit, token, _venue(token, unit, 1.05e18, DEEP, 3000), 1e15, 0);
        (Cycle memory cycle,,,) = balancer.planned(address(pool), token, unit);
        assertGt(cycle.most, 0, "most is figured");
        assertGt(cycle.gap, 0, "gap is figured");
        assertEq(cycle.most, IndexCycle._mostTaken(cycle), "most is the library's");
        assertEq(cycle.gap, IndexCycle._gapTaken(cycle), "gap is the library's");
        uint256 whole = cycle.gap > cycle.most ? cycle.most : cycle.gap;
        assertEq(balancer.whole(cycle), whole, "whole is held to most");
    }
}
