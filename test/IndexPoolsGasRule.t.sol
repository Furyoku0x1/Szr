// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexPoolsHooksBase, PoolsHook } from "./utils/IndexPoolsHookMocks.sol";

/// @notice Both sides of `full = hookGas * 64 / 63 + HOOK_CALL_GAS`, measured by calling the
/// swap with an explicit gas amount so the test sets `gasleft()` at each hook call.
contract IndexPoolsGasRuleTest is IndexPoolsHooksBase {
    uint32 internal H;

    function setUp() public override {
        super.setUp();
        H = gasSmall;
    }
    uint256 internal constant RICH = 2_000_000;

    PoolsHook internal hook;
    bytes internal data;

    /// A started pool on a fresh hook with the given one-sided answer, warmed up by one swap.
    function _setup(uint256 answer, bool approved) internal {
        hook = _newHook();
        hook.setAnswer(answer);
        (uint256 id, address[] memory list) = _fresh(address(hook), H, approved);
        data = _swapData(_one(id, list, 1e18));
        _probe(data, 30_000_000);
    }

    function _run(PoolsHook.Mode before_, PoolsHook.Mode after_, uint256 gas)
        internal
        returns (bool ok, bytes4 reason)
    {
        hook.setModes(before_, after_);
        bytes memory ret;
        (ok, ret) = _probe(data, gas);
        reason = _selector(ret);
    }

    function _fails(PoolsHook.Mode mode, uint256 gas, bytes4 want, string memory what)
        internal
    {
        (bool ok, bytes4 reason) = _run(mode, mode, gas);
        assertFalse(ok, what);
        assertEq(reason, want, what);
    }

    function _passes(PoolsHook.Mode mode, uint256 gas, string memory what) internal {
        (bool ok,) = _run(mode, mode, gas);
        assertTrue(ok, what);
    }

    // ---------------------------------------------------------------- unapproved

    function testUnapprovedShortOfFullAtTheBeforeCall() public {
        _setup(1, false);
        uint256 edge = _search(data, 100_000, 10_000_000);
        uint256 full = _full(H);
        assertGe(edge, full, "needs the full allowance on hand");
        assertLt(edge, full + (amsterdam ? 1_500_000 : 250_000), "and little else");
        (bool ok, bytes4 reason) = _run(PoolsHook.Mode.Record, PoolsHook.Mode.Record, edge - 1);
        assertFalse(ok, "one short fails");
        assertEq(reason, IndexPoolsState.InsufficientGas.selector, "InsufficientGas");
        (ok,) = address(pools).call{ gas: edge }(data);
        assertTrue(ok, "at the edge it passes");
        assertEq(hook.beforeCount(), 1, "before ran");
        assertEq(hook.afterCount(), 0, "after is not asked for");
        assertLe(hook.beforeGas(), H, "exactly the allowance, no more");
        assertGe(hook.beforeGas(), H - 2000, "and not less");
    }

    function testUnapprovedShortOfFullAtTheAfterCall() public {
        _setup(1, false);
        uint256 beforeEdge = _search(data, 100_000, 10_000_000);
        _setup(2, false);
        uint256 afterEdge = _search(data, 100_000, 10_000_000);
        assertGt(afterEdge, beforeEdge, "the after call comes later, so needs more");
        _fails(
            PoolsHook.Mode.Record,
            beforeEdge,
            IndexPoolsState.InsufficientGas.selector,
            "after only"
        );
        _fails(
            PoolsHook.Mode.Record,
            afterEdge - 1,
            IndexPoolsState.InsufficientGas.selector,
            "after edge"
        );
        _passes(PoolsHook.Mode.Record, afterEdge, "after edge passes");
        (bool ok,) = address(pools).call{ gas: afterEdge }(data);
        assertTrue(ok, "real call");
        assertEq(hook.beforeCount(), 0, "no before asked for");
        assertEq(hook.afterCount(), 1, "after ran");
        assertLe(hook.afterGas(), H, "exactly the allowance");
        assertGe(hook.afterGas(), H - 2000, "and not less");
        _setup(0, false);
        _fails(
            PoolsHook.Mode.Record,
            beforeEdge,
            IndexPoolsState.InsufficientGas.selector,
            "both, short"
        );
    }

    function testUnapprovedWithFullOnHandAtBothCallsSucceedsWhateverItDoes() public {
        _setup(0, false);
        hook.setMode(PoolsHook.Mode.Burn);
        uint256 edge = _search(data, 100_000, 30_000_000);
        assertGt(edge, 2 * uint256(H), "two burned allowances at least");
        _fails(PoolsHook.Mode.Burn, edge - 1, IndexPoolsState.InsufficientGas.selector, "short");
        PoolsHook.Mode[4] memory modes = [
            PoolsHook.Mode.Burn,
            PoolsHook.Mode.Revert,
            PoolsHook.Mode.HugeRevert,
            PoolsHook.Mode.Huge
        ];
        for (uint256 i; i < modes.length; i++) {
            _passes(modes[i], edge, "full on hand at both: passes");
            _passes(modes[i], edge + 3_000_000, "and with room to spare");
        }
    }

    // ---------------------------------------------------------------- approved, before

    function testApprovedShortOfFullAtTheBeforeCall() public {
        _setup(1, true);
        hook.setMode(PoolsHook.Mode.Revert);
        uint256 edge = _search(data, 100_000, 10_000_000);
        assertGe(edge, _full(H), "the edge is the full allowance");
        uint256 short = edge - 1;
        bytes4 insufficient = IndexPoolsState.InsufficientGas.selector;
        _fails(PoolsHook.Mode.Revert, short, insufficient, "revert");
        _fails(PoolsHook.Mode.Other, short, insufficient, "other error");
        _fails(PoolsHook.Mode.HugeRevert, short, insufficient, "huge revert");
        _fails(PoolsHook.Mode.BlockLong, short, insufficient, "blocked with extra bytes");
        _fails(PoolsHook.Mode.Burn, short, insufficient, "out of gas");
        _fails(PoolsHook.Mode.Block, short, IndexPoolsState.HookBlocked.selector, "blocked");
        _passes(PoolsHook.Mode.Record, short, "a hook that succeeds");
        _passes(PoolsHook.Mode.Huge, short, "huge return data");
        _passes(PoolsHook.Mode.Revert, edge, "full on hand: failure ignored");
        _passes(PoolsHook.Mode.Other, edge, "full on hand: other ignored");
        _passes(PoolsHook.Mode.Burn, edge + RICH, "full on hand: burning ignored");
        _fails(
            PoolsHook.Mode.Block,
            edge + RICH,
            IndexPoolsState.HookBlocked.selector,
            "still blocks"
        );
    }

    function testApprovedShortOfFullHookGetsAllTheGasThereIs() public {
        _setup(1, true);
        hook.setMode(PoolsHook.Mode.Revert);
        uint256 edge = _search(data, 100_000, 10_000_000);
        hook.setMode(PoolsHook.Mode.Record);
        (bool ok,) = address(pools).call{ gas: edge - 1 }(data);
        assertTrue(ok, "short, hook succeeds, swap succeeds");
        assertEq(hook.beforeCount(), 1, "hook ran");
        assertGt(hook.beforeGas(), H, "more than its allowance: all there is");
        (ok,) = address(pools).call{ gas: edge + RICH }(data);
        assertTrue(ok, "rich");
        assertEq(hook.beforeCount(), 2, "hook ran again");
        assertLe(hook.beforeGas(), H, "exactly its allowance when rich");
        assertGe(hook.beforeGas(), H - 2000, "and not less");
    }

    // ---------------------------------------------------------------- approved, after

    function testApprovedShortOfFullAtTheAfterCall() public {
        _setup(2, true);
        hook.setMode(PoolsHook.Mode.Revert);
        uint256 edge = _search(data, 100_000, 10_000_000);
        uint256 short = edge - 1;
        bytes4 insufficient = IndexPoolsState.InsufficientGas.selector;
        _fails(PoolsHook.Mode.Revert, short, insufficient, "revert");
        _fails(PoolsHook.Mode.Other, short, insufficient, "other error");
        _fails(PoolsHook.Mode.Burn, short, insufficient, "out of gas");
        _fails(PoolsHook.Mode.Block, short, insufficient, "Blocked from after is a failure");
        _passes(PoolsHook.Mode.Record, short, "a hook that succeeds");
        _passes(PoolsHook.Mode.Revert, edge, "full on hand: failure ignored");
        _passes(PoolsHook.Mode.Block, edge + RICH, "full on hand: Blocked from after ignored");
        _passes(PoolsHook.Mode.Burn, edge + RICH, "full on hand: burning ignored");
        hook.setMode(PoolsHook.Mode.Record);
        (bool ok,) = address(pools).call{ gas: short }(data);
        assertTrue(ok, "real call");
        assertGt(hook.afterGas(), H, "all the gas there is");
    }

    function testApprovedStrictAtTheAfterCallOnlyWhenBeforeHadFull() public {
        _setup(0, true);
        PoolsHook.Mode record = PoolsHook.Mode.Record;
        PoolsHook.Mode revert_ = PoolsHook.Mode.Revert;
        hook.setModes(record, revert_);
        uint256 edge = _search(data, 100_000, 10_000_000);
        (bool ok, bytes4 reason) = _run(record, revert_, edge - 1);
        assertFalse(ok, "short at the after call");
        assertEq(reason, IndexPoolsState.InsufficientGas.selector, "InsufficientGas");
        (ok,) = _run(record, record, edge - 1);
        assertTrue(ok, "an after hook that succeeds");
        hook.setModes(record, record);
        (ok,) = address(pools).call{ gas: edge - 1 }(data);
        assertTrue(ok, "real call");
        assertLe(hook.beforeGas(), H, "before had the full allowance: exactly hookGas");
        assertGt(hook.afterGas(), H, "after was short: all there is");
    }

    // ---------------------------------------------------------------- eight hooked pools

    function testEightUnapprovedBurningHooksNeedFullAtEachCall() public {
        address[] memory list = _tokens(_same(18, 2));
        IndexPools.Step[] memory steps = new IndexPools.Step[](8);
        for (uint256 i; i < 8; i++) {
            PoolsHook each = _newHook();
            each.setMode(PoolsHook.Mode.Burn);
            uint256 id = _make(list, address(each), 200_000, false);
            steps[i] = IndexPools.Step(id, list[i % 2], list[1 - (i % 2)], 1e18, true, 0);
        }
        bytes memory call_ = _swapData(steps);
        _probe(call_, 30_000_000);
        (bool ok, bytes memory ret) = _probe(call_, 30_000_000);
        assertTrue(ok, "plenty of gas: sixteen burned calls and a swap");
        (ok, ret) = _probe(call_, 1_000_000);
        assertFalse(ok, "short");
        assertEq(_selector(ret), IndexPoolsState.InsufficientGas.selector, "InsufficientGas");
    }
}
