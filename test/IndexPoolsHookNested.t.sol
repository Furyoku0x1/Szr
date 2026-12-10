// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsAux } from "../src/index/pools/IndexPoolsAux.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import {
    IndexPoolsHooksBase,
    PoolsDriver,
    PoolsHook,
    PoolsRelay
} from "./utils/IndexPoolsHookMocks.sol";

/// @notice What a hook may do from inside its own call (the lock is released), and the one
/// thing it may not: start a step on a pool with another hook (`HookNested`).
contract IndexPoolsHookNestedTest is IndexPoolsHooksBase {
    uint32 internal constant GAS = 2_000_000;

    // ---------------------------------------------------------------- lock released

    function testHookCanSwapJoinExitDonateCollectFromInside() public {
        for (uint256 side; side < 2; side++) {
            for (uint256 kind; kind < 5; kind++) {
                _actCase(kind, side == 0);
            }
        }
    }

    function _actCase(uint256 kind, bool beforeSide) internal {
        PoolsHook hook = _newHook();
        (uint256 id, address[] memory list) = _fresh(address(hook), GAS, true);
        IndexShare share = _share(id);
        share.transfer(address(hook), 1e23);
        bytes memory data = _actData(kind, id, list, address(hook));
        if (beforeSide) hook.setAct(data, "", false);
        else hook.setAct("", data, false);
        uint256 supply = pools.totalSupply(id);
        uint256 balance = pools.balances(id)[0];
        pools.swap(_one(id, list, 1e18), address(this), FAR);
        assertTrue(hook.actOk(), "the call from inside the hook worked");
        assertEq(hook.acts(), 1, "one act");
        assertEq(hook.beforeCount(), 1, "the hook was not called again");
        assertEq(hook.afterCount(), 1, "after once");
        _checkEffect(kind, id, list, supply, balance);
    }

    function _actData(uint256 kind, uint256 id, address[] memory list, address hook)
        internal
        pure
        returns (bytes memory)
    {
        if (kind == 0) {
            return abi.encodeCall(IndexPools.swap, (_one(id, list, 2e18), hook, FAR));
        }
        if (kind == 1) return abi.encodeCall(IndexPoolsAux.join, (id, 1e22, _maxes(2), FAR));
        if (kind == 2) {
            return abi.encodeCall(IndexPoolsAux.exit, (id, 1e22, _zeros(2), _none(), FAR));
        }
        if (kind == 3) return abi.encodeCall(IndexPoolsAux.donate, (id, list[0], 1e20));
        return abi.encodeCall(IndexPoolsAux.collect, (id, list));
    }

    function _checkEffect(
        uint256 kind,
        uint256 id,
        address[] memory list,
        uint256 supply,
        uint256 balance
    ) internal view {
        if (kind == 0) {
            assertGt(pools.balances(id)[0], balance + 2e18, "two swaps landed");
        }
        if (kind == 1) assertEq(pools.totalSupply(id), supply + 1e22, "joined");
        if (kind == 2) assertEq(pools.totalSupply(id), supply - 1e22, "exited");
        if (kind == 3) assertGt(pools.unreleased(id, list[0]), 0, "donated");
    }

    // ---------------------------------------------------------------- HookNested

    function testStepOnAnotherHooksPoolFromInsideAHookReverts() public {
        _otherHookCase(true);
        _otherHookCase(false);
    }

    function _otherHookCase(bool beforeSide) internal {
        PoolsHook mine = _newHook();
        PoolsHook other = _newHook();
        (uint256 idMine, address[] memory list) = _fresh(address(mine), GAS, true);
        (uint256 idOther, address[] memory otherList) = _fresh(address(other), GAS, true);
        _fundAll(address(mine), otherList, 1e30);
        bytes memory data = abi.encodeCall(
            IndexPools.swap, (_one(idOther, otherList, 1e18), address(mine), FAR)
        );
        if (beforeSide) mine.setAct(data, "", false);
        else mine.setAct("", data, false);
        uint256 otherBalance = pools.balances(idOther)[0];
        pools.swap(_one(idMine, list, 1e18), address(this), FAR);
        assertEq(mine.acts(), 1, "the hook tried");
        assertFalse(mine.actOk(), "nested step refused");
        assertEq(_selector(mine.actRet()), IndexPoolsState.HookNested.selector, "HookNested");
        assertEq(other.beforeCount() + other.afterCount(), 0, "the other hook never ran");
        assertEq(pools.balances(idOther)[0], otherBalance, "the other pool is untouched");
    }

    function testSameHookThroughAHelperContractReverts() public {
        PoolsHook hook = _newHook();
        (uint256 id, address[] memory list) = _fresh(address(hook), GAS, true);
        PoolsRelay relay = hook.relay();
        _fundAll(address(relay), list, 1e30);
        bytes memory data =
            abi.encodeCall(IndexPools.swap, (_one(id, list, 1e18), address(relay), FAR));
        hook.setAct(data, "", true);
        pools.swap(_one(id, list, 1e18), address(this), FAR);
        assertFalse(hook.actOk(), "no recursion through a helper");
        assertEq(_selector(hook.actRet()), IndexPoolsState.HookNested.selector, "HookNested");
        assertEq(hook.beforeCount(), 1, "the hook ran once, not twice");
        assertEq(hook.afterCount(), 1, "after once");
    }

    function testSameHookItselfMayStepItsOwnPoolWithoutHookCalls() public {
        PoolsHook hook = _newHook();
        (uint256 id, address[] memory list) = _fresh(address(hook), GAS, true);
        bytes memory data =
            abi.encodeCall(IndexPools.swap, (_one(id, list, 1e18), address(hook), FAR));
        hook.setAct(data, "", false);
        pools.swap(_one(id, list, 1e18), address(this), FAR);
        assertTrue(hook.actOk(), "the hook's own swap inside its call");
        assertEq(hook.beforeCount(), 1, "no second before");
        assertEq(hook.afterCount(), 1, "no extra after");
    }

    function testHooklessPoolWorksFromInsideAHook() public {
        PoolsHook hook = _newHook();
        (uint256 id, address[] memory list) = _fresh(address(hook), GAS, true);
        address[] memory plainList = _tokens(_same(18, 2));
        uint256 plain = _poolWithTokens(plainList, _equal(2), _units(1e6, 1e6), FEE);
        PoolsRelay relay = hook.relay();
        _fundAll(address(hook), plainList, 1e30);
        _fundAll(address(relay), plainList, 1e30);
        bytes memory direct =
            abi.encodeCall(IndexPools.swap, (_one(plain, plainList, 1e18), address(hook), FAR));
        hook.setAct(direct, "", false);
        pools.swap(_one(id, list, 1e18), address(this), FAR);
        assertTrue(hook.actOk(), "hookless pool, direct");
        bytes memory viaHelper = abi.encodeCall(
            IndexPools.swap, (_one(plain, plainList, 1e18), address(relay), FAR)
        );
        hook.setAct(viaHelper, "", true);
        pools.swap(_one(id, list, 1e18), address(this), FAR);
        assertTrue(hook.actOk(), "hookless pool, through a helper");
    }

    function testMixedListWithAHookedPoolRevertsAsAWholeInsideAHook() public {
        PoolsHook hook = _newHook();
        PoolsHook other = _newHook();
        (uint256 id, address[] memory list) = _fresh(address(hook), GAS, true);
        (uint256 idOther, address[] memory otherList) = _fresh(address(other), GAS, true);
        address[] memory plainList = _tokens(_same(18, 2));
        uint256 plain = _poolWithTokens(plainList, _equal(2), _units(1e6, 1e6), FEE);
        _fundAll(address(hook), otherList, 1e30);
        _fundAll(address(hook), plainList, 1e30);
        IndexPools.Step[] memory steps = new IndexPools.Step[](2);
        steps[0] = IndexPools.Step(plain, plainList[0], plainList[1], 1e18, true, 0);
        steps[1] = IndexPools.Step(idOther, otherList[0], otherList[1], 1e18, true, 0);
        uint256 plainBalance = pools.balances(plain)[0];
        hook.setAct(abi.encodeCall(IndexPools.swap, (steps, address(hook), FAR)), "", false);
        pools.swap(_one(id, list, 1e18), address(this), FAR);
        assertFalse(hook.actOk(), "the list is refused");
        assertEq(_selector(hook.actRet()), IndexPoolsState.HookNested.selector, "HookNested");
        assertEq(pools.balances(plain)[0], plainBalance, "the hookless step did not stick");
    }

    // ---------------------------------------------------------------- inHook is cleared

    function testInHookClearedAfterHooksThatSucceedRevertBurnOrBlock() public {
        _clearedCase(PoolsHook.Mode.Record, true, true);
        _clearedCase(PoolsHook.Mode.Revert, false, true);
        _clearedCase(PoolsHook.Mode.Burn, false, true);
        _clearedCase(PoolsHook.Mode.Other, false, true);
        _clearedCase(PoolsHook.Mode.Block, true, false);
    }

    /// First swap on a pool with a misbehaving hook, then a swap on a pool with another hook,
    /// in one transaction: the second must not find a hook call still running.
    function _clearedCase(PoolsHook.Mode mode, bool approved, bool firstShouldPass) internal {
        PoolsHook first = _newHook();
        PoolsHook second = _newHook();
        first.setMode(mode);
        (uint256 idFirst, address[] memory listFirst) =
            _fresh(address(first), gasSmall, approved);
        (uint256 idSecond, address[] memory listSecond) =
            _fresh(address(second), gasSmall, false);
        PoolsDriver driver = new PoolsDriver(pools);
        _fundAll(address(driver), listFirst, 1e30);
        _fundAll(address(driver), listSecond, 1e30);
        (bool firstOk, bytes memory err) =
            driver.swapThen(_one(idFirst, listFirst, 1e18), _one(idSecond, listSecond, 1e18));
        assertEq(firstOk, firstShouldPass, "first swap result");
        if (!firstShouldPass) {
            assertEq(
                _selector(err), IndexPoolsState.HookBlocked.selector, "blocked, not nested"
            );
        }
        assertEq(second.beforeCount(), 1, "the second swap ran its before");
        assertEq(second.afterCount(), 1, "the second swap ran its after");
    }
}
