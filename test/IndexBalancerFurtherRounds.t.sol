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
        assertGt(_sweep(3_100_000, 3_200_000, 1000), 30, "levels where the first cycle pays");
    }

    /// The same through the hook: a call after a swap never ends with less than the first
    /// cycle alone.
    function testTheFirstCycleStandsAfterASwapWhereItStartsToPay() public {
        uint256 paying;
        for (uint256 gas = 3_100_000; gas <= 3_200_000; gas += 1000) {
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
        assertGt(_sweep(3_200_000, 6_000_000, 40_000), 60, "levels where the first cycle pays");
    }

    /// Where a second cycle starts to pay, in fine steps.
    function testTheFirstCycleStandsWhereASecondStarts() public {
        assertGt(_sweep(4_500_000, 4_700_000, 2500), 70, "levels where the first cycle pays");
        assertEq(_keeper(pool, first, second, 4_700_000).cycles, 2, "two cycles at the top");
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
/// shows that no cycle is lost beyond that margin.
contract IndexBalancerFurtherRoundsV4Test is FurtherRoundsWorld {
    /// The most the boundaries moved, rounded up.
    uint256 internal constant SHIFT = 1_000;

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
        _sweep(1_300_000, 2_400_000, 20_000);
    }

    function testNoFewerCyclesWhereTheFirstStarts() public {
        _sweep(1_330_000, 1_350_000, 500);
    }

    function testNoFewerCyclesWhereTheSecondStarts() public {
        _sweep(1_415_000, 1_435_000, 500);
    }

    function testNoFewerCyclesWhereTheThirdStarts() public {
        _sweep(2_185_000, 2_200_000, 500);
    }

    function _sweep(uint256 low, uint256 high, uint256 step) internal {
        for (uint256 gas = low; gas <= high; gas += step) {
            uint256 cycles = _after(pool, unit, token, gas).cycles;
            assertGe(cycles, _today(gas - SHIFT), "fewer cycles than before the fix");
        }
    }

    function _today(uint256 gas) internal pure returns (uint256) {
        if (gas >= 2_192_500) return 3;
        if (gas >= 1_424_000) return 2;
        if (gas >= 1_337_500) return 1;
        return 0;
    }
}
