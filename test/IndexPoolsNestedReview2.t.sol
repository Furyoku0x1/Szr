// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { IndexPoolsNestedWorld } from "./utils/IndexPoolsNestedWorld.sol";

/// @notice Directed tests for nested index review 2: an outer swap step moving an inner share
/// (either paying `S_B` out or taking `S_B` in) must sync pending inner fees against the
/// PRE-swap recorded share balance before booking the new balance.
contract IndexPoolsNestedReview2Test is IndexPoolsNestedWorld {
    using FixedPointMathLib for uint256;

    uint256 internal constant Q128 = 1 << 128;

    /// Inner fee pending on B (no sync of A since), then outer swap on A with `S_B` OUT:
    /// A's holders must be credited the pending inner fee on the PRE-swap recorded `S_B`
    /// amount (exact figure), never the lower post-swap amount.
    function testOuterSwapShareOutSyncsBeforeBooking() public {
        (uint256 idB, uint256 idA, address shareB, address plain) =
            _nestedPair(100_000, 2e23, 2e23);
        address[] memory bToks = pools.tokens(idB);
        _share(idA).transfer(alice, 4e23);
        IndexToken(plain).mint(bob, 1e23);
        _approveAll(bob, _pairSorted(shareB, plain));

        uint256 preStoredSB = _storedOf(idA, shareB);
        uint256 supplyA = pools.totalSupply(idA);

        // Accrue a pending inner fee on B without touching A.
        _swapSingle(idB, bToks[0], bToks[1], 10_000e18, true);
        uint256 fpsB = pools.feesPerShare(idB, bToks[0]);
        assertGt(fpsB, 0, "inner fee must be pending");

        // Outer swap paying S_B out to bob.
        vm.prank(bob);
        (, uint256[] memory outs) =
            pools.swap(_singleStep(idA, plain, shareB, 5e22, true), bob, FAR);
        uint256 postStoredSB = _storedOf(idA, shareB);
        assertEq(postStoredSB, preStoredSB - outs[0], "S_B balance decreased by swap out");
        assertLt(postStoredSB, preStoredSB, "post-swap S_B must be smaller");

        uint256 expectedFps = preStoredSB.fullMulDiv(fpsB, supplyA);
        uint256 wrongPostFps = postStoredSB.fullMulDiv(fpsB, supplyA);
        assertGt(expectedFps, wrongPostFps, "pre-swap fps strictly exceeds post-swap fps");
        assertEq(pools.feesPerShare(idA, bToks[0]), expectedFps, "outer fps used pre-swap S_B");

        _assertHoldersCreditedExact(idA, bToks[0], expectedFps, wrongPostFps, true);
        assertEq(pools.earned(idB, bob)[0], 0, "paid-out S_B carries no past B fees");
        _assertPairSolvent(idB, idA, bToks, shareB, plain);
    }

    /// Inner fee pending on B (no sync of A since), then outer swap on A with `S_B` IN:
    /// A's holders must be credited the pending inner fee on the PRE-swap recorded `S_B`
    /// amount (exact figure), never the higher post-swap amount.
    function testOuterSwapShareInSyncsBeforeBooking() public {
        (uint256 idB, uint256 idA, address shareB, address plain) =
            _nestedPair(100_000, 2e23, 2e23);
        address[] memory bToks = pools.tokens(idB);
        _share(idA).transfer(alice, 4e23);
        IndexShare(shareB).transfer(bob, 1e23);
        _approveAll(bob, _pairSorted(shareB, plain));

        uint256 preStoredSB = _storedOf(idA, shareB);
        uint256 supplyA = pools.totalSupply(idA);

        // Accrue a pending inner fee on B without touching A.
        _swapSingle(idB, bToks[0], bToks[1], 10_000e18, true);
        uint256 fpsB = pools.feesPerShare(idB, bToks[0]);
        uint256 bobEarnedBefore = pools.earned(idB, bob)[0];
        assertGt(fpsB, 0, "inner fee must be pending");
        assertGt(bobEarnedBefore, 0, "bob earned inner fee before swap");

        // Outer swap taking S_B in from bob.
        vm.prank(bob);
        pools.swap(_singleStep(idA, shareB, plain, 5e22, true), bob, FAR);
        uint256 postStoredSB = _storedOf(idA, shareB);
        assertGt(postStoredSB, preStoredSB, "post-swap S_B must be larger");

        uint256 expectedFps = preStoredSB.fullMulDiv(fpsB, supplyA);
        uint256 wrongPostFps = postStoredSB.fullMulDiv(fpsB, supplyA);
        assertGt(wrongPostFps, expectedFps, "post-swap fps would over-credit");
        assertEq(pools.feesPerShare(idA, bToks[0]), expectedFps, "outer fps used pre-swap S_B");

        _assertHoldersCreditedExact(idA, bToks[0], expectedFps, wrongPostFps, false);
        assertEq(pools.earned(idB, bob)[0], bobEarnedBefore, "payer kept prior B fees");
        _assertPairSolvent(idB, idA, bToks, shareB, plain);
    }

    // ---------------------------------------------------------------- helpers

    function _storedOf(uint256 id, address token) internal view returns (uint256) {
        return pools.balances(id)[_indexOf(pools.tokens(id), token)];
    }

    function _assertHoldersCreditedExact(
        uint256 idA,
        address feeToken,
        uint256 expectedFps,
        uint256 wrongPostFps,
        bool shareOut
    ) internal {
        uint256 idx = _indexOf(nested.feeTokens(idA), feeToken);
        uint256 aliceShares = _share(idA).balanceOf(alice);
        uint256 aliceExpected = aliceShares.fullMulDiv(expectedFps, Q128);
        uint256 aliceWrong = aliceShares.fullMulDiv(wrongPostFps, Q128);
        if (shareOut) {
            assertGt(aliceExpected, aliceWrong, "pre-swap earned exceeds post-swap earned");
        } else {
            assertGt(aliceWrong, aliceExpected, "post-swap earned would exceed pre-swap earned");
        }
        assertEq(pools.earned(idA, alice)[idx], aliceExpected, "alice earned exact pre-swap");
        _collectOneExact(idA, alice, feeToken, aliceExpected);

        uint256 creatorShares = _share(idA).balanceOf(address(this));
        uint256 creatorExpected = creatorShares.fullMulDiv(expectedFps, Q128);
        assertEq(
            pools.earned(idA, address(this))[idx],
            creatorExpected,
            "creator earned exact pre-swap"
        );
        _collectOneExact(idA, address(this), feeToken, creatorExpected);
    }

    function _collectOneExact(uint256 idA, address holder, address token, uint256 expected)
        internal
    {
        address[] memory req = new address[](1);
        req[0] = token;
        uint256 beforeBal = ERC20(token).balanceOf(holder);
        vm.prank(holder);
        uint256[] memory paid = pools.collect(idA, req);
        assertEq(paid[0], expected, "collect paid exact pre-swap amount");
        assertEq(
            ERC20(token).balanceOf(holder), beforeBal + expected, "holder balance increased"
        );
    }

    function _assertPairSolvent(
        uint256 idB,
        uint256 idA,
        address[] memory bToks,
        address shareB,
        address plain
    ) internal view {
        uint256[] memory pids = new uint256[](2);
        pids[0] = idB;
        pids[1] = idA;
        address[] memory holders = new address[](4);
        holders[0] = address(this);
        holders[1] = alice;
        holders[2] = bob;
        holders[3] = pools.DEAD();
        _assertSolvent(bToks[0], pids, holders);
        _assertSolvent(bToks[1], pids, holders);
        _assertSolvent(shareB, pids, holders);
        _assertSolvent(plain, pids, holders);
    }
}
