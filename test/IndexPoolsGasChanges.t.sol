// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { IndexPoolsNestedWorld } from "./utils/IndexPoolsNestedWorld.sol";

/// @notice Gas changes A and C of `docs/specs/index-pools-prelaunch-fixes.md` Part 3: the
/// started-flag-first pool checks keep every error and its precedence, and `collect` pays and
/// stores exactly what it did at `e2c7333`.
contract IndexPoolsGasChangesTest is IndexPoolsNestedWorld {
    uint256 internal constant NOW = 1000;
    uint256 internal constant PAST = NOW - 1;

    uint256 internal id;
    address[] internal list;
    uint256 internal rawId;

    function setUp() public override {
        super.setUp();
        vm.warp(NOW);
        id = _pool(_same(18, 2), _equal(2), 100_000, address(0), 0);
        list = pools.tokens(id);
        rawId = _create(_tokens(_same(18, 2)), _equal(2), FEE, address(0), 0);
    }

    // ---------------------------------------------------------------- A: error precedence

    function _swapError(uint256 poolId, uint256 deadline, bytes4 error) internal {
        IndexPools.Step[] memory steps = _singleStep(poolId, list[0], list[1], 1e18, true);
        vm.expectRevert(error);
        pools.swap(steps, address(this), deadline);
    }

    function _joinError(uint256 poolId, uint256 deadline, bytes4 error) internal {
        uint256[] memory limits = _maxes(2);
        vm.expectRevert(error);
        pools.join(poolId, 1e18, limits, deadline);
    }

    function _exitError(uint256 poolId, uint256 deadline, bytes4 error) internal {
        uint256[] memory floors = _zeros(2);
        address[] memory none = _none();
        vm.expectRevert(error);
        pools.exit(poolId, 1e18, floors, none, deadline);
    }

    function _quoteError(uint256 poolId, bytes4 error) internal {
        vm.expectRevert(error);
        pools.quoteSwap(poolId, list[0], list[1], 1e18, true);
    }

    function _collectError(uint256 poolId, bytes4 error) internal {
        address[] memory tokenList = list;
        vm.expectRevert(error);
        pools.collect(poolId, tokenList);
    }

    function testSwapErrors() public {
        uint256 above = pools.poolCount() + 1;
        _swapError(0, FAR, IndexPoolsState.UnknownPool.selector);
        _swapError(above, FAR, IndexPoolsState.UnknownPool.selector);
        _swapError(rawId, FAR, IndexPoolsState.NotStarted.selector);
        // The deadline is checked before any pool, so it wins over every pool error.
        _swapError(id, PAST, IndexPoolsState.Expired.selector);
        _swapError(0, PAST, IndexPoolsState.Expired.selector);
        _swapError(above, PAST, IndexPoolsState.Expired.selector);
        _swapError(rawId, PAST, IndexPoolsState.Expired.selector);
    }

    function testJoinErrors() public {
        uint256 above = pools.poolCount() + 1;
        _joinError(0, FAR, IndexPoolsState.UnknownPool.selector);
        _joinError(above, FAR, IndexPoolsState.UnknownPool.selector);
        _joinError(rawId, FAR, IndexPoolsState.NotStarted.selector);
        _joinError(id, PAST, IndexPoolsState.Expired.selector);
        // An unknown id wins over the deadline, and the deadline over an unstarted pool.
        _joinError(0, PAST, IndexPoolsState.UnknownPool.selector);
        _joinError(above, PAST, IndexPoolsState.UnknownPool.selector);
        _joinError(rawId, PAST, IndexPoolsState.Expired.selector);
    }

    function testExitErrors() public {
        uint256 above = pools.poolCount() + 1;
        _exitError(0, FAR, IndexPoolsState.UnknownPool.selector);
        _exitError(above, FAR, IndexPoolsState.UnknownPool.selector);
        _exitError(rawId, FAR, IndexPoolsState.NotStarted.selector);
        _exitError(id, PAST, IndexPoolsState.Expired.selector);
        _exitError(0, PAST, IndexPoolsState.UnknownPool.selector);
        _exitError(above, PAST, IndexPoolsState.UnknownPool.selector);
        _exitError(rawId, PAST, IndexPoolsState.Expired.selector);
    }

    /// `quoteSwap` and `collect` take no deadline.
    function testQuoteAndCollectErrors() public {
        uint256 above = pools.poolCount() + 1;
        _quoteError(0, IndexPoolsState.UnknownPool.selector);
        _quoteError(above, IndexPoolsState.UnknownPool.selector);
        _quoteError(rawId, IndexPoolsState.NotStarted.selector);
        _collectError(0, IndexPoolsState.UnknownPool.selector);
        _collectError(above, IndexPoolsState.UnknownPool.selector);
        _collectError(rawId, IndexPoolsState.NotStarted.selector);
    }

    // ---------------------------------------------------------------- C: collect

    /// Raw `holderFees[poolId][holder][index]`: mapping slot 8, two words per entry.
    function _stored(uint256 poolId, address holder, uint256 index)
        internal
        view
        returns (uint256 settledAt, uint256 earnedNow)
    {
        bytes32 outer = keccak256(abi.encode(poolId, uint256(8)));
        uint256 base = uint256(keccak256(abi.encode(holder, outer))) + index * 2;
        settledAt = uint256(vm.load(address(pools), bytes32(base)));
        earnedNow = uint256(vm.load(address(pools), bytes32(base + 1)));
    }

    function _swaps(uint256 poolId, address[] memory tokenList) internal {
        _swapSingle(poolId, tokenList[0], tokenList[1], 1e21, true);
        _swapSingle(poolId, tokenList[1], tokenList[0], 1e21, true);
    }

    /// Collects for `holder` and checks every amount against `earned`, the tokens received,
    /// and the stored entry afterwards: no `earned` left, checkpoint at `feesPerShare`.
    function _collectChecked(uint256 poolId, address holder, address[] memory tokenList)
        internal
        returns (uint256[] memory got)
    {
        uint256[] memory expected = pools.earned(poolId, holder);
        uint256[] memory before = new uint256[](tokenList.length);
        for (uint256 i; i < tokenList.length; i++) {
            before[i] = ERC20(tokenList[i]).balanceOf(holder);
        }
        vm.prank(holder);
        got = pools.collect(poolId, tokenList);
        for (uint256 i; i < tokenList.length; i++) {
            assertEq(got[i], expected[i], "earned");
            uint256 received = ERC20(tokenList[i]).balanceOf(holder) - before[i];
            assertEq(received, got[i], "received");
            (uint256 settledAt, uint256 left) = _stored(poolId, holder, i);
            assertEq(left, 0, "earned cleared");
            assertEq(settledAt, pools.feesPerShare(poolId, tokenList[i]), "checkpoint");
        }
        _assertZero(pools.earned(poolId, holder));
    }

    function _assertZero(uint256[] memory amounts) internal pure {
        for (uint256 i; i < amounts.length; i++) {
            assertEq(amounts[i], 0, "zero");
        }
    }

    function _assertSome(uint256[] memory amounts) internal pure {
        for (uint256 i; i < amounts.length; i++) {
            assertGt(amounts[i], 0, "some");
        }
    }

    function testCollectNothingPending() public {
        _share(id).transfer(alice, 1e22);
        _assertZero(_collectChecked(id, alice, list));
        // A holder with no shares and no entry at all.
        _assertZero(_collectChecked(id, bob, list));
    }

    function testCollectOnlyStoredEarned() public {
        _share(id).transfer(alice, 1e22);
        _swaps(id, list);
        // A transfer settles alice into stored `earned`; nothing accrues after it.
        IndexShare share = _share(id);
        vm.prank(alice);
        share.transfer(bob, 1e21);
        (, uint256 storedEarned) = _stored(id, alice, 0);
        assertGt(storedEarned, 0, "stored");
        uint256[] memory got = _collectChecked(id, alice, list);
        assertEq(got[0], storedEarned, "stored paid");
    }

    function testCollectOnlyAccrued() public {
        _share(id).transfer(alice, 1e22);
        _swaps(id, list);
        _collectChecked(id, alice, list);
        (uint256 settledAt,) = _stored(id, alice, 0);
        assertGt(settledAt, 0, "non-zero checkpoint");
        _swaps(id, list);
        _assertSome(_collectChecked(id, alice, list));
    }

    function testCollectStoredAndAccrued() public {
        _share(id).transfer(alice, 1e22);
        _swaps(id, list);
        IndexShare share = _share(id);
        vm.prank(alice);
        share.transfer(bob, 1e21);
        (, uint256 storedEarned) = _stored(id, alice, 0);
        assertGt(storedEarned, 0, "stored");
        _swaps(id, list);
        uint256[] memory got = _collectChecked(id, alice, list);
        assertGt(got[0], storedEarned, "both");
    }

    function testCollectTwicePaysZero() public {
        _share(id).transfer(alice, 1e22);
        _swaps(id, list);
        _assertSome(_collectChecked(id, alice, list));
        _assertZero(_collectChecked(id, alice, list));
    }

    function testCollectDuplicateTokenPaysOnce() public {
        _share(id).transfer(alice, 1e22);
        _swaps(id, list);
        uint256 expected = pools.earned(id, alice)[0];
        address[] memory twice = new address[](2);
        twice[0] = list[0];
        twice[1] = list[0];
        uint256 before = ERC20(list[0]).balanceOf(alice);
        vm.prank(alice);
        uint256[] memory got = pools.collect(id, twice);
        assertEq(got[0], expected, "first");
        assertEq(got[1], 0, "second");
        assertEq(ERC20(list[0]).balanceOf(alice) - before, expected, "paid once");
    }

    /// An outer pool's fee tokens include its inner pool's tokens and the inner share itself.
    function testCollectInnerShareFeeToken() public {
        (uint256 idB, uint256 idA, address shareB, address plain) = _nestedPair(1e6, 1e23, 1e23);
        address[] memory listB = pools.tokens(idB);
        _share(idA).transfer(alice, 1e23);
        _swapSingle(idA, shareB, plain, 1e21, true);
        _swapSingle(idA, plain, shareB, 1e21, true);
        _swaps(idB, listB);
        address[] memory fees = nested.feeTokens(idA);
        assertGt(fees.length, 2, "inner fee tokens");
        uint256 shareIndex = _indexOf(fees, shareB);
        uint256 before = IndexShare(shareB).balanceOf(alice);
        uint256[] memory got = _collectChecked(idA, alice, fees);
        _assertSome(got);
        assertEq(IndexShare(shareB).balanceOf(alice) - before, got[shareIndex], "share paid");
        _assertZero(_collectChecked(idA, alice, fees));
    }
}
