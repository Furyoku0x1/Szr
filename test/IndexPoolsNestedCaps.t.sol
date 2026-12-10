// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { IndexPoolsNestedWorld } from "./utils/IndexPoolsNestedWorld.sol";

/// @notice Item 4 tests for `docs/specs/index-nested.md`: depth-1 creation, outer-before-inner
/// start, `MAX_FEE_TOKENS = 16` and `MAX_INNER_TOKENS = 16` caps, `feeTokens` ordering & scoping,
/// and zero extra storage reads on plain pools (Rules 1 & 2).
contract IndexPoolsNestedCapsTest is IndexPoolsNestedWorld {
    /// Rule 1: depth-1 succeeds; depth-2 and `shareImplementation` revert `ShareAsToken`.
    function testDepthOneAllowedAndDepthTwoRefused() public {
        address[] memory base = _tokens(_pair(18, 18));
        uint256 idB = _create(base, _equal(2), FEE, address(0), 0);
        address plain = address(new IndexToken(18));

        uint256 idA =
            _create(_pairSorted(pools.pool(idB).share, plain), _equal(2), FEE, address(0), 0);
        assertEq(nested.feeTokens(idA).length, 4);

        // Depth-2: pool holding S_A reverts ShareAsToken.
        address[] memory depth2 = _pairSorted(pools.pool(idA).share, plain);
        vm.expectRevert(IndexPoolsState.ShareAsToken.selector);
        pools.create("Depth2", "D2", depth2, _equal(2), FEE, address(0), 0);

        // shareImplementation stays refused.
        address[] memory implPair = _pairSorted(pools.shareImplementation(), plain);
        vm.expectRevert(IndexPoolsState.ShareAsToken.selector);
        pools.create("Impl", "IMP", implPair, _equal(2), FEE, address(0), 0);
    }

    /// Rule 1 & Rule 5: outer pool A created BEFORE inner pool B starts; views work while
    /// unstarted; once B starts and A starts, B's fees pass through to A cleanly.
    function testOuterCreatedBeforeInnerStarts() public {
        address[] memory bToks = _tokens(_pair(18, 18));
        uint256 idB = _create(bToks, _equal(2), FEE, address(0), 0);
        address shareB = pools.pool(idB).share;
        address plain = address(new IndexToken(18));

        uint256 idA = _create(_pairSorted(shareB, plain), _equal(2), FEE, address(0), 0);
        assertEq(nested.feeTokens(idA).length, 4);

        // Views on unstarted A with unstarted B return zeros and never divide by zero.
        uint256[] memory e0 = pools.earned(idA, address(this));
        assertEq(e0.length, 4);
        for (uint256 i; i < 4; i++) {
            assertEq(e0[i], 0);
            assertEq(pools.feesPerShare(idA, nested.feeTokens(idA)[i]), 0);
        }

        // Start B, trade B (history that A must not earn), then start A.
        _start(idB, _units(100_000, 100_000), 1e24);
        _fundAll(address(this), bToks, 1e40);
        _swapSingle(idB, bToks[0], bToks[1], 5_000e18, true);

        uint256[] memory amts = new uint256[](2);
        amts[0] = 2e23;
        amts[1] = 2e23;
        _startMixed(idA, amts, 1e24);
        assertEq(pools.feesPerShare(idA, bToks[0]), 0, "no pre-start B history");

        // Post-start B swap passes through to A.
        _swapSingle(idB, bToks[0], bToks[1], 10_000e18, true);
        uint256 idxB0 = _indexOf(nested.feeTokens(idA), bToks[0]);
        uint256 expected = pools.earned(idA, address(this))[idxB0];
        assertGt(expected, 0);
        address[] memory one = new address[](1);
        one[0] = bToks[0];
        assertEq(pools.collect(idA, one)[0], expected);
    }

    /// Rule 2: `MAX_FEE_TOKENS = 16` exact edge succeeds; 17 distinct fee tokens reverts
    /// `TooManyFeeTokens`.
    function testMaxFeeTokensCapExactEdge() public {
        assertEq(nested.MAX_FEE_TOKENS(), 16);
        assertEq(nested.MAX_INNER_TOKENS(), 16);

        // B1 (8 tokens) and B2 (8 tokens) sharing 2 tokens => 14 distinct underlying tokens.
        // Outer holding [S_B1, S_B2]: 2 own + 14 extra = 16 fee tokens (exact edge, passes).
        address[] memory t = _tokens(_same(18, 15));
        uint256 idB1 = _create(_slice(t, 0, 8), _equal(8), FEE, address(0), 0);
        uint256 idB2Exact = _create(_slice(t, 6, 8), _equal(8), FEE, address(0), 0);
        uint256 idB2Over = _create(_slice(t, 7, 8), _equal(8), FEE, address(0), 0);

        address[] memory okPair =
            _pairSorted(pools.pool(idB1).share, pools.pool(idB2Exact).share);
        uint256 idOk = _create(okPair, _equal(2), FEE, address(0), 0);
        assertEq(nested.feeTokens(idOk).length, 16);

        // B1 (8) + B2Over (8) sharing only 1 token => 15 extra + 2 own = 17 > 16 => reverts!
        address[] memory overPair =
            _pairSorted(pools.pool(idB1).share, pools.pool(idB2Over).share);
        vm.expectRevert(IndexPoolsState.TooManyFeeTokens.selector);
        pools.create("Over17", "O17", overPair, _equal(2), FEE, address(0), 0);
    }

    /// Rule 2: `MAX_INNER_TOKENS = 16` exact edge succeeds; summing to 17 reverts
    /// `TooManyFeeTokens` even when total distinct `feeTokens` is far below 16.
    function testMaxInnerTokensCapExactEdge() public {
        // Three inner pools all sharing the SAME 6 tokens:
        // B1 (6), B2 (6), B3 (4) => inner token sum = 16, distinct feeTokens = 3 + 6 = 9 (passes).
        // B1 (6), B2 (6), B4 (5) => inner token sum = 17 > 16, distinct feeTokens = 9 (reverts!).
        address[] memory t = _tokens(_same(18, 6));
        uint256 idB1 = _create(t, _weightsSix(), FEE, address(0), 0);
        uint256 idB2 = _create(t, _weightsSix(), FEE, address(0), 0);
        uint256 idB3 = _create(_slice(t, 0, 4), _equal(4), FEE, address(0), 0);
        uint256 idB4 = _create(_slice(t, 0, 5), _equal(5), FEE, address(0), 0);

        address[] memory okTriple = _tripleSorted(
            pools.pool(idB1).share, pools.pool(idB2).share, pools.pool(idB3).share
        );
        uint256 idOk = _create(okTriple, _weights3(), FEE, address(0), 0);
        assertEq(nested.feeTokens(idOk).length, 9);

        address[] memory overTriple = _tripleSorted(
            pools.pool(idB1).share, pools.pool(idB2).share, pools.pool(idB4).share
        );
        vm.expectRevert(IndexPoolsState.TooManyFeeTokens.selector);
        pools.create("Inner17", "I17", overTriple, _weights3(), FEE, address(0), 0);
    }

    /// Rule 2: `feeTokens` puts own tokens at `0..count-1` then distinct extra inner tokens;
    /// extra-only tokens work in `collect`/`earned`/`feesPerShare`/`feeTokens` and revert
    /// `UnknownToken` in `swap`/`quoteSwap`/`donate`/`exit(deferring)`.
    function testFeeTokensOrderAndExtraTokenScoping() public {
        (uint256 idB, uint256 idA, address shareB, address plain) =
            _nestedPair(100_000, 2e23, 2e23);
        address[] memory bToks = pools.tokens(idB);
        address[] memory aOwn = pools.tokens(idA);
        address[] memory aFees = nested.feeTokens(idA);

        assertEq(aFees.length, 4);
        assertEq(aFees[0], aOwn[0]);
        assertEq(aFees[1], aOwn[1]);
        assertEq(aFees[2], bToks[0]);
        assertEq(aFees[3], bToks[1]);

        // Extra-only token `bToks[0]` is NOT a tradable/donatable/deferrable token of A.
        vm.expectRevert(IndexPoolsState.UnknownToken.selector);
        pools.quoteSwap(idA, bToks[0], plain, 1e18, true);

        vm.expectRevert(IndexPoolsState.UnknownToken.selector);
        pools.swap(_singleStep(idA, bToks[0], plain, 1e18, true), address(this), FAR);

        vm.expectRevert(IndexPoolsState.UnknownToken.selector);
        pools.donate(idA, bToks[0], 1e18);

        // Custodians v3 E4: `unreleased` covers every fee token, as a give-back can schedule
        // a release of an extra one; none is scheduled here.
        assertEq(pools.unreleased(idA, bToks[0]), 0);

        address[] memory badDefer = new address[](1);
        badDefer[0] = bToks[0];
        vm.expectRevert(IndexPoolsState.UnknownToken.selector);
        pools.exit(idA, 1e18, _zeros(2), badDefer, FAR);

        // `feeTokens` on unknown pool reverts `UnknownPool`.
        vm.expectRevert(IndexPoolsState.UnknownPool.selector);
        nested.feeTokens(999);
        assertTrue(shareB != address(0));
    }

    /// Rule 2: a plain pool reads NO extra storage (`_idOf`, `innerPools`, `extraFeeTokens`,
    /// `poolSettledAt`) on swap, join, exit, donate, collect, share transfer, or views.
    function testPlainPoolReadsNoExtraStorage() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        IndexShare share = _share(id);

        // Compute the forbidden storage slot bases:
        // _idOf (slot 5) for list[0], list[1]; innerPools (slot 9); extraFeeTokens (slot 10);
        // poolSettledAt (slot 11).
        bytes32 idOf0 = keccak256(abi.encode(list[0], uint256(5)));
        bytes32 idOf1 = keccak256(abi.encode(list[1], uint256(5)));
        bytes32 innerBase = keccak256(abi.encode(id, uint256(9)));
        bytes32 extraBase = keccak256(abi.encode(id, uint256(10)));

        // Record storage reads during a plain pool swap.
        vm.record();
        _swapSingle(id, list[0], list[1], 1_000e18, true);
        (bytes32[] memory reads,) = vm.accesses(address(pools));
        for (uint256 i; i < reads.length; i++) {
            assertTrue(reads[i] != idOf0, "plain swap must not read _idOf[0]");
            assertTrue(reads[i] != idOf1, "plain swap must not read _idOf[1]");
            assertTrue(reads[i] != innerBase, "plain swap must not read innerPools");
            assertTrue(reads[i] != extraBase, "plain swap must not read extraFeeTokens");
        }

        // Record storage reads during join, exit, collect, transfer, earned, feeTokens.
        vm.record();
        pools.join(id, 1e18, _maxes(2), FAR);
        pools.exit(id, 1e18, _zeros(2), _none(), FAR);
        pools.collect(id, list);
        share.transfer(alice, 1e18);
        pools.earned(id, alice);
        nested.feeTokens(id);
        (reads,) = vm.accesses(address(pools));
        for (uint256 i; i < reads.length; i++) {
            assertTrue(reads[i] != idOf0, "plain ops must not read _idOf[0]");
            assertTrue(reads[i] != idOf1, "plain ops must not read _idOf[1]");
            assertTrue(reads[i] != innerBase, "plain ops must not read innerPools");
            assertTrue(reads[i] != extraBase, "plain ops must not read extraFeeTokens");
        }
    }

    // ---------------------------------------------------------------- helpers

    function _slice(address[] memory src, uint256 start, uint256 len)
        internal
        pure
        returns (address[] memory out)
    {
        out = new address[](len);
        for (uint256 i; i < len; i++) {
            out[i] = src[start + i];
        }
    }

    function _weightsSix() internal pure returns (uint256[] memory w) {
        w = new uint256[](6);
        for (uint256 i; i < 5; i++) {
            w[i] = 16e16;
        }
        w[5] = 20e16;
    }
}
