// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { IndexMath } from "../src/index/IndexMath.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexPoolsSwapsKit } from "./utils/IndexPoolsSwapsKit.sol";

/// @notice Spec "Swaps": every revert of the step rules, per-step limits, the per-step
/// `BalanceTooHigh`, and that one pool never pays out more than it records.
contract IndexPoolsSwapRulesTest is IndexPoolsSwapsKit {
    uint256 internal constant MAX = type(uint128).max;

    address[] internal list;
    uint256 internal id;

    function setUp() public override {
        super.setUp();
        list = _tokens(_same(18, 3));
        id = _poolWithTokens(list, _even(3), _flat(3, 100_000), FEE);
    }

    function _expect(bytes4 error, IndexPools.Step[] memory steps) internal {
        vm.expectRevert(error);
        pools.swap(steps, bob, FAR);
    }

    function _good() internal view returns (IndexPools.Step memory) {
        return _step(id, list[0], list[1], 1e18, true);
    }

    // ---------------------------------------------------------------- step rules

    function testExpired() public {
        vm.warp(1000);
        vm.expectRevert(IndexPoolsState.Expired.selector);
        pools.swap(_one(_good()), bob, 999);
        pools.swap(_one(_good()), bob, 1000);
    }

    function testRecipientMayNotBeTheContract() public {
        vm.expectRevert(IndexPoolsState.InvalidRecipient.selector);
        pools.swap(_one(_good()), address(pools), FAR);
    }

    function testStepCountBounds() public {
        _expect(IndexPoolsState.InvalidStepCount.selector, new IndexPools.Step[](0));
        IndexPools.Step[] memory many = new IndexPools.Step[](9);
        for (uint256 i; i < 9; i++) {
            many[i] = _good();
        }
        _expect(IndexPoolsState.InvalidStepCount.selector, many);
        IndexPools.Step[] memory eight = new IndexPools.Step[](8);
        for (uint256 i; i < 8; i++) {
            eight[i] = _good();
        }
        (uint256[] memory ins, uint256[] memory outs) = _run(eight, bob);
        assertEq(ins.length, 8);
        assertEq(outs.length, 8);
    }

    function testUnknownPoolInAnyStep() public {
        uint256 past = pools.poolCount() + 1;
        _expect(
            IndexPoolsState.UnknownPool.selector, _one(_step(0, list[0], list[1], 1e18, true))
        );
        _expect(
            IndexPoolsState.UnknownPool.selector,
            _one(_step(past, list[0], list[1], 1e18, true))
        );
        IndexPools.Step[] memory later =
            _two(_good(), _step(past, list[0], list[1], 1e18, true));
        _expect(IndexPoolsState.UnknownPool.selector, later);
    }

    function testUnstartedPoolIsRefused() public {
        uint256 fresh = _create(_pairOf(list[0], list[1]), _equal(2), FEE, address(0), 0);
        _expect(
            IndexPoolsState.NotStarted.selector,
            _one(_step(fresh, list[0], list[1], 1e18, true))
        );
    }

    function testSameTokenAndUnknownToken() public {
        address stranger = makeAddr("stranger");
        _expect(
            IndexPoolsState.SameToken.selector, _one(_step(id, list[0], list[0], 1e18, true))
        );
        _expect(
            IndexPoolsState.UnknownToken.selector,
            _one(_step(id, stranger, list[0], 1e18, true))
        );
        _expect(
            IndexPoolsState.UnknownToken.selector,
            _one(_step(id, list[0], stranger, 1e18, true))
        );
    }

    function testChainRules() public {
        uint256 chain = pools.CHAIN();
        _expect(
            IndexPoolsState.InvalidChain.selector,
            _one(_step(id, list[0], list[1], chain, true))
        );
        IndexPools.Step memory notExactIn =
            IndexPools.Step(id, list[1], list[2], chain, false, FAR);
        _expect(IndexPoolsState.InvalidChain.selector, _two(_good(), notExactIn));
        IndexPools.Step memory wrongToken = _step(id, list[0], list[2], chain, true);
        _expect(IndexPoolsState.InvalidChain.selector, _two(_good(), wrongToken));
        IndexPools.Step memory right = _step(id, list[1], list[2], chain, true);
        (uint256[] memory ins, uint256[] memory outs) = _run(_two(_good(), right), bob);
        assertEq(ins[1], outs[0]);
    }

    /// Checks run in a fixed order: the deadline, the recipient, the count, then each step.
    function testValidationOrder() public {
        vm.warp(1000);
        vm.expectRevert(IndexPoolsState.Expired.selector);
        pools.swap(new IndexPools.Step[](0), address(pools), 999);
        vm.expectRevert(IndexPoolsState.InvalidRecipient.selector);
        pools.swap(new IndexPools.Step[](0), address(pools), FAR);
        IndexPools.Step[] memory bad = _two(_good(), _step(0, list[0], list[0], 1e18, true));
        _expect(IndexPoolsState.UnknownPool.selector, bad);
    }

    /// A failing later step undoes the earlier ones: nothing is booked and nothing moves.
    function testALaterFailureLeavesNothingBehind() public {
        uint256[] memory before = pools.balances(id);
        uint256 held = _balanceOf(list[0], address(pools));
        IndexPools.Step memory bad = IndexPools.Step(id, list[1], list[2], 1e18, true, FAR);
        _expect(IndexPoolsState.Slippage.selector, _two(_good(), bad));
        assertEq(pools.balances(id)[0], before[0]);
        assertEq(pools.balances(id)[1], before[1]);
        assertEq(_balanceOf(list[0], address(pools)), held);
        assertEq(pools.owed(list[0]), 0);
    }

    /// Every step books its own `Swapped` event, in step order, with the pool and both tokens
    /// indexed and the swap's caller in the data.
    function testEachStepEmitsItsOwnSwappedEvent() public {
        IndexPools.Step[] memory steps = _two(
            _step(id, list[0], list[1], 100e18, true),
            _step(id, list[1], list[2], pools.CHAIN(), true)
        );
        uint256[] memory held = pools.balances(id);
        vm.recordLogs();
        (uint256[] memory ins, uint256[] memory outs) = _run(steps, bob);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256[] memory after_ = pools.balances(id);
        uint256 seen;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] != IndexPoolsState.Swapped.selector) continue;
            assertEq(uint256(logs[i].topics[1]), id);
            assertEq(address(uint160(uint256(logs[i].topics[2]))), steps[seen].tokenIn);
            assertEq(address(uint160(uint256(logs[i].topics[3]))), steps[seen].tokenOut);
            (address sender, uint256 amountIn, uint256 amountOut, uint256 feePaid) =
                abi.decode(logs[i].data, (address, uint256, uint256, uint256));
            assertEq(sender, address(this));
            assertEq(amountIn, ins[seen]);
            assertEq(amountOut, outs[seen]);
            // Step one's fee is its input less the rise of token 0; step two's input is
            // step one's output, which raised token 1 and then left it, so it is worked out
            // from the exact-in formula.
            if (seen == 0) {
                assertEq(feePaid, amountIn - (after_[0] - held[0]));
            } else {
                assertEq(feePaid, (amountIn * FEE + 1e18 - 1) / 1e18);
            }
            assertTrue(feePaid != FEE);
            seen++;
        }
        assertEq(seen, 2);
    }

    function _swappedFee() internal returns (uint256 feePaid) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 seen;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] != IndexPoolsState.Swapped.selector) continue;
            (,,, feePaid) = abi.decode(logs[i].data, (address, uint256, uint256, uint256));
            seen++;
        }
        assertEq(seen, 1);
    }

    function _feeMatchesStored(bool exactIn) internal {
        uint256 held = pools.balances(id)[0];
        vm.recordLogs();
        (uint256[] memory ins,) = _run(_one(_step(id, list[0], list[1], 100e18, exactIn)), bob);
        uint256 feePaid = _swappedFee();
        assertEq(feePaid, ins[0] - (pools.balances(id)[0] - held));
        assertGt(feePaid, 0);
        assertTrue(feePaid != FEE);
    }

    function testSwappedReportsFeePaidExactIn() public {
        _feeMatchesStored(true);
    }

    function testSwappedReportsFeePaidExactOut() public {
        _feeMatchesStored(false);
    }

    // ---------------------------------------------------------------- limits

    function testSlippageExactIn() public {
        (, uint256 out) = _quote(id, list[0], list[1], 100e18, true);
        IndexPools.Step memory step =
            IndexPools.Step(id, list[0], list[1], 100e18, true, out + 1);
        _expect(IndexPoolsState.Slippage.selector, _one(step));
        step.limit = out;
        (, uint256[] memory outs) = _run(_one(step), bob);
        assertEq(outs[0], out);
    }

    function testSlippageExactOut() public {
        (uint256 amountIn,) = _quote(id, list[0], list[1], 100e18, false);
        IndexPools.Step memory step =
            IndexPools.Step(id, list[0], list[1], 100e18, false, amountIn - 1);
        _expect(IndexPoolsState.Slippage.selector, _one(step));
        step.limit = amountIn;
        (uint256[] memory ins,) = _run(_one(step), bob);
        assertEq(ins[0], amountIn);
    }

    /// Each step has its own limit, on a chained step as on any other.
    function testPerStepLimitsInAManyStepSwap() public {
        uint256 chain = pools.CHAIN();
        IndexPools.Step memory first = IndexPools.Step(id, list[0], list[1], 100e18, true, 0);
        IndexPools.Step memory second = IndexPools.Step(id, list[1], list[2], chain, true, 0);
        uint256 snap = vm.snapshotState();
        (, uint256[] memory outs) = _run(_two(first, second), bob);
        vm.revertToState(snap);
        second.limit = outs[1] + 1;
        _expect(IndexPoolsState.Slippage.selector, _two(first, second));
        second.limit = outs[1];
        first.limit = outs[0] + 1;
        _expect(IndexPoolsState.Slippage.selector, _two(first, second));
        first.limit = outs[0];
        _run(_two(first, second), bob);
    }

    /// The slippage of a step is on its own figures, not the swap's net.
    function testLimitIsPerStepNotPerNet() public {
        IndexPools.Step memory out = IndexPools.Step(id, list[0], list[1], 100e18, false, 1);
        _expect(IndexPoolsState.Slippage.selector, _two(out, _good()));
    }

    function testTradeTooSmall() public {
        _expect(
            IndexPoolsState.TradeTooSmall.selector,
            _one(_step(id, list[0], list[1], 999_999, true))
        );
        _expect(
            IndexPoolsState.TradeTooSmall.selector,
            _one(_step(id, list[0], list[1], 999_999, false))
        );
        (, uint256 out) = _swapSingle(id, list[0], list[1], 1e7, true);
        assertGt(out, 0);
        (uint256 amountIn,) = _swapSingle(id, list[0], list[1], 1e6, false);
        assertGt(amountIn, 1e6 - 1);
    }

    /// The largest amount that passes and the error just above it. On an even pool the 30%
    /// limit on what comes in binds first, in either kind; on a 70/30 pool, trading the heavy
    /// token for the light one, the limit on what goes out does.
    function testRatioLimitsAreTheEdgeOfTheTrade() public {
        address[] memory two = _pairOf(list[0], list[1]);
        uint256 skew = _poolWithTokens(two, _weights(7e17, 3e17), _units(100_000, 100_000), FEE);
        bytes4 inRatio = IndexMath.MaxInRatio.selector;
        bytes4 outRatio = IndexMath.MaxOutRatio.selector;
        assertEq(_edge(id, list[0], list[1], true, 1e24), inRatio);
        assertEq(_edge(id, list[0], list[1], false, 1e23), inRatio);
        assertEq(_edge(skew, list[0], list[1], true, 1e24), outRatio);
        assertEq(_edge(skew, list[0], list[1], false, 1e23), outRatio);
    }

    function _edge(uint256 pool, address tokenIn, address tokenOut, bool exactIn, uint256 high)
        internal
        view
        returns (bytes4 error)
    {
        uint256 low = 1e18;
        while (high - low > 1) {
            uint256 mid = (low + high) / 2;
            (bool ok,) = _try(pool, tokenIn, tokenOut, mid, exactIn);
            if (ok) low = mid;
            else high = mid;
        }
        (bool fine,) = _try(pool, tokenIn, tokenOut, low, exactIn);
        assertTrue(fine, "the edge passes");
        bool above;
        (above, error) = _try(pool, tokenIn, tokenOut, low + 1, exactIn);
        assertFalse(above, "one more is refused");
    }

    function _try(uint256 pool, address tokenIn, address tokenOut, uint256 amount, bool exactIn)
        internal
        view
        returns (bool ok, bytes4 error)
    {
        try pools.quoteSwap(pool, tokenIn, tokenOut, amount, exactIn) {
            return (true, bytes4(0));
        } catch (bytes memory reason) {
            return (false, _selector(reason));
        }
    }

    /// A balance under `MIN_BALANCE` cannot be traded against; at the minimum it can (and
    /// then the trade is too small for what comes out).
    function testMinBalanceOnTheInSide() public {
        address[] memory two = _pairOf(list[0], list[1]);
        uint256 small = _rawPool(two, _flat(2, 1e9), 1e12);
        pools.exit(small, 1e12 - 999_999_000, _zeros(2), _none(), FAR);
        assertEq(pools.balances(small)[0], 999_999, "just under");
        vm.expectRevert(IndexPoolsState.BalanceTooLow.selector);
        pools.quoteSwap(small, list[0], list[1], 2e6, true);
        pools.join(small, 1000, _maxes(2), FAR);
        assertGe(pools.balances(small)[0], pools.MIN_BALANCE());
        (bool ok, bytes4 error) = _try(small, list[0], list[1], 2e6, true);
        assertFalse(ok);
        assertTrue(
            error != IndexPoolsState.BalanceTooLow.selector, "the minimum itself is enough"
        );
    }

    // ---------------------------------------------------------------- BalanceTooHigh

    /// Pool P holds `MAX - 1e21` of both tokens; pool Q is ordinary. A cycle into P and straight
    /// back out of Q nets to a small pull, but P's step alone would pass `MAX`.
    function _heavy() internal returns (uint256 heavy, uint256 normal) {
        address[] memory two = _pairOf(list[0], list[1]);
        heavy = _rawPool(two, _flat(2, MAX - 1e21), 1e30);
        normal = _poolWithTokens(two, _equal(2), _units(100_000, 100_000), FEE);
    }

    function _cycle(uint256 first, uint256 second, uint256 amount)
        internal
        view
        returns (IndexPools.Step[] memory)
    {
        return _two(
            _step(first, list[0], list[1], amount, true),
            _step(second, list[1], list[0], pools.CHAIN(), true)
        );
    }

    function testPerStepBalanceTooHighWhileTheNetIsSmall() public {
        (uint256 heavy, uint256 normal) = _heavy();
        _expect(IndexPoolsState.BalanceTooHigh.selector, _cycle(heavy, normal, 1e21 + 1));
        uint256 held = _balanceOf(list[0], address(pools));
        (uint256[] memory ins, uint256[] memory outs) = _run(_cycle(heavy, normal, 1e21), bob);
        assertEq(ins[0], 1e21, "exactly what fits");
        assertLt(ins[0] - outs[1], ins[0], "the net pull is less than the step's amount in");
        assertEq(_balanceOf(list[0], address(pools)), held + ins[0] - outs[1]);
    }

    /// The same single trade without the cycle is refused as well, at the same amount.
    function testBalanceTooHighOnASingleStep() public {
        (uint256 heavy,) = _heavy();
        vm.expectRevert(IndexPoolsState.BalanceTooHigh.selector);
        _quote(heavy, list[0], list[1], 2e21, true);
        _expect(
            IndexPoolsState.BalanceTooHigh.selector,
            _one(_step(heavy, list[0], list[1], 2e21, true))
        );
        IndexPools.Step memory out = _step(heavy, list[1], list[0], 2e21, false);
        vm.expectRevert(IndexPoolsState.BalanceTooHigh.selector);
        _quote(heavy, list[1], list[0], 2e21, false);
        _expect(IndexPoolsState.BalanceTooHigh.selector, _one(out));
    }

    /// An unreleased donation counts against the cap: it will be released into the fees but
    /// is held now.
    function testBalanceTooHighCountsTheUnreleasedDonation() public {
        (uint256 heavy, uint256 normal) = _heavy();
        pools.donate(heavy, list[0], 1e20);
        assertEq(pools.unreleased(heavy, list[0]), 7e19);
        _expect(IndexPoolsState.BalanceTooHigh.selector, _cycle(heavy, normal, 1e21 - 5e19));
        _run(_cycle(heavy, normal, 1e21 - 7e19), bob);
    }

    /// A pull the net never makes still has to fit: a cycle that pays a profit, through the
    /// heavy pool, passes while the middle amount fits it and fails once it does not.
    function testBalanceTooHighOnAProfitableCycle() public {
        (uint256 heavy,) = _heavy();
        uint256 rich = _poolWithTokens(
            _pairOf(list[0], list[1]), _equal(2), _units(100_000, 200_000), FEE
        );
        address trader = makeAddr("trader");
        IndexPools.Step[] memory fits = _cycle(rich, heavy, 4.9e20);
        IndexPools.Step[] memory over = _cycle(rich, heavy, 6e20);
        vm.prank(trader);
        (uint256[] memory ins, uint256[] memory outs) = pools.swap(fits, trader, FAR);
        assertGt(outs[1], ins[0], "it paid a profit and pulled nothing");
        vm.prank(trader);
        vm.expectRevert(IndexPoolsState.BalanceTooHigh.selector);
        pools.swap(over, trader, FAR);
    }

    // ---------------------------------------------------------------- one pool, its own money

    struct View {
        uint256[] balances;
        uint256[] fees;
        uint256 supply;
        uint256 unreleased;
        uint256[] earned;
    }

    function _view(uint256 pool) internal view returns (View memory snap) {
        address[] memory own = pools.tokens(pool);
        snap.balances = pools.balances(pool);
        snap.fees = new uint256[](own.length);
        for (uint256 i; i < own.length; i++) {
            snap.fees[i] = pools.feesPerShare(pool, own[i]);
        }
        snap.supply = pools.totalSupply(pool);
        snap.unreleased = pools.unreleased(pool, own[0]);
        snap.earned = pools.earned(pool, address(this));
    }

    function _untouched(View memory one, View memory two) internal pure {
        assertEq(abi.encode(one), abi.encode(two), "pool untouched");
    }

    /// Two pools over the same tokens. Every attempt to take more out of A than A records, by
    /// ratio, outflow limit or minimum balance, leaves B's books and balance share alone.
    function testDrainingOnePoolNeverTouchesTheOther() public {
        address[] memory two = _pairOf(list[0], list[1]);
        uint256 poolA = _poolWithTokens(two, _equal(2), _units(10_000, 10_000), FEE);
        uint256 poolB = _poolWithTokens(two, _equal(2), _units(1_000_000, 1_000_000), FEE);
        View memory beforeB = _view(poolB);
        uint256 startA = pools.balances(poolA)[1];
        // More than A holds, though the contract holds far more of it for B.
        vm.expectRevert();
        pools.swap(_one(_step(poolA, list[0], list[1], startA + 1e18, false)), bob, FAR);
        vm.expectRevert();
        pools.swap(_one(_step(poolA, list[0], list[1], startA, false)), bob, FAR);
        vm.expectRevert(IndexMath.MaxInRatio.selector);
        pools.swap(_one(_step(poolA, list[0], list[1], 1e30, true)), bob, FAR);
        _untouched(beforeB, _view(poolB));
        _drainUntilRefused(poolA, list[0], list[1]);
        uint256 floor = pools.balances(poolA)[1];
        assertGe(floor * 100, startA * 70, "A kept 70% of its own");
        _untouched(beforeB, _view(poolB));
        assertEq(pools.balances(poolB)[1], 1_000_000e18, "B's balance is untouched");
        assertGe(
            _balanceOf(list[1], address(pools)), floor + 1_000_000e18, "the contract holds both"
        );
    }

    function _drainUntilRefused(uint256 pool, address tokenIn, address tokenOut) internal {
        uint256 share = 250_000;
        while (share != 0) {
            uint256 piece = pools.balances(pool)[0] * share / 1e6;
            try pools.swap(_one(_step(pool, tokenIn, tokenOut, piece, true)), bob, FAR) { }
            catch (bytes memory reason) {
                bytes4 error = _selector(reason);
                if (error != IndexMath.MaxOutRatio.selector) {
                    assertEq(error, IndexPoolsState.OutflowLimit.selector);
                }
                share /= 2;
            }
        }
    }

    /// A pool with another's money in the contract still cannot pay out below `MIN_BALANCE`.
    function testNoPoolPaysOutBelowItsOwnMinimum() public {
        address[] memory two = _pairOf(list[0], list[1]);
        uint256 poolA = _rawPool(two, _flat(2, 1e9), 1e12);
        uint256 poolB = _poolWithTokens(two, _equal(2), _units(1_000_000, 1_000_000), FEE);
        View memory beforeB = _view(poolB);
        vm.expectRevert();
        pools.swap(_one(_step(poolA, list[0], list[1], 1e9, false)), bob, FAR);
        vm.expectRevert();
        pools.swap(_one(_step(poolA, list[0], list[1], 5e8, false)), bob, FAR);
        _untouched(beforeB, _view(poolB));
    }

    /// Normal trading in one pool changes nothing of the other's books.
    function testSwapsOnOnePoolLeaveTheOtherUntouched() public {
        address[] memory two = _pairOf(list[0], list[1]);
        uint256 poolA = _poolWithTokens(two, _equal(2), _units(50_000, 50_000), FEE);
        uint256 poolB = _poolWithTokens(two, _equal(2), _units(70_000, 70_000), FEE);
        View memory beforeB = _view(poolB);
        for (uint256 i; i < 5; i++) {
            _swapSingle(poolA, list[0], list[1], 100e18 * (i + 1), true);
            _swapSingle(poolA, list[1], list[0], 50e18 * (i + 1), false);
        }
        pools.donate(poolA, list[0], 1e18);
        vm.warp(block.timestamp + pools.DONATION_RELEASE() / 2);
        _untouched(beforeB, _view(poolB));
    }
}
