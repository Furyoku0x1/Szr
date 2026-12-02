// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console2 } from "forge-std/console2.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { Cycle } from "../src/index/IndexSizer.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { IndexBalancerThinVenueTest } from "./IndexBalancerThinVenue.t.sol";

/// @dev Measurements of a deep venue stuffed with dust rungs below its price, for the open
/// review finding of `docs/specs/index-venue-choice.md`: a walk cut short under
/// `minimumProfit` leaves the candidate to the fallback sizes, largest first, and those
/// cross the whole ladder. Each world logs a `STUFF` line per pair of successive hooked swaps
/// and a `STUFF-PLAN` line from a direct look at the plan and the walk, taken on a world of
/// its own so it warms nothing the swaps read. Only the worlds are asserted, unless
/// `EXPECT_STUFFED_FIXED` is set. The name differs from the inherited `EXPECT_FIXED`, which a
/// derived contract cannot declare again.
abstract contract StuffedWorld is IndexBalancerThinVenueTest {
    /// Set true to hold a build to the bar of `docs/specs/index-fallback-sizes.md`: in sweep
    /// A, at every rung count, two swaps capture something and at least 90% of the unstuffed
    /// world; in B the first swap at least `DEPTH_FIRST`% of its depth's unstuffed capture;
    /// in honest C two swaps at least today's one-swap figure, the first at least 65% of it.
    bool internal constant EXPECT_STUFFED_FIXED = true;

    /// The high allowance follows the `HOOK_GAS` override of the world (5,200,000 by
    /// default), so the hard cases can be read at 6M; the low one is a million under it.
    uint32 internal immutable HIGH_GAS = uint32(vm.envOr("HOOK_GAS", uint256(5_200_000)));
    uint32 internal immutable LOW_GAS = HIGH_GAS - 1_000_000;
    uint256 internal constant LEAST = 0.06e18;
    uint128 internal constant STUFFED_DEPTH = 3e20;
    /// The planner's stipend for one sizing.
    uint256 internal constant WALK_GAS = 240_000;
    /// The honest concentrated venue: more one-spacing positions than the walk has steps.
    uint256 internal constant HONEST_RUNGS = 12;
    uint128 internal constant HONEST_RUNG = 1e20;
    /// The row `testStuffedRowAlone` rebuilds by itself, for traces and order checks.
    uint256 internal constant ALONE_RUNGS = 50;
    /// Measured on the combined build: 53.8% at 1e20, the least of the five depths.
    uint256 internal constant DEPTH_FIRST = 50;
    /// What today's largest-first order (`37ffabb`) captured in one swap of honest C.
    uint256 internal constant HONEST_TODAY = 104157589177148037;

    /// A pool given `gas` for its hook and `least` as its minimum profit, A's one venue of
    /// `depth` over the whole range at 1.05 with `rungs` dust rungs below its price, and B's
    /// honest venue.
    function _stuffedWorld(uint32 gas, uint256 least, uint128 depth, uint256 rungs) internal {
        _poolWith(gas);
        honestB = _venue(b, u, 1e18, DEEP, 3000);
        PoolKey memory deep = _bare(a, 1.05e18, 3000);
        int24 top = TickMath.maxUsableTick(SPACING);
        _add(deep, -top, top, depth);
        if (rungs != 0) {
            _ladder(deep, rungs, WEI_DUST, true);
            assertEq(_initialised(deep, rungs + 1, true), rungs + 1, "the rungs");
        }
        _attachRoutes(pool, u, a, _routes(deep), 1e15, least);
        _listOne(b, honestB);
        _assertLeast(least);
    }

    /// As `_stuffedWorld`, with A's venue a whole-range 3e20 under twelve one-spacing
    /// positions of 1e20 on consecutive spacings below its price.
    function _honestWorld(uint32 gas, uint256 least) internal {
        _poolWith(gas);
        honestB = _venue(b, u, 1e18, DEEP, 3000);
        PoolKey memory venue = _bare(a, 1.05e18, 3000);
        int24 top = TickMath.maxUsableTick(SPACING);
        _add(venue, -top, top, STUFFED_DEPTH);
        _ladder(venue, HONEST_RUNGS, HONEST_RUNG, true);
        assertEq(_initialised(venue, HONEST_RUNGS + 1, true), HONEST_RUNGS + 1, "the positions");
        _attachRoutes(pool, u, a, _routes(venue), 1e15, least);
        _listOne(b, honestB);
        _assertLeast(least);
    }

    /// THIN case 3's paying ladder for A, beside A's honest venue or alone, at a minimum
    /// profit of 0.06.
    function _thinWorld(uint32 gas, bool beside) internal {
        _poolWith(gas);
        _honest();
        PoolKey memory thin = _bare(a, 1.1e18, 500);
        _ladder(thin, PAYING_RUNGS, PAYING_DUST, true);
        assertEq(_initialised(thin, PAYING_RUNGS + 1, true), PAYING_RUNGS + 1, "the rungs");
        if (beside) _attachRoutes(pool, u, a, _list2(thin, honestA), 1e15, LEAST);
        if (!beside) _attachRoutes(pool, u, a, _routes(thin), 1e15, LEAST);
        _listOne(b, honestB);
        _assertLeast(LEAST);
    }

    /// A new equal-weight pool of A and B, 1000 of each, its hook given `gas`.
    function _poolWith(uint32 gas) internal {
        address[] memory pair = new address[](2);
        (pair[0], pair[1]) = (a, b);
        pool = _create(pair, _equal(2), FEE, address(balancer), gas);
        IndexToken(a).approve(address(pool), type(uint256).max);
        IndexToken(b).approve(address(pool), type(uint256).max);
        pool.start(_amounts(1000e18, 1000e18), 1e24, FAR);
        assertEq(pool.hookGas(), gas, "the hook's gas");
    }

    function _assertLeast(uint256 least) internal view {
        (, uint128 set) = settings.limitsOf(address(pool));
        assertEq(set, least, "the minimum profit");
    }

    // ------------------------------------------------------------------ logging

    function _head(string memory head, string memory least, uint32 gas, uint256 rungs)
        internal
        view
        returns (string memory)
    {
        string memory label = vm.toString(uint256(gas) / 1000);
        return string.concat(head, least, " hookGas=", label, "k rungs=", vm.toString(rungs));
    }

    /// Set by a test that is held to less under Amsterdam's rules (`_assertsLess`).
    bool internal costBound;

    /// Whether a hard case is held to less than its capture floor: under Amsterdam's rules
    /// the cost of a stuffed venue's try is more than half of the allowance, and no rule of
    /// the balancer's mends that (`docs/specs/index-balancer-amsterdam.md`). Such a test
    /// asserts only what must still hold there: nothing reverts and nothing is set aside,
    /// the venue's tries not being failures the balancer saw. `always` for the cases that
    /// fail at 6M too; the others are held in full from 6M.
    function _assertsLess(bool always) internal view returns (bool) {
        if (!amsterdam) return false;
        return always || HIGH_GAS < 6_000_000;
    }

    /// Two successive hooked swaps, logged after `head`. Returns what each captured.
    function _row(string memory head) internal returns (uint256[2] memory) {
        Outcome memory one = _measure();
        Outcome memory two = _measure();
        // A test held to less asserts this where the swaps ran: a revert would undo it. Only
        // with no minimum profit: with one, a size that loses under it is a loss the
        // balancer sees, and setting the candidate aside for it is the rule.
        (, uint128 minimum) = settings.limitsOf(address(pool));
        if (costBound) {
            if (minimum == 0) assertEq(one.aside + two.aside, 0, "nothing is set aside");
        }
        string memory profits = string.concat(
            " swap1=", vm.toString(one.profit), " swap2=", vm.toString(two.profit)
        );
        string memory rest = string.concat(
            " aside=",
            vm.toString(one.aside + two.aside == 0 ? 0 : 1),
            " gas1=",
            vm.toString(one.gas),
            " gas2=",
            vm.toString(two.gas)
        );
        console2.log(string.concat(head, profits, rest));
        return [one.profit, two.profit];
    }

    /// The plan as the balancer makes it, then the sizer on its cycle at the planner's
    /// stipend, from cold, and without a limit.
    function _look(string memory head) internal {
        (Cycle memory cycle, uint256 found, uint256 first, bool short) =
            balancer.planned(address(pool), a, b);
        string memory plan = string.concat(
            " found=",
            vm.toString(found),
            " first=",
            vm.toString(first),
            " short=",
            vm.toString(short ? 1 : 0)
        );
        _cool();
        string memory capped = _walk(cycle, WALK_GAS, "");
        string memory unlimited = _walk(cycle, 0, "Unlimited");
        console2.log(string.concat(head, plan, capped, unlimited, _whole(cycle), _least(cycle)));
    }

    function _walk(Cycle memory cycle, uint256 limit, string memory tag)
        internal
        view
        returns (string memory)
    {
        uint256 stipend = limit == 0 ? gasleft() - 100_000 : limit;
        try balancer.sizer().size{ gas: stipend }(cycle) returns (
            uint256 amount, uint256 predicted, bool short
        ) {
            string memory sizes = string.concat(
                " walkAmount", tag, "=", vm.toString(amount), " walkPredicted", tag, "="
            );
            return string.concat(
                sizes,
                vm.toString(predicted),
                " walkShort",
                tag,
                "=",
                vm.toString(short ? 1 : 0)
            );
        } catch {
            return string.concat(" walk", tag, "=reverted");
        }
    }

    function _whole(Cycle memory cycle) internal view returns (string memory) {
        try balancer.whole(cycle) returns (uint256 amount) {
            return string.concat(" whole=", vm.toString(amount));
        } catch {
            return " whole=unavailable";
        }
    }

    /// The pool's minimum profit in `take`, as `_enough` compares a prediction with it.
    function _least(Cycle memory cycle) internal view returns (string memory) {
        (, uint128 least) = settings.limitsOf(address(pool));
        if (cycle.worth == 0) return " minimumProfitInTake=unavailable";
        // Rounded up: about the least prediction `_enough` lets through.
        uint256 inTake = FixedPointMathLib.fullMulDivUp(
            FixedPointMathLib.fullMulDivUp(least, Q96, cycle.worth), Q96, cycle.worth
        );
        return string.concat(" minimumProfitInTake=", vm.toString(inTake));
    }

    /// A prediction in units, as `_enough` counts it.
    function _worth(Cycle memory cycle, uint256 predicted) internal pure returns (uint256) {
        return FixedPointMathLib.fullMulDiv(
            FixedPointMathLib.fullMulDiv(predicted, cycle.worth, Q96), cycle.worth, Q96
        );
    }
}

/// @dev The sweeps, held to the bar when `EXPECT_STUFFED_FIXED` is set.
contract IndexBalancerStuffedTest is StuffedWorld {
    // ------------------------------------------------------------------ A: rung sweeps

    function testSweepStuffedNoMinimumLowGas() public {
        costBound = _assertsLess(true);
        _sweep(LOW_GAS, 0, STUFFED_DEPTH, _counts(), "STUFF min=0", "", 90, 0);
    }

    function testSweepStuffedNoMinimumHighGas() public {
        costBound = _assertsLess(false);
        _sweep(HIGH_GAS, 0, STUFFED_DEPTH, _counts(), "STUFF min=0", "STUFF-PLAN min=0", 90, 0);
    }

    function testSweepStuffedMinimumLowGas() public {
        costBound = _assertsLess(true);
        _sweep(LOW_GAS, LEAST, STUFFED_DEPTH, _counts(), "STUFF min=1", "", 90, 0);
    }

    function testSweepStuffedMinimumHighGas() public {
        costBound = _assertsLess(true);
        _sweep(
            HIGH_GAS, LEAST, STUFFED_DEPTH, _counts(), "STUFF min=1", "STUFF-PLAN min=1", 90, 0
        );
    }

    // ------------------------------------------------------------------ B: venue depth

    /// Forty rungs on venues of five depths. At 1e20 the unstuffed world's whole capture is
    /// under 0.06, so its minimum is a third of that, 0.02, which its capped walk is still
    /// under.
    function testSweepStuffedDepths() public {
        costBound = _assertsLess(false);
        uint128[5] memory depths = [uint128(1e20), 3e20, 1e21, 3e21, 1e22];
        uint256[] memory counts = new uint256[](2);
        counts[1] = 40;
        for (uint256 index; index < depths.length; index++) {
            uint256 least = depths[index] < STUFFED_DEPTH ? LEAST / 3 : LEAST;
            string memory depth = string.concat(
                " liquidity=", vm.toString(uint256(depths[index])), " min=", vm.toString(least)
            );
            _sweep(
                HIGH_GAS,
                least,
                depths[index],
                counts,
                string.concat("STUFF name=depth", depth),
                string.concat("STUFF-PLAN name=depth", depth),
                0,
                DEPTH_FIRST
            );
        }
    }

    // ------------------------------------------------------------------ C: honest cut short

    /// No attacker: A's venue has real one-spacing positions below its price, more than the
    /// walk has steps, so the walk is cut short honestly. `minimumProfit` at zero, just above
    /// the capped walk's prediction, and ten times that.
    function testHonestCutShort() public {
        costBound = _assertsLess(true);
        uint32[2] memory gases = [LOW_GAS, HIGH_GAS];
        uint256 snapshot = vm.snapshotState();
        _honestWorld(HIGH_GAS, 0);
        (Cycle memory cycle,,,) = balancer.planned(address(pool), a, b);
        (, uint256 unlimited, bool cut) = balancer.sizer().size(cycle);
        // At the planner's stipend the walk stops earlier still, for gas.
        assertTrue(cut, "cut short even with no gas limit, at the step cap");
        assertGt(unlimited, 0, "the walk predicts");
        _cool();
        (, uint256 predicted,) = balancer.sizer().size{ gas: WALK_GAS }(cycle);
        uint256 worth = _worth(cycle, predicted);
        vm.revertToState(snapshot);
        uint256[3] memory leasts = [uint256(0), worth + 1, 10 * worth];
        string[3] memory names = ["0", "justAbove", "wellAbove"];
        console2.log(string.concat("STUFF-HONEST cappedPredictedInUnits=", vm.toString(worth)));
        for (uint256 least; least < leasts.length; least++) {
            for (uint256 gas; gas < gases.length; gas++) {
                snapshot = vm.snapshotState();
                _honestWorld(gases[gas], leasts[least]);
                uint256[2] memory got =
                    _row(_head("STUFF name=honest min=", names[least], gases[gas], 12));
                vm.revertToState(snapshot);
                // Ten times the capped prediction is more than any size pays: nothing to hold.
                if (least != 2) _assertHonest(got);
            }
            snapshot = vm.snapshotState();
            _honestWorld(HIGH_GAS, leasts[least]);
            _look(string.concat("STUFF-PLAN name=honest min=", names[least], " rungs=12"));
            vm.revertToState(snapshot);
        }
    }

    // ------------------------------------------------------------------ D: thin ladders

    /// The paying dust ladder of THIN case 3 beside A's honest venue, then alone.
    function testThinLadders() public {
        uint32[2] memory gases = [LOW_GAS, HIGH_GAS];
        string[2] memory names = ["thin-beside", "thin-alone"];
        for (uint256 kind; kind < 2; kind++) {
            for (uint256 gas; gas < gases.length; gas++) {
                uint256 snapshot = vm.snapshotState();
                _thinWorld(gases[gas], kind == 0);
                string memory head = string.concat("STUFF name=", names[kind], " min=");
                _row(_head(head, "1", gases[gas], PAYING_RUNGS));
                vm.revertToState(snapshot);
            }
            uint256 again = vm.snapshotState();
            _thinWorld(HIGH_GAS, kind == 0);
            _look(string.concat("STUFF-PLAN name=", names[kind], " min=1 rungs=40"));
            vm.revertToState(again);
        }
    }

    // ------------------------------------------------------------------ the traced first try

    /// The traced case of Phase 0, at the 5.2M it was traced at whatever the allowance of
    /// the suite: a first swap over a deep venue with 5 dust rungs. Under Amsterdam's rules
    /// the first try is given 2.31M and runs out of gas in `donate`, its frames above handed
    /// their state gas back, so it reads cheap; two of the five tries are silent and two are
    /// certain. Nothing is set aside. Under today's rules it captures.
    function testFiveRungsFirstTryRunsOutAndSetsNothingAside() public {
        _stuffedWorld(5_200_000, 0, STUFFED_DEPTH, 5);
        Outcome memory out = _measure();
        assertEq(out.aside, 0, "nothing set aside");
        if (!amsterdam) assertGt(out.profit, 0, "captured");
    }

    // ------------------------------------------------------------------ one row alone

    /// One row of the high-gas minimum sweep, built in a fresh test: run it alone with
    /// `-vvvv` to see why each try fails, and compare it with the sweep's row.
    function testStuffedRowAlone() public {
        _stuffedWorld(HIGH_GAS, LEAST, STUFFED_DEPTH, ALONE_RUNGS);
        _row(_head("STUFF-ALONE min=", "1", HIGH_GAS, ALONE_RUNGS));
    }

    // ------------------------------------------------------------------ worlds

    function _counts() internal pure returns (uint256[] memory counts) {
        uint8[15] memory list = [0, 5, 8, 10, 15, 20, 25, 30, 35, 40, 45, 50, 60, 80, 100];
        counts = new uint256[](list.length);
        for (uint256 index; index < list.length; index++) {
            counts[index] = list[index];
        }
    }

    function _assertHonest(uint256[2] memory got) internal view {
        if (!EXPECT_STUFFED_FIXED) return;
        if (costBound) return;
        assertGe(got[0] + got[1], HONEST_TODAY, "two swaps under today's one");
        assertGe(got[0], HONEST_TODAY * 65 / 100, "first swap under 65% of today's");
    }

    /// One row per rung count, `counts[0]` the unstuffed world every other is held to, and
    /// a plan line per count when `planHead` is not empty. Two swaps must capture `both`%
    /// of the unstuffed world, and the first `first`%.
    function _sweep(
        uint32 gas,
        uint256 least,
        uint128 depth,
        uint256[] memory counts,
        string memory head,
        string memory planHead,
        uint256 both,
        uint256 first
    ) internal {
        assertEq(counts[0], 0, "the unstuffed world first");
        uint256 base;
        for (uint256 index; index < counts.length; index++) {
            uint256 snapshot = vm.snapshotState();
            _stuffedWorld(gas, least, depth, counts[index]);
            uint256[2] memory got = _row(_head(head, "", gas, counts[index]));
            uint256 captured = got[0] + got[1];
            vm.revertToState(snapshot);
            if (bytes(planHead).length != 0) {
                snapshot = vm.snapshotState();
                _stuffedWorld(gas, least, depth, counts[index]);
                _look(string.concat(planHead, " rungs=", vm.toString(counts[index])));
                vm.revertToState(snapshot);
            }
            if (costBound) continue;
            if (index == 0) base = captured;
            assertGt(base, 0, "the unstuffed world captures");
            if (!EXPECT_STUFFED_FIXED) continue;
            assertGt(captured, 0, "nothing captured over two swaps");
            assertGe(captured, base * both / 100, "two swaps under the floor");
            assertGe(got[0], base * first / 100, "the first swap under the floor");
        }
    }
}
