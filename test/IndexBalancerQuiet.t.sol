// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { console } from "forge-std/console.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";
import { MockBinPool } from "./utils/metric/MockBinPool.sol";

/// @dev The after-swap skip (`docs/specs/index-balancer-lean.md`, 2): when the call before
/// a swap planned its pair in full and found it in line, and the swap moved the pool's
/// price too little to open the floor, the call after it returns at once. The planner reads
/// the pool's weights once per plan, and nothing else does, so the calls to `weights` count
/// the plans.
contract IndexBalancerQuietTest is BalancerWorld {
    address internal token;
    address internal unit;
    IndexPool internal pool;

    function setUp() public override {
        super.setUp();
        address[] memory list = _two(18, 18);
        (token, unit) = (list[0], list[1]);
        pool = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
    }

    /// The token's one deep v4 venue at `price`; the pool is at 1.00.
    function _world(uint256 price) internal {
        _attach(pool, unit, token, _venue(token, unit, price, DEEP, 3000), 1e15, 0);
    }

    function _expectPlans(IndexPool target, uint64 count) internal {
        vm.expectCall(
            address(target), abi.encodeWithSelector(IndexPool.weights.selector), count
        );
    }

    /// In line, a small swap: the call before plans, the call after does not.
    function testSmallSwapAfterACleanCallIsNotSearched() public {
        _world(1e18);
        _expectPlans(pool, 1);
        _swap(pool, unit, token, 1e18, true);
    }

    /// In line, a swap that opens a gap past the floor is searched after and captured.
    function testSwapThatOpensAGapIsSearchedAndCaptured() public {
        _world(1e18);
        _expectPlans(pool, 2);
        vm.recordLogs();
        _swap(pool, unit, token, 30e18, true);
        assertEq(_balanced(), 1, "captured after the swap");
    }

    /// A call before that captured leaves no record: the call after plans.
    function testNoSkipAfterACapture() public {
        _world(1.05e18);
        _expectPlans(pool, 2);
        vm.recordLogs();
        _swap(pool, unit, token, 1e18, true);
        assertGe(_balanced(), 1, "captured before the swap");
    }

    /// A call before that dropped a refusing Metric venue leaves no record, though its last
    /// plan found nothing: two plans before the swap, one after it.
    function testNoSkipAfterADroppedVenue() public {
        address[] memory list = new address[](2);
        (list[0], list[1]) = token < unit ? (token, unit) : (unit, token);
        pool = _hookedAt(FULL_HOOK_GAS, list, _equal(2), _amounts(1000e18, 1000e18));
        MockBinPool venue = _metricVenue(token, unit, 1.06e18, 2000e18, true);
        venue.setSwitches(0, false, true, false);
        _attachRoutes(pool, unit, token, _metricRoutes(address(venue)), 1e15, 0);
        // Under 6M the refusal is not quick (its try is under `FULL_TRY_GAS`): the venue is only
        // dropped for the call, and one more plan follows.
        _expectPlans(pool, FULL_HOOK_GAS < 6_000_000 ? 4 : 3);
        _swap(pool, unit, token, 1e18, true);
    }

    /// A call before that was too short of gas to size every candidate leaves no record.
    function testNoSkipAfterAShortCall() public {
        address[] memory list = new address[](2);
        (list[0], list[1]) = token < unit ? (token, unit) : (unit, token);
        IndexPool small = _create(list, _equal(2), FEE, address(balancer), 500_000);
        IndexToken(token).approve(address(small), type(uint256).max);
        IndexToken(unit).approve(address(small), type(uint256).max);
        small.start(_amounts(1000e18, 1000e18), 1e24, FAR);
        PoolKey memory one = _venue(token, unit, 1.05e18, DEEP, 3000);
        PoolKey memory two = _venue(token, unit, 1.06e18, DEEP, 500);
        _attachRoutes(small, unit, token, _list(one, two), 0, 0);
        _expectPlans(small, 2);
        vm.recordLogs();
        _swap(small, unit, token, 1e18, true);
        assertEq(_balanced(), 0, "too short to balance");
    }

    /// The record is read only for its own pool and pair, either order of the tokens being
    /// a pair of its own, and is cleared when read.
    function testRecordOfAnotherPairIsNotUsed() public {
        _world(1e18);
        bytes32 own = keccak256(abi.encode(address(pool), unit, token));
        (bool skipped, bool cleared) =
            balancer.quietAfter(own, 1, address(pool), unit, token, 1e18, 0.99e18);
        assertTrue(skipped, "its own pair is skipped");
        assertTrue(cleared, "cleared when read");
        (skipped,) = balancer.quietAfter(own, 1, address(pool), token, unit, 1e18, 0.99e18);
        assertFalse(skipped, "the other order is another pair");
        bytes32 other = keccak256(abi.encode(address(1), unit, token));
        (skipped,) = balancer.quietAfter(other, 1, address(pool), unit, token, 1e18, 0.99e18);
        assertFalse(skipped, "another pool's record");
    }

    /// The recorded gap counts: one just under the floor leaves no room for any move.
    function testRecordedGapCounts() public {
        _world(1e18);
        bytes32 own = keccak256(abi.encode(address(pool), unit, token));
        // The floor is twice the pool's fee, 0.6%.
        (bool skipped,) =
            balancer.quietAfter(own, 0.0059e18 + 1, address(pool), unit, token, 1e18, 0.99e18);
        assertFalse(skipped, "a gap near the floor is searched after any swap");
        (skipped,) = balancer.quietAfter(own, 1, address(pool), unit, token, 1e18, 0.99e18);
        assertTrue(skipped, "an empty gap is not");
    }

    /// A plan made between the record and the check, by anyone through `gap`, does not
    /// change the gap the record holds.
    function testAPlanInBetweenDoesNotChangeTheRecord() public {
        _world(1e18);
        bytes32 own = keccak256(abi.encode(address(pool), unit, token));
        bool skipped = balancer.quietAfterAPlan(
            own, 0.0059e18 + 1, address(pool), unit, token, 1e18, 0.99e18
        );
        assertFalse(skipped, "the recorded gap still counts");
    }

    /// The bound is never below the pool's real price move, for any size, either way, at
    /// equal and uneven weights.
    function testFuzzTheBoundIsNeverBelowTheMove(uint256 amount, bool forward, uint8 shape)
        public
    {
        uint256[3] memory heavy = [uint256(0.5e18), 0.8e18, 0.98e18];
        (IndexPool plain, address[] memory list) = _plain(heavy[shape % 3]);
        (address tokenIn, address tokenOut) = forward ? (list[0], list[1]) : (list[1], list[0]);
        amount = bound(amount, 1e12, (forward ? 1000e18 : 30e18) / 500);
        uint256[] memory before = plain.balances();
        (uint256 paid, uint256 sent) = _swap(plain, tokenIn, tokenOut, amount, true);
        uint256 most = balancer.moved(address(plain), tokenIn, tokenOut, paid, sent);
        assertGt(most, 0, "a move this size is bounded");
        _assertCovers(plain, before, forward, most);
    }

    /// A hookless pool of the two tokens at `first` and the rest of the weight, 1000 and 30.
    function _plain(uint256 first) internal returns (IndexPool plain, address[] memory list) {
        list = new address[](2);
        (list[0], list[1]) = token < unit ? (token, unit) : (unit, token);
        plain = _create(list, _weights(first, 1e18 - first), FEE, address(0), 0);
        IndexToken(list[0]).approve(address(plain), type(uint256).max);
        IndexToken(list[1]).approve(address(plain), type(uint256).max);
        plain.start(_amounts(1000e18, 30e18), 1e24, FAR);
    }

    /// The pool's price of what was paid out, in what was paid in, rose by the factor
    /// `(in' × out) / (in × out')`, the weights cancelling: `most` must be at least that.
    function _assertCovers(IndexPool plain, uint256[] memory before, bool forward, uint256 most)
        internal
        view
    {
        uint256[] memory later = plain.balances();
        (uint256 into, uint256 outOf) = forward ? (0, 1) : (1, 0);
        uint256 risen = later[into] * before[outOf];
        uint256 base = before[into] * later[outOf];
        assertGe(most * base, risen * 1e18, "the bound is under the move");
    }

    /// The gas of a hooked swap with nothing to do before or after it, logged.
    function testGasOfAQuietSwap() public {
        _world(1e18);
        _swap(pool, unit, token, 1e18, true);
        _cool();
        uint256 start = gasleft();
        _swap(pool, token, unit, 1e18, true);
        console.log("quiet hooked swap, both hook calls and the swap", start - gasleft());
    }

    function _cool() internal {
        vm.cool(address(manager));
        vm.cool(address(balancer));
        vm.cool(balancer.planner());
        vm.cool(address(factory));
        vm.cool(address(pool));
        vm.cool(token);
        vm.cool(unit);
    }

    function _balanced() internal returns (uint256 count) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].emitter != address(balancer)) continue;
            if (logs[index].topics[0] == IndexBalancer.Balanced.selector) count++;
        }
    }

    function _list(PoolKey memory one, PoolKey memory two)
        internal
        pure
        returns (IndexBalancerState.Route[] memory routes)
    {
        routes = new IndexBalancerState.Route[](2);
        routes[0] = IndexBalancerState.Route(false, one, address(0));
        routes[1] = IndexBalancerState.Route(false, two, address(0));
    }
}
