// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";
import { MockBinPool } from "./utils/metric/MockBinPool.sol";

/// @dev Properties of the balancer that hold at every hook gas, swept across the range under
/// whichever rule set the suite runs in, beside the tests that pin a gas level
/// (`docs/specs/index-balancer-amsterdam.md`, E2): more gas never captures less; a paid
/// cycle is never taken back by a later round; a healthy candidate is never set aside; a
/// hooked swap through the pool either goes through or reverts `InsufficientGas`, and one that
/// goes through at some gas goes through at every gas above it. Coarse steps first; every
/// level where the capture changes is then found to 250 gas by bisection, and the levels
/// round it are checked, so the boundaries are found at run time, not written here.
abstract contract SweepProperties is BalancerWorld {
    uint256 internal constant LOW = 300_000;
    uint256 internal constant HIGH = 8_000_000;
    uint256 internal constant COARSE = 200_000;
    uint256 internal constant FINE = 250;
    /// How far apart a keeper's and a hook's first cycles may start.
    uint256 internal constant LAG = 2000;

    IndexPool internal pool;
    /// The pair the hook is called on: `take` taken, `pay` paid, as for a swap that buys
    /// `take`.
    address internal take;
    address internal pay;

    /// Builds the world: `pool`, `take`, `pay`, with a gap to capture.
    function _build() internal virtual;

    function setUp() public virtual override {
        super.setUp();
        _build();
    }

    struct Outcome {
        uint256 profit;
        uint256 cycles;
        uint256 asides;
    }

    function _read() internal returns (Outcome memory seen) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].emitter != address(balancer)) continue;
            bytes32 topic = logs[index].topics[0];
            if (topic == IndexBalancer.SetAside.selector) seen.asides++;
            if (topic != IndexBalancer.Balanced.selector) continue;
            (, uint256 earned) = abi.decode(logs[index].data, (uint256, uint256));
            (seen.profit, seen.cycles) = (seen.profit + earned, seen.cycles + 1);
        }
    }

    /// A call after a swap at `gas`, undone.
    function _after(uint256 gas) internal returns (Outcome memory seen) {
        uint256 snapshot = vm.snapshotState();
        vm.recordLogs();
        vm.prank(address(pool));
        balancer.afterSwap{ gas: gas }(address(this), pay, take, 0, 0);
        seen = _read();
        vm.revertToState(snapshot);
    }

    /// A call before a swap at `gas`, undone.
    function _before(uint256 gas) internal returns (Outcome memory seen) {
        uint256 snapshot = vm.snapshotState();
        vm.recordLogs();
        vm.prank(address(pool));
        balancer.beforeSwap{ gas: gas }(address(this), pay, take);
        seen = _read();
        vm.revertToState(snapshot);
    }

    /// A keeper's call at `gas`, undone: it must return what its cycles reported.
    function _keeper(uint256 gas) internal returns (Outcome memory seen) {
        uint256 snapshot = vm.snapshotState();
        vm.recordLogs();
        uint256 profit = balancer.balance{ gas: gas }(address(pool), take, pay);
        seen = _read();
        assertEq(profit, seen.profit, "the keeper returned what its cycles paid");
        vm.revertToState(snapshot);
    }

    /// The properties at one level, given the capture at the level below it.
    function _check(uint256 gas, uint256 below) internal returns (uint256 profit) {
        Outcome memory after_ = _after(gas);
        Outcome memory before_ = _before(gas);
        Outcome memory keeper = _keeper(gas);
        string memory at = vm.toString(gas);
        assertGe(after_.profit, below, string.concat("more gas captured less at ", at));
        assertEq(
            after_.asides + before_.asides,
            0,
            string.concat("a healthy candidate set aside at ", at)
        );
        // A paid cycle is never taken back by a later round of the same call: a keeper's call
        // at `gas` pays at least what a call before a swap paid with `LAG` less, which runs
        // that first cycle and no other. The calls start their first cycle a few hundred gas
        // apart, so the same level is not compared; the bug this guards against (a later
        // round's planning running out of gas) took the whole capture over thousands of gas.
        uint256 less = gas > LOW + LAG ? gas - LAG : LOW;
        assertGe(
            keeper.profit,
            _before(less).profit,
            string.concat("a later round took it back at ", at)
        );
        return after_.profit;
    }

    /// Where the capture first reaches `profit` or more between `low` and `high`, to `FINE`,
    /// by bisection: the capture is not below `low`'s and is at `high`'s.
    function _boundary(uint256 low, uint256 high, uint256 target) internal returns (uint256) {
        while (high - low > FINE) {
            uint256 middle = (low + high) / 2;
            if (_after(middle).profit >= target) high = middle;
            else low = middle;
        }
        return high;
    }

    function testMoreGasNeverCapturesLessAndNothingHealthyIsSetAside() public {
        uint256 previous;
        uint256 lastGas = LOW;
        uint256 steps;
        for (uint256 gas = LOW; gas <= HIGH; gas += COARSE) {
            uint256 profit = _check(gas, previous);
            if (profit > previous) {
                // A boundary lies in (lastGas, gas]: found, then the levels round it.
                uint256 edge = _boundary(lastGas, gas, profit);
                uint256 floorGas = edge > 4 * FINE ? edge - 4 * FINE : LOW;
                uint256 held;
                for (uint256 near = floorGas; near <= edge + 4 * FINE; near += FINE) {
                    held = _check(near, held);
                }
                steps++;
            }
            previous = profit;
            lastGas = gas;
        }
        assertGt(previous, 0, "the gap is captured at the top of the range");
        assertGt(steps, 0, "the capture has a boundary in the range");
    }

    /// A swap through the pool at `gas`, undone: 0 if it went through, else the first four
    /// bytes of what it reverted with (all ones for no data).
    function _swapAt(uint256 gas) internal returns (bytes4 result) {
        uint256 snapshot = vm.snapshotState();
        try pool.swap{ gas: gas }(pay, take, 1e18, true, 0, address(this), FAR) {
            result = bytes4(0);
        } catch (bytes memory reason) {
            // No data at all would be an out-of-gas in the swap itself: the pool's entry
            // check (`SWAP_GAS`) covers the swap under both rule sets, so none is allowed.
            result = reason.length < 4 ? bytes4(0xffffffff) : bytes4(reason);
        }
        vm.revertToState(snapshot);
    }

    /// A swap through the pool, given `gas`, either goes through or reverts
    /// `InsufficientGas` (never with no data); and once it goes through, so does it at every
    /// gas above. The coarse pass finds where it first goes through; the boundary is then
    /// bisected to `FINE` and the levels round it checked.
    function testAHookedSwapGoesThroughOrRevertsInsufficientGas() public {
        IndexToken(pay).approve(address(pool), type(uint256).max);
        bool through;
        uint256 lastRefused = LOW;
        uint256 firstThrough;
        for (uint256 gas = LOW; gas <= 4 * HIGH; gas += 4 * COARSE) {
            bytes4 result = _swapAt(gas);
            if (result == bytes4(0)) {
                if (!through) firstThrough = gas;
                through = true;
                continue;
            }
            assertEq(
                result,
                IndexPool.InsufficientGas.selector,
                "a hooked swap reverted for another reason"
            );
            assertFalse(through, "more gas made a swap that had gone through fail");
            lastRefused = gas;
        }
        assertTrue(through, "the swap goes through with plenty of gas");
        uint256 low = lastRefused;
        uint256 high = firstThrough;
        while (high - low > FINE) {
            uint256 middle = (low + high) / 2;
            if (_swapAt(middle) == bytes4(0)) high = middle;
            else low = middle;
        }
        for (uint256 near = high - 4 * FINE; near <= high + 4 * FINE; near += FINE) {
            bytes4 result = _swapAt(near);
            if (near < high) {
                assertEq(result, IndexPool.InsufficientGas.selector, "below the boundary");
            }
            if (near >= high) assertEq(result, bytes4(0), "from the boundary up");
        }
    }
}

/// @dev One v4 venue, the token three times dearer there than in the pool.
contract IndexBalancerSweepsV4Test is SweepProperties {
    function _build() internal override {
        address[] memory list = _two(18, 18);
        (take, pay) = (list[0], list[1]);
        pool = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
        _attach(pool, pay, take, _venue(take, pay, 3e18, DEEP, 3000), 1e15, 0);
    }
}

/// @dev One healthy Metric venue.
contract IndexBalancerSweepsMetricTest is SweepProperties {
    function _build() internal override {
        address[] memory list = _two(18, 18);
        (take, pay) = (list[0], list[1]);
        pool = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
        MockBinPool venue = _metricVenue(take, pay, 1.3e18, 2000e18, true);
        _attachRoutes(pool, pay, take, _metricRoutes(address(venue)), 1e15, 0);
    }
}

/// @dev The launch setup: a v4 and a Metric venue per token, the unit outside the pool.
contract IndexBalancerSweepsLaunchTest is SweepProperties {
    function _build() internal override {
        address unit = address(new IndexToken(18));
        _readyToken(unit);
        address[] memory list = _two(18, 18);
        (take, pay) = (list[0], list[1]);
        pool = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
        for (uint256 index; index < 2; index++) {
            uint256 price = index == 0 ? 1.3e18 : 1e18;
            MockBinPool metric = _metricVenue(list[index], unit, price, 2000e18, true);
            IndexBalancerState.Route[] memory routes = new IndexBalancerState.Route[](2);
            routes[0] = IndexBalancerState.Route(
                false, _venue(list[index], unit, price, DEEP, 3000), address(0)
            );
            routes[1].metric = true;
            routes[1].pool = address(metric);
            _attachRoutes(pool, unit, list[index], routes, 1e15, 0);
        }
    }
}
