// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import {
    HookCall,
    HookLog,
    IndexPoolsHooksBase,
    PoolsDoubtfulHook,
    PoolsHook,
    PoolsPlainHook
} from "./utils/IndexPoolsHookMocks.sol";

/// @notice What the singleton passes to a pool's hook, in what order, and for which steps.
contract IndexPoolsHooksTest is IndexPoolsHooksBase {
    uint32 internal GAS;

    function setUp() public override {
        super.setUp();
        GAS = gasBig;
    }

    // ---------------------------------------------------------------- arguments

    function testArgumentsExactInAndOut() public {
        _checkArguments(true);
        _checkArguments(false);
    }

    function _checkArguments(bool exactIn) internal {
        PoolsHook hook = _newHook();
        hook.setRecordFull(true);
        (uint256 id, address[] memory list) = _fresh(address(hook), GAS, true);
        _fundAll(alice, list, 1e30);
        uint256 initial = pools.balances(id)[0];
        IndexPools.Step[] memory steps = _singleStep(id, list[0], list[1], 1e18, exactIn);
        (uint256[] memory ins, uint256[] memory outs) = _swapAs(alice, steps);
        assertEq(hook.recordedLength(), 2, "two calls");
        HookCall memory first = hook.recordedCall(0);
        HookCall memory second = hook.recordedCall(1);
        assertTrue(first.before, "first is before");
        assertFalse(second.before, "second is after");
        _checkCall(first, id, list);
        _checkCall(second, id, list);
        assertEq(first.amountIn + first.amountOut, 0, "no amounts before");
        assertEq(first.bal0, initial, "before sees the old books");
        assertEq(second.amountIn, ins[0], "after amountIn");
        assertEq(second.amountOut, outs[0], "after amountOut");
        assertEq(second.bal0, pools.balances(id)[0], "after sees the new books");
        assertTrue(second.bal0 != initial, "the swap moved the books");
    }

    function _checkCall(HookCall memory call_, uint256 id, address[] memory list)
        internal
        view
    {
        assertEq(call_.id, id, "id");
        assertEq(call_.caller, address(pools), "caller");
        assertEq(call_.sender, alice, "sender");
        assertEq(call_.tokenIn, list[0], "tokenIn");
        assertEq(call_.tokenOut, list[1], "tokenOut");
    }

    // ---------------------------------------------------------------- order

    function testEightHookedPoolsAllBeforesThenAllAfters() public {
        HookLog log = new HookLog();
        address[] memory list = _tokens(_same(18, 2));
        uint256[] memory ids = new uint256[](8);
        PoolsHook[] memory hooks = new PoolsHook[](8);
        for (uint256 i; i < 8; i++) {
            hooks[i] = _newHook();
            hooks[i].setLog(log);
            ids[i] = _make(list, address(hooks[i]), GAS, true);
        }
        // A permutation, so step order differs from pool order.
        IndexPools.Step[] memory steps = new IndexPools.Step[](8);
        uint256[] memory initial = new uint256[](8);
        for (uint256 i; i < 8; i++) {
            uint256 pick = (i * 3) % 8;
            bool flip = i % 2 == 1;
            steps[i] = IndexPools.Step(
                ids[pick], list[flip ? 1 : 0], list[flip ? 0 : 1], 1e18 * (i + 1), true, 0
            );
            initial[i] = pools.balances(ids[pick])[0];
        }
        (uint256[] memory ins, uint256[] memory outs) = pools.swap(steps, address(this), FAR);
        assertEq(log.length(), 16, "sixteen calls");
        for (uint256 i; i < 8; i++) {
            HookCall memory entry = log.get(i);
            assertTrue(entry.before, "befores first");
            assertEq(entry.id, steps[i].id, "before in step order");
            assertEq(entry.bal0, initial[i], "before sees untouched books");
            HookCall memory later = log.get(8 + i);
            assertFalse(later.before, "afters last");
            assertEq(later.id, steps[i].id, "after in step order");
            assertEq(later.amountIn, ins[i], "after amountIn");
            assertEq(later.amountOut, outs[i], "after amountOut");
            assertEq(later.bal0, pools.balances(steps[i].id)[0], "after sees final books");
        }
        for (uint256 i; i < 8; i++) {
            assertEq(hooks[i].beforeCount(), 1, "each hook before once");
            assertEq(hooks[i].afterCount(), 1, "each hook after once");
        }
    }

    function testRepeatedPoolCallsItsHookPerStep() public {
        HookLog log = new HookLog();
        PoolsHook hook = _newHook();
        hook.setLog(log);
        (uint256 id, address[] memory list) = _fresh(address(hook), GAS, true);
        uint256 initial = pools.balances(id)[0];
        IndexPools.Step[] memory steps = new IndexPools.Step[](3);
        steps[0] = IndexPools.Step(id, list[0], list[1], 3e18, true, 0);
        steps[1] = IndexPools.Step(id, list[1], list[0], 1e18, true, 0);
        steps[2] = IndexPools.Step(id, list[0], list[1], pools.CHAIN(), true, 0);
        (uint256[] memory ins, uint256[] memory outs) = pools.swap(steps, address(this), FAR);
        uint256 last = pools.balances(id)[0];
        assertTrue(last != initial, "books moved");
        assertEq(hook.beforeCount(), 3, "before per step");
        assertEq(hook.afterCount(), 3, "after per step");
        assertEq(log.length(), 6, "six calls");
        for (uint256 i; i < 3; i++) {
            HookCall memory entry = log.get(i);
            assertTrue(entry.before, "befores first");
            assertEq(entry.bal0, initial, "every before sees the untouched books");
            HookCall memory later = log.get(3 + i);
            assertFalse(later.before, "afters last");
            assertEq(later.bal0, last, "every after sees the final books");
            assertEq(later.amountIn, ins[i], "per-step amountIn");
            assertEq(later.amountOut, outs[i], "per-step amountOut");
            assertEq(later.tokenIn, steps[i].tokenIn, "per-step tokenIn");
            assertEq(entry.tokenOut, steps[i].tokenOut, "per-step tokenOut");
        }
    }

    function testTwoHooksInterleavedStepsKeepStepOrder() public {
        HookLog log = new HookLog();
        address[] memory list = _tokens(_same(18, 2));
        PoolsHook one = _newHook();
        PoolsHook two = _newHook();
        one.setLog(log);
        two.setLog(log);
        uint256 idOne = _make(list, address(one), GAS, true);
        uint256 idTwo = _make(list, address(two), GAS, true);
        IndexPools.Step[] memory steps = new IndexPools.Step[](3);
        steps[0] = IndexPools.Step(idOne, list[0], list[1], 1e18, true, 0);
        steps[1] = IndexPools.Step(idTwo, list[0], list[1], 1e18, true, 0);
        steps[2] = IndexPools.Step(idOne, list[1], list[0], 1e18, true, 0);
        pools.swap(steps, address(this), FAR);
        uint256[6] memory expected = [idOne, idTwo, idOne, idOne, idTwo, idOne];
        assertEq(log.length(), 6, "six calls");
        for (uint256 i; i < 6; i++) {
            assertEq(log.get(i).id, expected[i], "call order");
            assertEq(log.get(i).before, i < 3, "before then after");
        }
        assertEq(one.beforeCount(), 2, "first hook twice");
        assertEq(two.beforeCount(), 1, "second hook once");
    }

    // ---------------------------------------------------------------- the hook as sender

    function testHookAsSenderMakesNoHookCallsAndPaysTheFee() public {
        PoolsHook hook = _newHook();
        (uint256 id, address[] memory list) = _fresh(address(hook), GAS, true);
        IndexPools.Step[] memory steps = _one(id, list, 1e18);
        (, uint256 quoted) = pools.quoteSwap(id, list[0], list[1], 1e18, true);
        bytes memory data = abi.encodeCall(IndexPools.swap, (steps, address(hook), FAR));
        (bool ok, bytes memory ret) = hook.asHook(data);
        assertTrue(ok, "the hook's own swap works");
        (, uint256[] memory outs) = abi.decode(ret, (uint256[], uint256[]));
        assertEq(outs[0], quoted, "same amount as anyone gets, fee included");
        assertEq(hook.beforeCount() + hook.afterCount(), 0, "no hook calls for its own swap");
        assertGt(pools.feesPerShare(id, list[0]), 0, "holders were paid the fee");
        assertGt(pools.owed(list[0]), 0, "the protocol took its cut");
    }

    function testHookAsSenderStillCallsOtherPoolsHooks() public {
        PoolsHook mine = _newHook();
        PoolsHook other = _newHook();
        other.setRecordFull(true);
        (uint256 idMine, address[] memory list) = _fresh(address(mine), GAS, true);
        uint256 idOther = _make(list, address(other), GAS, true);
        IndexPools.Step[] memory steps = new IndexPools.Step[](2);
        steps[0] = IndexPools.Step(idMine, list[0], list[1], 1e18, true, 0);
        steps[1] = IndexPools.Step(idOther, list[0], list[1], 1e18, true, 0);
        bytes memory data = abi.encodeCall(IndexPools.swap, (steps, address(mine), FAR));
        (bool ok,) = mine.asHook(data);
        assertTrue(ok, "swap works");
        assertEq(mine.beforeCount() + mine.afterCount(), 0, "own pool: no calls");
        assertEq(other.beforeCount(), 1, "other pool: before");
        assertEq(other.afterCount(), 1, "other pool: after");
        assertEq(other.recordedCall(0).sender, address(mine), "sender is the hook");
    }

    // ---------------------------------------------------------------- one-sided hooks

    function testOneSidedAnswers() public {
        _checkAnswer(1, true, false);
        _checkAnswer(2, false, true);
        _checkAnswer(0, true, true);
    }

    function testUnexpectedAnswersKeepBothCalls() public {
        uint256[6] memory values = [
            uint256(3),
            uint256(7),
            uint256(2 ** 255) | 1,
            uint256(257),
            uint256(258),
            type(uint256).max
        ];
        for (uint256 i; i < values.length; i++) {
            _checkAnswer(values[i], true, true);
        }
    }

    function _checkAnswer(uint256 answer, bool before_, bool after_) internal {
        PoolsHook hook = _newHook();
        hook.setAnswer(answer);
        (uint256 id, address[] memory list) = _fresh(address(hook), GAS, true);
        assertEq(pools.pool(id).callsBefore, before_, "callsBefore flag");
        assertEq(pools.pool(id).callsAfter, after_, "callsAfter flag");
        pools.swap(_one(id, list, 1e18), address(this), FAR);
        assertEq(hook.beforeCount(), before_ ? 1 : 0, "before calls");
        assertEq(hook.afterCount(), after_ ? 1 : 0, "after calls");
    }

    function testMissingFunctionKeepsBothCalls() public {
        PoolsPlainHook plain = new PoolsPlainHook();
        (uint256 id, address[] memory list) = _fresh(address(plain), GAS, true);
        assertTrue(pools.pool(id).callsBefore, "callsBefore");
        assertTrue(pools.pool(id).callsAfter, "callsAfter");
        pools.swap(_one(id, list, 1e18), address(this), FAR);
        assertEq(plain.beforeCount(), 1, "before ran");
        assertEq(plain.afterCount(), 1, "after ran");
    }

    function testCodelessHookKeepsBothCallsAndSwapsCleanly() public {
        address codeless = makeAddr("codeless");
        (uint256 id, address[] memory list) = _fresh(codeless, GAS, true);
        assertTrue(pools.pool(id).callsBefore, "callsBefore");
        assertTrue(pools.pool(id).callsAfter, "callsAfter");
        (, uint256 quoted) = pools.quoteSwap(id, list[0], list[1], 1e18, true);
        (, uint256[] memory outs) = pools.swap(_one(id, list, 1e18), address(this), FAR);
        assertEq(outs[0], quoted, "swap matches its quote");
    }

    function testDoubtfulAnswersKeepBothCalls() public {
        _checkDoubtful(PoolsDoubtfulHook.Kind.Revert, 0);
        _checkDoubtful(PoolsDoubtfulHook.Kind.Burn, 0);
        _checkDoubtful(PoolsDoubtfulHook.Kind.SlowOne, 0);
        uint256[6] memory lengths = [uint256(0), 3, 7, 64, 4096, 100_000];
        for (uint256 i; i < lengths.length; i++) {
            _checkDoubtful(PoolsDoubtfulHook.Kind.RawBytes, lengths[i]);
        }
    }

    function testProbeCannotWriteState() public {
        PoolsDoubtfulHook writer = new PoolsDoubtfulHook(PoolsDoubtfulHook.Kind.WriteState, 0);
        _checkDoubtful(PoolsDoubtfulHook.Kind.WriteState, 0);
        (uint256 id,) = _fresh(address(writer), GAS, true);
        assertEq(writer.written(), 0, "the probe is a static call");
        assertTrue(pools.pool(id).callsBefore, "keeps both");
    }

    function _checkDoubtful(PoolsDoubtfulHook.Kind kind, uint256 rawLen) internal {
        PoolsDoubtfulHook hook = new PoolsDoubtfulHook(kind, rawLen);
        (uint256 id, address[] memory list) = _fresh(address(hook), GAS, true);
        assertTrue(pools.pool(id).callsBefore, "doubtful keeps callsBefore");
        assertTrue(pools.pool(id).callsAfter, "doubtful keeps callsAfter");
        pools.swap(_one(id, list, 1e18), address(this), FAR);
        assertEq(hook.beforeCount(), 1, "before ran");
        assertEq(hook.afterCount(), 1, "after ran");
    }

    function testBurningProbeCostsAtMostCallsGasExtra() public {
        address[] memory list = _tokens(_same(18, 2));
        PoolsHook fast = _newHook();
        PoolsDoubtfulHook burner = new PoolsDoubtfulHook(PoolsDoubtfulHook.Kind.Burn, 0);
        pools.setHookApproved(address(fast), GAS);
        pools.setHookApproved(address(burner), GAS);
        uint256[] memory weights = _equal(2);
        uint256 snapshot = vm.snapshotState();
        uint256 start = gasleft();
        pools.create("I", "I", list, weights, FEE, address(fast), GAS);
        uint256 baseGas = start - gasleft();
        vm.revertToState(snapshot);
        start = gasleft();
        uint256 id = pools.create("I", "I", list, weights, FEE, address(burner), GAS);
        uint256 burnGas = start - gasleft();
        assertTrue(pools.pool(id).callsBefore, "burning probe keeps callsBefore");
        assertTrue(pools.pool(id).callsAfter, "burning probe keeps callsAfter");
        assertLe(burnGas, baseGas + pools.CALLS_GAS() + 10_000, "extra gas is bounded");
    }

    function testAnswerChangeLeavesExistingPoolsAlone() public {
        PoolsHook hook = _newHook();
        hook.setAnswer(1);
        (uint256 first, address[] memory list) = _fresh(address(hook), GAS, true);
        hook.setAnswer(2);
        uint256 second = _make(list, address(hook), GAS, true);
        hook.setAnswer(0);
        uint256 third = _make(list, address(hook), GAS, true);
        assertTrue(pools.pool(first).callsBefore, "first before");
        assertFalse(pools.pool(first).callsAfter, "first after");
        assertFalse(pools.pool(second).callsBefore, "second before");
        assertTrue(pools.pool(second).callsAfter, "second after");
        assertTrue(pools.pool(third).callsBefore, "third before");
        assertTrue(pools.pool(third).callsAfter, "third after");
        pools.swap(_one(first, list, 1e18), address(this), FAR);
        assertEq(hook.beforeCount() * 10 + hook.afterCount(), 10, "first: before only");
        pools.swap(_one(second, list, 1e18), address(this), FAR);
        assertEq(hook.beforeCount() * 10 + hook.afterCount(), 11, "second: after only");
        pools.swap(_one(third, list, 1e18), address(this), FAR);
        assertEq(hook.beforeCount() * 10 + hook.afterCount(), 22, "third: both");
    }

    function testNoHookPoolHasNoFlags() public {
        address[] memory list = _tokens(_same(18, 2));
        uint256 id = _poolWithTokens(list, _equal(2), _units(1e6, 1e6), FEE);
        IndexPools.PoolInfo memory info = pools.pool(id);
        assertEq(info.hook, address(0), "no hook");
        assertFalse(info.callsBefore, "callsBefore");
        assertFalse(info.callsAfter, "callsAfter");
        assertFalse(info.hookApproved, "approved");
        (, uint256 quoted) = pools.quoteSwap(id, list[0], list[1], 1e18, true);
        (, uint256[] memory outs) = pools.swap(_one(id, list, 1e18), address(this), FAR);
        assertEq(outs[0], quoted, "quote");
    }

    // ---------------------------------------------------------------- blocking by mode

    function testBlockingByMode() public {
        // After-only: a Blocked() before never runs; a reverting after is ignored.
        (PoolsHook onlyAfter, uint256 idA, address[] memory listA) = _sided(2);
        onlyAfter.setModes(PoolsHook.Mode.Block, PoolsHook.Mode.Block);
        pools.swap(_one(idA, listA, 1e18), address(this), FAR);
        assertEq(onlyAfter.beforeCount(), 0, "before never called");
        assertEq(onlyAfter.afterCount(), 0, "reverting after ignored");
        // Before-only: Blocked() before blocks, and after is never called.
        (PoolsHook onlyBefore, uint256 idB, address[] memory listB) = _sided(1);
        onlyBefore.setModes(PoolsHook.Mode.Block, PoolsHook.Mode.Record);
        vm.expectRevert(IndexPoolsState.HookBlocked.selector);
        pools.swap(_one(idB, listB, 1e18), address(this), FAR);
        onlyBefore.setMode(PoolsHook.Mode.Record);
        pools.swap(_one(idB, listB, 1e18), address(this), FAR);
        assertEq(onlyBefore.beforeCount(), 1, "before ran");
        assertEq(onlyBefore.afterCount(), 0, "after never called");
        // Both: only the before refusal blocks.
        (PoolsHook both, uint256 idC, address[] memory listC) = _sided(0);
        both.setModes(PoolsHook.Mode.Record, PoolsHook.Mode.Block);
        pools.swap(_one(idC, listC, 1e18), address(this), FAR);
        assertEq(both.beforeCount(), 1, "before ran");
        assertEq(both.afterCount(), 0, "after refusal ignored");
    }

    function _sided(uint256 answer)
        internal
        returns (PoolsHook hook, uint256 id, address[] memory list)
    {
        hook = _newHook();
        hook.setAnswer(answer);
        (id, list) = _fresh(address(hook), GAS, true);
    }
}
