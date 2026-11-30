// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { HoleWorld } from "./utils/HoleWorld.sol";
import { Currency } from "v4-core/types/Currency.sol";

/// @dev Kills mutant T02 (docs/specs/hook-mutation-kills.md) on the real hook: a stand-in whose
/// venue is Core, made by a real hooked swap.
contract ArbitrageHoleCoreStandinTest is HoleWorld {
    function testADustFocusBelowNavEarnsAgainstCoreThroughAStandIn() public {
        (int24 navTick, bool szr0) = _coreSetup(900);
        // Dust where the price is, and the deep range from 600 ticks short of NAV onward.
        _unposition(navTick - 6_000, navTick + 6_000, BIG);
        if (szr0) {
            _position(navTick - 6_000, navTick - 600, 1e15);
            _position(navTick - 600, navTick + 6_000, BIG);
        } else {
            _position(navTick + 600, navTick + 6_000, 1e15);
            _position(navTick - 6_000, navTick + 600, BIG);
        }
        hook.setLimits(1, address(szr), 11_000_000, 10e18, 1.0001e18);
        uint256 inventory = core.unreleasedSupply();
        // A tiny purchase of SZR, toward NAV.
        _swapTo(!szr0, -1e9, szr0 ? type(uint160).max / 2 : 4295128740);
        assertGt(core.unreleasedSupply() - inventory, 10e18, "the stand-in against Core earned");
    }
}
