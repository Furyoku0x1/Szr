// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IndexMath } from "../src/index/IndexMath.sol";

/// @notice `IndexMath` against the rounding its spec and comments give, step by step, from
/// solady's primitives (mutation pass, `docs/specs/index-test-gaps.md`): every power off
/// `powWad` carries a margin of 1e-14 of itself, rounded up, plus one wei; exponents of 1,
/// 2 and 4 are exact; and each swap step rounds against the swapper.
contract IndexPoolGapsMathTest is Test {
    using FixedPointMathLib for uint256;

    uint256 internal constant WAD = 1e18;

    function _raw(uint256 x, uint256 y) internal pure returns (uint256) {
        return uint256(FixedPointMathLib.powWad(int256(x), int256(y)));
    }

    function _margin(uint256 raw) internal pure returns (uint256) {
        return raw.mulWadUp(1e4) + 1;
    }

    function _powUp(uint256 x, uint256 y) internal pure returns (uint256) {
        uint256 raw = _raw(x, y);
        return raw + _margin(raw);
    }

    function testPowersCarryTheStatedMargin() public pure {
        uint256[3] memory bases = [uint256(77e16), 95e16, 143e16];
        uint256[3] memory exponents = [uint256(1e16), 333333333333333333, 99e18];
        for (uint256 i; i < 3; i++) {
            for (uint256 j; j < 3; j++) {
                uint256 raw = _raw(bases[i], exponents[j]);
                assertEq(IndexMath.powUp(bases[i], exponents[j]), raw + _margin(raw), "up");
                assertEq(IndexMath.powDown(bases[i], exponents[j]), raw - _margin(raw), "down");
            }
        }
    }

    /// A power below its own margin rounds down to nothing rather than reverting: an
    /// index pool's balance can fall to one wei, and its growth index must still read.
    function testPowerBelowItsMarginIsZero() public pure {
        assertLt(_raw(1, 99e16), _margin(_raw(1, 99e16)), "a case below the margin");
        assertEq(IndexMath.powDown(1, 99e16), 0);
    }

    function testWholeExponentsAreExact() public pure {
        uint256 x = 987_654_321_987_654_321;
        assertEq(IndexMath.powDown(x, WAD), x, "down 1");
        assertEq(IndexMath.powDown(x, 2 * WAD), x.mulWad(x), "down 2");
        assertEq(IndexMath.powDown(x, 4 * WAD), x.mulWad(x).mulWad(x.mulWad(x)), "down 4");
        assertEq(IndexMath.powUp(x, 2 * WAD), x.mulWadUp(x), "up 2");
        uint256 square = x.mulWadUp(x);
        assertEq(IndexMath.powUp(x, 4 * WAD), square.mulWadUp(square), "up 4");
    }

    /// Exact in: base up, exponent down, power up, and the amount out rounded down.
    function testOutGivenExactInRoundsEachStep() public pure {
        uint256 balanceIn = 1_234_567e18 + 891;
        uint256 balanceOut = 7_654_321e18 + 123;
        uint256 weightIn = 333333333333333333;
        uint256 weightOut = 666666666666666667;
        uint256 amountIn = 12_345e18 + 6789;
        uint256 base = balanceIn.divWadUp(balanceIn + amountIn);
        uint256 power = _powUp(base, weightIn.divWad(weightOut));
        uint256 expected = balanceOut.mulWad(WAD - power);
        uint256 got =
            IndexMath.outGivenExactIn(balanceIn, weightIn, balanceOut, weightOut, amountIn);
        assertEq(got, expected);
        assertTrue(weightIn.divWad(weightOut) != weightIn.divWadUp(weightOut), "inexact");
    }

    /// Exact out: base up, exponent up, power up, and the amount in rounded up.
    function testInGivenExactOutRoundsEachStep() public pure {
        uint256 balanceIn = 1_234_567e18 + 891;
        uint256 balanceOut = 7_654_321e18 + 123;
        uint256 weightIn = 333333333333333333;
        uint256 weightOut = 666666666666666667;
        uint256 amountOut = 12_345e18 + 6789;
        uint256 base = balanceOut.divWadUp(balanceOut - amountOut);
        uint256 power = _powUp(base, weightOut.divWadUp(weightIn));
        uint256 expected = balanceIn.mulWadUp(power - WAD);
        uint256 got =
            IndexMath.inGivenExactOut(balanceIn, weightIn, balanceOut, weightOut, amountOut);
        assertEq(got, expected);
        assertTrue(weightOut.divWad(weightIn) != weightOut.divWadUp(weightIn), "inexact");
    }

    /// One wei of exponent rarely moves a power, so this walks the amount out until it
    /// does, then holds the maths to the exponent rounded up.
    function testExactOutExponentRoundsUp() public pure {
        uint256 balanceIn = 1e30;
        uint256 balanceOut = 1e30;
        uint256 weightIn = 333333333333333333;
        uint256 weightOut = 666666666666666667;
        uint256 up = weightOut.divWadUp(weightIn);
        uint256 amountOut = 2e29;
        uint256 base = balanceOut.divWadUp(balanceOut - amountOut);
        while (_powUp(base, up) == _powUp(base, up - 1)) {
            amountOut += 1e25;
            base = balanceOut.divWadUp(balanceOut - amountOut);
        }
        assertLe(amountOut, 3e29, "found inside the limit");
        uint256 expected = balanceIn.mulWadUp(_powUp(base, up) - WAD);
        uint256 got =
            IndexMath.inGivenExactOut(balanceIn, weightIn, balanceOut, weightOut, amountOut);
        assertEq(got, expected);
    }
}
