// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { IndexMetric } from "../src/index/IndexMetric.sol";
import { Cycle, IndexSizer } from "../src/index/IndexSizer.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";
import { MockBinPool } from "./utils/metric/MockBinPool.sol";

/// @dev Stands in for the planner (reached by delegatecall): a plan with a Metric buy pool,
/// a gap and no size, so that no try is made. It counts its calls in a slot of its own.
contract CountingPlanner {
    bytes32 internal constant COUNT = keccak256("counting planner");

    function plan(address pool, address tokenA, address tokenB, address[] memory, IndexSizer)
        external
        returns (Cycle memory cycle, uint256 found, uint256 first, bool short)
    {
        bytes32 slot = COUNT;
        assembly {
            sstore(slot, add(sload(slot), 1))
        }
        cycle.pool = pool;
        cycle.take = tokenA;
        cycle.pay = tokenB;
        cycle.buyPool = address(1);
        found = 1e18;
        first = 0;
        short = false;
    }
}

/// @dev A Metric-sold candidate whose size loses after its legs returned
/// (`docs/specs/index-balancer-amsterdam.md`, D2) is a failure the balancer saw, so it is
/// set aside on the first swap and the pair's honest v4 venue captures on the next. The
/// Metric venue's reading is mocked to promise more than it fills, so that it is planned
/// and every size loses. Without the loss told from `carry` failing, the candidate is never
/// set aside and is chosen on every swap.
contract IndexBalancerMetricLossTest is BalancerWorld {
    address internal unit;
    IndexPool internal pool;
    address internal first;
    address internal second;
    MockBinPool internal liar;
    MockBinPool internal honestSecond;

    function setUp() public override {
        super.setUp();
        unit = address(new IndexToken(18));
        _readyToken(unit);
        address[] memory list = _two(18, 18);
        (first, second) = (list[0], list[1]);
    }

    function _setSetAsides() internal returns (uint256 asides, uint256 balanced) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].emitter != address(balancer)) continue;
            if (logs[index].topics[0] == IndexBalancer.SetAside.selector) asides++;
            if (logs[index].topics[0] == IndexBalancer.Balanced.selector) balanced++;
        }
    }

    /// `first` sold on a Metric venue that promises 20% over what it fills, or on an honest
    /// v4 venue priced a little lower; `second` bought on `secondRoute`.
    function _world(uint32 gas, bool secondOnMetric) internal {
        address[] memory list = new address[](2);
        (list[0], list[1]) = (first, second);
        pool = _hookedAt(gas, list, _equal(2), _amounts(1000e18, 1000e18));
        liar = _metricVenue(first, unit, 0.99e18, 2000e18, true);
        // The balancer's own reading of the venue promises more than the venue fills, which
        // reads itself with a reader of its own: the book's price, and so its range, up 12%
        // in the square root, 25% in price, in whichever order the tokens are.
        address low = first < unit ? first : unit;
        uint256[5] memory book = liar.reader().read(address(liar), low);
        uint256 up = first < unit ? 112 : 89;
        book[0] = book[0] * up / 100;
        book[3] = book[3] * up / 100;
        book[4] = book[4] * up / 100;
        vm.mockCall(
            address(balancer.metric()),
            abi.encodeWithSelector(IndexMetric.read.selector, address(liar), low),
            abi.encode(book)
        );
        IndexBalancerState.Route[] memory both = new IndexBalancerState.Route[](2);
        both[0] = _metricRoutes(address(liar))[0];
        both[1] = _routes(_venue(first, unit, 1.04e18, DEEP, 3000))[0];
        _attachRoutes(pool, unit, first, both, 1e15, 0);
        if (secondOnMetric) {
            honestSecond = _metricVenue(second, unit, 1e18, 2000e18, true);
            _attachRoutes(pool, unit, second, _metricRoutes(address(honestSecond)), 1e15, 0);
        } else {
            _attachRoutes(
                pool, unit, second, _routes(_venue(second, unit, 1e18, DEEP, 3000)), 1e15, 0
            );
        }
        IndexToken(second).approve(address(pool), type(uint256).max);
    }

    function _check(uint32 gas, bool secondOnMetric) internal {
        _world(gas, secondOnMetric);
        (Cycle memory planned,,,) = balancer.planned(address(pool), first, second);
        assertEq(planned.sellPool, address(liar), "the liar is planned");
        vm.recordLogs();
        _swap(pool, second, first, 1e18, true);
        (uint256 asides, uint256 balanced) = _setSetAsides();
        assertGe(asides, 1, "the losing candidate is set aside on the first swap");
        uint256 captured = balanced;
        vm.recordLogs();
        _swap(pool, second, first, 1e18, true);
        (, balanced) = _setSetAsides();
        // The call after the first swap may already capture through v4; if the loser were
        // chosen every time nothing would, there or on the next swap.
        assertGe(captured + balanced, 1, "the honest v4 venue captures");
    }

    /// The Metric venue sold first, the v4 venue bought, run reordered: the loss is the
    /// index pool returning too little to pay Metric for the units.
    function testALosingMetricSoldCandidateBeforeV4IsSetAside() public {
        uint32[2] memory gases = [uint32(3_000_000), 5_200_000];
        for (uint256 run; run < gases.length; run++) {
            uint256 snapshot = vm.snapshotState();
            _check(gases[run], false);
            vm.revertToState(snapshot);
        }
    }

    /// The Metric venue sold first and bought second too: the rest of the cycle runs inside
    /// Metric's callback, and the loss is the cycle returning no more than it paid.
    function testALosingMetricSoldCandidateBeforeMetricIsSetAside() public {
        uint32[2] memory gases = [uint32(3_000_000), 5_200_000];
        for (uint256 run; run < gases.length; run++) {
            uint256 snapshot = vm.snapshotState();
            _check(gases[run], true);
            vm.revertToState(snapshot);
        }
    }

    /// `carry` failing, as an out-of-gas inside it would, is not the size losing: nothing is
    /// set aside however many swaps follow. (The mock reverts with no data, as one does.)
    function testACarryThatFailsSetsNothingAside() public {
        uint32[2] memory gases = [uint32(3_000_000), 6_000_000];
        for (uint256 run; run < gases.length; run++) {
            uint256 snapshot = vm.snapshotState();
            _world(gases[run], true);
            vm.mockCallRevert(
                address(balancer), abi.encodeWithSelector(IndexBalancer.carry.selector), ""
            );
            vm.recordLogs();
            _swap(pool, second, first, 1e18, true);
            (uint256 asides,) = _setSetAsides();
            assertEq(asides, 0, "a carry that failed sets nothing aside");
            vm.revertToState(snapshot);
        }
    }

    /// A Metric-first candidate that fails with nothing the balancer saw (its `carry` fails,
    /// as an out-of-gas inside it would) is dropped for the call, nothing set aside, and the
    /// pair's other venue captures in the same call, before a swap and on a keeper's call
    /// (`docs/specs/index-balancer-amsterdam.md`, I4; the review of 2026-12-01, finding 4).
    /// Before, the same candidate was chosen by every call and the v4 venue never captured.
    function testAnUnwitnessedFailureOfAMetricCandidateDropsItForTheCall() public {
        for (uint256 run; run < 2; run++) {
            uint256 snapshot = vm.snapshotState();
            _world(6_000_000, true);
            vm.mockCallRevert(
                address(balancer), abi.encodeWithSelector(IndexBalancer.carry.selector), ""
            );
            vm.recordLogs();
            if (run == 0) {
                vm.prank(address(pool));
                balancer.beforeSwap{ gas: 6_000_000 }(address(this), second, first);
            }
            if (run == 1) balancer.balance{ gas: 30_000_000 }(address(pool), first, second);
            (uint256 asides, uint256 balanced) = _setSetAsides();
            assertEq(asides, 0, "nothing is set aside");
            assertGe(balanced, 1, "the v4 venue captures in the same call");
            vm.revertToState(snapshot);
        }
    }

    /// A Metric pool that reports `type(int128).min` paid out is `MetricFailed`, not a panic
    /// (`docs/specs/index-balancer-amsterdam.md`, I5): a refusal on a full try's gas sets its
    /// candidate aside, which a panic, an unwitnessed failure, would not.
    function testAnExtremeAmountIsARefusalNotAPanic() public {
        _world(6_000_000, true);
        // The leg that buys with exact input negates what the pool reports.
        honestSecond.setExtreme(true);
        vm.recordLogs();
        vm.prank(address(pool));
        balancer.beforeSwap{ gas: 6_000_000 }(address(this), second, first);
        (uint256 asides,) = _setSetAsides();
        assertGe(asides, 1, "the Metric venue's candidate is set aside as refusing");
    }

    /// Pool of `first` and `second` with the routes given (a Metric route is its pool), the
    /// pool's `donate` mocked to fail named, so every try fails with nothing the balancer
    /// saw; the plans the call makes are counted by the pool's weights read.
    function _plansWithFailingTries(address[] memory firstMetric, address[] memory secondMetric)
        internal
    {
        address[] memory list = new address[](2);
        (list[0], list[1]) = (first, second);
        pool = _hookedAt(6_000_000, list, _equal(2), _amounts(1000e18, 1000e18));
        _attachRoutes(pool, unit, first, _listOf(first, 1.05e18, firstMetric), 1e15, 0);
        _attachRoutes(pool, unit, second, _listOf(second, 1e18, secondMetric), 1e15, 0);
        vm.mockCallRevert(
            address(pool), abi.encodeWithSelector(IndexPool.donate.selector), "no"
        );
    }

    /// `count` Metric venues of `token` at `price`, or one v4 venue if `count` is zero.
    function _listOf(address token, uint256 price, address[] memory venues)
        internal
        returns (IndexBalancerState.Route[] memory routes)
    {
        if (venues.length == 0) {
            routes = new IndexBalancerState.Route[](1);
            routes[0] = _routes(_venue(token, unit, price, DEEP, 3000))[0];
            return routes;
        }
        routes = new IndexBalancerState.Route[](venues.length);
        for (uint256 index; index < venues.length; index++) {
            MockBinPool venue = _metricVenue(token, unit, price, 2000e18, true);
            venues[index] = address(venue);
            routes[index].metric = true;
            routes[index].pool = address(venue);
        }
    }

    /// A v4-first cycle with a Metric buy pool whose tries all fail unwitnessed drops that
    /// Metric pool, then the next, and is planned a third time to find nothing: three plans
    /// (`docs/specs/index-balancer-amsterdam.md`, I4 and J4); nothing is set aside. Before,
    /// one plan: the same candidate was chosen by every call.
    function testAV4FirstCycleWithAMetricBuyPoolDropsItWhenItsTriesFailUnwitnessed() public {
        _plansWithFailingTries(new address[](0), new address[](2));
        vm.expectCall(address(pool), abi.encodeWithSelector(IndexPool.weights.selector), 3);
        vm.recordLogs();
        balancer.balance{ gas: 30_000_000 }(address(pool), first, second);
        (uint256 asides,) = _setSetAsides();
        assertEq(asides, 0, "nothing is set aside");
    }

    /// A two-Metric cycle: its first trade's Metric pool is dropped; with no other venue for
    /// the token the plan after it finds nothing: two plans.
    function testATwoMetricCycleDropsItsFirstPoolWhenItsTriesFailUnwitnessed() public {
        _plansWithFailingTries(new address[](1), new address[](2));
        vm.expectCall(address(pool), abi.encodeWithSelector(IndexPool.weights.selector), 2);
        vm.recordLogs();
        balancer.balance{ gas: 30_000_000 }(address(pool), first, second);
        (uint256 asides,) = _setSetAsides();
        assertEq(asides, 0, "nothing is set aside");
    }

    /// A round that made no try saw no failure, so it drops no Metric pool: the planner is
    /// asked once, not again with a venue dropped (I4 and J4).
    function testARoundWithNoTriesDropsNoMetricPool() public {
        _plansWithFailingTries(new address[](0), new address[](1));
        vm.clearMockedCalls();
        vm.etch(balancer.planner(), type(CountingPlanner).runtimeCode);
        balancer.balance{ gas: 30_000_000 }(address(pool), first, second);
        bytes32 count = vm.load(address(balancer), keccak256("counting planner"));
        assertEq(uint256(count), 1, "planned once");
    }
}
