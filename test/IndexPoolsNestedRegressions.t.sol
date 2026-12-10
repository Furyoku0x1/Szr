// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { IndexPoolsNestedWorld } from "./utils/IndexPoolsNestedWorld.sol";

/// @notice Item 2 regressions for `docs/specs/index-nested.md` (each notes which rule it guards).
contract IndexPoolsNestedRegressionsTest is IndexPoolsNestedWorld {
    // ---------------------------------------------------------------- Rule 6: step ordering

    /// Rule 6: `[A1: S_B in, B: swap, A2: S_B out]` must revert `InnerAfterShare`.
    /// Fails without Rule 6 because B's fee would credit both A1's booked S_B and the payer.
    function testSwapOuterInInnerSwapOuterOutReverts() public {
        (uint256 idB, uint256 idA1, address shareB, address plain) =
            _nestedPair(100_000, 2e23, 2e23);
        address[] memory listA2 = _pairSorted(shareB, plain);
        uint256 idA2 = _create(listA2, _equal(2), FEE, address(0), 0);
        uint256[] memory amts = new uint256[](2);
        amts[0] = 2e23;
        amts[1] = 2e23;
        _startMixed(idA2, amts, 1e24);

        address[] memory bToks = pools.tokens(idB);
        IndexPools.Step[] memory steps = new IndexPools.Step[](3);
        steps[0] = _step(idA1, shareB, plain, 1e21);
        steps[1] = _step(idB, bToks[0], bToks[1], 10_000e18);
        steps[2] = _step(idA2, plain, shareB, 1e21);

        vm.expectRevert(IndexPoolsState.InnerAfterShare.selector);
        pools.swap(steps, address(this), FAR);
    }

    /// Rule 6: `[A: S_B in, B: swap]` and `[A: S_B out, B: swap]` must revert `InnerAfterShare`.
    /// Fails without Rule 6 checking both `tokenIn == S_B` and `tokenOut == S_B`.
    function testSwapOuterMoveThenInnerSwapRevertsBothDirections() public {
        (uint256 idB, uint256 idA, address shareB, address plain) =
            _nestedPair(100_000, 2e23, 2e23);
        address[] memory bToks = pools.tokens(idB);

        // S_B as tokenIn then B swap.
        IndexPools.Step[] memory inFirst = new IndexPools.Step[](2);
        inFirst[0] = _step(idA, shareB, plain, 1e21);
        inFirst[1] = _step(idB, bToks[0], bToks[1], 10_000e18);
        vm.expectRevert(IndexPoolsState.InnerAfterShare.selector);
        pools.swap(inFirst, address(this), FAR);

        // S_B as tokenOut then B swap.
        IndexPools.Step[] memory outFirst = new IndexPools.Step[](2);
        outFirst[0] = _step(idA, plain, shareB, 1e21);
        outFirst[1] = _step(idB, bToks[0], bToks[1], 10_000e18);
        vm.expectRevert(IndexPoolsState.InnerAfterShare.selector);
        pools.swap(outFirst, address(this), FAR);
    }

    /// Rules 4, 5, 6: `[B: swap, A: S_B in]` passes and stays solvent across B and A.
    /// Fails without Rules 4/5/6 (double earning or wrong sync order before stored[A][S_B] rises).
    function testSwapInnerThenOuterShareInPassesAndStaysSolvent() public {
        (uint256 idB, uint256 idA, address shareB, address plain) =
            _nestedPair(100_000, 2e23, 2e23);
        address[] memory bToks = pools.tokens(idB);

        IndexPools.Step[] memory steps = new IndexPools.Step[](2);
        steps[0] = _step(idB, bToks[0], bToks[1], 10_000e18);
        steps[1] = _step(idA, shareB, plain, 5e22);
        pools.swap(steps, address(this), FAR);

        uint256[] memory pids = new uint256[](2);
        pids[0] = idB;
        pids[1] = idA;
        address[] memory holders = new address[](3);
        holders[0] = address(this);
        holders[1] = pools.DEAD();
        holders[2] = address(pools);

        _assertSolvent(bToks[0], pids, holders);
        _assertSolvent(bToks[1], pids, holders);
        _assertSolvent(shareB, pids, holders);
        _assertSolvent(plain, pids, holders);

        // Singleton holds zero holderFees on B (Rule 3 / N6).
        uint256[] memory singletonEarned = pools.earned(idB, address(pools));
        assertEq(singletonEarned[0], 0);
        assertEq(singletonEarned[1], 0);

        // Both B's direct holder and A's holder earned from B's swap without exceeding B's fee.
        uint256 idxB0InA = _indexOf(nested.feeTokens(idA), bToks[0]);
        uint256 earnedOnA = pools.earned(idA, address(this))[idxB0InA];
        uint256 earnedOnB = pools.earned(idB, address(this))[0];
        assertGt(earnedOnA, 0, "A earned from B swap on its pre-step S_B");
        assertGt(earnedOnB, 0, "payer kept B fees on its pre-move S_B");
        // Collect both and verify exact payout succeeds without insolvency.
        pools.collect(idB, bToks);
        pools.collect(idA, nested.feeTokens(idA));
    }

    // ---------------------------------------------------------------- Rule 4 & 5: join with fees

    /// Rules 4 & 5: joining A with `S_B` that carries uncollected B fees keeps those fees on the
    /// payer, credits none of them to A, and leaves exact totals across B and A.
    /// Fails without Rule 4 (`_pullToken` settling payer via `poolsMove`) or Rule 5.
    function testJoinWithFeeBearingShareKeepsFeesOnPayer() public {
        (uint256 idB, uint256 idA, address shareB, address plain) =
            _nestedPair(100_000, 2e23, 2e23);
        address[] memory bToks = pools.tokens(idB);

        // Give alice S_B and plain; run a swap on B so S_B carries uncollected fees.
        IndexShare(shareB).transfer(alice, 2e23);
        IndexToken(plain).mint(alice, 1e30);
        _approveAll(alice, pools.tokens(idA));
        _swapSingle(idB, bToks[0], bToks[1], 10_000e18, true);

        uint256 aliceEarnedBBefore = pools.earned(idB, alice)[0];
        uint256 idxB0InA = _indexOf(nested.feeTokens(idA), bToks[0]);
        uint256 ownerEarnedABefore = pools.earned(idA, address(this))[idxB0InA];
        assertGt(aliceEarnedBBefore, 0);
        assertGt(ownerEarnedABefore, 0);

        vm.prank(alice);
        pools.join(idA, 5e23, _maxes(2), FAR);

        // Payer kept all B fees earned before the join; none were credited to A or alice on A.
        assertEq(pools.earned(idB, alice)[0], aliceEarnedBBefore, "payer keeps B fees");
        assertEq(pools.earned(idA, alice)[idxB0InA], 0, "new joiner gets no past B fees on A");
        assertEq(
            pools.earned(idA, address(this))[idxB0InA],
            ownerEarnedABefore,
            "existing A holder gains nothing from payer's past B fees"
        );
        assertEq(pools.earned(idB, address(pools))[0], 0, "singleton earns nothing on B");

        // Alice can collect her exact B fees directly from B.
        vm.prank(alice);
        uint256[] memory collected = pools.collect(idB, bToks);
        assertEq(collected[0], aliceEarnedBBefore);
    }

    // ---------------------------------------------------------------- Rule 5: start history

    /// Rule 5: `start(A)` sets `poolSettledAt` checkpoints only and earns none of B's history.
    /// Fails without Rule 5 calling `_syncAll(A)` in `start` before storing `S_B`.
    function testStartEarnsNoneOfInnerHistory() public {
        uint256 idB = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory bToks = pools.tokens(idB);
        address shareB = pools.pool(idB).share;
        address plain = address(new IndexToken(18));

        // Accrue both swap fees and a partially-released donation on B before starting A.
        _swapSingle(idB, bToks[0], bToks[1], 10_000e18, true);
        pools.donate(idB, bToks[1], 5_000e18);
        vm.warp(block.timestamp + pools.DONATION_RELEASE() / 2);

        uint256[] memory creatorB = pools.earned(idB, address(this));
        assertGt(creatorB[0], 0);
        assertGt(creatorB[1], 0);

        address[] memory listA = _pairSorted(shareB, plain);
        uint256 idA = _create(listA, _equal(2), FEE, address(0), 0);
        uint256[] memory amts = new uint256[](2);
        amts[0] = 2e23;
        amts[1] = 2e23;
        _startMixed(idA, amts, 1e24);

        // Immediately after start(A), A has zero fps and zero earned for B's historical tokens.
        assertEq(pools.feesPerShare(idA, bToks[0]), 0);
        assertEq(pools.feesPerShare(idA, bToks[1]), 0);
        uint256[] memory earnedA = pools.earned(idA, address(this));
        for (uint256 i; i < earnedA.length; i++) {
            assertEq(earnedA[i], 0, "start must earn no history");
        }
        // Creator kept all historical B fees.
        assertEq(pools.earned(idB, address(this))[0], creatorB[0]);
        assertEq(pools.earned(idB, address(this))[1], creatorB[1]);

        // Future release of the remaining half of B's donation DOES flow to A.
        vm.warp(block.timestamp + pools.DONATION_RELEASE());
        uint256 idxB1 = _indexOf(nested.feeTokens(idA), bToks[1]);
        assertGt(pools.earned(idA, address(this))[idxB1], 0, "future B release accrues to A");
    }

    // ---------------------------------------------------------------- Rule 3: singleton refused

    /// Rule 3: sending a share to the singleton reverts (`transfer` and `transferFrom`),
    /// `shareMoved` reverts if either side is the singleton, and `poolsMove` is pools-only.
    /// Fails without Rule 3 guards in `IndexShare` and `IndexPools.shareMoved`.
    function testShareToSingletonAndDirectCallsRevert() public {
        uint256 idB = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        IndexShare shareB = _share(idB);

        vm.expectRevert(IndexShare.InvalidRecipient.selector);
        shareB.transfer(address(pools), 1e18);

        vm.expectRevert(IndexShare.InvalidRecipient.selector);
        shareB.transfer(address(pools), 0);

        shareB.approve(alice, type(uint256).max);
        vm.prank(alice);
        vm.expectRevert(IndexShare.InvalidRecipient.selector);
        shareB.transferFrom(address(this), address(pools), 1e18);

        vm.prank(alice);
        vm.expectRevert(IndexShare.InvalidRecipient.selector);
        shareB.transferFrom(address(this), address(pools), 0);

        // `transferFrom(pools, bob, 0)` hits `_beforeTokenTransfer` -> `shareMoved` -> reverts.
        vm.prank(alice);
        vm.expectRevert(IndexPoolsState.InvalidRecipient.selector);
        shareB.transferFrom(address(pools), bob, 0);

        // Direct `shareMoved` spoofed from the share address with either side == pools reverts.
        vm.prank(address(shareB));
        vm.expectRevert(IndexPoolsState.InvalidRecipient.selector);
        pools.shareMoved(address(pools), 1e18, alice, 0, 1e18);

        vm.prank(address(shareB));
        vm.expectRevert(IndexPoolsState.InvalidRecipient.selector);
        pools.shareMoved(alice, 1e18, address(pools), 0, 1e18);

        vm.prank(address(shareB));
        vm.expectRevert(IndexPoolsState.InvalidRecipient.selector);
        pools.shareMoved(address(pools), 0, alice, 0, 0);

        // `poolsMove` is pools-only and requires exactly one side == pools.
        vm.expectRevert(IndexShare.NotPools.selector);
        shareB.poolsMove(address(this), address(pools), 1e18);

        vm.prank(address(pools));
        vm.expectRevert(IndexShare.InvalidRecipient.selector);
        shareB.poolsMove(address(this), alice, 1e18);

        vm.prank(address(pools));
        vm.expectRevert(IndexShare.InvalidRecipient.selector);
        shareB.poolsMove(address(pools), address(pools), 1e18);
    }

    // ---------------------------------------------------------------- Rules 4 & 5 / N3: flash join

    /// Rules 4 & 5 (Invariant N3): flash-joining A around a B swap or around a B donation release
    /// yields no more than holding the deposited `S_B` directly.
    /// Fails without `_syncAll(A)` before settling joiner / updating `stored[A][S_B]`.
    function testFlashJoinAroundInnerSwapAndRelease() public {
        (uint256 idB, uint256 idA, address shareB, address plain) =
            _nestedPair(100_000, 2e23, 2e23);
        address[] memory bToks = pools.tokens(idB);

        // Seed alice with S_B and plain; also donate to B and let half accrue BEFORE alice joins.
        IndexShare(shareB).transfer(alice, 4e23);
        IndexToken(plain).mint(alice, 1e30);
        _approveAll(alice, pools.tokens(idA));
        pools.donate(idB, bToks[1], 10_000e18);
        vm.warp(block.timestamp + pools.DONATION_RELEASE() / 2);

        uint256 joinShares = 1e24;
        uint256 depositedSB =
            pools.previewJoin(idA, joinShares)[_indexOf(pools.tokens(idA), shareB)];

        vm.prank(alice);
        pools.join(idA, joinShares, _maxes(2), FAR);

        uint256[2] memory fpsBefore =
            [pools.feesPerShare(idB, bToks[0]), pools.feesPerShare(idB, bToks[1])];
        _swapSingle(idB, bToks[0], bToks[1], 10_000e18, true);
        vm.warp(block.timestamp + pools.DONATION_RELEASE());
        uint256[2] memory fpsDelta = [
            pools.feesPerShare(idB, bToks[0]) - fpsBefore[0],
            pools.feesPerShare(idB, bToks[1]) - fpsBefore[1]
        ];

        vm.startPrank(alice);
        pools.exit(idA, joinShares, _zeros(2), _none(), FAR);
        address[] memory aFees = nested.feeTokens(idA);
        uint256[] memory got = pools.collect(idA, aFees);
        vm.stopPrank();

        uint256 gotB0 = got[_indexOf(aFees, bToks[0])];
        uint256 gotB1 = got[_indexOf(aFees, bToks[1])];
        assertLe(gotB0, (depositedSB * fpsDelta[0]) >> 128, "no excess from B swap");
        assertLe(gotB1, (depositedSB * fpsDelta[1]) >> 128, "no excess from B release");
        assertGt(gotB0, 0, "earned legitimate B swap share");
        assertGt(gotB1, 0, "earned legitimate future B release");
    }

    // ---------------------------------------------------------------- Rules 4 & 7: donate(A, S_B)

    /// Rules 4 & 7: `donate(A, S_B, amount)` settles donor on B, keeps B fees on donor, releases
    /// 70% into A's `feesPerShare[S_B]`, sends 30% to `owed[S_B]`, and leaves B's fees earned by
    /// those unstored `S_B` unowned in the contract.
    /// Fails without Rule 4 in `donate` or Rule 7 (not crediting unstored `S_B` to A).
    function testDonateInnerShareToOuterPool() public {
        (uint256 idB, uint256 idA, address shareB,) = _nestedPair(100_000, 2e23, 2e23);
        address[] memory bToks = pools.tokens(idB);

        // Give alice S_B and accrue B fees before she donates S_B to A.
        IndexShare(shareB).transfer(alice, 1e23);
        vm.prank(alice);
        IndexShare(shareB).approve(address(pools), type(uint256).max);
        _swapSingle(idB, bToks[0], bToks[1], 5_000e18, true);

        uint256 aliceBBefore = pools.earned(idB, alice)[0];
        uint256 storedBefore = pools.balances(idA)[_indexOf(pools.tokens(idA), shareB)];
        assertGt(aliceBBefore, 0);

        vm.prank(alice);
        pools.donate(idA, shareB, 5e22);

        // Donor kept past B fees; stored[A][S_B] did not rise; owed and unreleased booked exact.
        assertEq(pools.earned(idB, alice)[0], aliceBBefore, "donor keeps past B fees");
        assertEq(
            pools.balances(idA)[_indexOf(pools.tokens(idA), shareB)],
            storedBefore,
            "donate does not change stored"
        );
        assertEq(pools.owed(shareB), 15e21, "30% protocol cut in S_B");
        assertEq(pools.unreleased(idA, shareB), 35e21, "70% unreleased S_B");

        // While donated S_B sits outside stored, a new B swap stays solvent and unowned on it.
        _swapSingle(idB, bToks[0], bToks[1], 10_000e18, true);
        vm.warp(block.timestamp + pools.DONATION_RELEASE());

        // Holder collects donated S_B from A -> carries zero past B fees (Rule 4).
        address[] memory one = new address[](1);
        one[0] = shareB;
        uint256 bEarnedBefore = pools.earned(idB, address(this))[0];
        uint256[] memory collected = pools.collect(idA, one);
        assertGt(collected[0], 0);
        assertEq(
            pools.earned(idB, address(this))[0], bEarnedBefore, "collected S_B has no B fees"
        );
        assertEq(pools.earned(idB, address(pools))[0], 0, "singleton holderFees stay 0");
    }

    // ---------------------------------------------------------------- Rule 5: sub-unit spam

    /// Rule 5: spamming 1-wei transfers of A's share must NOT wipe pending sub-unit pass-through
    /// gains (single-floor Q128 accounting preserves fractional units across syncs).
    /// Fails if `_syncInner` floors to whole units before updating `poolSettledAt`.
    function testOneUnitTransferSpamLosesNoPassThrough() public {
        // Use a large B supply (1e24) and small A holding of S_B (2e12) so each small B swap
        // gives A a sub-unit (< 1 wei) pending gain that accumulates across swaps.
        uint256 idB = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address shareB = pools.pool(idB).share;
        address plain = address(new IndexToken(18));
        IndexToken(plain).mint(address(this), 1e40);
        IndexToken(plain).approve(address(pools), type(uint256).max);
        IndexShare(shareB).approve(address(pools), type(uint256).max);

        address[] memory listA = _pairSorted(shareB, plain);
        uint256 idA = _create(listA, _equal(2), FEE, address(0), 0);
        uint256[] memory amts = new uint256[](2);
        amts[0] = 2e12;
        amts[1] = 2e12;
        pools.start(idA, amts, 1e12, FAR);

        address[] memory bToks = pools.tokens(idB);
        IndexShare shareA = _share(idA);
        uint256 idxB0 = _indexOf(nested.feeTokens(idA), bToks[0]);
        // Give attacker alice 100 wei of S_A so she can spam 1-wei transfers to carol.
        shareA.transfer(alice, 100);

        // Each swap on B adds holderFee = ceil(1e14 * 3e15 / 1e18) * 85% = 2.55e11 wei of bToks[0].
        // A holds 2e12 / 1e24 = 2e-12 of B, so per swap A's fractional gain is 0.51 wei (< 1).
        // Between every single swap, attacker alice spams a 1-wei transfer of S_A to carol.
        for (uint256 k; k < 20; k++) {
            _swapSingle(idB, bToks[0], bToks[1], 1e14, true);
            vm.prank(alice);
            shareA.transfer(carol, 1);
        }

        // Single-floor Q128 keeps every fractional unit on every sync, so 10.2 units accumulate
        // and honest holder (address(this), ~99.9999% of A) earns 10 wei.
        assertGt(pools.feesPerShare(idA, bToks[0]), 0, "fps[A] rose from accumulated sub-units");
        assertGe(
            pools.earned(idA, address(this))[idxB0],
            10,
            "sub-unit pass-through preserved across 1-wei transfer spam"
        );
        assertEq(pools.earned(idB, address(pools))[0], 0);
        assertGt(IndexShare(shareB).balanceOf(address(pools)), 0);
    }

    // ---------------------------------------------------------------- Rule 5: views == collect

    /// Rule 5: `earned(A, holder)` and `feesPerShare(A, tok)` match `collect(A, feeTokens(A))`
    /// to the exact wei across two inner pools sharing a token, a token shared with A itself,
    /// and mid-release donations on both B1/B2 and A.
    /// Fails if views use a different rounding order (e.g. summing gains before dividing by
    /// supply).
    function testViewsEqualCollectToTheUnit() public {
        address[] memory t = _tokens(_same(18, 4));
        // B1 holds [t0, t1]; B2 holds [t1, t2] (t1 shared between B1 and B2).
        uint256 idB1 =
            _poolWithTokens(_pairSorted(t[0], t[1]), _equal(2), _units(10_000, 10_000), FEE);
        uint256 idB2 =
            _poolWithTokens(_pairSorted(t[1], t[2]), _equal(2), _units(10_000, 10_000), FEE);
        address sB1 = pools.pool(idB1).share;
        address sB2 = pools.pool(idB2).share;

        // A holds [sB1, sB2, t[2]] (t[2] shared with B2; t[0], t[1] are extra fee tokens).
        address[] memory listA = _tripleSorted(sB1, sB2, t[2]);
        uint256 idA = _create(listA, _weights3(), FEE, address(0), 0);
        uint256[] memory amts = new uint256[](3);
        amts[0] = 3e23;
        amts[1] = 3e23;
        amts[2] = 3e23;
        _startMixed(idA, amts, 1e24);

        // Transfer a prime fraction of S_A to alice to exercise rounding.
        _share(idA).transfer(alice, 333_333_333_333_333_333_333_333);

        // Generate swaps & mid-release donations on B1, B2, and A simultaneously.
        _swapSingle(idB1, t[0], t[1], 777e18, true);
        _swapSingle(idB1, t[1], t[0], 555e18, true);
        _swapSingle(idB2, t[1], t[2], 888e18, true);
        _swapSingle(idB2, t[2], t[1], 444e18, true);
        _swapSingle(idA, t[2], sB1, 1e20, true);
        _swapSingle(idA, sB1, t[2], 1e20, true);
        _swapSingle(idA, sB2, t[2], 1e20, true);
        pools.donate(idB1, t[1], 1234e18);
        pools.donate(idB2, t[1], 2345e18);
        pools.donate(idA, t[2], 3456e18);
        vm.warp(block.timestamp + 7_777);

        address[] memory fTokens = nested.feeTokens(idA);
        assertEq(fTokens.length, 5, "3 own + 2 distinct extra (t0, t1)");

        uint256[] memory viewFps = new uint256[](fTokens.length);
        for (uint256 i; i < fTokens.length; i++) {
            viewFps[i] = pools.feesPerShare(idA, fTokens[i]);
        }
        uint256[] memory viewOwner = pools.earned(idA, address(this));
        uint256[] memory viewAlice = pools.earned(idA, alice);

        uint256[] memory gotOwner = pools.collect(idA, fTokens);
        vm.prank(alice);
        uint256[] memory gotAlice = pools.collect(idA, fTokens);

        for (uint256 i; i < fTokens.length; i++) {
            assertEq(gotOwner[i], viewOwner[i], "owner collect == earned view to the wei");
            assertEq(gotAlice[i], viewAlice[i], "alice collect == earned view to the wei");
            assertEq(pools.feesPerShare(idA, fTokens[i]), viewFps[i], "fps view == synced fps");
            assertGt(gotOwner[i], 0, "every fee token earned something");
        }
    }

    /// Rules 2 & 5: transferring A's share syncs inner pools and moves
    /// proportional uncollected inner-pool fees to the receiver alongside A's own fees.
    /// Fails if `shareMoved` loops only over `tokenCount` instead of `feeCount`.
    function testOuterShareTransferMovesInnerPassThroughFees() public {
        (uint256 idB, uint256 idA, address shareB, address plain) =
            _nestedPair(100_000, 2e23, 2e23);
        address[] memory bToks = pools.tokens(idB);

        // Accrue both A's own fees (plain) and B's inner fees (bToks[0]).
        _swapSingle(idA, plain, shareB, 5e21, true);
        _swapSingle(idB, bToks[0], bToks[1], 10_000e18, true);

        address[] memory aFees = nested.feeTokens(idA);
        uint256 idxB0 = _indexOf(aFees, bToks[0]);
        uint256 idxPlain = _indexOf(aFees, plain);
        uint256[] memory beforeE = pools.earned(idA, address(this));
        assertGt(beforeE[idxB0], 0);
        assertGt(beforeE[idxPlain], 0);

        // Transfer half of owner's S_A to alice -> alice receives half of both own & inner fees.
        IndexShare shareA = _share(idA);
        shareA.transfer(alice, shareA.balanceOf(address(this)) / 2);

        uint256[] memory aliceE = pools.earned(idA, alice);
        uint256[] memory ownerE = pools.earned(idA, address(this));
        assertEq(
            aliceE[idxB0] + ownerE[idxB0],
            beforeE[idxB0],
            "inner pass-through fees conserved on S_A transfer"
        );
        assertApproxEqAbs(aliceE[idxB0], beforeE[idxB0] / 2, 1, "half of inner fees moved");
        assertEq(
            aliceE[idxPlain] + ownerE[idxPlain],
            beforeE[idxPlain],
            "own fees conserved on S_A transfer"
        );
    }
}
