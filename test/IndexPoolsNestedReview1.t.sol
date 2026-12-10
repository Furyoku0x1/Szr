// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IIndexPoolsHook } from "../src/interfaces/IIndexPoolsHook.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { PoolsHook } from "./utils/IndexPoolsHookMocks.sol";
import { IndexPoolsNestedWorld } from "./utils/IndexPoolsNestedWorld.sol";

/// @notice Tests for nested index review 1 fixes (`docs/specs/index-nested.md` Rule 5 single
/// floor, `swap` recipient zero refusal, and review edge cases a-i).
contract IndexPoolsNestedReview1Test is IndexPoolsNestedWorld {
    using FixedPointMathLib for uint256;

    uint256 internal constant Q128 = 1 << 128;

    struct TwoOuters {
        uint256 idB;
        uint256 idA1;
        uint256 idA2;
        address shareB;
        address x;
        address y;
    }

    // ---------------------------------------------------------------- a: reviewer's case

    /// Item a: B with 6-decimal tokens, A holding 1e-6 of B's supply, 200 swaps on B with a
    /// 1-share join(A) after each. Under single-floor Rule 5, A's holder ends with the same
    /// earned as with no activity on A, within 1 unit total (two-floor lost 49 vs 0).
    function testReviewerCaseSixDecimalTwoHundredSwapsWithOneShareJoins() public {
        uint256 idB = _pool(_pair(6, 6), _equal(2), 100_000_000, address(0), 0);
        address shareB = pools.pool(idB).share;
        address plain = address(new IndexToken(18));
        IndexToken(plain).mint(address(this), 1e30);
        IndexToken(plain).approve(address(pools), type(uint256).max);
        IndexShare(shareB).approve(address(pools), type(uint256).max);

        // A holds 1e18 / 1e24 = 1e-6 of B's supply, with supply[A] = 1e18.
        address[] memory listA = _pairSorted(shareB, plain);
        uint256 idA = _create(listA, _equal(2), FEE, address(0), 0);
        uint256[] memory amts = new uint256[](2);
        amts[0] = 1e18;
        amts[1] = 1e18;
        pools.start(idA, amts, 1e18, FAR);

        // Fund alice for 200 one-share joins on A.
        IndexShare(shareB).transfer(alice, 1e18);
        IndexToken(plain).mint(alice, 1e18);
        _approveAll(alice, listA);

        address[] memory bToks = pools.tokens(idB);
        uint256 idxB0 = _indexOf(nested.feeTokens(idA), bToks[0]);
        uint256 snap = vm.snapshotState();

        // Baseline: 200 swaps on B with NO activity on A (~0.245 raw units/swap -> ~49 total).
        for (uint256 k; k < 200; k++) {
            _swapSingle(idB, bToks[0], bToks[1], 96_000_000, true);
        }
        uint256 baseline = pools.earned(idA, address(this))[idxB0];
        assertGe(baseline, 48, "baseline earned ~49 units");

        // With 1-share join(A) after every single B swap.
        vm.revertToState(snap);
        for (uint256 k; k < 200; k++) {
            _swapSingle(idB, bToks[0], bToks[1], 96_000_000, true);
            vm.prank(alice);
            pools.join(idA, 1, _maxes(2), FAR);
        }
        uint256 withJoins = pools.earned(idA, address(this))[idxB0];
        assertApproxEqAbs(withJoins, baseline, 1, "single-floor matches baseline within 1 unit");

        address[] memory one = new address[](1);
        one[0] = bToks[0];
        assertEq(pools.collect(idA, one)[0], withJoins, "collect matches earned view");
    }

    // ---------------------------------------------------------------- b: B donation mid-release

    /// Item b: a B donation mid-release while one swap call moves S_B into A1 and out of A2
    /// stays solvent and lets every holder collect every fee token.
    function testInnerDonationMidReleaseDuringTwoOuterSwapStaysSolvent() public {
        TwoOuters memory w = _twoOuters(100_000, 2e23);
        address[] memory bToks = pools.tokens(w.idB);

        // Spread shares across multiple holders on B, A1, A2.
        IndexShare(w.shareB).transfer(alice, 1e23);
        _share(w.idA1).transfer(alice, 3e23);
        _share(w.idA2).transfer(bob, 4e23);
        IndexToken(w.y).mint(alice, 1e30);
        _approveAll(alice, _pairSorted(w.shareB, w.y));

        // Donate to B and warp halfway through release (mid-release).
        pools.donate(w.idB, bToks[0], 10_000e18);
        pools.donate(w.idB, bToks[1], 8_000e18);
        vm.warp(block.timestamp + pools.DONATION_RELEASE() / 2);

        // One swap call moves S_B into A1 and out of A2 while B's donations are mid-release.
        IndexPools.Step[] memory steps = new IndexPools.Step[](2);
        steps[0] = _step(w.idA1, w.shareB, w.x, 3e22);
        steps[1] = _step(w.idA2, w.y, w.shareB, 1e22);
        vm.prank(alice);
        pools.swap(steps, bob, FAR);

        uint256[] memory pids = _ids3(w.idB, w.idA1, w.idA2);
        address[] memory holders = _holders4();
        _assertSolventAll(bToks, w.shareB, w.x, w.y, pids, holders);

        // Warp past full release and let every non-DEAD holder collect all fee tokens.
        vm.warp(block.timestamp + pools.DONATION_RELEASE());
        _assertSolventAll(bToks, w.shareB, w.x, w.y, pids, holders);
        _collectAllPools(address(this), pids);
        _collectAllPools(alice, pids);
        _collectAllPools(bob, pids);
        _assertSolventAll(bToks, w.shareB, w.x, w.y, pids, holders);
    }

    // ---------------------------------------------------------------- c: CHAIN through shares

    /// Item c: `CHAIN` through inner shares, including net-zero `[A1: X -> S_B, A2: S_B (CHAIN)
    /// -> Y]` where the caller holds zero `S_B` and zero `S_B` allowance.
    function testChainThroughSharesNetZero() public {
        TwoOuters memory w = _twoOuters(100_000, 2e23);
        address[] memory bToks = pools.tokens(w.idB);
        _swapSingle(w.idB, bToks[0], bToks[1], 10_000e18, true);

        // Alice has X only: zero S_B balance and zero S_B approval.
        IndexToken(w.x).mint(alice, 5e22);
        vm.prank(alice);
        IndexToken(w.x).approve(address(pools), type(uint256).max);
        assertEq(IndexShare(w.shareB).balanceOf(alice), 0);

        uint256 poolsSBBefore = IndexShare(w.shareB).balanceOf(address(pools));
        uint256 a1SBBefore = _storedOf(w.idA1, w.shareB);
        uint256 a2SBBefore = _storedOf(w.idA2, w.shareB);

        IndexPools.Step[] memory steps = new IndexPools.Step[](2);
        steps[0] = _step(w.idA1, w.x, w.shareB, 2e22);
        steps[1] = _step(w.idA2, w.shareB, w.y, pools.CHAIN());
        vm.prank(alice);
        (uint256[] memory ins, uint256[] memory outs) = pools.swap(steps, bob, FAR);

        assertEq(ins[1], outs[0], "chained step took exact S_B output of step 0");
        assertEq(IndexShare(w.shareB).balanceOf(alice), 0, "net-zero: alice S_B unchanged");
        assertEq(IndexShare(w.shareB).balanceOf(bob), 0, "net-zero: bob S_B unchanged");
        assertEq(
            IndexShare(w.shareB).balanceOf(address(pools)),
            poolsSBBefore,
            "net-zero: singleton S_B unchanged"
        );
        assertEq(_storedOf(w.idA1, w.shareB), a1SBBefore - outs[0], "A1 stored S_B decreased");
        assertGt(_storedOf(w.idA2, w.shareB), a2SBBefore, "A2 stored S_B increased");
        assertEq(IndexToken(w.y).balanceOf(bob), outs[1], "bob received Y");

        uint256[] memory pids = _ids3(w.idB, w.idA1, w.idA2);
        _assertSolventAll(bToks, w.shareB, w.x, w.y, pids, _holders4());
    }

    // ---------------------------------------------------------------- d: [A1: S_B in, A2: S_B out]

    /// Item d: `[A1: S_B in, A2: S_B out]` with no B step passes and stays solvent for both
    /// net-inflow and net-outflow of `S_B`.
    function testTwoOuterSwapShareInAndOutWithNoInnerStep() public {
        TwoOuters memory w = _twoOuters(100_000, 2e23);
        address[] memory bToks = pools.tokens(w.idB);
        IndexShare(w.shareB).transfer(alice, 1e23);
        IndexToken(w.y).mint(alice, 1e30);
        _approveAll(alice, _pairSorted(w.shareB, w.y));

        // Accrue pending B fees before the two-outer swap.
        _swapSingle(w.idB, bToks[0], bToks[1], 10_000e18, true);
        uint256 aliceBBefore = pools.earned(w.idB, alice)[0];
        assertGt(aliceBBefore, 0);

        // Case 1: net S_B inflow (A1 takes 3e22 S_B, A2 gives < 3e22 S_B).
        IndexPools.Step[] memory netIn = new IndexPools.Step[](2);
        netIn[0] = _step(w.idA1, w.shareB, w.x, 3e22);
        netIn[1] = _step(w.idA2, w.y, w.shareB, 1e22);
        vm.prank(alice);
        pools.swap(netIn, bob, FAR);
        assertEq(pools.earned(w.idB, alice)[0], aliceBBefore, "payer kept prior B fees");

        // Case 2: net S_B outflow (A1 takes 5e21 S_B, A2 gives > 5e21 S_B to fresh carol).
        IndexPools.Step[] memory netOut = new IndexPools.Step[](2);
        netOut[0] = _step(w.idA1, w.shareB, w.x, 5e21);
        netOut[1] = _step(w.idA2, w.y, w.shareB, 4e22);
        vm.prank(alice);
        pools.swap(netOut, carol, FAR);
        assertGt(IndexShare(w.shareB).balanceOf(carol), 0, "carol received net S_B");
        assertEq(pools.earned(w.idB, carol)[0], 0, "recipient S_B carries no past B fees");

        uint256[] memory pids = _ids3(w.idB, w.idA1, w.idA2);
        address[] memory holders = new address[](5);
        holders[0] = address(this);
        holders[1] = alice;
        holders[2] = bob;
        holders[3] = carol;
        holders[4] = pools.DEAD();
        _assertSolventAll(bToks, w.shareB, w.x, w.y, pids, holders);
    }

    // ---------------------------------------------------------------- e: poolsMove refusals

    /// Item e: `IndexShare.poolsMove` refuses non-pools callers, zero addresses, `from == to`,
    /// and neither side equal to `pools`.
    function testPoolsMoveRefusals() public {
        uint256 idB = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        IndexShare shareB = _share(idB);
        shareB.transfer(alice, 1e22);

        // Non-pools caller.
        vm.prank(alice);
        vm.expectRevert(IndexShare.NotPools.selector);
        shareB.poolsMove(alice, address(pools), 1e18);

        // Zero address on either or both sides.
        vm.prank(address(pools));
        vm.expectRevert(IndexShare.InvalidRecipient.selector);
        shareB.poolsMove(address(0), address(pools), 1e18);

        vm.prank(address(pools));
        vm.expectRevert(IndexShare.InvalidRecipient.selector);
        shareB.poolsMove(address(pools), address(0), 1e18);

        vm.prank(address(pools));
        vm.expectRevert(IndexShare.InvalidRecipient.selector);
        shareB.poolsMove(address(0), address(0), 1e18);

        // from == to (both pools == pools and non-pools == non-pools).
        vm.prank(address(pools));
        vm.expectRevert(IndexShare.InvalidRecipient.selector);
        shareB.poolsMove(address(pools), address(pools), 1e18);

        vm.prank(address(pools));
        vm.expectRevert(IndexShare.InvalidRecipient.selector);
        shareB.poolsMove(alice, alice, 1e18);

        // Neither side is pools.
        vm.prank(address(pools));
        vm.expectRevert(IndexShare.InvalidRecipient.selector);
        shareB.poolsMove(alice, bob, 1e18);
    }

    // ---------------------------------------------------------------- f: collect duplicates/mixed

    /// Item f: `collect` on an outer pool with duplicated tokens and with an inner fee token
    /// plus own tokens (plain and `S_B`) in one call pays once and matches `earned` exactly.
    function testCollectOuterDuplicatedAndMixedOwnPlusInner() public {
        (uint256 idB, uint256 idA, address shareB, address plain) =
            _nestedPair(100_000, 2e23, 2e23);
        address[] memory bToks = pools.tokens(idB);
        _share(idA).transfer(alice, 4e23);

        // Accrue own fees (plain and S_B) on A and inner fees (b0, b1) on B.
        _swapSingle(idA, plain, shareB, 5e21, true);
        _swapSingle(idA, shareB, plain, 5e21, true);
        _swapSingle(idB, bToks[0], bToks[1], 10_000e18, true);
        _swapSingle(idB, bToks[1], bToks[0], 8_000e18, true);

        address[] memory fees = nested.feeTokens(idA);
        uint256[] memory exp = pools.earned(idA, alice);
        uint256 expB0 = exp[_indexOf(fees, bToks[0])];
        uint256 expPlain = exp[_indexOf(fees, plain)];
        uint256 expSB = exp[_indexOf(fees, shareB)];
        assertGt(expB0, 0);
        assertGt(expPlain, 0);
        assertGt(expSB, 0);

        // One call mixing inner fee token + own plain + own S_B + duplicates of each.
        address[] memory req = new address[](6);
        req[0] = bToks[0];
        req[1] = plain;
        req[2] = shareB;
        req[3] = bToks[0];
        req[4] = plain;
        req[5] = shareB;

        vm.prank(alice);
        uint256[] memory got = pools.collect(idA, req);
        assertEq(got[0], expB0, "inner fee token paid exact");
        assertEq(got[1], expPlain, "own plain token paid exact");
        assertEq(got[2], expSB, "own share token paid exact");
        assertEq(got[3], 0, "duplicate inner token paid zero");
        assertEq(got[4], 0, "duplicate plain token paid zero");
        assertEq(got[5], 0, "duplicate share token paid zero");
        assertEq(ERC20(bToks[0]).balanceOf(alice), expB0);
        assertEq(ERC20(plain).balanceOf(alice), expPlain);
        assertEq(IndexShare(shareB).balanceOf(alice), expSB);
        assertEq(pools.earned(idB, alice)[0], 0, "collected S_B carries no past B fees");
    }

    // ---------------------------------------------------------------- g: two inners share token

    /// Item g: an outer pool with two inner pools sharing a token the outer does not list maps
    /// that token to one fee index and `collect` pays the exact sum of both inner pools.
    function testTwoInnersSharingUnlistedTokenMapToOneFeeIndex() public {
        address[] memory t = _tokens(_same(18, 4));
        // B1 = [t0, t1], B2 = [t1, t2]; A = [S_B1, S_B2, t3] (t1 unlisted on A).
        uint256 idB1 =
            _poolWithTokens(_pairSorted(t[0], t[1]), _equal(2), _units(100_000, 100_000), FEE);
        uint256 idB2 =
            _poolWithTokens(_pairSorted(t[1], t[2]), _equal(2), _units(100_000, 100_000), FEE);
        address sB1 = pools.pool(idB1).share;
        address sB2 = pools.pool(idB2).share;
        address[] memory listA = _tripleSorted(sB1, sB2, t[3]);
        uint256 idA = _create(listA, _weights3(), FEE, address(0), 0);
        uint256[] memory amts = new uint256[](3);
        amts[0] = 2e23;
        amts[1] = 3e23;
        amts[2] = 4e23;
        _startMixed(idA, amts, 1e24);

        // t1 appears exactly once in feeTokens(A) and not in tokens(A).
        _assertSingleFeeHit(idA, t[1], 6);

        // Accrue swap and mid-release donation fees in t1 on BOTH B1 and B2.
        _swapSingle(idB1, t[1], t[0], 5_000e18, true);
        _swapSingle(idB2, t[1], t[2], 7_000e18, true);
        pools.donate(idB1, t[1], 1_000e18);
        pools.donate(idB2, t[1], 2_000e18);
        vm.warp(block.timestamp + pools.DONATION_RELEASE() / 2);

        uint256 expectedFps = _expectedDualFps(idA, idB1, idB2, t[1]);
        uint256 expectedPay = _share(idA).balanceOf(address(this)).fullMulDiv(expectedFps, Q128);

        assertEq(pools.feesPerShare(idA, t[1]), expectedFps, "fps equals exact sum");
        address[] memory one = new address[](1);
        one[0] = t[1];
        uint256 beforeBal = ERC20(t[1]).balanceOf(address(this));
        uint256[] memory got = pools.collect(idA, one);
        assertEq(got[0], expectedPay, "collect pays exact sum from B1 + B2");
        assertEq(ERC20(t[1]).balanceOf(address(this)), beforeBal + expectedPay);
    }

    // ---------------------------------------------------------------- h: swap to address(0)

    /// Item h: `swap` with `recipient == address(0)` reverts `InvalidRecipient` before any hook
    /// runs, for both plain and share outputs.
    function testSwapToZeroRecipientRevertsBeforeHooks() public {
        PoolsHook hook = new PoolsHook(pools);
        hook.setMode(PoolsHook.Mode.Block);
        uint256 idB = _pool(_pair(18, 18), _equal(2), 100_000, address(hook), 1_000_000);
        address[] memory bToks = pools.tokens(idB);
        address shareB = pools.pool(idB).share;

        address plain = address(new IndexToken(18));
        IndexToken(plain).mint(address(this), 1e30);
        IndexToken(plain).approve(address(pools), type(uint256).max);
        IndexShare(shareB).approve(address(pools), type(uint256).max);
        address[] memory listA = _pairSorted(shareB, plain);
        uint256 idA = _create(listA, _equal(2), FEE, address(hook), 1_000_000);
        uint256[] memory amts = new uint256[](2);
        amts[0] = 2e23;
        amts[1] = 2e23;
        pools.start(idA, amts, 1e24, FAR);

        // Sanity: valid recipient reaches the blocking hook on both B and A.
        vm.expectRevert(IIndexPoolsHook.Blocked.selector);
        pools.swap(_singleStep(idB, bToks[0], bToks[1], 1e18, true), alice, FAR);
        vm.expectRevert(IIndexPoolsHook.Blocked.selector);
        pools.swap(_singleStep(idA, plain, shareB, 1e18, true), alice, FAR);

        // Plain output to address(0): InvalidRecipient before hook runs.
        vm.expectRevert(IndexPoolsState.InvalidRecipient.selector);
        pools.swap(_singleStep(idB, bToks[0], bToks[1], 1e18, true), address(0), FAR);

        // Share output to address(0): InvalidRecipient before hook runs.
        vm.expectRevert(IndexPoolsState.InvalidRecipient.selector);
        pools.swap(_singleStep(idA, plain, shareB, 1e18, true), address(0), FAR);

        // Plain output from outer pool to address(0): InvalidRecipient before hook runs.
        vm.expectRevert(IndexPoolsState.InvalidRecipient.selector);
        pools.swap(_singleStep(idA, shareB, plain, 1e18, true), address(0), FAR);
        assertEq(hook.beforeCount(), 0, "hook never ran");
    }

    // ---------------------------------------------------------------- i: selector disjointness

    /// Item i: selectors of `IndexPools` and `IndexPoolsAux` read from compiled ABI artifacts
    /// are completely disjoint (no collision and no duplicates within either contract).
    function testMainAndAuxSelectorsAreDisjoint() public view {
        string memory outDir = keccak256(bytes(vm.envOr("FOUNDRY_PROFILE", string(""))))
            == keccak256("amsterdam")
            ? "out-amsterdam"
            : "out";
        string memory mainJson =
            vm.readFile(string.concat(outDir, "/IndexPools.sol/IndexPools.json"));
        string memory auxJson =
            vm.readFile(string.concat(outDir, "/IndexPoolsAux.sol/IndexPoolsAux.json"));
        string[] memory mainSigs = vm.parseJsonKeys(mainJson, ".methodIdentifiers");
        string[] memory auxSigs = vm.parseJsonKeys(auxJson, ".methodIdentifiers");

        assertGt(mainSigs.length, 0, "IndexPools ABI has selectors");
        assertGt(auxSigs.length, 0, "IndexPoolsAux ABI has selectors");

        bytes4[] memory mainSels = _selectorsOf(mainSigs);
        bytes4[] memory auxSels = _selectorsOf(auxSigs);

        for (uint256 i; i < mainSels.length; i++) {
            for (uint256 j = i + 1; j < mainSels.length; j++) {
                assertTrue(mainSels[i] != mainSels[j], "duplicate selector in IndexPools");
            }
            for (uint256 j; j < auxSels.length; j++) {
                assertTrue(
                    mainSels[i] != auxSels[j],
                    string.concat("selector collision: ", mainSigs[i], " vs ", auxSigs[j])
                );
            }
        }
        for (uint256 i; i < auxSels.length; i++) {
            for (uint256 j = i + 1; j < auxSels.length; j++) {
                assertTrue(auxSels[i] != auxSels[j], "duplicate selector in IndexPoolsAux");
            }
        }
    }

    // ---------------------------------------------------------------- helpers

    function _twoOuters(uint256 innerUnits, uint256 outerAmt)
        internal
        returns (TwoOuters memory w)
    {
        w.idB = _pool(_pair(18, 18), _equal(2), innerUnits, address(0), 0);
        w.shareB = pools.pool(w.idB).share;
        w.x = address(new IndexToken(18));
        w.y = address(new IndexToken(18));
        IndexToken(w.x).mint(address(this), 1e40);
        IndexToken(w.y).mint(address(this), 1e40);
        IndexToken(w.x).approve(address(pools), type(uint256).max);
        IndexToken(w.y).approve(address(pools), type(uint256).max);
        IndexShare(w.shareB).approve(address(pools), type(uint256).max);

        w.idA1 = _create(_pairSorted(w.shareB, w.x), _equal(2), FEE, address(0), 0);
        w.idA2 = _create(_pairSorted(w.shareB, w.y), _equal(2), FEE, address(0), 0);
        uint256[] memory amts = new uint256[](2);
        amts[0] = outerAmt;
        amts[1] = outerAmt;
        pools.start(w.idA1, amts, 1e24, FAR);
        pools.start(w.idA2, amts, 1e24, FAR);
        _share(w.idA1).approve(address(pools), type(uint256).max);
        _share(w.idA2).approve(address(pools), type(uint256).max);
    }

    function _storedOf(uint256 id, address token) internal view returns (uint256) {
        return pools.balances(id)[_indexOf(pools.tokens(id), token)];
    }

    function _assertSingleFeeHit(uint256 id, address token, uint256 expectedLen) internal view {
        address[] memory fees = nested.feeTokens(id);
        assertEq(fees.length, expectedLen, "unexpected feeTokens length");
        uint256 hits;
        for (uint256 i; i < fees.length; i++) {
            if (fees[i] == token) hits++;
        }
        assertEq(hits, 1, "shared unlisted token has exactly one fee index");
    }

    function _expectedDualFps(uint256 idA, uint256 idB1, uint256 idB2, address token)
        internal
        view
        returns (uint256)
    {
        uint256 supplyA = pools.totalSupply(idA);
        uint256 held1 = _storedOf(idA, pools.pool(idB1).share);
        uint256 held2 = _storedOf(idA, pools.pool(idB2).share);
        return held1.fullMulDiv(pools.feesPerShare(idB1, token), supplyA)
            + held2.fullMulDiv(pools.feesPerShare(idB2, token), supplyA);
    }

    function _ids3(uint256 a, uint256 b, uint256 c)
        internal
        pure
        returns (uint256[] memory out)
    {
        out = new uint256[](3);
        out[0] = a;
        out[1] = b;
        out[2] = c;
    }

    function _holders4() internal view returns (address[] memory out) {
        out = new address[](4);
        out[0] = address(this);
        out[1] = alice;
        out[2] = bob;
        out[3] = pools.DEAD();
    }

    function _assertSolventAll(
        address[] memory bToks,
        address shareB,
        address x,
        address y,
        uint256[] memory pids,
        address[] memory holders
    ) internal view {
        _assertSolvent(bToks[0], pids, holders);
        _assertSolvent(bToks[1], pids, holders);
        _assertSolvent(shareB, pids, holders);
        _assertSolvent(x, pids, holders);
        _assertSolvent(y, pids, holders);
    }

    function _collectAllPools(address who, uint256[] memory pids) internal {
        for (uint256 k; k < pids.length; k++) {
            address[] memory fees = nested.feeTokens(pids[k]);
            uint256[] memory exp = pools.earned(pids[k], who);
            vm.prank(who);
            uint256[] memory got = pools.collect(pids[k], fees);
            for (uint256 i; i < fees.length; i++) {
                assertEq(got[i], exp[i], "collect matches earned view");
            }
        }
    }

    function _selectorsOf(string[] memory sigs) internal pure returns (bytes4[] memory sels) {
        sels = new bytes4[](sigs.length);
        for (uint256 i; i < sigs.length; i++) {
            sels[i] = bytes4(keccak256(bytes(sigs[i])));
        }
    }
}
