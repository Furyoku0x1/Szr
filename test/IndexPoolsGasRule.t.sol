// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IIndexPoolsHook } from "../src/interfaces/IIndexPoolsHook.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsHooksBase, PoolsHook } from "./utils/IndexPoolsHookMocks.sol";

/// @notice Verifies the uncapped hook gas model (Uniswap v4 style): hooks receive all
/// available gas with no fixed cap, and any hook revert or OOG bubbles up to revert the swap.
contract IndexPoolsGasRuleTest is IndexPoolsHooksBase {
    uint256 internal constant RICH = 20_000_000;

    PoolsHook internal hook;
    bytes internal data;

    /// A started pool on a fresh approved hook with the given one-sided answer, warmed up.
    function _setup(uint256 answer) internal {
        hook = _newHook();
        hook.setAnswer(answer);
        (uint256 id, address[] memory list) = _fresh(address(hook));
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

    function testBeforeHookGetsAllAvailableGasWithNoCeiling() public {
        _setup(1);
        hook.setMode(PoolsHook.Mode.Record);
        (bool ok,) = address(pools).call{ gas: RICH }(data);
        assertTrue(ok, "swap passes");
        assertEq(hook.beforeCount(), 1, "before ran");
        assertGt(hook.beforeGas(), 15_000_000, "received uncapped gas (> old 8M ceiling)");
    }

    function testAfterHookGetsAllAvailableGasWithNoCeiling() public {
        _setup(2);
        hook.setMode(PoolsHook.Mode.Record);
        (bool ok,) = address(pools).call{ gas: RICH }(data);
        assertTrue(ok, "swap passes");
        assertEq(hook.afterCount(), 1, "after ran");
        assertGt(hook.afterGas(), 15_000_000, "received uncapped gas (> old 8M ceiling)");
    }

    function testBeforeHookRevertsAlwaysBubbleUpEvenWithAmpleGas() public {
        _setup(1);
        (bool ok, bytes4 reason) = _run(PoolsHook.Mode.Block, PoolsHook.Mode.Record, RICH);
        assertFalse(ok, "Block reverts");
        assertEq(reason, IIndexPoolsHook.Blocked.selector, "Blocked bubbles verbatim");

        (ok, reason) = _run(PoolsHook.Mode.Other, PoolsHook.Mode.Record, RICH);
        assertFalse(ok, "Other reverts");
        assertEq(reason, PoolsHook.Other.selector, "Other bubbles verbatim");

        (ok,) = _run(PoolsHook.Mode.Revert, PoolsHook.Mode.Record, RICH);
        assertFalse(ok, "Revert bubbles up");

        (ok,) = _run(PoolsHook.Mode.Burn, PoolsHook.Mode.Record, 5_000_000);
        assertFalse(ok, "OOG reverts the swap");
    }

    function testAfterHookRevertsAlwaysBubbleUpEvenWithAmpleGas() public {
        _setup(2);
        (bool ok, bytes4 reason) = _run(PoolsHook.Mode.Record, PoolsHook.Mode.Block, RICH);
        assertFalse(ok, "Block reverts");
        assertEq(reason, IIndexPoolsHook.Blocked.selector, "Blocked bubbles verbatim");

        (ok, reason) = _run(PoolsHook.Mode.Record, PoolsHook.Mode.Other, RICH);
        assertFalse(ok, "Other reverts");
        assertEq(reason, PoolsHook.Other.selector, "Other bubbles verbatim");

        (ok,) = _run(PoolsHook.Mode.Record, PoolsHook.Mode.Revert, RICH);
        assertFalse(ok, "Revert bubbles up");

        (ok,) = _run(PoolsHook.Mode.Record, PoolsHook.Mode.Burn, 5_000_000);
        assertFalse(ok, "OOG reverts the swap");
    }

    function testStarvingGasNeverSkipsBeforeOrAfterHook() public {
        _setup(0);
        hook.setMode(PoolsHook.Mode.Record);
        uint256 edge = _search(data, 50_000, 10_000_000);

        // One unit below the edge must revert (never silently skip a hook).
        (bool ok,) = _probe(data, edge - 1);
        assertFalse(ok, "starved swap must revert");

        // At the edge, both hooks ran.
        (ok,) = address(pools).call{ gas: edge }(data);
        assertTrue(ok, "at edge swap passes");
        assertEq(hook.beforeCount(), 1, "before ran");
        assertEq(hook.afterCount(), 1, "after ran");
    }

    function testEightHookedPoolsNeedAmpleGasAndRevertWhenStarved() public {
        address[] memory list = _tokens(_same(18, 2));
        IndexPools.Step[] memory steps = new IndexPools.Step[](8);
        PoolsHook[] memory hooks = new PoolsHook[](8);
        for (uint256 i; i < 8; i++) {
            hooks[i] = _newHook();
            hooks[i].setMode(PoolsHook.Mode.Record);
            uint256 id = _make(list, address(hooks[i]));
            steps[i] = IndexPools.Step(id, list[i % 2], list[1 - (i % 2)], 1e18, true, 0);
        }
        bytes memory call_ = _swapData(steps);
        (bool ok,) = _probe(call_, 100_000);
        assertFalse(ok, "starved 8-hook swap reverts");
        (ok,) = address(pools).call{ gas: 30_000_000 }(call_);
        assertTrue(ok, "ample gas passes all 8 hooks");
        for (uint256 i; i < 8; i++) {
            assertEq(hooks[i].beforeCount(), 1, "before ran");
            assertEq(hooks[i].afterCount(), 1, "after ran");
        }
    }
}
