// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ArbitrageWorld } from "./utils/ArbitrageWorld.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";

/// @dev 28-L-7 (docs/specs/pre-freeze-fixes-2026-11-28.md, L2): Core is dropped as a venue
/// only where its price cannot be converted, not above a NAV of 18.4 WETH per SZR.
contract ArbitrageCoreQuoteTest is ArbitrageWorld {
    function _quote() internal returns (uint256 rate, uint256 keep) {
        return _probeInHook().redeemQuote();
    }

    function _donateUpTo(uint256 nav) internal {
        uint256 wanted = nav * core.activeSupply() / 1e18;
        backing.mint(address(this), wanted - core.backingAmount());
        core.donateBacking(wanted - core.backingAmount());
    }

    function testCoreStillQuotesAboveEighteenPointFourWethPerSzr() public {
        _donateUpTo(30e18);
        assertGt(core.NAV(), uint256(type(uint64).max), "above the old bound");
        (uint256 rate, uint256 keep) = _quote();
        assertEq(keep, 1e18, "Core takes no fee");
        uint256 expected =
            FixedPointMathLib.sqrt(FixedPointMathLib.fullMulDiv(core.NAV(), 1 << 192, 1e18));
        assertEq(rate, expected, "and its price is quoted");
    }

    function testCoreIsDroppedWhereTheConversionCouldOverflow() public {
        _donateUpTo(2 ** 64 * 1e18);
        (uint256 rate, uint256 keep) = _quote();
        assertEq(rate, 0, "no price");
        assertEq(keep, 0);
    }
}
