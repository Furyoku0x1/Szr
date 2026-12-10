// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IIndexPoolsHook } from "../src/interfaces/IIndexPoolsHook.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexPoolsHooksBase, PoolsHook } from "./utils/IndexPoolsHookMocks.sol";

/// @notice Everything a swap is refused for before any hook is called, hook approval, and
/// which hook failures may block a swap when the full allowance is on hand.
contract IndexPoolsHookGuardsTest is IndexPoolsHooksBase {
    uint32 internal GAS;
    address internal constant NOBODY = address(0xBEEF);

    function setUp() public override {
        super.setUp();
        GAS = gasSmall;
    }

    PoolsHook internal guard;
    uint256 internal gid;
    address[] internal glist;

    /// A pool whose approved hook refuses every swap, so a swap that reached it reverts
    /// `HookBlocked`; any other revert proves the refusal came first.
    function _guarded() internal {
        guard = _newHook();
        guard.setMode(PoolsHook.Mode.Block);
        (gid, glist) = _fresh(address(guard), GAS, true);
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
        vm.expectRevert(IndexPoolsState.HookBlocked.selector);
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
        uint256 idle = pools.create("I", "I", list, _equal(2), FEE, address(guard), GAS);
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

    function testApprovedHookGetsItsGasWhateverTheCreatorPasses() public {
        PoolsHook hook = _newHook();
        pools.setHookApproved(address(hook), 700_000);
        uint32[3] memory asked = [uint32(1), 8_000_000, 0];
        for (uint256 i; i < asked.length; i++) {
            address[] memory list = _tokens(_same(18, 2));
            uint256 id = pools.create("I", "I", list, _equal(2), FEE, address(hook), asked[i]);
            assertEq(pools.pool(id).hookGas, 700_000, "approved gas");
            assertTrue(pools.pool(id).hookApproved, "approved");
        }
    }

    function testUnapprovedHookRefusedUnlessOpen() public {
        PoolsHook hook = _newHook();
        address[] memory list = _tokens(_same(18, 2));
        uint256[] memory weights = _equal(2);
        vm.expectRevert(IndexPoolsState.HookNotApproved.selector);
        pools.create("I", "I", list, weights, FEE, address(hook), GAS);
        pools.setOpenHooks(true);
        uint256 id = pools.create("I", "I", list, weights, FEE, address(hook), 123_456);
        assertEq(pools.pool(id).hookGas, 123_456, "the creator's gas");
        assertFalse(pools.pool(id).hookApproved, "not approved");
        vm.expectRevert(IndexPoolsState.InvalidHookGas.selector);
        pools.create("I", "I", list, weights, FEE, address(hook), 0);
        vm.expectRevert(IndexPoolsState.InvalidHookGas.selector);
        pools.create("I", "I", list, weights, FEE, address(hook), 8_000_001);
        id = pools.create("I", "I", list, weights, FEE, address(hook), 8_000_000);
        assertEq(pools.pool(id).hookGas, 8_000_000, "the most");
        pools.setOpenHooks(false);
        vm.expectRevert(IndexPoolsState.HookNotApproved.selector);
        pools.create("I", "I", list, weights, FEE, address(hook), GAS);
    }

    function testOnlyTheManagerSetsApprovals() public {
        PoolsHook hook = _newHook();
        vm.startPrank(alice);
        vm.expectRevert(IndexPoolsState.NotManager.selector);
        pools.setHookApproved(address(hook), GAS);
        vm.expectRevert(IndexPoolsState.NotManager.selector);
        pools.setOpenHooks(true);
        vm.stopPrank();
        liquidity.setManager(alice);
        vm.expectRevert(IndexPoolsState.NotManager.selector);
        pools.setOpenHooks(true);
        vm.startPrank(alice);
        vm.expectEmit(true, false, false, true, address(pools));
        emit IndexPoolsState.HookApproved(address(hook), GAS);
        pools.setHookApproved(address(hook), GAS);
        vm.expectEmit(false, false, false, true, address(pools));
        emit IndexPoolsState.OpenHooksSet(true);
        pools.setOpenHooks(true);
        vm.expectRevert(IndexPoolsState.ZeroAddress.selector);
        pools.setHookApproved(address(0), GAS);
        vm.expectRevert(IndexPoolsState.InvalidHookGas.selector);
        pools.setHookApproved(address(hook), 8_000_001);
        vm.stopPrank();
        assertEq(pools.approvedHookGas(address(hook)), GAS, "set");
        assertTrue(pools.openHooks(), "open");
    }

    function testRemovingApprovalLeavesExistingPoolsAlone() public {
        PoolsHook hook = _newHook();
        (uint256 id, address[] memory list) = _fresh(address(hook), GAS, true);
        pools.setHookApproved(address(hook), 0);
        assertTrue(pools.pool(id).hookApproved, "still approved");
        assertEq(pools.pool(id).hookGas, GAS, "still its gas");
        hook.setMode(PoolsHook.Mode.Block);
        vm.expectRevert(IndexPoolsState.HookBlocked.selector);
        pools.swap(_one(id, list, 1e18), address(this), FAR);
        vm.expectRevert(IndexPoolsState.HookNotApproved.selector);
        pools.create("I", "I", list, _equal(2), FEE, address(hook), GAS);
    }

    function testHookGasIsIgnoredWithoutAHook() public {
        address[] memory list = _tokens(_same(18, 2));
        uint256 id = pools.create("I", "I", list, _equal(2), FEE, address(0), 77);
        assertEq(pools.pool(id).hookGas, 0, "no gas");
        assertFalse(pools.pool(id).hookApproved, "not approved");
    }

    // ---------------------------------------------------------------- what may block

    function testApprovedBlockedFromBeforeBlocks() public {
        PoolsHook hook = _newHook();
        hook.setMode(PoolsHook.Mode.Block);
        (uint256 id, address[] memory list) = _fresh(address(hook), GAS, true);
        vm.expectRevert(IndexPoolsState.HookBlocked.selector);
        pools.swap(_one(id, list, 1e18), address(this), FAR);
    }

    function testBlockedFromAfterOrFromAnUnapprovedHookDoesNotBlock() public {
        for (uint256 side; side < 3; side++) {
            PoolsHook hook = _newHook();
            if (side == 0) hook.setModes(PoolsHook.Mode.Record, PoolsHook.Mode.Block);
            else hook.setMode(PoolsHook.Mode.Block);
            (uint256 id, address[] memory list) = _fresh(address(hook), GAS, side == 0);
            (, uint256 quoted) = pools.quoteSwap(id, list[0], list[1], 1e18, true);
            (, uint256[] memory outs) = pools.swap(_one(id, list, 1e18), address(this), FAR);
            assertEq(outs[0], quoted, "the swap went through");
        }
    }

    function testOtherFailuresDoNotBlockWithTheFullAllowanceOnHand() public {
        PoolsHook.Mode[9] memory modes = [
            PoolsHook.Mode.Revert,
            PoolsHook.Mode.Other,
            PoolsHook.Mode.HugeRevert,
            PoolsHook.Mode.Burn,
            PoolsHook.Mode.BlockLong,
            PoolsHook.Mode.BlockShort,
            PoolsHook.Mode.HugeBlocked,
            PoolsHook.Mode.ReturnBlocked,
            PoolsHook.Mode.Huge
        ];
        for (uint256 i; i < modes.length; i++) {
            _unblocked(modes[i], true);
            _unblocked(modes[i], false);
        }
    }

    function _unblocked(PoolsHook.Mode mode, bool approved) internal {
        PoolsHook hook = _newHook();
        hook.setMode(mode);
        (uint256 id, address[] memory list) = _fresh(address(hook), GAS, approved);
        (, uint256 quoted) = pools.quoteSwap(id, list[0], list[1], 1e18, true);
        (, uint256[] memory outs) = pools.swap(_one(id, list, 1e18), address(this), FAR);
        assertEq(outs[0], quoted, "the swap went through");
    }
}
