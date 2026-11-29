// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { VmSafe } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { StateLibrary } from "v4-core/libraries/StateLibrary.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { PoolIdLibrary } from "v4-core/types/PoolId.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { Cycle, IndexSizer } from "../src/index/IndexSizer.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";
import { MockBinPool } from "./utils/metric/MockBinPool.sol";

/// @dev Survivors of the mutation pass of `docs/specs/index-test-gaps.md` in the planner:
/// the edge limit, the sizing reserve, a Metric read's stipend, a comparison cut short and
/// the gap the front-end view reports.
contract IndexBalancerGapsPlannerTest is BalancerWorld {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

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

    /// A venue sixteen times the pool's price is within `MAX_EDGE`'s twenty-five: it is a
    /// candidate, and the gap is balanced.
    function testAGapOfSixteenTimesIsBalanced() public {
        (IndexPool pool, address coin) = _plain();
        _attachRoutes(pool, unit, coin, _routes(_venue(coin, unit, 16e18, DEEP, 3000)), 0, 0);
        assertGt(balancer.balance(address(pool), coin, unit), 0, "balanced");
    }

    /// A Metric pool whose price read costs 200,000 gas is still read, within the read's
    /// 300,000, and the pair balanced on it.
    function testACostlyMetricReadIsStillPriced() public {
        (IndexPool pool, address coin) = _plain();
        MockBinPool metric = _metricVenue(coin, unit, 1.05e18, 2000e18, true);
        metric.setReadBurn(200_000);
        _attachRoutes(pool, unit, coin, _metricRoutes(address(metric)), 1e15, 0);
        (Cycle memory cycle,) = balancer.plan(address(pool), coin, unit);
        assertEq(cycle.sellPool, address(metric), "priced and planned");
        assertGt(balancer.balance(address(pool), coin, unit), 0, "balanced");
    }

    /// Over a sweep of hook gas, a call that sized its one candidate always had gas left
    /// to try it: the planner keeps back `SIZING_RESERVE` after the last sizing.
    function testASizedCandidateIsAlwaysTried() public {
        (IndexPool pool, address coin) = _plain();
        _attachRoutes(pool, unit, coin, _routes(_venue(coin, unit, 1.05e18, DEEP, 3000)), 0, 0);
        uint256 sizedRuns;
        for (uint256 gas = 300_000; gas <= 1_100_000; gas += 20_000) {
            uint256 snapshot = vm.snapshotState();
            vm.startStateDiffRecording();
            vm.prank(address(pool));
            balancer.beforeSwap{ gas: gas }(address(this), coin, unit);
            (uint256 sized, uint256 tried) = _calls();
            if (sized != 0) sizedRuns++;
            if (sized != 0) assertGt(tried, 0, "sized but not tried");
            vm.revertToState(snapshot);
        }
        assertGt(sizedRuns, 0, "some calls sized");
    }

    /// The same where the walk uses its whole 240,000 gas, a deep venue under forty dust
    /// rungs, so the reserve kept back after it is all the tries have.
    function testASizedCandidateIsTriedWhenTheWalkUsesAllItsGas() public {
        (IndexPool pool, address coin) = _plain();
        _attachRoutes(pool, unit, coin, _routes(_rungs(coin)), 0, 0);
        uint256 sizedRuns;
        for (uint256 gas = 450_000; gas <= 900_000; gas += 10_000) {
            uint256 snapshot = vm.snapshotState();
            vm.startStateDiffRecording();
            vm.prank(address(pool));
            balancer.beforeSwap{ gas: gas }(address(this), coin, unit);
            (uint256 sized, uint256 tried) = _calls();
            if (sized != 0) sizedRuns++;
            if (sized != 0) assertGt(tried, 0, "sized but not tried");
            vm.revertToState(snapshot);
        }
        assertGt(sizedRuns, 0, "some calls sized");
    }

    /// A spacing-10 venue of `coin` at 1.05, 3e20 over the whole range and forty positions of
    /// 2,000 on consecutive spacings below the price.
    function _rungs(address coin) internal returns (PoolKey memory key) {
        bool coinFirst = coin < unit;
        key = PoolKey(
            Currency.wrap(coinFirst ? coin : unit),
            Currency.wrap(coinFirst ? unit : coin),
            3000,
            10,
            IHooks(address(0))
        );
        uint256 ratio = coinFirst ? 1.05e18 : FixedPointMathLib.fullMulDiv(1e18, 1e18, 1.05e18);
        manager.initialize(
            key,
            uint160(FixedPointMathLib.sqrt(FixedPointMathLib.fullMulDiv(ratio, Q192, 1e18)))
        );
        int24 top = TickMath.maxUsableTick(10);
        _position(key, -top, top, 3e20);
        (, int24 tick,,) = manager.getSlot0(key.toId());
        int24 start = tick - ((tick % 10) + 10) % 10;
        for (int24 rung; rung < 40; rung++) {
            // Below the price for a sale of the coin: down if it is token0, up if not.
            int24 lower = coinFirst ? start - rung * 10 : start + rung * 10;
            _position(key, lower, lower + 10, 2000);
        }
    }

    function _position(PoolKey memory key, int24 lower, int24 upper, uint128 units) internal {
        provider.modifyLiquidity(
            key, IPoolManager.ModifyLiquidityParams(lower, upper, int256(uint256(units)), 0), ""
        );
    }

    /// Over a sweep of the plan's gas, two candidates: a plan that does not report itself
    /// short has sized both, so a comparison cut short never picks a venue.
    function testAPlanThatIsNotShortSizedEveryCandidate() public {
        (IndexPool pool, address coin) = _plain();
        IndexBalancerState.Route[] memory two = new IndexBalancerState.Route[](2);
        two[0] = _routes(_venue(coin, unit, 1.05e18, DEEP, 3000))[0];
        two[1] = _routes(_venue(coin, unit, 1.06e18, DEEP, 500))[0];
        _attachRoutes(pool, unit, coin, two, 0, 0);
        uint256 shortRuns;
        for (uint256 gas = 200_000; gas <= 900_000; gas += 20_000) {
            vm.startStateDiffRecording();
            try balancer.planned{ gas: gas }(address(pool), coin, unit) returns (
                Cycle memory, uint256 found, uint256, bool short
            ) {
                (uint256 sized,) = _calls();
                if (short) shortRuns++;
                if (found == 0) continue;
                if (!short) assertEq(sized, 2, "a plan from both sizings");
            } catch {
                vm.stopAndReturnStateDiff();
            }
        }
        assertGt(shortRuns, 0, "some plans ran short");
    }

    /// The front-end view reports a gap under the floor too, and which way it runs: the
    /// coin dear in the pool by half a percent, under the floor of 0.6%.
    function testTheGapViewReportsAGapUnderTheFloor() public {
        (IndexPool pool, address coin) = _plain();
        _attachRoutes(pool, unit, coin, _routes(_venue(coin, unit, 0.995e18, DEEP, 100)), 0, 0);
        (uint256 width, bool coinCheap) = balancer.gap(address(pool), coin, unit);
        assertGt(width, 0, "a gap reported");
        assertFalse(coinCheap, "the coin is dear");
        assertEq(balancer.balance(address(pool), coin, unit), 0, "under the floor");
    }

    /// Two candidates cut short and predicting the same, nothing: the wider gap is kept,
    /// whichever is listed first.
    function testOfEqualCutCandidatesTheWiderGapIsKept() public {
        (IndexPool pool, address coin) = _plain();
        PoolKey memory wide = _venue(coin, unit, 1.06e18, DEEP, 500);
        PoolKey memory narrow = _venue(coin, unit, 1.04e18, DEEP, 3000);
        vm.mockCallRevert(
            address(balancer.sizer()), abi.encodeWithSelector(IndexSizer.size.selector), ""
        );
        for (uint256 order; order < 2; order++) {
            uint256 snapshot = vm.snapshotState();
            IndexBalancerState.Route[] memory two = new IndexBalancerState.Route[](2);
            two[order] = _routes(wide)[0];
            two[1 - order] = _routes(narrow)[0];
            _attachRoutes(pool, unit, coin, two, 0, 0);
            (Cycle memory cycle,, uint256 first,) = balancer.planned(address(pool), coin, unit);
            assertEq(first, 0, "cut short");
            assertEq(cycle.sell.fee, 500, "the wider gap");
            vm.revertToState(snapshot);
        }
    }

    /// A prediction worth exactly `minimumProfit` is enough: the candidate keeps its size.
    function testAPredictionAtTheMinimumIsEnough() public {
        (IndexPool pool, address coin) = _plain();
        _attachRoutes(pool, unit, coin, _routes(_venue(coin, unit, 1.05e18, DEEP, 3000)), 0, 0);
        (Cycle memory cycle,, uint256 first,) = balancer.planned(address(pool), coin, unit);
        (uint256 amount, uint256 predicted, bool short) = balancer.sizer().size(cycle);
        assertFalse(short, "a complete walk");
        assertEq(first, amount, "the walk's size");
        uint256 worth = FixedPointMathLib.fullMulDiv(
            FixedPointMathLib.fullMulDiv(predicted, cycle.worth, Q96), cycle.worth, Q96
        );
        settings.setLimits(address(pool), 0, worth);
        _apply(pool, coin);
        (,, uint256 kept,) = balancer.planned(address(pool), coin, unit);
        assertEq(kept, amount, "kept at the minimum");
    }

    /// A v4 venue with no liquidity in range is not priced, so it is never sized.
    function testAnEmptyVenueIsNotSized() public {
        (IndexPool pool, address coin) = _plain();
        IndexBalancerState.Route[] memory two = new IndexBalancerState.Route[](2);
        two[0] = _routes(_venue(coin, unit, 1.1e18, 0, 500))[0];
        two[1] = _routes(_venue(coin, unit, 1.05e18, DEEP, 3000))[0];
        _attachRoutes(pool, unit, coin, two, 0, 0);
        vm.expectCall(
            address(balancer.sizer()), abi.encodeWithSelector(IndexSizer.size.selector), 1
        );
        (Cycle memory cycle,,,) = balancer.planned(address(pool), coin, unit);
        assertEq(cycle.sell.fee, 3000, "the deep venue");
    }

    /// A venue priced past `MAX_EDGE`, a hundred times the pool's price, shows no gap at all.
    function testAGapPastTheEdgeLimitIsNoGap() public {
        (IndexPool pool, address coin) = _plain();
        _attachRoutes(pool, unit, coin, _routes(_venue(coin, unit, 100e18, DEEP, 3000)), 0, 0);
        (uint256 width,) = balancer.gap(address(pool), coin, unit);
        assertEq(width, 0, "no gap");
        assertEq(balancer.balance(address(pool), coin, unit), 0, "nothing tried");
    }

    /// A pool whose balances price a token past `2^64` raw units a raw token, beyond the band
    /// the pricing arithmetic is safe in, is left alone that way round, though a venue sells
    /// the coin 5% cheaper.
    function testAPoolPricedBeyondTheSafeBandIsLeftAlone() public {
        address coin = address(new IndexToken(6));
        _readyToken(coin);
        address[] memory list = new address[](2);
        (list[0], list[1]) = coin < unit ? (coin, unit) : (unit, coin);
        uint256[] memory amounts = coin < unit ? _amounts(1e6, 1e26) : _amounts(1e26, 1e6);
        IndexPool pool = _hooked(list, _equal(2), amounts);
        assertGt(1e26 / 1e6, uint256(1) << 64, "past the band");
        _attachRoutes(pool, unit, coin, _routes(_steep(coin, 0.95e20)), 0, 0);
        (uint256 width,) = balancer.gap(address(pool), coin, unit);
        assertEq(width, 0, "no gap read");
        assertEq(balancer.balance(address(pool), coin, unit), 0, "left alone");
    }

    /// A deep venue of `coin` at `price` raw units a raw coin, built from its square root,
    /// for prices too steep for `_venue`'s arithmetic.
    function _steep(address coin, uint256 price) internal returns (PoolKey memory key) {
        bool coinFirst = coin < unit;
        key = PoolKey(
            Currency.wrap(coinFirst ? coin : unit),
            Currency.wrap(coinFirst ? unit : coin),
            3000,
            60,
            IHooks(address(0))
        );
        uint256 root = FixedPointMathLib.sqrt(price);
        manager.initialize(key, uint160(coinFirst ? root * Q96 : Q96 * Q96 / (root * Q96)));
        int24 top = TickMath.maxUsableTick(60);
        provider.modifyLiquidity(
            key, IPoolManager.ModifyLiquidityParams(-top, top, int256(uint256(DEEP)), 0), ""
        );
    }

    /// The sizer's and the balancer's `attempt` calls since recording began.
    function _calls() internal returns (uint256 sized, uint256 tried) {
        VmSafe.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        address sizer = address(balancer.sizer());
        for (uint256 index; index < accesses.length; index++) {
            VmSafe.AccountAccess memory access = accesses[index];
            if (access.kind != VmSafe.AccountAccessKind.StaticCall) {
                if (access.kind != VmSafe.AccountAccessKind.Call) continue;
            }
            if (access.data.length < 4) continue;
            bytes4 selector = bytes4(access.data);
            if (access.account == sizer) {
                if (selector == IndexSizer.size.selector) sized++;
            }
            if (access.account == address(balancer)) {
                if (selector == IndexBalancer.attempt.selector) tried++;
            }
        }
    }
}
