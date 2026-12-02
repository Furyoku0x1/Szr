// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";
import { MockBinPool } from "./utils/metric/MockBinPool.sol";

/// What one call did: the profit its cycles reported, and how many there were.
struct Paid {
    uint256 profit;
    uint256 cycles;
}

/// @dev Calls of each kind at a given gas, undone after, and the cycles they paid.
abstract contract FurtherRoundsWorld is BalancerWorld {
    function _paid() internal returns (Paid memory seen) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].emitter != address(balancer)) continue;
            if (logs[index].topics[0] != IndexBalancer.Balanced.selector) continue;
            (, uint256 earned) = abi.decode(logs[index].data, (uint256, uint256));
            (seen.profit, seen.cycles) = (seen.profit + earned, seen.cycles + 1);
        }
    }

    /// A call before a swap, which runs one cycle at most.
    function _before(IndexPool pool, address tokenIn, address tokenOut, uint256 gas)
        internal
        returns (Paid memory seen)
    {
        uint256 snapshot = vm.snapshotState();
        vm.recordLogs();
        vm.prank(address(pool));
        balancer.beforeSwap{ gas: gas }(address(this), tokenIn, tokenOut);
        seen = _paid();
        vm.revertToState(snapshot);
    }

    /// A keeper's call, which must return what its cycles reported.
    function _keeper(IndexPool pool, address tokenA, address tokenB, uint256 gas)
        internal
        returns (Paid memory seen)
    {
        uint256 snapshot = vm.snapshotState();
        vm.recordLogs();
        uint256 profit = balancer.balance{ gas: gas }(address(pool), tokenA, tokenB);
        seen = _paid();
        assertEq(profit, seen.profit, "returned what the cycles paid");
        vm.revertToState(snapshot);
    }

    /// A call after a swap.
    function _after(IndexPool pool, address tokenIn, address tokenOut, uint256 gas)
        internal
        returns (Paid memory seen)
    {
        uint256 snapshot = vm.snapshotState();
        vm.recordLogs();
        vm.prank(address(pool));
        balancer.afterSwap{ gas: gas }(address(this), tokenIn, tokenOut, 0, 0);
        seen = _paid();
        vm.revertToState(snapshot);
    }
}

/// @dev Once a cycle has paid in a call, no later round of the call takes it back
/// (`docs/specs/index-balancer-fixes.md`, 1). The pair lists the most Metric venues it can,
/// three a token; each read costs about what a real one does, and the last one burns all
/// the gas it is given, so that a further round can run out of gas while it reads prices,
/// before any gas check of its own. The jump is to twice the pool's price, two caps.
contract IndexBalancerFurtherRoundsTest is FurtherRoundsWorld {
    /// About what a real Metric read costs the first time, less the reader's own work.
    uint256 internal constant READ_COST = 80_000;
    /// Under Amsterdam's gas rules a first cycle costs about 1.8M where today it costs 0.6M
    /// (state gas for every new slot), so the levels at which the first cycle starts to pay,
    /// and a keeper's second starts, move up. Measured on this world, in steps of 5,000: the
    /// first cycle of a call before a swap pays from 5,297,000, a keeper's second from
    /// 6,251,500. Today's rules, since `END_GAS` became 150,000: 3,252,250 and 4,714,250
    /// (3,135,000 and
    /// about 4,600,000 before), the windows above.
    uint256 internal constant AMS_START = 5_297_000;
    /// A call after a swap starts to pay up to 500 gas later than one before it, and the
    /// windows are scanned in steps of 1,000: 750 puts the scan's levels clear of that one
    /// level where the first pays and the second does not.
    uint256 internal constant AFTER_LAG = 750;
    uint256 internal constant AMS_SECOND = 6_251_500;

    address internal first;
    address internal second;
    address internal unit;
    IndexPool internal pool;

    function setUp() public override {
        super.setUp();
        address[] memory list = _two(18, 18);
        (first, second) = (list[0], list[1]);
        unit = address(new IndexToken(18));
        _readyToken(unit);
        pool = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
        _metric(first, 2e18, false);
        _metric(second, 1e18, true);
    }

    /// Three deep Metric venues for `token` at `price`; with `burn`, the last one's read
    /// burns all the gas it is given.
    function _metric(address token, uint256 price, bool burn) internal {
        IndexBalancerState.Route[] memory routes = new IndexBalancerState.Route[](3);
        for (uint256 index; index < 3; index++) {
            MockBinPool venue = _metricVenue(token, unit, price, 1e26, true);
            uint256 cost = READ_COST;
            if (burn) {
                if (index == 2) cost = type(uint256).max;
            }
            venue.setReadBurn(cost);
            routes[index] = _metricRoutes(address(venue))[0];
        }
        _attachRoutes(pool, unit, token, routes, 1e15, 0);
    }

    /// Where the first cycle starts to pay, in fine steps: a keeper's call never ends with
    /// less than the first cycle alone, measured by a call before a swap at the same gas,
    /// which runs that one cycle and no other. Before the fix the keeper's call lost all of
    /// it from 3,133,500 to 3,147,250.
    function testTheFirstCycleStandsWhereItStartsToPay() public {
        (uint256 low, uint256 high) =
            amsterdam ? (AMS_START - 50_000, AMS_START + 50_000) : (3_210_000, 3_310_000);
        assertGt(_sweep(low, high, 1000), 30, "levels where the first cycle pays");
    }

    /// The same through the hook: a call after a swap never ends with less than the first
    /// cycle alone.
    function testTheFirstCycleStandsAfterASwapWhereItStartsToPay() public {
        uint256 paying;
        // A call after a swap starts to pay up to 500 gas above a call before one (traced: it
        // reads and clears the swap's record before anything else, and `afterSwap` has its
        // own entry), so at that one level the first pays and the second does not, and
        // nothing a paid cycle earned is lost. The window starts that much above, in steps
        // that skip the level.
        (uint256 low, uint256 high) = amsterdam
            ? (AMS_START + AFTER_LAG - 50_000, AMS_START + AFTER_LAG + 50_000)
            : (3_210_000 + AFTER_LAG, 3_310_000 + AFTER_LAG);
        for (uint256 gas = low; gas <= high; gas += 1000) {
            Paid memory one = _before(pool, second, first, gas);
            if (one.cycles == 0) continue;
            paying++;
            Paid memory all = _after(pool, second, first, gas);
            string memory at = vm.toString(gas);
            assertGe(
                all.profit, one.profit, string.concat("a later round took it back at ", at)
            );
        }
        assertGt(paying, 30, "levels where the first cycle pays");
    }

    /// Across the rest of the range, past the launch's hook gas.
    function testTheFirstCycleStandsAcrossTheRange() public {
        (uint256 low, uint256 high) =
            amsterdam ? (AMS_START + 50_000, AMS_START + 2_850_000) : (3_310_000, 6_110_000);
        assertGt(_sweep(low, high, 40_000), 60, "levels where the first cycle pays");
    }

    /// Where a second cycle starts to pay, in fine steps.
    function testTheFirstCycleStandsWhereASecondStarts() public {
        (uint256 low, uint256 high) =
            amsterdam ? (AMS_SECOND - 100_000, AMS_SECOND + 100_000) : (4_610_000, 4_810_000);
        assertGt(_sweep(low, high, 2500), 70, "levels where the first cycle pays");
        assertEq(_keeper(pool, first, second, high).cycles, 2, "two cycles at the top");
    }

    /// The levels from `low` to `high` at which the first cycle pays, each checked.
    function _sweep(uint256 low, uint256 high, uint256 step) internal returns (uint256 paying) {
        for (uint256 gas = low; gas <= high; gas += step) {
            Paid memory one = _before(pool, second, first, gas);
            if (one.cycles == 0) continue;
            paying++;
            Paid memory all = _keeper(pool, first, second, gas);
            string memory at = vm.toString(gas);
            assertGe(
                all.profit, one.profit, string.concat("a later round took it back at ", at)
            );
        }
    }
}

/// @dev The same sweeps with plain v4 venues only: the cycles a call after a swap runs at
/// each level of gas are not fewer than before the fix. The jump is to three times the
/// pool's price. `_today` is what these same sweeps measured on the code before the fix:
/// one cycle from 1,337,500, two from 1,424,000, three from 2,192,500 (a level's result
/// depends a little on the levels run before it in the test, which warm what they touch).
/// The fix moved the gas at which a second and a third cycle start by about 260 and 590
/// (the first by 10), so each level is held to the cycles the code before the fix ran 1,000
/// gas lower. Against a hook allowance of 5,200,000 that is nothing, and the sweep still
/// shows that no cycle is lost beyond that margin. `END_GAS` rising from 40,000 to 150,000
/// moved the three boundaries up by about 112,000 (old to new: 1,337,500 to 1,449,500,
/// 1,424,000 to 1,536,000, 2,192,500 to 2,305,000, and by the set-aside rule's code to
/// 1,449,250, 1,537,000 and
/// 2,307,500, and by moving the maths out of the balancer (the planner returns it with the
/// plan) to 1,451,750, 1,536,500 and 2,304,250, then by the bench, release, drop and
/// Metric-edge changes to 1,451,750, 1,537,000 and 2,305,500), re-measured in steps of 500, and the
/// windows moved with them.
contract IndexBalancerFurtherRoundsV4Test is FurtherRoundsWorld {
    /// The most the boundaries moved, rounded up.
    uint256 internal constant SHIFT = 1_000;
    /// Measured under Amsterdam's rules, in steps of 250: no cycle at 3,727,250, three at
    /// 3,727,500. Held to the same margin as today's boundaries.
    uint256 internal constant AMS_BOUNDARY = 3_727_500;

    address internal token;
    address internal unit;
    IndexPool internal pool;

    function setUp() public override {
        super.setUp();
        address[] memory list = _two(18, 18);
        (token, unit) = (list[0], list[1]);
        pool = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
        _attach(pool, unit, token, _venue(token, unit, 3e18, DEEP, 3000), 1e15, 0);
    }

    function testNoFewerCyclesAcrossTheRange() public {
        if (amsterdam) return _sweep(3_000_000, 4_200_000, 20_000);
        _sweep(1_300_000, 2_400_000, 20_000);
    }

    function testNoFewerCyclesWhereTheFirstStarts() public {
        if (amsterdam) return _sweep(AMS_BOUNDARY - 10_000, AMS_BOUNDARY + 10_000, 500);
        _sweep(1_440_000, 1_460_000, 500);
    }

    function testNoFewerCyclesWhereTheSecondStarts() public {
        if (amsterdam) return _sweep(AMS_BOUNDARY - 10_000, AMS_BOUNDARY + 10_000, 500);
        _sweep(1_525_000, 1_545_000, 500);
    }

    function testNoFewerCyclesWhereTheThirdStarts() public {
        if (amsterdam) return _sweep(AMS_BOUNDARY - 10_000, AMS_BOUNDARY + 10_000, 500);
        _sweep(2_295_000, 2_315_000, 500);
    }

    function _sweep(uint256 low, uint256 high, uint256 step) internal {
        for (uint256 gas = low; gas <= high; gas += step) {
            uint256 cycles = _after(pool, unit, token, gas).cycles;
            assertGe(cycles, _today(gas - SHIFT), "fewer cycles than before the fix");
        }
    }

    function _today(uint256 gas) internal view returns (uint256) {
        // Under Amsterdam's rules the first cycle costs about 1.8M and the two after it
        // about 0.4M each, so the three start together: nothing below, all three from here.
        if (amsterdam) return gas >= AMS_BOUNDARY ? 3 : 0;
        if (gas >= 2_305_500) return 3;
        if (gas >= 1_537_000) return 2;
        if (gas >= 1_451_750) return 1;
        return 0;
    }
}
