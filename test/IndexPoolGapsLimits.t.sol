// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexWorld } from "./utils/IndexWorld.sol";

/// @notice The computed side's limits are inclusive: at the edge a swap computes exactly
/// the limit and passes (mutation pass, `docs/specs/index-test-gaps.md`). Each pool is set
/// so the computed amount moves by less than one wei per wei given, so the edge lands on
/// the limit itself; the balance out is kept at 1e17 so a step of the maths' WAD power
/// moves it by less than one wei.
contract IndexPoolGapsLimitsTest is IndexWorld {
    using FixedPointMathLib for uint256;

    function _uneven(uint256[] memory weights, uint256 first, uint256 second)
        internal
        returns (IndexPool pool, address[] memory list)
    {
        pool = _unstarted(_same(18, 2), weights);
        list = pool.tokens();
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = first;
        amounts[1] = second;
        pool.start(amounts, 1e24, FAR);
    }

    function _passes(IndexPool pool, address[] memory list, uint256 amount, bool exactIn)
        internal
        view
        returns (bool)
    {
        try pool.quoteSwap(list[0], list[1], amount, exactIn) {
            return true;
        } catch {
            return false;
        }
    }

    /// The largest passing amount in `low..high`; `low` passes and `high` fails.
    function _top(
        IndexPool pool,
        address[] memory list,
        bool exactIn,
        uint256 low,
        uint256 high
    ) internal view returns (uint256) {
        while (low + 1 < high) {
            uint256 middle = (low + high) / 2;
            if (_passes(pool, list, middle, exactIn)) low = middle;
            else high = middle;
        }
        return low;
    }

    /// The smallest passing amount in `low..high`; `low` fails and `high` passes.
    function _bottom(
        IndexPool pool,
        address[] memory list,
        bool exactIn,
        uint256 low,
        uint256 high
    ) internal view returns (uint256) {
        while (low + 1 < high) {
            uint256 middle = (low + high) / 2;
            if (_passes(pool, list, middle, exactIn)) high = middle;
            else low = middle;
        }
        return high;
    }

    /// What is paid for a fee-free amount `net`, as the pool adds its fee.
    function _gross(uint256 net) internal pure returns (uint256) {
        return net + net.fullMulDivUp(FEE, 1e18 - FEE);
    }

    function testExactInMayPayOutExactlyThirtyPercent() public {
        (IndexPool pool, address[] memory list) = _uneven(_weights(8e17, 2e17), 1e19, 1e17);
        uint256 edge = _top(pool, list, true, 1e13, 3e18);
        (, uint256 out) = pool.quoteSwap(list[0], list[1], edge, true);
        assertEq(out, 3e16, "30% of the balance out");
    }

    function testExactOutMayAskExactlyThirtyPercentIn() public {
        (IndexPool pool, address[] memory list) = _uneven(_weights(2e17, 8e17), 1e22, 1e24);
        uint256 edge = _top(pool, list, false, 1e18, 3e23);
        (uint256 paid,) = pool.quoteSwap(list[0], list[1], edge, false);
        assertEq(paid, _gross(3e21), "30% of the balance in, plus the fee");
    }

    function testExactInMayPayOutExactlyTheMinimum() public {
        (IndexPool pool, address[] memory list) = _uneven(_equal(2), 1000e18, 500e18);
        uint256 edge = _bottom(pool, list, true, 1e6, 1e8);
        (, uint256 out) = pool.quoteSwap(list[0], list[1], edge, true);
        assertEq(out, 1e6, "MIN_TRADE out");
    }

    function testExactOutMayAskExactlyTheMinimum() public {
        (IndexPool pool, address[] memory list) = _uneven(_equal(2), 500e18, 1000e18);
        uint256 edge = _bottom(pool, list, false, 1e6, 1e8);
        (uint256 paid,) = pool.quoteSwap(list[0], list[1], edge, false);
        assertEq(paid, _gross(1e6), "MIN_TRADE in, plus the fee");
    }
}
