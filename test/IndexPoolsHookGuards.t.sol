// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IIndexPoolsHook } from "../src/interfaces/IIndexPoolsHook.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexPoolsHooksBase, PoolsHook } from "./utils/IndexPoolsHookMocks.sol";

/// @notice Everything a swap is refused for before any hook is called, hook approval, and
/// revert-bubbling behavior (any hook failure reverts the swap, so callers cannot skip hooks).
contract IndexPoolsHookGuardsTest is IndexPoolsHooksBase {
    address internal constant NOBODY = address(0xBEEF);

    PoolsHook internal guard;
    uint256 internal gid;
    address[] internal glist;

    /// A pool whose approved hook refuses every swap, so a swap that reached it reverts
    /// `IIndexPoolsHook.Blocked`; any other revert proves the refusal came first.
    function _guarded() internal {
        guard = _newHook();
        guard.setMode(PoolsHook.Mode.Block);
        (gid, glist) = _fresh(address(guard));
        vm.warp(10_000);
    }

    function _step(address tokenIn, address tokenOut, uint256 amount, bool exactIn)
        internal
        view
        returns (IndexPools.Step memory)
    {
        return IndexPools.Step(gid, tokenIn, tokenOut, amount, exactIn, 0);
    }

    function _good() internal view returns (IndexPools.Step memory) {
        return _step(glist[0], glist[1], 1e18, true);
    }

    function _listOf(IndexPools.Step memory first, IndexPools.Step memory second)
        internal
        pure
        returns (IndexPools.Step[] memory steps)
    {
        steps = new IndexPools.Step[](2);
        steps[0] = first;
        steps[1] = second;
    }

    function _refused(IndexPools.Step[] memory steps, bytes4 reason) internal {
        vm.expectRevert(reason);
        pools.swap(steps, address(this), FAR);
    }

    function _single(IndexPools.Step memory step)
        internal
        pure
        returns (IndexPools.Step[] memory)
    {
        IndexPools.Step[] memory steps = new IndexPools.Step[](1);
        steps[0] = step;
        return steps;
    }

    function testGuardWorks() public {
        _guarded();
        vm.expectRevert(IIndexPoolsHook.Blocked.selector);
        pools.swap(_single(_good()), address(this), FAR);
    }

    // ---------------------------------------------------------------- before any hook

    function testExpiredAndBadRecipientRefusedBeforeHooks() public {
        _guarded();
        vm.expectRevert(IndexPoolsState.Expired.selector);
        pools.swap(_single(_good()), address(this), block.timestamp - 1);
        vm.expectRevert(IndexPoolsState.InvalidRecipient.selector);
        pools.swap(_single(_good()), address(pools), FAR);
    }

    function testStepCountRefusedBeforeHooks() public {
        _guarded();
        _refused(new IndexPools.Step[](0), IndexPoolsState.InvalidStepCount.selector);
        IndexPools.Step[] memory nine = new IndexPools.Step[](9);
        for (uint256 i; i < 9; i++) {
            nine[i] = _good();
        }
        _refused(nine, IndexPoolsState.InvalidStepCount.selector);
    }

    function testUnknownAndUnstartedPoolRefusedBeforeHooks() public {
        _guarded();
        IndexPools.Step memory zero = _good();
        zero.id = 0;
        _refused(_single(zero), IndexPoolsState.UnknownPool.selector);
        IndexPools.Step memory beyond = _good();
        beyond.id = pools.poolCount() + 1;
        _refused(_single(beyond), IndexPoolsState.UnknownPool.selector);
        address[] memory list = _tokens(_same(18, 2));
        uint256 idle = pools.create("I", "I", list, _equal(2), FEE, address(guard));
        IndexPools.Step memory unstarted = _good();
        unstarted.id = idle;
        _refused(_single(unstarted), IndexPoolsState.NotStarted.selector);
    }

    function testTokenPairRefusedBeforeHooks() public {
        _guarded();
        _refused(
            _single(_step(glist[0], glist[0], 1e18, true)), IndexPoolsState.SameToken.selector
        );
        _refused(
            _single(_step(NOBODY, glist[1], 1e18, true)), IndexPoolsState.UnknownToken.selector
        );
        _refused(
            _single(_step(glist[0], NOBODY, 1e18, true)), IndexPoolsState.UnknownToken.selector
        );
    }

    function testChainRulesRefusedBeforeHooks() public {
        _guarded();
        uint256 chain = pools.CHAIN();
        bytes4 bad = IndexPoolsState.InvalidChain.selector;
        // First step.
        _refused(_single(_step(glist[0], glist[1], chain, true)), bad);
        // Not exact-in.
        _refused(_listOf(_good(), _step(glist[1], glist[0], chain, false)), bad);
        // Its input is not the last step's output.
        _refused(_listOf(_good(), _step(glist[0], glist[1], chain, true)), bad);
    }

    /// A good first step on a hooked pool followed by a bad one: nothing is called at all.
    function testLaterBadStepStopsTheFirstStepsHook() public {
        _guarded();
        IndexPools.Step memory unknown = _good();
        unknown.id = pools.poolCount() + 1;
        _refused(_listOf(_good(), unknown), IndexPoolsState.UnknownPool.selector);
        _refused(
            _listOf(_good(), _step(glist[1], glist[1], 1e18, true)),
            IndexPoolsState.SameToken.selector
        );
        _refused(
            _listOf(_good(), _step(glist[0], glist[1], pools.CHAIN(), true)),
            IndexPoolsState.InvalidChain.selector
        );
    }

    function testNoHookCallIsMadeWhenRefused() public {
        _guarded();
        vm.expectCall(
            address(guard), abi.encodeWithSelector(IIndexPoolsHook.beforeSwap.selector), 0
        );
        vm.expectCall(
            address(guard), abi.encodeWithSelector(IIndexPoolsHook.afterSwap.selector), 0
        );
        _refused(
            _single(_step(glist[0], glist[0], 1e18, true)), IndexPoolsState.SameToken.selector
        );
    }

    // ---------------------------------------------------------------- approval

    function testUnapprovedHookIsAlwaysRefused() public {
        PoolsHook hook = _newHook();
        address[] memory list = _tokens(_same(18, 2));
        uint256[] memory weights = _equal(2);
        vm.expectRevert(IndexPoolsState.HookNotApproved.selector);
        pools.create("I", "I", list, weights, FEE, address(hook));
        pools.setHookApproved(address(hook), true);
        uint256 id = pools.create("I", "I", list, weights, FEE, address(hook));
        assertEq(pools.pool(id).hook, address(hook), "hook set");
    }

    function testOnlyTheManagerSetsApprovals() public {
        PoolsHook hook = _newHook();
        vm.prank(alice);
        vm.expectRevert(IndexPoolsState.NotManager.selector);
        pools.setHookApproved(address(hook), true);
        liquidity.setManager(alice);
        vm.expectRevert(IndexPoolsState.NotManager.selector);
        pools.setHookApproved(address(hook), true);
        vm.startPrank(alice);
        vm.expectEmit(true, false, false, true, address(pools));
        emit IndexPoolsState.HookApproved(address(hook), true);
        pools.setHookApproved(address(hook), true);
        vm.expectRevert(IndexPoolsState.ZeroAddress.selector);
        pools.setHookApproved(address(0), true);
        vm.stopPrank();
        assertTrue(pools.isHookApproved(address(hook)), "approved");
    }

    function testApprovalRefusesNoCodeSelfModuleAndShares() public {
        (uint256 id,) = _fresh(address(_newHook()));
        address share = pools.pool(id).share;
        address[5] memory bad = [alice, address(pools), pools.aux(), share, address(0xC0DE)];
        for (uint256 i; i < bad.length; i++) {
            vm.expectRevert(IndexPoolsState.InvalidHook.selector);
            pools.setHookApproved(bad[i], true);
        }
        PoolsHook hook = _newHook();
        pools.setHookApproved(address(hook), true);
        assertTrue(pools.isHookApproved(address(hook)), "a real hook approves");
        // Revoking is never refused, whatever the address.
        for (uint256 i; i < bad.length; i++) {
            pools.setHookApproved(bad[i], false);
            assertFalse(pools.isHookApproved(bad[i]));
        }
        pools.setHookApproved(address(hook), false);
        assertFalse(pools.isHookApproved(address(hook)), "revoked");
    }

    function testRemovingApprovalLeavesExistingPoolsAlone() public {
        PoolsHook hook = _newHook();
        (uint256 id, address[] memory list) = _fresh(address(hook));
        pools.setHookApproved(address(hook), false);
        assertFalse(pools.isHookApproved(address(hook)), "revoked");
        assertEq(pools.pool(id).hook, address(hook), "existing pool keeps its hook");
        hook.setMode(PoolsHook.Mode.Block);
        vm.expectRevert(IIndexPoolsHook.Blocked.selector);
        pools.swap(_one(id, list, 1e18), address(this), FAR);
        vm.expectRevert(IndexPoolsState.HookNotApproved.selector);
        pools.create("I", "I", list, _equal(2), FEE, address(hook));
    }

    // ---------------------------------------------------------------- revert bubbling

    function testBlockedFromBeforeOrAfterBubblesUp() public {
        // Before reverts Blocked().
        PoolsHook beforeHook = _newHook();
        beforeHook.setModes(PoolsHook.Mode.Block, PoolsHook.Mode.Record);
        (uint256 idBefore, address[] memory listBefore) = _fresh(address(beforeHook));
        vm.expectRevert(IIndexPoolsHook.Blocked.selector);
        pools.swap(_one(idBefore, listBefore, 1e18), address(this), FAR);

        // After reverts Blocked().
        PoolsHook afterHook = _newHook();
        afterHook.setModes(PoolsHook.Mode.Record, PoolsHook.Mode.Block);
        (uint256 idAfter, address[] memory listAfter) = _fresh(address(afterHook));
        vm.expectRevert(IIndexPoolsHook.Blocked.selector);
        pools.swap(_one(idAfter, listAfter, 1e18), address(this), FAR);
    }

    function testAnyHookFailureRevertsTheSwap() public {
        PoolsHook.Mode[7] memory failingModes = [
            PoolsHook.Mode.Revert,
            PoolsHook.Mode.Other,
            PoolsHook.Mode.HugeRevert,
            PoolsHook.Mode.Burn,
            PoolsHook.Mode.BlockLong,
            PoolsHook.Mode.BlockShort,
            PoolsHook.Mode.HugeBlocked
        ];
        for (uint256 i; i < failingModes.length; i++) {
            PoolsHook hook = _newHook();
            hook.setMode(failingModes[i]);
            (uint256 id, address[] memory list) = _fresh(address(hook));
            (bool ok, bytes memory ret) = _probe(_swapData(_one(id, list, 1e18)), 3_000_000);
            assertFalse(ok, "hook failure must revert swap");
            _assertHookRevert(failingModes[i], ret);
        }

        // Clean returns (including non-empty return data) succeed.
        PoolsHook.Mode[2] memory cleanModes =
            [PoolsHook.Mode.ReturnBlocked, PoolsHook.Mode.Huge];
        for (uint256 i; i < cleanModes.length; i++) {
            PoolsHook hook = _newHook();
            hook.setMode(cleanModes[i]);
            (uint256 id, address[] memory list) = _fresh(address(hook));
            (, uint256 quoted) = pools.quoteSwap(id, list[0], list[1], 1e18, true);
            (, uint256[] memory outs) = pools.swap(_one(id, list, 1e18), address(this), FAR);
            assertEq(outs[0], quoted, "clean hook return lets swap through");
        }
    }

    /// The swap reverts with exactly what the hook reverted with.
    function _assertHookRevert(PoolsHook.Mode mode, bytes memory ret) internal pure {
        bytes4 blocked = IIndexPoolsHook.Blocked.selector;
        if (mode == PoolsHook.Mode.Revert) {
            assertEq(ret, abi.encodeWithSignature("Error(string)", "hook"), "Error(hook)");
        } else if (mode == PoolsHook.Mode.Other) {
            assertEq(ret, abi.encodeWithSelector(PoolsHook.Other.selector), "Other()");
        } else if (mode == PoolsHook.Mode.Burn) {
            assertEq(ret.length, 0, "out of gas: no data");
        } else if (mode == PoolsHook.Mode.BlockLong) {
            assertEq(ret, abi.encodePacked(blocked, bytes1(0)), "5 bytes");
        } else if (mode == PoolsHook.Mode.BlockShort) {
            assertEq(ret, abi.encodePacked(bytes3(blocked)), "3 bytes");
        } else {
            // HugeRevert and HugeBlocked: 100,000 bytes starting with `Blocked`.
            assertEq(ret.length, 100_000, "huge data bubbled whole");
            assertEq(_selector(ret), blocked, "starts with Blocked");
        }
    }
}
