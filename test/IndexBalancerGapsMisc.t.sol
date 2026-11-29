// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { PoolKey } from "v4-core/types/PoolKey.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { IndexSizer } from "../src/index/IndexSizer.sol";
import { IMetricPool, IMetricSwapCallback } from "../src/interfaces/metric/IMetricPool.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { BalancerWorld, IndexRouter } from "./utils/IndexBalancerWorld.sol";
import { MockBinPool } from "./utils/metric/MockBinPool.sol";

/// @dev In one transaction: a swap on a Metric pool whose callback asks the balancer to
/// balance a pair priced on that pool, which it reads as locked; then, the Metric swap done,
/// a swap in the index pool.
contract LockThenSwap is IMetricSwapCallback {
    IndexBalancer internal immutable balancer;
    IndexPool internal pool;
    address internal coin;
    address internal unit;
    bool public swapped;

    constructor(IndexBalancer balancer_) {
        balancer = balancer_;
    }

    function go(MockBinPool metric, IndexPool pool_, address coin_, address unit_) external {
        (pool, coin, unit) = (pool_, coin_, unit_);
        IndexToken(unit).approve(address(pool), type(uint256).max);
        metric.swap(address(this), false, int128(int256(10e18)), type(uint128).max, "", "");
        pool.swap(unit, coin, 20e18, true, 0, address(this), block.timestamp);
        swapped = true;
    }

    function metricOmmSwapCallback(int256 amount0, int256 amount1, bytes calldata) external {
        balancer.balance(address(pool), coin, unit);
        address token0 = MockBinPool(msg.sender).token0();
        address token1 = MockBinPool(msg.sender).token1();
        if (amount0 > 0) IndexToken(token0).transfer(msg.sender, uint256(amount0));
        if (amount1 > 0) IndexToken(token1).transfer(msg.sender, uint256(amount1));
    }
}

/// @dev Survivors of the mutation pass of `docs/specs/index-test-gaps.md` in the balancer's
/// entry and rounds, each held by a test that fails under it.
contract IndexBalancerGapsMiscTest is BalancerWorld {
    address internal token;
    address internal unit;
    IndexPool internal pool;
    PoolKey internal venue;

    function setUp() public override {
        super.setUp();
        address[] memory list = _two(18, 18);
        (token, unit) = (list[0], list[1]);
        pool = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
        venue = _venue(token, unit, 1.05e18, DEEP, 3000);
        _attach(pool, unit, token, venue, 1e15, 0);
    }

    /// A hook call that arrives with less than `ENTRY_GAS` (100,000) after its checks does
    /// no work at all: the self-call that runs the search is never made.
    function testCallUnderTheEntryGasDoesNoWork() public {
        vm.expectCall(address(balancer), abi.encodeWithSelector(IndexBalancer.run.selector), 0);
        vm.prank(address(pool));
        balancer.beforeSwap{ gas: 90_000 }(address(this), token, unit);
    }

    /// The same call with a little more gas makes it, so the test above is not empty.
    function testCallOverTheEntryGasWorks() public {
        vm.expectCall(address(balancer), abi.encodeWithSelector(IndexBalancer.run.selector), 1);
        vm.prank(address(pool));
        balancer.beforeSwap{ gas: 200_000 }(address(this), token, unit);
    }

    /// A keeper's call made inside another's unlock while a token of the pool is marked as
    /// being paid in, with nothing yet paid, still balances: only a payment waiting with no
    /// one to credit it stops a keeper.
    function testAMarkWithNothingWaitingDoesNotStopAKeeper() public {
        IndexRouter router = new IndexRouter(manager);
        bytes memory call = abi.encode(
            address(balancer),
            abi.encodeCall(IndexBalancer.balance, (address(pool), token, unit))
        );
        vm.recordLogs();
        router.run(router.MARK_ONLY(), token, 0, call);
        assertGe(_assertDonated(), 1, "balanced");
        assertEq(router.markedAfter(), token, "marked again after");
    }

    /// A keeper's call that found a Metric venue locked leaves no mark on a swap later in
    /// the same transaction: each run starts with the lock and the refusals cleared.
    function testALockSeenEarlierInTheTransactionDoesNotBlockASwap() public {
        address[] memory list = _two(18, 18);
        address coin = list[0];
        IndexPool priced = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
        MockBinPool metric = _metricVenue(coin, list[1], 1.02e18, 2000e18, true);
        _attachRoutes(priced, list[1], coin, _metricRoutes(address(metric)), 1e15, 0);
        LockThenSwap both = new LockThenSwap(balancer);
        IndexToken(list[1]).mint(address(both), 1000e18);
        vm.recordLogs();
        both.go(metric, priced, coin, list[1]);
        assertTrue(both.swapped(), "the later swap went through");
        assertGe(_assertDonated(), 1, "and was balanced");
    }

    /// Rising tries after a swap, inside a router holding all of the pool manager's token:
    /// the first try finds the pool manager short of what it owes, which no other size
    /// changes, so the tries stop there and nothing is set aside. The walk is switched off,
    /// so the fractions rise.
    function testADrainAfterASwapStopsRisingTriesAndSetsNothingAside() public {
        vm.mockCallRevert(
            address(balancer.sizer()), abi.encodeWithSelector(IndexSizer.size.selector), ""
        );
        IndexRouter router = new IndexRouter(manager);
        IndexToken(unit).mint(address(router), 100e18);
        router.approve(unit, address(pool));
        // The pool and its venue in line before the swap, so only the swap opens a gap.
        uint256 price = _poolPrice(pool, token, unit);
        _attachRoutes(pool, unit, token, _routes(_venue(token, unit, price, DEEP, 500)), 0, 0);
        bytes memory swap = abi.encode(
            address(pool),
            abi.encodeCall(
                IndexPool.swap, (unit, token, 50e18, true, 0, address(router), block.timestamp)
            )
        );
        vm.expectCall(
            address(balancer), abi.encodeWithSelector(IndexBalancer.attempt.selector), 1
        );
        router.run(router.DRAIN(), token, 0, swap);
        (uint64 until,) = balancer.benchedPair(address(pool), token, unit);
        assertEq(until, 0, "nothing set aside");
    }
}
