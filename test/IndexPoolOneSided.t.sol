// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { IIndexHook, IIndexHookCalls } from "../src/interfaces/IIndexHook.sol";
import { IMetricFactory } from "../src/interfaces/metric/IMetricFactory.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexMetric } from "../src/index/IndexMetric.sol";
import { IndexSettings } from "../src/index/IndexSettings.sol";
import { IndexToken, IndexWorld } from "./utils/IndexWorld.sol";

/// @notice Configurable test hook implementing `IIndexHookCalls`, able to record gas, burn its
/// whole allowance, revert `Blocked()`, or swap back into the pool from either side.
contract OneSidedHook is IIndexHook, IIndexHookCalls {
    uint256 public answer;
    IndexPool public pool;
    bool public burn;
    bool public blockBefore;
    bool public blockAfter;
    bool public swapInBefore;
    bool public swapInAfter;
    uint256 public beforeCount;
    uint256 public afterCount;
    uint256 public beforeGas;
    uint256 public afterGas;
    uint256 public innerSwaps;

    constructor(uint256 answer_) {
        answer = answer_;
    }

    function indexHookCalls() external view returns (uint256) {
        return answer;
    }

    function setAnswer(uint256 answer_) external {
        answer = answer_;
    }

    function setPool(IndexPool pool_) external {
        pool = pool_;
        address[] memory list = pool_.tokens();
        for (uint256 index; index < list.length; index++) {
            ERC20(list[index]).approve(address(pool_), type(uint256).max);
        }
    }

    function setBurn(bool burn_) external {
        burn = burn_;
    }

    function setBlock(bool before_, bool after_) external {
        blockBefore = before_;
        blockAfter = after_;
    }

    function setInnerSwap(bool before_, bool after_) external {
        swapInBefore = before_;
        swapInAfter = after_;
    }

    function resetCounts() external {
        beforeCount = 0;
        afterCount = 0;
        beforeGas = 0;
        afterGas = 0;
        innerSwaps = 0;
    }

    function swapAsHook(address tokenIn, address tokenOut, uint256 amount)
        external
        returns (uint256, uint256)
    {
        return pool.swap(tokenIn, tokenOut, amount, true, 0, address(this), type(uint256).max);
    }

    function beforeSwap(address, address tokenIn, address tokenOut) external {
        uint256 entry = gasleft();
        if (burn) _burn();
        if (blockBefore) revert IIndexHook.Blocked();
        beforeCount++;
        beforeGas = entry;
        if (swapInBefore) {
            pool.swap(tokenIn, tokenOut, 1e18, true, 0, address(this), type(uint256).max);
            innerSwaps++;
        }
    }

    function afterSwap(address, address tokenIn, address tokenOut, uint256, uint256) external {
        uint256 entry = gasleft();
        if (burn) _burn();
        if (blockAfter) revert IIndexHook.Blocked();
        afterCount++;
        afterGas = entry;
        if (swapInAfter) {
            pool.swap(tokenOut, tokenIn, 1e18, true, 0, address(this), type(uint256).max);
            innerSwaps++;
        }
    }

    function _burn() internal pure {
        uint256 spin;
        while (true) {
            spin++;
        }
    }
}

/// @notice Hook whose `indexHookCalls()` misbehaves in a chosen way: reverts, burns all gas,
/// spends 40,000 gas before answering 1, returns an arbitrary byte length, or tries to write.
contract DoubtfulCallsHook is IIndexHook {
    enum Kind {
        Revert,
        Burn,
        SlowOne,
        RawBytes,
        WriteState
    }

    Kind public immutable kind;
    uint256 public immutable rawLen;
    uint256 public written;
    uint256 public beforeCount;
    uint256 public afterCount;

    constructor(Kind kind_, uint256 rawLen_) {
        kind = kind_;
        rawLen = rawLen_;
    }

    function indexHookCalls() external returns (uint256) {
        if (kind == Kind.Revert) revert("nope");
        if (kind == Kind.Burn) {
            uint256 spin;
            while (true) {
                spin++;
            }
        }
        if (kind == Kind.SlowOne) {
            uint256 start = gasleft();
            while (start - gasleft() < 40_000) { }
            return 1;
        }
        if (kind == Kind.WriteState) {
            written = 1;
            return 1;
        }
        uint256 len = rawLen;
        // Write 1 in the first word and at the final byte so a caller that skips the
        // 32-byte length check would misread a short or overlong return as `1`.
        assembly {
            mstore(0, 1)
            if gt(len, 0) { mstore8(sub(len, 1), 1) }
            return(0, len)
        }
    }

    function beforeSwap(address, address, address) external {
        beforeCount++;
    }

    function afterSwap(address, address, address, uint256, uint256) external {
        afterCount++;
    }
}

contract IndexPoolOneSidedTest is IndexWorld {
    // ---------------------------------------------------------------- gas boundary

    function testGasBoundaryOneMillion() public {
        _checkGasBoundary(1_000_000, 1);
        _checkGasBoundary(1_000_000, 2);
        _checkGasBoundary(1_000_000, 0);
    }

    function testGasBoundarySevenMillion() public {
        _checkGasBoundary(7_000_000, 1);
        _checkGasBoundary(7_000_000, 2);
        _checkGasBoundary(7_000_000, 0);
    }

    /// In after-only mode, when the swap itself exceeds `SWAP_GAS`, the check before
    /// `afterSwap` still decides and hands `afterSwap` its full allowance.
    function testGasRuleAfterOnlyWhenSecondCheckDecides() public {
        uint32 allowance = 1_000_000;
        (IndexPool pool, OneSidedHook hook) = _oneSided(2, allowance);
        address[] memory list = pool.tokens();
        IndexToken(list[0]).setTransferBurn(900_000);
        IndexToken(list[1]).setTransferBurn(900_000);
        bytes memory data = abi.encodeCall(
            IndexPool.swap, (list[0], list[1], 1e18, true, 0, address(this), FAR)
        );
        uint256 high = _searchMinGas(pool, data, 100_000, 30_000_000);
        uint256 callGas = uint256(allowance) * 64 / 63 + pool.HOOK_CALL_GAS();
        assertGt(high, callGas + pool.SWAP_GAS() + 100_000, "second check decides");
        (bool okLow, bytes memory reason) = _probe(pool, data, high - 1);
        assertFalse(okLow, "below threshold fails");
        assertEq(bytes4(reason), IndexPool.InsufficientGas.selector, "insufficient gas");
        (bool okHigh,) = address(pool).call{ gas: high }(data);
        assertTrue(okHigh, "at threshold passes");
        assertEq(hook.beforeCount(), 0, "beforeSwap not called");
        assertEq(hook.afterCount(), 1, "afterSwap called once");
        assertGe(hook.afterGas(), uint256(allowance) - 1000, "afterSwap full gas");
    }

    // ---------------------------------------------------------------- blocking

    function testBlockingByMode() public {
        // After-only: an approved hook that would revert `Blocked()` does not block and its
        // `beforeSwap` is never called.
        (IndexPool afterPool, OneSidedHook afterHook) = _oneSided(2, 1_000_000);
        assertFalse(afterPool.callsBefore(), "after-only callsBefore");
        assertTrue(afterPool.callsAfter(), "after-only callsAfter");
        assertTrue(afterPool.hookApproved(), "after-only approved");
        address[] memory afterList = afterPool.tokens();
        afterHook.setBlock(true, false);
        _swap(afterPool, afterList[0], afterList[1], 1e18, true);
        assertEq(afterHook.beforeCount(), 0, "beforeSwap never called");
        assertEq(afterHook.afterCount(), 1, "afterSwap called");
        afterHook.setBlock(true, true);
        _swap(afterPool, afterList[0], afterList[1], 1e18, true);
        assertEq(afterHook.beforeCount(), 0, "beforeSwap still never called");
        assertEq(afterHook.afterCount(), 1, "reverted afterSwap ignored");

        // Before-only: an approved hook reverting `Blocked()` gives `HookBlocked`, and its
        // `afterSwap` is never called in either case.
        (IndexPool beforePool, OneSidedHook beforeHook) = _oneSided(1, 1_000_000);
        assertTrue(beforePool.callsBefore(), "before-only callsBefore");
        assertFalse(beforePool.callsAfter(), "before-only callsAfter");
        address[] memory beforeList = beforePool.tokens();
        beforeHook.setBlock(true, false);
        vm.expectRevert(IndexPool.HookBlocked.selector);
        _swap(beforePool, beforeList[0], beforeList[1], 1e18, true);
        assertEq(beforeHook.afterCount(), 0, "afterSwap never called on block");
        beforeHook.setBlock(false, false);
        _swap(beforePool, beforeList[0], beforeList[1], 1e18, true);
        assertEq(beforeHook.beforeCount(), 1, "beforeSwap called");
        assertEq(beforeHook.afterCount(), 0, "afterSwap never called");

        // Both-mode: behaves as before.
        (IndexPool bothPool, OneSidedHook bothHook) = _oneSided(0, 1_000_000);
        assertTrue(bothPool.callsBefore(), "both callsBefore");
        assertTrue(bothPool.callsAfter(), "both callsAfter");
        address[] memory bothList = bothPool.tokens();
        bothHook.setBlock(true, false);
        vm.expectRevert(IndexPool.HookBlocked.selector);
        _swap(bothPool, bothList[0], bothList[1], 1e18, true);
        assertEq(bothHook.afterCount(), 0, "afterSwap skipped when blocked");
        bothHook.setBlock(false, true);
        _swap(bothPool, bothList[0], bothList[1], 1e18, true);
        assertEq(bothHook.beforeCount(), 1, "beforeSwap ran");
        assertEq(bothHook.afterCount(), 0, "afterSwap revert ignored");
        bothHook.setBlock(false, false);
        _swap(bothPool, bothList[0], bothList[1], 1e18, true);
        assertEq(bothHook.beforeCount(), 2, "beforeSwap ran again");
        assertEq(bothHook.afterCount(), 1, "afterSwap ran");
    }

    // ---------------------------------------------------------------- doubtful answers

    function testDoubtfulHookBehaviorsKeepBothCalls() public {
        _assertDoubtful(DoubtfulCallsHook.Kind.Revert, 0);
        _assertDoubtful(DoubtfulCallsHook.Kind.Burn, 0);

        // Uses 40,000 gas and then answers 1: exceeds `CALLS_GAS`, so the pool keeps both.
        DoubtfulCallsHook slow = new DoubtfulCallsHook(DoubtfulCallsHook.Kind.SlowOne, 0);
        assertEq(slow.indexHookCalls(), 1, "slow hook answers 1 with enough gas");
        IndexPool slowPool = _startWithHook(address(slow), 1_000_000);
        _assertBothCallsRun(slowPool, slow);

        // Tries to write state during the constructor probe: staticcall rejects it.
        DoubtfulCallsHook writer = new DoubtfulCallsHook(DoubtfulCallsHook.Kind.WriteState, 0);
        IndexPool writerPool = _startWithHook(address(writer), 1_000_000);
        assertEq(writer.written(), 0, "probe cannot write state");
        _assertBothCallsRun(writerPool, writer);
    }

    function testBurningProbeCostsAtMostCallsGasExtra() public {
        address[] memory list = _tokens(_same(18, 2));
        uint256[] memory weights = _equal(2);
        OneSidedHook fast = new OneSidedHook(0);
        DoubtfulCallsHook burner = new DoubtfulCallsHook(DoubtfulCallsHook.Kind.Burn, 0);
        factory.setHookApproved(address(fast), 1_000_000);
        factory.setHookApproved(address(burner), 1_000_000);

        // Measure both creations from the same state snapshot so token warmth is identical.
        uint256 snapshot = vm.snapshotState();
        uint256 start = gasleft();
        IndexPool basePool =
            IndexPool(factory.create("I", "I", list, weights, FEE, address(fast), 1_000_000));
        uint256 baseGas = start - gasleft();
        vm.revertToState(snapshot);

        start = gasleft();
        IndexPool burnPool =
            IndexPool(factory.create("I", "I", list, weights, FEE, address(burner), 1_000_000));
        uint256 burnGas = start - gasleft();

        assertTrue(burnPool.callsBefore(), "burning probe keeps callsBefore");
        assertTrue(burnPool.callsAfter(), "burning probe keeps callsAfter");
        assertLe(burnGas, baseGas + basePool.CALLS_GAS() + 10_000, "extra gas bounded");
    }

    function testUnexpectedValuesAndHighBitsKeepBothCalls() public {
        uint256[6] memory values = [
            uint256(0),
            uint256(3),
            uint256(7),
            (uint256(1) << 255) | 1,
            (uint256(1) << 8) | 1,
            (uint256(1) << 8) | 2
        ];
        for (uint256 index; index < values.length; index++) {
            (IndexPool pool, OneSidedHook hook) = _oneSided(values[index], 1_000_000);
            assertTrue(pool.callsBefore(), "unexpected answer keeps callsBefore");
            assertTrue(pool.callsAfter(), "unexpected answer keeps callsAfter");
            address[] memory list = pool.tokens();
            _swap(pool, list[0], list[1], 1e18, true);
            assertEq(hook.beforeCount(), 1, "beforeSwap ran");
            assertEq(hook.afterCount(), 1, "afterSwap ran");
        }
    }

    function testWrongReturnLengthsAndCodelessHookKeepBothCalls() public {
        uint256[6] memory lengths =
            [uint256(0), uint256(3), uint256(7), uint256(64), uint256(4_096), uint256(100_000)];
        for (uint256 index; index < lengths.length; index++) {
            _assertDoubtful(DoubtfulCallsHook.Kind.RawBytes, lengths[index]);
        }

        // A hook address with no code gets both calls and still swaps cleanly.
        address codeless = makeAddr("codeless");
        IndexPool pool = _startWithHook(codeless, 1_000_000);
        assertTrue(pool.callsBefore(), "codeless hook keeps callsBefore");
        assertTrue(pool.callsAfter(), "codeless hook keeps callsAfter");
        address[] memory list = pool.tokens();
        (, uint256 quoted) = pool.quoteSwap(list[0], list[1], 1e18, true);
        (, uint256 got) = _swap(pool, list[0], list[1], 1e18, true);
        assertEq(got, quoted, "codeless hook swap matches quote");
    }

    // ---------------------------------------------------------------- immutability & edges

    function testAnswerChangeLeavesExistingPoolAlone() public {
        OneSidedHook hook = new OneSidedHook(1);
        IndexPool first = _startWithHook(address(hook), 1_000_000);
        assertTrue(first.callsBefore(), "first pool callsBefore");
        assertFalse(first.callsAfter(), "first pool callsAfter");

        hook.setAnswer(2);
        assertTrue(first.callsBefore(), "first pool callsBefore unchanged");
        assertFalse(first.callsAfter(), "first pool callsAfter unchanged");
        IndexPool second = _startWithHook(address(hook), 1_000_000);
        assertFalse(second.callsBefore(), "second pool callsBefore");
        assertTrue(second.callsAfter(), "second pool callsAfter");

        hook.setAnswer(0);
        IndexPool third = _startWithHook(address(hook), 1_000_000);
        assertTrue(third.callsBefore(), "third pool callsBefore");
        assertTrue(third.callsAfter(), "third pool callsAfter");

        address[] memory firstList = first.tokens();
        _swap(first, firstList[0], firstList[1], 1e18, true);
        assertEq(hook.beforeCount(), 1, "first pool ran beforeSwap");
        assertEq(hook.afterCount(), 0, "first pool skipped afterSwap");

        hook.resetCounts();
        address[] memory secondList = second.tokens();
        _swap(second, secondList[0], secondList[1], 1e18, true);
        assertEq(hook.beforeCount(), 0, "second pool skipped beforeSwap");
        assertEq(hook.afterCount(), 1, "second pool ran afterSwap");

        hook.resetCounts();
        address[] memory thirdList = third.tokens();
        _swap(third, thirdList[0], thirdList[1], 1e18, true);
        assertEq(hook.beforeCount(), 1, "third pool ran beforeSwap");
        assertEq(hook.afterCount(), 1, "third pool ran afterSwap");
    }

    function testNoHookPoolHasBothFlagsFalseAndSwapsAsBefore() public {
        IndexPool pool = _pool(_same(18, 2), _equal(2), 1e6, address(0), 0);
        assertEq(pool.hook(), address(0), "no hook");
        assertFalse(pool.callsBefore(), "no hook callsBefore");
        assertFalse(pool.callsAfter(), "no hook callsAfter");
        address[] memory list = pool.tokens();
        (, uint256 quoted) = pool.quoteSwap(list[0], list[1], 1e18, true);
        (, uint256 got) = _swap(pool, list[0], list[1], 1e18, true);
        assertEq(got, quoted, "hookless swap matches quote");
        // A hookless swap does not run the `SWAP_GAS` entry check.
        bytes memory data = abi.encodeCall(
            IndexPool.swap, (list[1], list[0], 1e18, true, 0, address(this), FAR)
        );
        (bool ok,) = address(pool).call{ gas: pool.SWAP_GAS() - 1 }(data);
        assertTrue(ok, "hookless swap passes below SWAP_GAS");
        _assertSolvent(pool, _none());
    }

    function testRealIndexBalancerHasBothFlagsTrue() public {
        IPoolManager manager = IPoolManager(makeAddr("poolManager"));
        IMetricFactory metricFactory = IMetricFactory(makeAddr("metricFactory"));
        IndexMetric metric = new IndexMetric(metricFactory);
        IndexSettings settings = new IndexSettings(manager, factory, metric);
        address planner = vm.deployCode(
            "IndexPlanner.sol:IndexPlanner", abi.encode(manager, factory, metric)
        );
        address balancer = vm.deployCode(
            "IndexBalancer.sol:IndexBalancer",
            abi.encode(manager, factory, metric, settings, planner)
        );
        IndexPool pool = _startWithHook(balancer, 7_000_000);
        assertEq(pool.hook(), balancer, "hook is balancer");
        assertTrue(pool.hookApproved(), "balancer approved");
        assertEq(pool.hookGas(), 7_000_000, "balancer allowance");
        assertTrue(pool.callsBefore(), "balancer callsBefore");
        assertTrue(pool.callsAfter(), "balancer callsAfter");
    }

    function testHookOwnSwapIsNotHookedAgainInEachMode() public {
        _checkHookOwnSwap(1);
        _checkHookOwnSwap(2);
        _checkHookOwnSwap(0);
    }

    // ---------------------------------------------------------------- helpers

    function _checkGasBoundary(uint32 allowance, uint256 mode) internal {
        (IndexPool pool, OneSidedHook hook) = _oneSided(mode, allowance);
        assertEq(pool.callsBefore(), mode != 2, "callsBefore matches mode");
        assertEq(pool.callsAfter(), mode != 1, "callsAfter matches mode");

        address[] memory list = pool.tokens();
        bytes memory data = abi.encodeCall(
            IndexPool.swap, (list[0], list[1], 1e18, true, 0, address(this), FAR)
        );

        // Search with a hook that burns its entire allowance.
        hook.setBurn(true);
        uint256 high = _searchMinGas(pool, data, 100_000, 30_000_000);
        uint256 formula = _entryFormula(pool, allowance);
        assertGe(high, formula, "threshold at least formula");
        assertLe(high, formula + 12_000, "threshold within 12000 of formula");

        (bool okLow, bytes memory reason) = _probe(pool, data, high - 1);
        assertFalse(okLow, "one below threshold fails");
        assertEq(bytes4(reason), IndexPool.InsufficientGas.selector, "insufficient gas");

        for (uint256 extra = 1; extra < 6_000_000; extra = extra * 7 + 1) {
            (bool more,) = _probe(pool, data, high + extra);
            assertTrue(more, "more gas never fails");
        }

        _assertGasAtThreshold(pool, hook, data, high, allowance);
    }

    function _assertGasAtThreshold(
        IndexPool pool,
        OneSidedHook hook,
        bytes memory data,
        uint256 high,
        uint32 allowance
    ) internal {
        // At the same threshold with a recording hook, each active call receives full gas.
        hook.setBurn(false);
        (bool okHigh,) = address(pool).call{ gas: high }(data);
        assertTrue(okHigh, "passes at threshold");
        if (pool.callsBefore()) {
            assertEq(hook.beforeCount(), 1, "beforeSwap called once");
            assertGe(hook.beforeGas(), uint256(allowance) - 1000, "beforeSwap full gas");
        } else {
            assertEq(hook.beforeCount(), 0, "beforeSwap not called");
        }
        if (pool.callsAfter()) {
            assertEq(hook.afterCount(), 1, "afterSwap called once");
            assertGe(hook.afterGas(), uint256(allowance) - 1000, "afterSwap full gas");
        } else {
            assertEq(hook.afterCount(), 0, "afterSwap not called");
        }
    }

    function _entryFormula(IndexPool pool, uint32 allowance) internal view returns (uint256) {
        uint256 callGas = uint256(allowance) * 64 / 63 + pool.HOOK_CALL_GAS();
        uint256 calls;
        if (pool.callsBefore()) calls++;
        if (pool.callsAfter()) calls++;
        return calls * callGas + pool.SWAP_GAS();
    }

    function _checkHookOwnSwap(uint256 mode) internal {
        uint32 allowance = _isAmsterdam() ? 4_000_000 : 1_000_000;
        (IndexPool pool, OneSidedHook hook) = _oneSided(mode, allowance);
        bool expectBefore = mode != 2;
        bool expectAfter = mode != 1;
        address[] memory list = pool.tokens();

        // Direct swap by the hook itself calls neither side.
        hook.swapAsHook(list[0], list[1], 1e18);
        assertEq(hook.beforeCount(), 0, "direct hook swap skips beforeSwap");
        assertEq(hook.afterCount(), 0, "direct hook swap skips afterSwap");

        // Swapping from inside the active hook call(s) must not re-invoke the hook.
        hook.setInnerSwap(expectBefore, expectAfter);
        _swap(pool, list[0], list[1], 1e18, true);
        uint256 expectedSwaps;
        if (expectBefore) expectedSwaps++;
        if (expectAfter) expectedSwaps++;
        assertEq(hook.innerSwaps(), expectedSwaps, "inner hook swaps ran");
        assertEq(hook.beforeCount(), expectBefore ? 1 : 0, "not hooked again before");
        assertEq(hook.afterCount(), expectAfter ? 1 : 0, "not hooked again after");
        _assertSolvent(pool, _none());
    }

    function _assertDoubtful(DoubtfulCallsHook.Kind kind, uint256 rawLen) internal {
        DoubtfulCallsHook hook = new DoubtfulCallsHook(kind, rawLen);
        IndexPool pool = _startWithHook(address(hook), 1_000_000);
        _assertBothCallsRun(pool, hook);
    }

    function _assertBothCallsRun(IndexPool pool, DoubtfulCallsHook hook) internal {
        assertTrue(pool.callsBefore(), "doubtful hook keeps callsBefore");
        assertTrue(pool.callsAfter(), "doubtful hook keeps callsAfter");
        address[] memory list = pool.tokens();
        _swap(pool, list[0], list[1], 1e18, true);
        assertEq(hook.beforeCount(), 1, "doubtful hook beforeSwap ran");
        assertEq(hook.afterCount(), 1, "doubtful hook afterSwap ran");
    }

    function _oneSided(uint256 answer, uint32 allowance)
        internal
        returns (IndexPool pool, OneSidedHook hook)
    {
        hook = new OneSidedHook(answer);
        pool = _startWithHook(address(hook), allowance);
        _fundAll(address(hook), pool, 1e40);
        hook.setPool(pool);
    }

    function _startWithHook(address hook, uint32 allowance) internal returns (IndexPool pool) {
        pool = _create(_tokens(_same(18, 2)), _equal(2), FEE, hook, allowance);
        uint256[] memory units = new uint256[](2);
        units[0] = 1e6;
        units[1] = 1e6;
        _start(pool, units, 1e24);
        _fundAll(address(this), pool, 1e40);
    }

    function _searchMinGas(IndexPool pool, bytes memory data, uint256 low, uint256 high)
        internal
        returns (uint256)
    {
        (bool okTop,) = _probe(pool, data, high);
        assertTrue(okTop, "upper gas bound passes");
        while (low + 1 < high) {
            uint256 middle = (low + high) / 2;
            (bool ok,) = _probe(pool, data, middle);
            if (ok) high = middle;
            else low = middle;
        }
        return high;
    }

    function _probe(IndexPool pool, bytes memory data, uint256 gas)
        internal
        returns (bool ok, bytes memory reason)
    {
        uint256 snapshot = vm.snapshotState();
        (ok, reason) = address(pool).call{ gas: gas }(data);
        vm.revertToState(snapshot);
    }
}
