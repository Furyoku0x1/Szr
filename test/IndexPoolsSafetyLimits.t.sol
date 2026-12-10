// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { ERC20 } from "solady/tokens/ERC20.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { IndexPoolsSwapsKit } from "./utils/IndexPoolsSwapsKit.sol";

/// @notice Spec "Safety": the limits at their edges, 0 and 18 decimals, 2 and 8 tokens, and
/// weights of 1% and 99%.
contract IndexPoolsSafetyLimitsTest is IndexPoolsSwapsKit {
    using FixedPointMathLib for uint256;

    uint256 internal constant MAX = type(uint128).max;

    function _fresh(uint8 first, uint8 second)
        internal
        returns (address[] memory two, uint256 id)
    {
        two = _tokens(_pair(first, second));
        id = _create(two, _equal(2), FEE, address(0), 0);
        _fundAll(address(this), two, 1e40);
    }

    // ---------------------------------------------------------------- start

    function testStartMinimumPerToken() public {
        (address[] memory two, uint256 id) = _fresh(18, 18);
        uint256[] memory amounts = _flat(2, 1e9);
        amounts[0] = 1e9 - 1;
        vm.expectRevert(IndexPoolsState.StartTooSmall.selector);
        pools.start(id, amounts, 1e12, FAR);
        amounts[0] = 1e9;
        amounts[1] = 1e9 - 1;
        vm.expectRevert(IndexPoolsState.StartTooSmall.selector);
        pools.start(id, amounts, 1e12, FAR);
        amounts[1] = 1e9;
        pools.start(id, amounts, 1e12, FAR);
        assertEq(pools.balances(id)[0], 1e9);
        assertEq(two.length, 2);
    }

    /// A token of six decimals counts in its own units: a thousand of the least unit starts it.
    function testStartMinimumInTheTokenOwnUnits() public {
        (, uint256 id) = _fresh(6, 6);
        uint256[] memory amounts = _flat(2, 1000);
        amounts[1] = 999;
        vm.expectRevert(IndexPoolsState.StartTooSmall.selector);
        pools.start(id, amounts, 1e12, FAR);
        amounts[1] = 1000;
        pools.start(id, amounts, 1e12, FAR);
    }

    function testStartShareBounds() public {
        (, uint256 id) = _fresh(18, 18);
        uint256[] memory amounts = _flat(2, 1e33);
        uint256 least = pools.MIN_START_SHARES();
        vm.expectRevert(IndexPoolsState.InvalidShares.selector);
        pools.start(id, amounts, least - 1, FAR);
        vm.expectRevert(IndexPoolsState.InvalidShares.selector);
        pools.start(id, amounts, MAX + 1, FAR);
        vm.expectRevert(IndexPoolsState.InvalidShares.selector);
        pools.start(id, amounts, 0, FAR);
        pools.start(id, amounts, least, FAR);
    }

    /// The least a pool can start with is exact: at 1e9 of each, the most shares that pass
    /// are those that leave the index at `MIN_START_INDEX`, and one more fails.
    function testStartIndexBoundIsExact() public {
        (, uint256 id) = _fresh(18, 18);
        uint256[] memory amounts = _flat(2, 1e9);
        uint256 low = 1e14;
        uint256 high = 1e16;
        uint256 snap = vm.snapshotState();
        while (high - low > 1) {
            uint256 mid = (low + high) / 2;
            try pools.start(id, amounts, mid, FAR) {
                low = mid;
                vm.revertToState(snap);
                snap = vm.snapshotState();
            } catch (bytes memory reason) {
                assertEq(_selector(reason), IndexPoolsState.InvalidShares.selector);
                high = mid;
            }
        }
        assertGt(low, 9e14, "about 1e9 * 1e18 / 1e12");
        assertLt(low, 11e14);
        pools.start(id, amounts, low, FAR);
        assertGe(_growthIndex(id), pools.MIN_START_INDEX());
    }

    // ---------------------------------------------------------------- dead shares

    function testDeadSharesStayAndKeepThePoolAlive() public {
        (, uint256 id) = _fresh(18, 18);
        pools.start(id, _flat(2, 1e9), 1e12, FAR);
        IndexShare share = _share(id);
        assertEq(share.balanceOf(pools.DEAD()), pools.DEAD_SHARES());
        assertEq(pools.totalSupply(id), 1e12);
        pools.exit(id, 1e12 - pools.DEAD_SHARES(), _zeros(2), _none(), FAR);
        assertEq(pools.totalSupply(id), pools.DEAD_SHARES(), "only the dead shares are left");
        assertEq(share.balanceOf(address(this)), 0);
        assertEq(pools.balances(id)[0], 1e9 * 1e6 / 1e12, "their part of each token stays");
        assertGt(_growthIndex(id), 0);
        vm.expectRevert();
        pools.exit(id, 1, _zeros(2), _none(), FAR);
        uint256[] memory need = pools.previewJoin(id, 1e6);
        assertEq(need[0], pools.balances(id)[0], "a join of the same size doubles it");
        pools.join(id, 1e6, _maxes(2), FAR);
        assertEq(pools.totalSupply(id), 2 * pools.DEAD_SHARES());
    }

    // ---------------------------------------------------------------- supply cap

    function _capped(uint256 shares) internal returns (uint256 id) {
        (, id) = _fresh(18, 18);
        pools.start(id, _flat(2, 1e33), shares, FAR);
    }

    function testSupplyCapAtStartAndJoin() public {
        uint256 id = _capped(MAX - 5);
        assertEq(pools.totalSupply(id), MAX - 5);
        vm.expectRevert(IndexPoolsState.InvalidShares.selector);
        pools.join(id, 6, _maxes(2), FAR);
        pools.join(id, 5, _maxes(2), FAR);
        assertEq(pools.totalSupply(id), MAX);
        vm.expectRevert(IndexPoolsState.InvalidShares.selector);
        pools.join(id, 1, _maxes(2), FAR);
        pools.exit(id, 1e30, _zeros(2), _none(), FAR);
        pools.join(id, 1e30, _maxes(2), FAR);
        assertEq(pools.totalSupply(id), MAX);
    }

    function testSupplyAtTheCapStillTradesAndQuotes() public {
        uint256 id = _capped(MAX);
        assertEq(_share(id).totalSupply(), MAX);
        address[] memory two = pools.tokens(id);
        (, uint256 out) = _swapSingle(id, two[0], two[1], 1e30, true);
        assertGt(out, 0);
        assertGt(pools.feesPerShare(id, two[0]), 0);
        assertGt(_growthIndex(id), 0);
    }

    // ---------------------------------------------------------------- decimals

    /// A 0-decimal token with an 18-decimal one: whole units trade, every amount is exact in
    /// its own units, and the books move by what was said, the whole fee kept out of `stored`.
    function testZeroAndEighteenDecimals() public {
        address[] memory two = _tokens(_pair(0, 18));
        uint256 id = _poolWithTokens(two, _equal(2), _units(100_000, 100_000), FEE);
        for (uint256 k; k < 2; k++) {
            _tradeBothKinds(id, two[k], two[1 - k]);
        }
    }

    function _tradeBothKinds(uint256 id, address tokenIn, address tokenOut) internal {
        uint256 unitIn = 10 ** ERC20(tokenIn).decimals();
        uint256 unitOut = 10 ** ERC20(tokenOut).decimals();
        uint256 inBefore = _stored(id, tokenIn);
        uint256 outBefore = _stored(id, tokenOut);
        (uint256 amountIn, uint256 amountOut) =
            _swapSingle(id, tokenIn, tokenOut, 100 * unitIn, true);
        assertEq(amountIn, 100 * unitIn);
        // A whole unit of a 0-decimal token is a coarse fee: 100 units pay at least 1, or 1%.
        assertGe(amountOut, 98 * unitOut, "about one for one, less the fee");
        assertLt(amountOut, 100 * unitOut);
        assertEq(_stored(id, tokenIn), inBefore + amountIn - amountIn.mulWadUp(FEE));
        assertEq(_stored(id, tokenOut), outBefore - amountOut);
        (uint256 needed, uint256 got) = _swapSingle(id, tokenIn, tokenOut, 50 * unitOut, false);
        assertEq(got, 50 * unitOut);
        assertGt(needed, 50 * unitIn);
    }

    // ---------------------------------------------------------------- token counts

    function testTokenCountBounds() public {
        address[] memory nine = _tokens(_same(18, 9));
        vm.expectRevert(IndexPoolsState.InvalidTokenCount.selector);
        pools.create("N", "N", nine, _even(9), FEE, address(0), 0);
        address[] memory one = new address[](1);
        one[0] = nine[0];
        uint256[] memory whole = new uint256[](1);
        whole[0] = 1e18;
        vm.expectRevert(IndexPoolsState.InvalidTokenCount.selector);
        pools.create("N", "N", one, whole, FEE, address(0), 0);
    }

    /// Eight tokens: every ordered pair trades, the books stay solvent, and a round trip
    /// through join and exit never returns more than went in.
    function testEightTokensEveryPair() public {
        address[] memory eight = _tokens(_same(18, 8));
        uint256 id = _evenPool(eight, 100_000);
        assertEq(pools.tokens(id).length, 8);
        for (uint256 i; i < 8; i++) {
            for (uint256 j; j < 8; j++) {
                if (i == j) continue;
                (, uint256 out) = _swapSingle(id, eight[i], eight[j], 10e18, true);
                assertGt(out, 0);
            }
        }
        address[] memory none = new address[](0);
        for (uint256 i; i < 8; i++) {
            _assertSolvent(eight[i], none);
        }
        uint256[] memory held = new uint256[](8);
        for (uint256 i; i < 8; i++) {
            held[i] = _balanceOf(eight[i], address(this));
        }
        pools.join(id, 1e20, _maxes(8), FAR);
        pools.exit(id, 1e20, _zeros(8), _none(), FAR);
        for (uint256 i; i < 8; i++) {
            uint256 now_ = _balanceOf(eight[i], address(this));
            assertLe(now_, held[i], "no free tokens");
            assertLe(held[i] - now_, 2, "at most the two roundings");
        }
    }

    function testTwoTokensTradeBothWays() public {
        (address[] memory two, uint256 id) = _fresh(18, 18);
        pools.start(id, _flat(2, 1e24), 1e24, FAR);
        _tradeBothKinds(id, two[0], two[1]);
        _tradeBothKinds(id, two[1], two[0]);
    }

    // ---------------------------------------------------------------- weights

    function testWeightsAtOneAndNinetyNinePercent() public {
        address[] memory two = _tokens(_pair(18, 18));
        uint256 id = _poolWithTokens(two, _weights(1e16, 99e16), _units(10_000, 10_000), FEE);
        for (uint256 k; k < 2; k++) {
            address from = two[k];
            address to = two[1 - k];
            (uint256 qIn, uint256 qOut) = _quote(id, from, to, 1e18, true);
            (uint256 gotIn, uint256 gotOut) = _swapSingle(id, from, to, 1e18, true);
            assertEq(gotIn, qIn);
            assertEq(gotOut, qOut);
            (qIn, qOut) = _quote(id, from, to, 1e17, false);
            (gotIn, gotOut) = _swapSingle(id, from, to, 1e17, false);
            assertEq(gotIn, qIn);
            assertEq(gotOut, qOut);
        }
    }

    function testWeightBelowOnePercentIsRefused() public {
        address[] memory two = _tokens(_pair(18, 18));
        vm.expectRevert(IndexPoolsState.WeightTooLow.selector);
        pools.create("W", "W", two, _weights(1e16 - 1, 99e16 + 1), FEE, address(0), 0);
    }

    /// A 1% token trades against a 99% one and neither side's value per share falls by more
    /// than the power function's own noise.
    function testNinetyNineOneSwapsDoNotLowerTheIndex() public {
        address[] memory two = _tokens(_pair(18, 18));
        uint256 id = _poolWithTokens(two, _weights(99e16, 1e16), _units(10_000, 10_000), FEE);
        uint256 before = _growthIndex(id);
        _swapSingle(id, two[0], two[1], 1e18, true);
        _swapSingle(id, two[1], two[0], 1e16, true);
        assertGe(_growthIndex(id) + before / 1e12, before, "no loss beyond the noise");
    }
}
