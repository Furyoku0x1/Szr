// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console } from "forge-std/console.sol";
import { Vm } from "forge-std/Vm.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { StateLibrary } from "v4-core/libraries/StateLibrary.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { PoolIdLibrary } from "v4-core/types/PoolId.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { IIndexHook } from "../src/interfaces/IIndexHook.sol";
import { IMetricPool } from "../src/interfaces/metric/IMetricPool.sol";
import { MetricBook } from "../src/pricers/lib/MetricBook.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";
import { MockBinPool } from "./utils/metric/MockBinPool.sol";

/// What a live Metric pool's swap reverts with while the pool is paused.
error PoolPaused();

/// @dev One listed venue of a token in a routine bad state, beside an honest deep v4 venue
/// and alone (`docs/specs/index-balancer-mainnet.md`, section 2): a paused Metric pool, one
/// with no price, one that prices but whose swap is paused, an uninitialised v4 pool and an
/// empty one. Hooked swaps must go on, never blocked, the honest venue must still close the
/// gap with nothing set aside, the hook must not burn its allowance swap after swap, and a
/// venue that recovers must be used again with no manual step. Mock reads cost less than
/// live ones, so the gas figures are lower bounds of what the chain would show.
contract IndexBalancerVenueStatesTest is BalancerWorld {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    /// The launch figure, `DeployIndexBalancer.HOOK_GAS`.
    uint32 internal constant LAUNCH_GAS = 6_000_000;
    /// Fixed before measuring: once the gap is closed, both hook calls of a swap together
    /// stay under a quarter of one call's allowance.
    uint256 internal constant QUIET = LAUNCH_GAS / 4;
    uint256 internal constant PAUSED = 0;
    uint256 internal constant NO_PRICE = 1;
    uint256 internal constant SWAP_PAUSED = 2;
    uint256 internal constant UNINITIALISED = 3;
    uint256 internal constant EMPTY = 4;
    /// `live` is the balancer's second storage slot, after `units`.
    uint256 internal constant LIVE_SLOT = 1;

    address internal token;
    address internal unit;
    IndexPool internal pool;
    /// The same pool with no hook: its swap's gas is taken off the hooked pool's.
    IndexPool internal twin;
    PoolKey internal honest;
    MockBinPool internal badMetric;
    PoolKey internal badKey;

    function setUp() public override {
        super.setUp();
        address[] memory list = _two(18, 18);
        (token, unit) = (list[0], list[1]);
        pool = _create(list, _equal(2), FEE, address(balancer), LAUNCH_GAS);
        twin = _create(list, _equal(2), FEE, address(0), 0);
        for (uint256 index; index < 2; index++) {
            IndexToken(list[index]).approve(address(pool), type(uint256).max);
            IndexToken(list[index]).approve(address(twin), type(uint256).max);
        }
        twin.start(_amounts(1000e18, 1000e18), 1e24, FAR);
        // The bad venue's v4 key, a fee tier of its own beside the honest venue's.
        (address low, address high) = token < unit ? (token, unit) : (unit, token);
        badKey = PoolKey(Currency.wrap(low), Currency.wrap(high), 500, 60, IHooks(address(0)));
    }

    // ------------------------------------------------------------------ beside an honest venue

    function testPausedMetricBesideHonest() public {
        _beside(PAUSED);
    }

    function testNoPriceMetricBesideHonest() public {
        _beside(NO_PRICE);
    }

    function testSwapPausedMetricBesideHonest() public {
        _beside(SWAP_PAUSED);
    }

    function testUninitialisedV4BesideHonest() public {
        _beside(UNINITIALISED);
    }

    function testEmptyV4BesideHonest() public {
        _beside(EMPTY);
    }

    // ------------------------------------------------------------------ alone

    function testPausedMetricAlone() public {
        _alone(PAUSED);
    }

    function testNoPriceMetricAlone() public {
        _alone(NO_PRICE);
    }

    function testSwapPausedMetricAlone() public {
        _alone(SWAP_PAUSED);
    }

    function testUninitialisedV4Alone() public {
        _alone(UNINITIALISED);
    }

    function testEmptyV4Alone() public {
        _alone(EMPTY);
    }

    // ------------------------------------------------------------------ keepers and listing

    /// `balance` and `sweep` return in every state, beside an honest venue and alone, each
    /// from the same open gap: beside the honest venue each closes it.
    function testKeeperPathsInEveryState() public {
        for (uint256 state; state < 5; state++) {
            for (uint256 withHonest; withHonest < 2; withHonest++) {
                uint256 snapshot = vm.snapshotState();
                _build(state, withHonest == 1);
                uint256 opened = vm.snapshotState();
                uint256 profit = balancer.balance(address(pool), token, unit);
                _assertClean(pool);
                vm.revertToState(opened);
                uint256 swept = balancer.sweep(address(pool));
                _assertClean(pool);
                console.log("state, beside honest, balance profit, sweep pairs");
                console.log(state, withHonest, profit, swept);
                if (withHonest == 0) assertEq(profit, 0, "nothing to balance through");
                if (withHonest == 0) assertEq(swept, 0, "nothing to sweep through");
                if (withHonest == 1) assertGt(profit, 0, "balanced through the honest venue");
                if (withHonest == 1) assertEq(swept, 1, "swept through the honest venue");
                vm.revertToState(snapshot);
            }
        }
    }

    /// An uninitialised v4 pool cannot be listed, before the start or after it: the state
    /// is reached in these tests only by writing the route into storage.
    function testUninitialisedV4CannotBeListed() public {
        settings.setUnit(address(pool), unit);
        IndexBalancerState.Route[] memory list = _routes(badKey);
        vm.expectRevert(IndexBalancerState.NotInitialised.selector);
        settings.setRoutes(address(pool), token, list);
    }

    // ------------------------------------------------------------------ runs

    /// Five swaps with the bad venue beside the honest one, then the bad venue recovers.
    function _beside(uint256 state) internal {
        _build(state, true);
        uint256 honestBefore = _venuePrice(honest, token);
        bytes32 badBefore = _badMark(state);
        uint256[5] memory gas;
        for (uint256 index; index < 5; index++) {
            vm.recordLogs();
            gas[index] = _measuredSwap(index);
            (uint256 balanced, uint256 asides) = _scan();
            // A Metric venue that prices and will not trade sets its own candidate aside on
            // its first refusal (`docs/specs/index-balancer-lean.md`, 4); no other state
            // sets anything aside.
            uint256 refused = state == SWAP_PAUSED ? 1 : 0;
            assertEq(asides, index == 0 ? refused : 0, "nothing set aside");
            if (index == 0) assertGe(balanced, 1, "the honest venue closed the gap");
            console.log("beside honest: state, swap, hook gas", state, index, gas[index]);
        }
        assertTrue(_venuePrice(honest, token) != honestBefore, "the honest venue traded");
        assertEq(_badMark(state), badBefore, "the bad venue never traded");
        if (state != SWAP_PAUSED) _assertNotBenched();
        if (state == SWAP_PAUSED) {
            _assertOnlyRefusingAside(pool, unit, token, 0);
            (uint64 until,) = balancer.benchedPair(address(pool), token, unit);
            assertEq(until, 0, "nothing set aside, token paid");
            // Its candidate waits out its bench before the recovered venue is tried.
            (until,) = balancer.benchedPair(address(pool), unit, token);
            vm.warp(until);
        }
        for (uint256 index = 1; index < 5; index++) {
            assertLt(gas[index], QUIET, "quiet once the gap is closed");
        }
        _assertClean(pool);
        _recoverAndUse(state, badBefore);
    }

    /// Five swaps with the bad venue the token's only one, then it recovers.
    function _alone(uint256 state) internal {
        _build(state, false);
        bytes32 badBefore = _badMark(state);
        uint256 asidesTotal;
        uint256[5] memory gas;
        for (uint256 index; index < 5; index++) {
            vm.recordLogs();
            gas[index] = _measuredSwap(index);
            (uint256 balanced, uint256 asides) = _scan();
            assertEq(balanced, 0, "nothing to balance through");
            asidesTotal += asides;
            console.log("alone: state, swap, hook gas", state, index, gas[index]);
        }
        console.log("alone: state, set-asides over five swaps", state, asidesTotal);
        for (uint256 index = 1; index < 5; index++) {
            assertLt(gas[index], QUIET, "no allowance burnt swap after swap");
        }
        assertEq(_badMark(state), badBefore, "the bad venue never traded");
        _assertClean(pool);
        // A pair set aside waits out its bench before the recovered venue is tried.
        (uint64 until,) = balancer.benchedPair(address(pool), unit, token);
        if (until > block.timestamp) vm.warp(until);
        _recoverAndUse(state, badBefore);
    }

    /// The venue comes back; the next hooked swap balances through it.
    function _recoverAndUse(uint256 state, bytes32 badBefore) internal {
        _recover(state);
        vm.recordLogs();
        uint256 used = _measuredSwap(0);
        (uint256 balanced, uint256 asides) = _scan();
        console.log("recovered: state, hook gas", state, used);
        assertGe(balanced, 1, "balanced once the venue is back");
        assertEq(asides, 0, "nothing set aside");
        assertTrue(_badMark(state) != badBefore, "the recovered venue was used");
        _assertClean(pool);
    }

    // ------------------------------------------------------------------ the world

    /// The pool's unit, limits and routes set before its start, as at launch: the bad venue
    /// first and, `withHonest`, a deep v4 venue at 1.04 beside it. The bad venue prices at
    /// 1.06 when it works, so it would be chosen first. The pool is at 1.00.
    function _build(uint256 state, bool withHonest) internal {
        settings.setUnit(address(pool), unit);
        settings.setLimits(address(pool), 1e15, 0);
        IndexBalancerState.Route[] memory list =
            new IndexBalancerState.Route[](withHonest ? 2 : 1);
        if (state < UNINITIALISED) {
            badMetric = _metricVenue(token, unit, 1.06e18, 2000e18, true);
            list[0] = _metricRoutes(address(badMetric))[0];
        }
        if (state == EMPTY) list[0] = _routes(_venue(token, unit, 1.06e18, 0, 500))[0];
        if (withHonest) {
            honest = _venue(token, unit, 1.04e18, DEEP, 3000);
            list[1] = _routes(honest)[0];
        }
        if (state == UNINITIALISED) list = _withoutFirst(list);
        settings.setRoutes(address(pool), token, list);
        if (state == UNINITIALISED) _forceRoute();
        pool.start(_amounts(1000e18, 1000e18), 1e24, FAR);
        _break(state);
    }

    function _withoutFirst(IndexBalancerState.Route[] memory list)
        internal
        pure
        returns (IndexBalancerState.Route[] memory rest)
    {
        rest = new IndexBalancerState.Route[](list.length - 1);
        for (uint256 index = 1; index < list.length; index++) {
            rest[index - 1] = list[index];
        }
    }

    /// Writes the uninitialised v4 route into the token's live routes, which no setting can.
    function _forceRoute() internal {
        bytes32 inner = keccak256(abi.encode(address(pool), LIVE_SLOT));
        bytes32 slot = keccak256(abi.encode(token, inner));
        uint256 length = uint256(vm.load(address(balancer), slot));
        uint256 word = uint256(badKey.fee) << 160 | uint256(uint24(badKey.tickSpacing)) << 184;
        bytes32 at = bytes32(uint256(keccak256(abi.encode(slot))) + length);
        vm.store(address(balancer), at, bytes32(word));
        vm.store(address(balancer), slot, bytes32(length + 1));
        IndexBalancerState.Route[] memory listed = settings.routesOf(address(pool), token);
        assertEq(listed[listed.length - 1].venue.fee, 500, "forced route listed");
    }

    /// Puts the bad venue in its state. A paused pool has its pause byte set and its swap
    /// reverts `PoolPaused()`; its price read is made to revert `PoolPaused()` too, though
    /// a live paused pool still reads (`test/fork/IndexBalancerPausedFork.t.sol`), so that
    /// either way is covered.
    function _break(uint256 state) internal {
        bytes memory paused = abi.encodeWithSelector(PoolPaused.selector);
        bytes4 read = IMetricPool.getSellAndBuyPrices.selector;
        if (state == PAUSED) {
            badMetric.setSwitches(1, false, false, false);
            vm.mockCallRevert(address(badMetric), abi.encodeWithSelector(read), paused);
            badMetric.setRevertData(paused);
        }
        if (state == NO_PRICE) {
            bytes memory none = abi.encodeWithSelector(MetricBook.NoPrice.selector);
            vm.mockCallRevert(address(badMetric), abi.encodeWithSelector(read), none);
        }
        if (state == SWAP_PAUSED) badMetric.setRevertData(paused);
    }

    function _recover(uint256 state) internal {
        if (state == PAUSED) {
            badMetric.setSwitches(0, false, false, false);
            vm.clearMockedCalls();
            badMetric.setRevertData("");
        }
        if (state == NO_PRICE) vm.clearMockedCalls();
        if (state == SWAP_PAUSED) badMetric.setRevertData("");
        if (state == UNINITIALISED) _venue(token, unit, 1.06e18, DEEP, 500);
        if (state == EMPTY) {
            int24 top = TickMath.maxUsableTick(60);
            provider.modifyLiquidity(
                badKey,
                IPoolManager.ModifyLiquidityParams(-top, top, int256(uint256(DEEP)), 0),
                ""
            );
        }
    }

    /// What changes when the bad venue trades: a Metric pool's midpoint, a v4 pool's price.
    function _badMark(uint256 state) internal view returns (bytes32) {
        if (state < UNINITIALISED) return bytes32(badMetric.mid());
        (uint160 root,,,) = manager.getSlot0(badKey.toId());
        return bytes32(uint256(root));
    }

    /// A small swap, buying the token on even swaps and selling it on odd ones, with
    /// everything it touches cold, as at the start of a transaction. Returns the gas of
    /// its two hook calls: its own less the same swap's on the hookless twin. Both hook
    /// calls are expected; a `HookBlocked` would revert the swap and fail the test.
    function _measuredSwap(uint256 index) internal returns (uint256) {
        (address tokenIn, address tokenOut) = index % 2 == 0 ? (unit, token) : (token, unit);
        uint256 plain = _plainSwap(tokenIn, tokenOut);
        vm.expectCall(address(balancer), abi.encodeWithSelector(IIndexHook.beforeSwap.selector));
        vm.expectCall(address(balancer), abi.encodeWithSelector(IIndexHook.afterSwap.selector));
        _cool();
        uint256 before = gasleft();
        pool.swap(tokenIn, tokenOut, 1e18, true, 0, address(this), FAR);
        uint256 used = before - gasleft();
        return used > plain ? used - plain : 0;
    }

    function _plainSwap(address tokenIn, address tokenOut) internal returns (uint256) {
        vm.cool(address(twin));
        vm.cool(tokenIn);
        vm.cool(tokenOut);
        uint256 before = gasleft();
        twin.swap(tokenIn, tokenOut, 1e18, true, 0, address(this), FAR);
        return before - gasleft();
    }

    function _cool() internal {
        vm.cool(address(manager));
        vm.cool(address(balancer));
        vm.cool(address(balancer.sizer()));
        vm.cool(address(balancer.metric()));
        vm.cool(balancer.settings());
        vm.cool(balancer.planner());
        vm.cool(address(factory));
        vm.cool(address(pool));
        vm.cool(token);
        vm.cool(unit);
        if (address(badMetric) != address(0)) vm.cool(address(badMetric));
    }

    /// The balancer's `Balanced` and `SetAside` events since `vm.recordLogs`, and that
    /// every swap it made in the pool was matched by a donation to it.
    function _scan() internal returns (uint256 balanced, uint256 asides) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 donor = bytes32(uint256(uint160(address(balancer))));
        uint256 swaps;
        uint256 donations;
        for (uint256 index; index < logs.length; index++) {
            Vm.Log memory entry = logs[index];
            bytes32 topic = entry.topics.length == 0 ? bytes32(0) : entry.topics[0];
            if (entry.emitter == address(balancer)) {
                if (topic == IndexBalancer.Balanced.selector) balanced++;
                if (topic == IndexBalancer.SetAside.selector) asides++;
            }
            if (entry.topics.length < 2) continue;
            if (entry.topics[1] != donor) continue;
            if (topic == IndexPool.Swapped.selector) swaps++;
            if (topic == IndexPool.Donated.selector) donations++;
        }
        assertEq(swaps, donations, "every balancing swap donated");
        assertEq(swaps, balanced, "one balancing swap a cycle");
    }

    function _assertNotBenched() internal view {
        (uint64 until,) = balancer.benchedPair(address(pool), unit, token);
        assertEq(until, 0, "nothing set aside, unit paid");
        (until,) = balancer.benchedPair(address(pool), token, unit);
        assertEq(until, 0, "nothing set aside, token paid");
    }
}
