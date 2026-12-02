// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { console } from "forge-std/console.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { Cycle } from "../src/index/IndexSizer.sol";
import { IndexMetric } from "../src/index/IndexMetric.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";
import { MockBinPool } from "./utils/metric/MockBinPool.sol";

/// What a call's events showed: its cycles, each matched by a donation, and the set-asides.
struct Cycles {
    uint256 count;
    uint256 profit;
    uint256 asides;
    address take;
    bool oneWay;
}

/// @dev A second cycle when the first was capped (`docs/specs/index-balancer-lean.md`, 3):
/// a cycle moves at most a quarter of a balance, so after a jump larger than that the call
/// plans and tries again, the same way round, up to `MAX_CYCLES` cycles, while gas lasts.
/// And after a cycle has paid, a later failure in the call sets nothing aside (4).
contract IndexBalancerCyclesTest is BalancerWorld {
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
    function _world(IndexPool target, uint256 price) internal {
        _attach(target, unit, token, _venue(token, unit, price, DEEP, 3000), 1e15, 0);
    }

    /// A jump to twice the price: more than one cycle may close. Two or three cycles in one
    /// call, each donating, all the same way round. The pool lets no more than 30% of a
    /// token out in one window, so the cycles after the first take what is left of that, and
    /// the gap is not closed in one call.
    function testAJumpPastTheCapTakesMoreCycles() public {
        _world(pool, 2e18);
        vm.recordLogs();
        uint256 profit = balancer.balance(address(pool), token, unit);
        Cycles memory seen = _read();
        console.log("cycles, profit", seen.count, profit);
        assertGe(seen.count, 2, "more than one cycle");
        assertLe(seen.count, balancer.MAX_CYCLES(), "no more than the most");
        assertEq(seen.profit, profit, "the profit is every cycle's");
        assertTrue(seen.oneWay, "one way round");
        assertEq(seen.take, token, "the token taken");
        _assertClean(pool);
    }

    /// A call before a swap runs one cycle only, plans once, however wide the jump: further
    /// cycles there would use up the window's outflow the swap itself may need.
    function testABeforeCallRunsOneCycle() public {
        uint256[2] memory prices = [uint256(2e18), 6e18];
        for (uint256 index; index < prices.length; index++) {
            uint256 snapshot = vm.snapshotState();
            _world(pool, prices[index]);
            vm.recordLogs();
            vm.startStateDiffRecording();
            vm.prank(address(pool));
            balancer.beforeSwap(address(this), unit, token);
            assertEq(_plans(vm.stopAndReturnStateDiff()), 1, "one plan before a swap");
            assertEq(_read().count, 1, "one cycle before a swap");
            vm.revertToState(snapshot);
        }
    }

    /// The same jump through a hooked swap: one cycle before it, the rest after it.
    function testAJumpPastTheCapTakesMoreCyclesAfterASwap() public {
        _world(pool, 2e18);
        vm.recordLogs();
        _swap(pool, unit, token, 1e18, true);
        (uint256 before, uint256 later) = _aroundTheSwap(vm.getRecordedLogs());
        assertEq(before, 1, "one cycle before the swap");
        assertGe(later, 1, "the rest after it");
        _assertClean(pool);
    }

    /// The reviewer's world: after a jump past the cap, a user's buy of 1% to 10% of the
    /// cheap token's balance goes through, as it did with one cycle a call, and the call
    /// after it plans again. Logged per case, then asserted, so a build that fails shows
    /// every case.
    function testSameWayBuysAfterACappedGapGoThrough() public {
        uint256[2] memory prices = [uint256(2e18), 3e18];
        uint256[4] memory shares = [uint256(1), 3, 5, 10];
        uint256 failed;
        for (uint256 price; price < prices.length; price++) {
            for (uint256 share; share < shares.length; share++) {
                failed += _buy(prices[price], shares[share]);
            }
        }
        assertEq(failed, 0, "a same-way buy was refused");
    }

    /// One buy of `share`% of the cheap token's balance on a fresh world at `price`.
    /// Returns 1 if the swap was refused.
    function _buy(uint256 price, uint256 share) internal returns (uint256 refused) {
        uint256 snapshot = vm.snapshotState();
        _world(pool, price);
        vm.recordLogs();
        vm.startStateDiffRecording();
        try pool.swap(unit, token, 1000e18 * share / 100, false, FAR, address(this), FAR) {
            uint256 plans = _plans(vm.stopAndReturnStateDiff());
            (uint256 before, uint256 later) = _aroundTheSwap(vm.getRecordedLogs());
            console.log("price, buy %, cycles before, cycles after", price / 1e18, share);
            console.log("  ", before, later, plans);
            assertEq(before, 1, "one cycle before the swap");
            assertGe(plans, 2, "planned again after the swap");
        } catch {
            vm.stopAndReturnStateDiff();
            console.log("price, buy %: refused", price / 1e18, share);
            refused = 1;
        }
        vm.revertToState(snapshot);
    }

    /// The balancer's cycles before and after the user's own swap in `logs`.
    function _aroundTheSwap(Vm.Log[] memory logs)
        internal
        view
        returns (uint256 before, uint256 later)
    {
        bool swapped;
        bytes32 user = bytes32(uint256(uint160(address(this))));
        for (uint256 index; index < logs.length; index++) {
            Vm.Log memory entry = logs[index];
            bytes32 topic = entry.topics.length == 0 ? bytes32(0) : entry.topics[0];
            if (topic == IndexPool.Swapped.selector) {
                if (entry.topics[1] == user) swapped = true;
            }
            if (entry.emitter != address(balancer)) continue;
            if (topic != IndexBalancer.Balanced.selector) continue;
            if (swapped) later++;
            if (!swapped) before++;
        }
    }

    /// A sweep, a keeper's call, runs further cycles too.
    function testASweepTakesMoreCycles() public {
        _world(pool, 2e18);
        vm.recordLogs();
        assertEq(balancer.sweep(address(pool)), 1, "the pair balanced");
        assertGe(_read().count, 2, "more than one cycle");
    }

    /// A further cycle that meets a Metric venue read as locked, after the first has paid,
    /// leaves the first standing: the keeper's call returns its profit and nothing is
    /// undone. The lock is mocked from inside the first cycle's own Metric trade.
    function testALockAfterACaptureKeepsIt() public {
        MockBinPool venue = _metricVenue(token, unit, 2e18, 2000e18, true);
        bytes memory locked = abi.encodeWithSelector(IndexMetric.Locked.selector);
        bytes memory read = abi.encodeWithSelector(IndexMetric.read.selector);
        venue.setExtension(
            address(vm),
            abi.encodeWithSignature(
                "mockCallRevert(address,bytes,bytes)", address(balancer.metric()), read, locked
            )
        );
        _attachRoutes(pool, unit, token, _metricRoutes(address(venue)), 1e15, 0);
        vm.expectCall(address(pool), abi.encodeWithSelector(IndexPool.weights.selector), 2);
        vm.recordLogs();
        uint256 profit = balancer.balance(address(pool), token, unit);
        Cycles memory seen = _read();
        assertEq(seen.count, 1, "the first cycle stands");
        assertGt(profit, 0, "its profit is returned");
        assertEq(profit, seen.profit, "and only its");
        _assertClean(pool);
    }

    /// A jump far larger: never more than `MAX_CYCLES` plans and cycles, and the rest of
    /// the gap left. The third cycle is planned and tried, and fails at the pool's outflow
    /// limit.
    function testNeverMoreThanTheMostCycles() public {
        _world(pool, 6e18);
        uint64 most = uint64(balancer.MAX_CYCLES());
        assertEq(most, 3, "three cycles at most");
        vm.expectCall(address(pool), abi.encodeWithSelector(IndexPool.weights.selector), most);
        vm.recordLogs();
        uint256 profit = balancer.balance(address(pool), token, unit);
        Cycles memory seen = _read();
        assertEq(seen.profit, profit, "what the cycles that paid made stands");
        assertGe(seen.count, 2, "more than one cycle");
        assertLe(seen.count, most, "no more than the most");
    }

    /// A gap one cycle closes runs one cycle, and plans once.
    function testAnUncappedCaptureRunsOneCycle() public {
        _world(pool, 1.05e18);
        vm.expectCall(address(pool), abi.encodeWithSelector(IndexPool.weights.selector), 1);
        vm.recordLogs();
        assertGt(balancer.balance(address(pool), token, unit), 0, "captured");
        assertEq(_read().count, 1, "one cycle");
    }

    /// Short of gas for another plan and try, the call stops after the cycles it could pay
    /// for, and keeps them: across a sweep of hook gas, once a level captures, every higher
    /// level captures too, and the low levels run fewer cycles than the high.
    function testStopsWhenGasIsShortAndKeepsWhatPaid() public {
        bool captured;
        uint256 fewest = type(uint256).max;
        uint256 most;
        (uint32 low, uint32 high, uint32 step) =
            amsterdam ? (2_500_000, 4_500_000, 20_000) : (700_000, 1_800_000, 10_000);
        for (uint32 gas = low; gas <= high; gas += step) {
            uint256 snapshot = vm.snapshotState();
            IndexPool target = _pool(gas);
            _world(target, 2e18);
            vm.recordLogs();
            _swap(target, unit, token, 1e18, true);
            Cycles memory seen = _read();
            if (captured) assertGt(seen.count, 0, "more gas lost the capture");
            if (seen.count != 0) {
                captured = true;
                if (seen.count < fewest) fewest = seen.count;
                if (seen.count > most) most = seen.count;
            }
            vm.revertToState(snapshot);
        }
        assertTrue(captured, "some level captures");
        // Under Amsterdam's rules the first cycle costs about 1.8M and each after it about
        // 0.4M, so no level pays exactly one: the first capture is already two cycles.
        if (!amsterdam) assertEq(fewest, 1, "a level with gas for one cycle only");
        assertGe(most, 2, "a level with gas for more");
    }

    /// A further cycle is not even planned without the gas for a plan and a try: across a
    /// sweep of the gas a call after a swap is given, every call that paid one cycle
    /// planned once, and every call that paid more planned more.
    function testNoFurtherPlanWithoutTheGasForIt() public {
        _world(pool, 2e18);
        // A first-ever cycle under EIP-8037 costs 1.8M and the ones after it 0.4M, so no gas
        // level pays exactly one on a fresh pool. On a seasoned one (a call that has run
        // cycles in this transaction, its window since passed) one cycle costs about 0.4M
        // again, and the sweep has its premise, from about 2.6M.
        if (amsterdam) {
            balancer.balance(address(pool), token, unit);
            vm.warp(block.timestamp + 1 days);
        }
        uint256 single;
        (uint256 low, uint256 high, uint256 step) =
            amsterdam ? (2_000_000, 4_000_000, 100_000) : (700_000, 1_800_000, 20_000);
        for (uint256 gas = low; gas <= high; gas += step) {
            uint256 snapshot = vm.snapshotState();
            vm.recordLogs();
            vm.startStateDiffRecording();
            vm.prank(address(pool));
            balancer.afterSwap{ gas: gas }(address(this), unit, token, 0, 0);
            uint256 plans = _plans(vm.stopAndReturnStateDiff());
            uint256 count = _read().count;
            if (count == 1) {
                assertEq(plans, 1, "a further plan with too little gas");
                single++;
            }
            if (count > 1) assertGe(plans, count, "a plan a cycle");
            vm.revertToState(snapshot);
        }
        assertGt(single, 0, "some calls had gas for one cycle only");
    }

    /// The plans in `accesses`: the planner reads the pool's weights once a plan.
    function _plans(Vm.AccountAccess[] memory accesses) internal view returns (uint256 count) {
        for (uint256 index; index < accesses.length; index++) {
            if (accesses[index].account != address(pool)) continue;
            if (accesses[index].reverted) continue;
            bytes memory data = accesses[index].data;
            if (data.length < 4) continue;
            if (bytes4(data) == IndexPool.weights.selector) count++;
        }
    }

    /// After a cycle has paid, a further cycle that fails sets nothing aside: here the
    /// token's Metric venue refuses every swap after its first. A later call that finds it
    /// refusing sets it aside as ever.
    function testNoSetAsideAfterACaptureInTheSameCall() public {
        MockBinPool venue = _metricVenue(token, unit, 2e18, 2000e18, true);
        bytes memory paused = abi.encodeWithSelector(bytes4(keccak256("PoolPaused()")));
        venue.setExtension(
            address(venue), abi.encodeWithSelector(MockBinPool.setRevertData.selector, paused)
        );
        _attachRoutes(pool, unit, token, _metricRoutes(address(venue)), 1e15, 0);
        // The call after a swap, alone: it plans twice, as its first cycle was capped.
        vm.expectCall(address(pool), abi.encodeWithSelector(IndexPool.weights.selector), 2);
        vm.recordLogs();
        vm.prank(address(pool));
        balancer.afterSwap(address(this), unit, token, 0, 0);
        Cycles memory seen = _read();
        assertEq(seen.count, 1, "one cycle paid");
        assertEq(venue.revertData(), paused, "refusing after it");
        assertEq(seen.asides, 0, "nothing set aside after the capture");
        (uint64 until,) = balancer.benchedPair(address(pool), unit, token);
        assertEq(until, 0, "nothing set aside");
    }

    /// A further cycle runs only the way round the first did: here the first cycle's own
    /// Metric trade drops the token's second Metric venue to a fifth of the pool's price, so
    /// the next plan runs the other way round, and the call stops there.
    function testStopsWhenTheWayRoundFlips() public {
        MockBinPool seller = _metricVenue(token, unit, 2e18, 2000e18, true);
        MockBinPool other = _metricVenue(token, unit, 1e18, 2000e18, true);
        uint256 low = FixedPointMathLib.fullMulDiv(0.2e18, 1 << 64, 1e18);
        seller.setExtension(
            address(other), abi.encodeWithSelector(MockBinPool.setMid.selector, low)
        );
        IndexBalancerState.Route[] memory both = new IndexBalancerState.Route[](2);
        both[0] = _metricRoutes(address(seller))[0];
        both[1] = _metricRoutes(address(other))[0];
        _attachRoutes(pool, unit, token, both, 1e15, 0);
        vm.recordLogs();
        balancer.balance(address(pool), token, unit);
        Cycles memory seen = _read();
        assertEq(seen.count, 1, "one cycle");
        assertEq(seen.take, token, "the token taken");
        assertEq(other.mid(), low, "the other venue dropped");
        (Cycle memory next,) = balancer.plan(address(pool), token, unit);
        assertEq(next.take, unit, "the next plan runs the other way round");
    }

    /// A pool of the two tokens whose hook is given `gas`.
    function _pool(uint32 gas) internal returns (IndexPool target) {
        address[] memory list = new address[](2);
        (list[0], list[1]) = token < unit ? (token, unit) : (unit, token);
        target = _create(list, _equal(2), FEE, address(balancer), gas);
        IndexToken(token).approve(address(target), type(uint256).max);
        IndexToken(unit).approve(address(target), type(uint256).max);
        target.start(_amounts(1000e18, 1000e18), 1e24, FAR);
    }

    /// The balancer's cycles and set-asides since `vm.recordLogs`, every swap it made in an
    /// index pool matched by a donation to the same pool.
    function _read() internal returns (Cycles memory seen) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 donor = bytes32(uint256(uint160(address(balancer))));
        (uint256 swaps, uint256 donations) = (0, 0);
        seen.oneWay = true;
        for (uint256 index; index < logs.length; index++) {
            Vm.Log memory entry = logs[index];
            bytes32 topic = entry.topics.length == 0 ? bytes32(0) : entry.topics[0];
            if (entry.emitter == address(balancer)) {
                if (topic == IndexBalancer.SetAside.selector) seen.asides++;
                if (topic == IndexBalancer.Balanced.selector) _cycle(seen, entry);
            }
            if (entry.topics.length < 2) continue;
            if (entry.topics[1] != donor) continue;
            if (topic == IndexPool.Swapped.selector) swaps++;
            if (topic == IndexPool.Donated.selector) donations++;
        }
        assertEq(swaps, seen.count, "one swap a cycle");
        assertEq(donations, seen.count, "one donation a cycle");
    }

    function _cycle(Cycles memory seen, Vm.Log memory entry) internal pure {
        address take = address(uint160(uint256(entry.topics[3])));
        if (seen.count != 0) {
            if (take != seen.take) seen.oneWay = false;
        }
        (, uint256 profit) = abi.decode(entry.data, (uint256, uint256));
        (seen.count, seen.profit, seen.take) = (seen.count + 1, seen.profit + profit, take);
    }
}
