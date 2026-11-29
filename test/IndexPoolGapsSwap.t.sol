// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IndexMath } from "../src/index/IndexMath.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexToken, IndexWorld } from "./utils/IndexWorld.sol";

/// @notice Swap rules that no earlier test held to (mutation pass,
/// `docs/specs/index-test-gaps.md`).
contract IndexPoolGapsSwapTest is IndexWorld {
    using FixedPointMathLib for uint256;

    /// A limit equal to the quote is met, one beyond it is not, both ways.
    function testSlippageLimitIsInclusive() public {
        IndexPool pool = _pool(_same(18, 2), _equal(2), 1e6, address(0), 0);
        address[] memory list = pool.tokens();
        (, uint256 out) = pool.quoteSwap(list[0], list[1], 1e21, true);
        uint256 snapshot = vm.snapshotState();
        vm.expectRevert(IndexPool.Slippage.selector);
        pool.swap(list[0], list[1], 1e21, true, out + 1, address(this), FAR);
        pool.swap(list[0], list[1], 1e21, true, out, address(this), FAR);
        vm.revertToState(snapshot);
        (uint256 paid,) = pool.quoteSwap(list[0], list[1], 1e21, false);
        vm.expectRevert(IndexPool.Slippage.selector);
        pool.swap(list[0], list[1], 1e21, false, paid - 1, address(this), FAR);
        pool.swap(list[0], list[1], 1e21, false, paid, address(this), FAR);
    }

    /// Token 0 is worth 1e12 of token 1, so a given amount of it below `MIN_TRADE` would
    /// still compute a large amount of the other: the given side is checked on its own.
    function testGivenSideBelowTheMinimumIsRefused() public {
        IndexPool pool = _unstarted(_same(18, 2), _equal(2));
        address[] memory list = pool.tokens();
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 1e12;
        amounts[1] = 1e24;
        // Fewer shares than the usual 1e24: at 1e24 the growth index of this skewed start is
        // a hair under `MIN_START_INDEX`.
        pool.start(amounts, 1e23, FAR);
        vm.expectRevert(IndexPool.TradeTooSmall.selector);
        pool.quoteSwap(list[0], list[1], 1e6 - 1, true);
        vm.expectRevert(IndexPool.TradeTooSmall.selector);
        pool.quoteSwap(list[1], list[0], 1e6 - 1, false);
        pool.quoteSwap(list[0], list[1], 1e6, true);
        pool.quoteSwap(list[1], list[0], 1e6, false);
    }

    /// The minimum trade is in 18 decimals: a thousand raw units of a 6-decimal token are
    /// 1e15 and pass, though the raw amount is below 1e6.
    function testMinimumIsScaledForFewerDecimals() public {
        IndexPool pool = _pool(_pair(6, 18), _equal(2), 1e6, address(0), 0);
        address[] memory list = pool.tokens();
        bool sixFirst = IndexToken(list[0]).decimals() == 6;
        address six = sixFirst ? list[0] : list[1];
        address other = sixFirst ? list[1] : list[0];
        (, uint256 got) = _swap(pool, six, other, 1000, true);
        assertGt(got, 0);
    }

    /// The growth index exactly as its formula: `Π (bᵢ × scaleᵢ) ^ wᵢ × 1e18 / supply`, each
    /// power and product rounded down.
    function testGrowthIndexRoundsDown() public {
        IndexPool pool = _pool(_pair(6, 18), _weights(3e17, 7e17), 1e6, address(0), 0);
        address[] memory list = pool.tokens();
        _swap(pool, list[0], list[1], pool.balances()[0] / 7, true);
        uint256[] memory held = pool.balances();
        uint256[] memory weights = pool.weights();
        uint256 value = 1e18;
        for (uint256 index; index < 2; index++) {
            uint256 scale = 10 ** (18 - IndexToken(list[index]).decimals());
            value = value.mulWad(IndexMath.powDown(held[index] * scale, weights[index]));
        }
        assertEq(pool.growthIndex(), value.divWad(pool.totalSupply()));
    }

    /// A quote counts what has been released of a donation in the token paid in, as the
    /// swap does.
    function testQuoteCountsTheReleasedTokenIn() public {
        IndexPool pool = _pool(_same(18, 2), _equal(2), 1e6, address(0), 0);
        address[] memory list = pool.tokens();
        pool.donate(list[0], 3e23);
        vm.warp(block.timestamp + 1 days);
        (, uint256 quoted) = pool.quoteSwap(list[0], list[1], 1e21, true);
        (, uint256 got) = _swap(pool, list[0], list[1], 1e21, true);
        assertEq(got, quoted);
    }

    /// The same at a supply of 1e12 shares, where the final division keeps every wei of
    /// the product, so rounding any product up would show.
    function testGrowthIndexRoundsDownAtASmallSupply() public {
        IndexPool pool = _unstarted(_same(18, 3), _three());
        uint256[] memory amounts = new uint256[](3);
        amounts[0] = 1_234_567_891_011;
        amounts[1] = 9_876_543_210_987;
        amounts[2] = 5_555_555_555_557;
        pool.start(amounts, 1e12, FAR);
        uint256[] memory weights = pool.weights();
        uint256 value = 1e18;
        for (uint256 index; index < 3; index++) {
            value = value.mulWad(IndexMath.powDown(amounts[index], weights[index]));
        }
        assertEq(pool.growthIndex(), value.divWad(1e12));
    }

    function _three() internal pure returns (uint256[] memory weights) {
        weights = new uint256[](3);
        weights[0] = 2e17;
        weights[1] = 3e17;
        weights[2] = 5e17;
    }

    function testPreviewJoinBeforeStart() public {
        IndexPool pool = _unstarted(_same(18, 2), _equal(2));
        vm.expectRevert(IndexPool.NotStarted.selector);
        pool.previewJoin(1e18);
    }

    /// A deadline of the current second is still in time.
    function testDeadlineIsInclusive() public {
        IndexPool pool = _pool(_same(18, 2), _equal(2), 1e6, address(0), 0);
        address[] memory list = pool.tokens();
        uint256 now_ = block.timestamp;
        pool.swap(list[0], list[1], 1e18, true, 0, address(this), now_);
        pool.join(1e18, _maxes(2), now_);
        pool.exit(1e18, _zeros(2), _none(), now_);
    }
}
