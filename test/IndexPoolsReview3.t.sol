// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { IndexPoolsWorld } from "./utils/IndexPoolsWorld.sol";

/// @notice Regression tests for build task 6 (review round 3 contract edits).
contract IndexPoolsReview3Test is IndexPoolsWorld {
    uint256 internal constant MAX128 = type(uint128).max;

    function _twoAmounts(uint256 first, uint256 second)
        internal
        pure
        returns (uint256[] memory amounts)
    {
        amounts = new uint256[](2);
        amounts[0] = first;
        amounts[1] = second;
    }

    function _heavyPool(uint256 headroom) internal returns (uint256 id, address[] memory list) {
        list = _tokens(_pair(18, 18));
        id = _create(list, _equal(2), FEE, address(0), 0);
        _fundAll(address(this), list, 1e45);
        pools.start(id, _twoAmounts(MAX128 - headroom, MAX128 - headroom), 1e30, FAR);
    }

    // ---------------------------------------------------------------- 1. growthIndex removed

    function testGrowthIndexPublicViewRemovedAndStartFloorEnforced() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);

        (bool ok, bytes memory ret) =
            address(pools).staticcall(abi.encodeWithSignature("growthIndex(uint256)", id));
        assertFalse(ok, "growthIndex(uint256) selector must not exist");
        assertEq(ret.length, 0);

        // Internal `_growthIndex` still enforces `MIN_START_INDEX` during `start`.
        address[] memory list = _tokens(_pair(18, 18));
        uint256 fresh = _create(list, _equal(2), FEE, address(0), 0);
        _fundAll(address(this), list, 1e30);
        uint256[] memory small = _twoAmounts(1e9, 1e9);

        vm.expectRevert(IndexPoolsState.InvalidShares.selector);
        pools.start(fresh, small, 1e16, FAR);

        pools.start(fresh, small, 9e14, FAR);
        assertGe(_growthIndex(fresh), pools.MIN_START_INDEX());
    }

    // ---------------------------------------------------------------- 2. quoteSwap BalanceTooHigh

    function testQuoteSwapBalanceCapExactInMatchesSwap() public {
        uint256 headroom = 1e21;
        (uint256 id, address[] memory list) = _heavyPool(headroom);

        vm.expectRevert(IndexPoolsState.BalanceTooHigh.selector);
        pools.quoteSwap(id, list[0], list[1], headroom + 1, true);

        vm.expectRevert(IndexPoolsState.BalanceTooHigh.selector);
        pools.swap(_singleStep(id, list[0], list[1], headroom + 1, true), address(this), FAR);

        (uint256 qIn, uint256 qOut) = pools.quoteSwap(id, list[0], list[1], headroom, true);
        (uint256 aIn, uint256 aOut) = _swapSingle(id, list[0], list[1], headroom, true);
        assertEq(qIn, headroom);
        assertEq(aIn, qIn);
        assertEq(aOut, qOut);
    }

    function testQuoteSwapBalanceCapExactOutMatchesSwap() public {
        uint256 headroom = 1e21;
        (uint256 id, address[] memory list) = _heavyPool(headroom);

        uint256 low = 1e18;
        uint256 high = 2 * headroom;
        while (high - low > 1) {
            uint256 mid = (low + high) / 2;
            try pools.quoteSwap(id, list[0], list[1], mid, false) {
                low = mid;
            } catch {
                high = mid;
            }
        }

        // One unit past the edge reverts BalanceTooHigh in both quoteSwap and swap.
        vm.expectRevert(IndexPoolsState.BalanceTooHigh.selector);
        pools.quoteSwap(id, list[0], list[1], low + 1, false);

        vm.expectRevert(IndexPoolsState.BalanceTooHigh.selector);
        pools.swap(_singleStep(id, list[0], list[1], low + 1, false), address(this), FAR);

        // At the edge both quoteSwap and swap succeed with identical figures.
        (uint256 qIn, uint256 qOut) = pools.quoteSwap(id, list[0], list[1], low, false);
        assertLe(qIn, headroom);
        assertEq(qOut, low);
        (uint256 aIn, uint256 aOut) = _swapSingle(id, list[0], list[1], low, false);
        assertEq(aIn, qIn);
        assertEq(aOut, qOut);
    }

    function testQuoteSwapBalanceCapTracksDonationReleaseLikeSwap() public {
        uint256 initial = 1e21;
        (uint256 id, address[] memory list) = _heavyPool(initial);
        pools.donate(id, list[0], 1e20);
        uint256 unrel0 = pools.unreleased(id, list[0]);
        assertEq(unrel0, 7e19);

        // Immediately after donate: headroom reduced by full unreleased amount.
        _assertQuoteAndSwapCapEdge(id, list[0], list[1], initial - unrel0);

        // Halfway through release: quoteSwap accounts for due release just like swap does.
        vm.warp(block.timestamp + pools.DONATION_RELEASE() / 2);
        uint256 unrelMid = pools.unreleased(id, list[0]);
        assertLt(unrelMid, unrel0);
        assertGt(unrelMid, 0);
        _assertQuoteAndSwapCapEdge(id, list[0], list[1], initial - unrelMid);

        // After full release: full headroom is back for both quoteSwap and swap.
        vm.warp(block.timestamp + pools.DONATION_RELEASE());
        assertEq(pools.unreleased(id, list[0]), 0);
        _assertQuoteAndSwapCapEdge(id, list[0], list[1], initial);
    }

    function _assertQuoteAndSwapCapEdge(
        uint256 id,
        address tokenIn,
        address tokenOut,
        uint256 headroom
    ) internal {
        vm.expectRevert(IndexPoolsState.BalanceTooHigh.selector);
        pools.quoteSwap(id, tokenIn, tokenOut, headroom + 1, true);

        vm.expectRevert(IndexPoolsState.BalanceTooHigh.selector);
        pools.swap(_singleStep(id, tokenIn, tokenOut, headroom + 1, true), address(this), FAR);

        uint256 snap = vm.snapshotState();
        (uint256 qIn, uint256 qOut) = pools.quoteSwap(id, tokenIn, tokenOut, headroom, true);
        (uint256 aIn, uint256 aOut) = _swapSingle(id, tokenIn, tokenOut, headroom, true);
        assertEq(aIn, qIn);
        assertEq(aOut, qOut);
        vm.revertToState(snap);
    }

    // ---------------------------------------------------------------- 3. shareImplementation

    function testCreateRefusesShareImplementationAsToken() public {
        address impl = pools.shareImplementation();
        address template = address(new IndexToken(18));
        address low = address(0x10000);
        address high = address(type(uint160).max - 1);
        vm.etch(low, template.code);
        vm.etch(high, template.code);
        assertTrue(low < impl);
        assertTrue(impl < high);

        uint256 countBefore = pools.poolCount();

        // shareImplementation in position 0: [impl, high]
        address[] memory first = new address[](2);
        first[0] = impl;
        first[1] = high;
        vm.expectRevert(IndexPoolsState.ShareAsToken.selector);
        pools.create("ImplFirst", "IF", first, _equal(2), FEE, address(0), 0);

        // shareImplementation in position 1: [low, impl]
        address[] memory second = new address[](2);
        second[0] = low;
        second[1] = impl;
        vm.expectRevert(IndexPoolsState.ShareAsToken.selector);
        pools.create("ImplSecond", "IS", second, _equal(2), FEE, address(0), 0);

        // shareImplementation in the middle of a 3-token pool: [low, impl, high]
        address[] memory middle = new address[](3);
        middle[0] = low;
        middle[1] = impl;
        middle[2] = high;
        uint256[] memory w3 = new uint256[](3);
        w3[0] = 3e17;
        w3[1] = 3e17;
        w3[2] = 4e17;
        vm.expectRevert(IndexPoolsState.ShareAsToken.selector);
        pools.create("ImplMid", "IM", middle, w3, FEE, address(0), 0);

        assertEq(pools.poolCount(), countBefore);
    }
}
