// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { IndexPoolsWorld } from "./utils/IndexPoolsWorld.sol";

contract IndexPoolsBasicsTest is IndexPoolsWorld {
    using FixedPointMathLib for uint256;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    function testCreateStartJoinExit() public {
        address[] memory list = _tokens(_pair(18, 6));
        uint256 id = _create(list, _weights(6e17, 4e17), FEE, address(0), 0);
        assertEq(id, 1);
        assertEq(pools.poolCount(), 1);
        IndexPools.PoolInfo memory info = pools.pool(id);
        assertEq(info.creator, address(this));
        assertEq(info.swapFee, FEE);
        assertEq(info.tokenCount, 2);
        assertFalse(info.started);
        assertEq(pools.idOf(info.share), id);
        IndexShare share = IndexShare(info.share);
        assertEq(share.name(), "Index");
        assertEq(share.symbol(), "IDX");
        assertEq(share.totalSupply(), 0);

        _start(id, _units(10_000, 10_000), 1e24);
        assertTrue(pools.pool(id).started);
        assertEq(pools.totalSupply(id), 1e24);
        assertEq(share.totalSupply(), 1e24);
        assertEq(share.balanceOf(pools.DEAD()), pools.DEAD_SHARES());
        assertEq(share.balanceOf(address(this)), 1e24 - pools.DEAD_SHARES());

        _fundAll(alice, list, 1e30);
        uint256[] memory previewIn = pools.previewJoin(id, 2e23);
        uint256 aliceA = _balanceOf(list[0], alice);
        uint256 aliceB = _balanceOf(list[1], alice);
        vm.prank(alice);
        pools.join(id, 2e23, _maxes(2), FAR);
        assertEq(aliceA - _balanceOf(list[0], alice), previewIn[0]);
        assertEq(aliceB - _balanceOf(list[1], alice), previewIn[1]);
        assertEq(share.balanceOf(alice), 2e23);
        assertEq(pools.totalSupply(id), 12e23);

        uint256[] memory previewOut = pools.previewExit(id, 1e23);
        aliceA = _balanceOf(list[0], alice);
        aliceB = _balanceOf(list[1], alice);
        vm.prank(alice);
        pools.exit(id, 1e23, _zeros(2), _none(), FAR);
        assertEq(_balanceOf(list[0], alice) - aliceA, previewOut[0]);
        assertEq(_balanceOf(list[1], alice) - aliceB, previewOut[1]);
        assertEq(share.balanceOf(alice), 1e23);
        assertEq(pools.totalSupply(id), 11e23);
    }

    function testSwapEachWayExactInAndExactOut() public {
        uint256 id = _pool(_pair(18, 6), _weights(5e17, 5e17), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);

        // Exact-in A -> B
        (uint256 qIn, uint256 qOut) = pools.quoteSwap(id, list[0], list[1], 1000e18, true);
        (uint256 aIn, uint256 aOut) = _swapSingle(id, list[0], list[1], 1000e18, true);
        assertEq(aIn, qIn);
        assertEq(aOut, qOut);

        // Exact-in B -> A
        (qIn, qOut) = pools.quoteSwap(id, list[1], list[0], 1000e6, true);
        (aIn, aOut) = _swapSingle(id, list[1], list[0], 1000e6, true);
        assertEq(aIn, qIn);
        assertEq(aOut, qOut);

        // Exact-out A -> B
        (qIn, qOut) = pools.quoteSwap(id, list[0], list[1], 500e6, false);
        (aIn, aOut) = _swapSingle(id, list[0], list[1], 500e6, false);
        assertEq(aIn, qIn);
        assertEq(aOut, qOut);

        // Exact-out B -> A
        (qIn, qOut) = pools.quoteSwap(id, list[1], list[0], 500e18, false);
        (aIn, aOut) = _swapSingle(id, list[1], list[0], 500e18, false);
        assertEq(aIn, qIn);
        assertEq(aOut, qOut);
    }

    function testSplitSwapOverTwoPools() public {
        address[] memory list = _tokens(_pair(18, 18));
        uint256 id1 = _poolWithTokens(list, _weights(5e17, 5e17), _units(100_000, 100_000), FEE);
        uint256 id2 = _poolWithTokens(list, _weights(6e17, 4e17), _units(100_000, 100_000), FEE);

        IndexPools.Step[] memory steps = new IndexPools.Step[](2);
        steps[0] = IndexPools.Step(id1, list[0], list[1], 1000e18, true, 0);
        steps[1] = IndexPools.Step(id2, list[0], list[1], 2000e18, true, 0);

        uint256 beforeIn = _balanceOf(list[0], address(this));
        uint256 beforeOut = _balanceOf(list[1], bob);
        (uint256[] memory ins, uint256[] memory outs) = pools.swap(steps, bob, FAR);
        assertEq(ins[0], 1000e18);
        assertEq(ins[1], 2000e18);
        assertEq(beforeIn - _balanceOf(list[0], address(this)), 3000e18);
        assertEq(_balanceOf(list[1], bob) - beforeOut, outs[0] + outs[1]);
        assertGt(outs[0], 0);
        assertGt(outs[1], 0);
    }

    function testChainedSwap() public {
        address[] memory all = _tokens(_same(18, 3));
        address[] memory ab = new address[](2);
        ab[0] = all[0];
        ab[1] = all[1];
        address[] memory bc = new address[](2);
        bc[0] = all[1];
        bc[1] = all[2];

        uint256 id1 = _poolWithTokens(ab, _equal(2), _units(100_000, 100_000), FEE);
        uint256 id2 = _poolWithTokens(bc, _equal(2), _units(100_000, 100_000), FEE);

        // Alice only holds token A and approves only token A; middle token B never touches her.
        IndexToken(all[0]).mint(alice, 1000e18);
        vm.prank(alice);
        IndexToken(all[0]).approve(address(pools), 1000e18);

        IndexPools.Step[] memory steps = new IndexPools.Step[](2);
        steps[0] = IndexPools.Step(id1, all[0], all[1], 1000e18, true, 0);
        steps[1] = IndexPools.Step(id2, all[1], all[2], pools.CHAIN(), true, 0);

        vm.prank(alice);
        (uint256[] memory ins, uint256[] memory outs) = pools.swap(steps, bob, FAR);
        assertEq(ins[0], 1000e18);
        assertEq(ins[1], outs[0]);
        assertEq(_balanceOf(all[0], alice), 0);
        assertEq(_balanceOf(all[1], alice), 0);
        assertEq(_balanceOf(all[1], bob), 0);
        assertEq(_balanceOf(all[2], bob), outs[1]);
    }

    function testCycleNetsNothingPulledForMiddleTokenAndProfitCyclePullsNothing() public {
        address[] memory list = _tokens(_pair(18, 18));
        // Pool 1 prices B cheaply in A (100k A : 200k B); pool 2 prices B richly (200k A : 100k B).
        uint256 id1 = _poolWithTokens(list, _equal(2), _units(100_000, 200_000), FEE);
        uint256 id2 = _poolWithTokens(list, _equal(2), _units(200_000, 100_000), FEE);

        // Alice holds zero of both tokens and gives zero approvals, yet runs A -> B -> A.
        IndexPools.Step[] memory steps = new IndexPools.Step[](2);
        steps[0] = IndexPools.Step(id1, list[0], list[1], 1000e18, true, 0);
        steps[1] = IndexPools.Step(id2, list[1], list[0], pools.CHAIN(), true, 0);

        vm.prank(alice);
        (uint256[] memory ins, uint256[] memory outs) = pools.swap(steps, bob, FAR);
        assertEq(ins[1], outs[0]);
        assertGt(outs[1], ins[0]);
        assertEq(_balanceOf(list[0], alice), 0);
        assertEq(_balanceOf(list[1], alice), 0);
        assertEq(_balanceOf(list[1], bob), 0);
        assertEq(_balanceOf(list[0], bob), outs[1] - ins[0]);
    }

    function testDonateAndRelease() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        uint256[] memory balBefore = pools.balances(id);

        uint256 period = pools.DONATION_RELEASE();
        assertEq(period, 24 hours);

        uint256 donation = 10_000e18;
        uint256 cut = donation * pools.DONATION_CUT_BPS() / 10_000;
        uint256 net = donation - cut;

        pools.donate(id, list[0], donation);
        assertEq(pools.owed(list[0]), cut);
        assertEq(pools.unreleased(id, list[0]), net);
        assertEq(pools.balances(id)[0], balBefore[0]);
        assertEq(pools.earned(id, address(this))[0], 0);

        // Halfway through the release period: half released to feesPerShare, stored unchanged.
        vm.warp(block.timestamp + period / 2);
        assertEq(pools.unreleased(id, list[0]), net - net / 2);
        assertEq(pools.balances(id)[0], balBefore[0]);
        uint256 expectedHalf =
            _share(id).balanceOf(address(this)).fullMulDiv(net / 2, pools.totalSupply(id));
        assertApproxEqAbs(pools.earned(id, address(this))[0], expectedHalf, 1);

        // Full release period: fully released.
        vm.warp(block.timestamp + period - period / 2);
        assertEq(pools.unreleased(id, list[0]), 0);
        uint256 expectedFull =
            _share(id).balanceOf(address(this)).fullMulDiv(net, pools.totalSupply(id));
        assertApproxEqAbs(pools.earned(id, address(this))[0], expectedFull, 1);
    }

    function testCollectPaysHolderAndHandlesDuplicatesAndPaused() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        _swapSingle(id, list[0], list[1], 5000e18, true);
        _swapSingle(id, list[1], list[0], 5000e18, true);

        uint256[] memory owedBefore = pools.earned(id, address(this));
        assertGt(owedBefore[0], 0);
        assertGt(owedBefore[1], 0);

        // Listing token 0 twice pays it once, and leaving paused token 1 off succeeds.
        IndexToken(list[1]).setPaused(true);
        address[] memory dup = new address[](2);
        dup[0] = list[0];
        dup[1] = list[0];
        uint256 bal0 = _balanceOf(list[0], address(this));
        uint256[] memory got = pools.collect(id, dup);
        assertEq(got[0], owedBefore[0]);
        assertEq(got[1], 0);
        assertEq(_balanceOf(list[0], address(this)) - bal0, owedBefore[0]);
        assertEq(pools.earned(id, address(this))[0], 0);

        // Unknown token reverts.
        address[] memory bad = new address[](1);
        bad[0] = makeAddr("unknown");
        vm.expectRevert(IndexPoolsState.UnknownToken.selector);
        pools.collect(id, bad);

        // Unpause token 1 and collect it.
        IndexToken(list[1]).setPaused(false);
        address[] memory one = new address[](1);
        one[0] = list[1];
        uint256 bal1 = _balanceOf(list[1], address(this));
        got = pools.collect(id, one);
        assertEq(got[0], owedBefore[1]);
        assertEq(_balanceOf(list[1], address(this)) - bal1, owedBefore[1]);
    }

    function testShareTransferMovesProportionalEarnedFees() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        IndexShare share = _share(id);

        _swapSingle(id, list[0], list[1], 10_000e18, true);
        uint256 beforeTransfer = pools.earned(id, address(this))[0];
        assertGt(beforeTransfer, 0);

        uint256 balBefore = share.balanceOf(address(this));
        uint256 half = balBefore / 2;
        // Self-transfer changes nothing.
        share.transfer(address(this), half);
        assertEq(pools.earned(id, address(this))[0], beforeTransfer);

        // Transfer half to alice: half of uncollected fees travel with the shares.
        share.transfer(alice, half);
        uint256 expectedMoved = beforeTransfer.fullMulDiv(half, balBefore);
        uint256 senderMid = pools.earned(id, address(this))[0];
        uint256 aliceMid = pools.earned(id, alice)[0];
        assertEq(aliceMid, expectedMoved);
        assertEq(senderMid, beforeTransfer - expectedMoved);
        assertEq(senderMid + aliceMid, beforeTransfer);

        // New swap fees split equally between sender and alice.
        _swapSingle(id, list[0], list[1], 10_000e18, true);
        uint256 aliceDelta = pools.earned(id, alice)[0] - aliceMid;
        uint256 senderDelta = pools.earned(id, address(this))[0] - senderMid;
        assertGt(aliceDelta, 0);
        assertApproxEqAbs(senderDelta, aliceDelta, 1);
    }

    function testUnknownIdRevertsEverywhereExceptTotalSupply() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        _assertUnknownReverts(0, list);
        _assertUnknownReverts(id + 1, list);
        assertEq(pools.totalSupply(0), 0);
        assertEq(pools.totalSupply(id + 1), 0);
    }

    function testPayProtocol() public {
        address[] memory list = _tokens(_pair(18, 18));
        uint256 id1 = _poolWithTokens(list, _equal(2), _units(100_000, 100_000), FEE);
        uint256 id2 = _poolWithTokens(list, _equal(2), _units(100_000, 100_000), FEE);

        _swapSingle(id1, list[0], list[1], 1000e18, true);
        _swapSingle(id2, list[0], list[1], 2000e18, true);
        uint256 totalOwed = pools.owed(list[0]);
        assertGt(totalOwed, 0);

        uint256 paid = pools.payProtocol(list[0]);
        assertEq(paid, totalOwed);
        assertEq(_balanceOf(list[0], protocol), totalOwed);
        assertEq(pools.owed(list[0]), 0);
        assertEq(pools.payProtocol(list[0]), 0);
    }

    function testClaimDeferredExit() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        uint256 shares = _share(id).balanceOf(address(this)) / 4;
        uint256[] memory expected = pools.previewExit(id, shares);

        IndexToken(list[1]).setPaused(true);
        address[] memory defer = new address[](1);
        defer[0] = list[1];
        uint256 bal0 = _balanceOf(list[0], address(this));
        pools.exit(id, shares, _zeros(2), defer, FAR);
        assertEq(_balanceOf(list[0], address(this)) - bal0, expected[0]);
        assertEq(pools.deferred(address(this), list[1]), expected[1]);

        IndexToken(list[1]).setPaused(false);
        vm.expectRevert(IndexPoolsState.InvalidRecipient.selector);
        pools.claim(list[1], address(0));
        vm.expectRevert(IndexPoolsState.InvalidRecipient.selector);
        pools.claim(list[1], address(pools));

        uint256 bobBefore = _balanceOf(list[1], bob);
        uint256 claimed = pools.claim(list[1], bob);
        assertEq(claimed, expected[1]);
        assertEq(_balanceOf(list[1], bob) - bobBefore, expected[1]);
        assertEq(pools.deferred(address(this), list[1]), 0);
        assertEq(pools.claim(list[1]), 0);
    }

    function _assertUnknownReverts(uint256 badId, address[] memory list) internal {
        vm.expectRevert(IndexPoolsState.UnknownPool.selector);
        pools.start(badId, _zeros(2), 1e18, FAR);
        vm.expectRevert(IndexPoolsState.UnknownPool.selector);
        pools.join(badId, 1e18, _maxes(2), FAR);
        vm.expectRevert(IndexPoolsState.UnknownPool.selector);
        pools.exit(badId, 1e18, _zeros(2), _none(), FAR);
        vm.expectRevert(IndexPoolsState.UnknownPool.selector);
        pools.donate(badId, list[0], 1e18);
        vm.expectRevert(IndexPoolsState.UnknownPool.selector);
        pools.collect(badId, list);
        vm.expectRevert(IndexPoolsState.UnknownPool.selector);
        pools.swap(_singleStep(badId, list[0], list[1], 1e18, true), address(this), FAR);
        vm.expectRevert(IndexPoolsState.UnknownPool.selector);
        pools.pool(badId);
        vm.expectRevert(IndexPoolsState.UnknownPool.selector);
        pools.tokens(badId);
        vm.expectRevert(IndexPoolsState.UnknownPool.selector);
        pools.weights(badId);
        vm.expectRevert(IndexPoolsState.UnknownPool.selector);
        pools.balances(badId);
        vm.expectRevert(IndexPoolsState.UnknownPool.selector);
        pools.unreleased(badId, list[0]);
        vm.expectRevert(IndexPoolsState.UnknownPool.selector);
        pools.quoteSwap(badId, list[0], list[1], 1e18, true);
        vm.expectRevert(IndexPoolsState.UnknownPool.selector);
        pools.previewJoin(badId, 1e18);
        vm.expectRevert(IndexPoolsState.UnknownPool.selector);
        pools.previewExit(badId, 1e18);
        vm.expectRevert(IndexPoolsState.UnknownPool.selector);
        pools.feesPerShare(badId, list[0]);
        vm.expectRevert(IndexPoolsState.UnknownPool.selector);
        pools.earned(badId, address(this));
    }
}
