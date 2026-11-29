// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { PartialWorld, Outcome } from "./ArbitragePartial.t.sol";

/// @dev Mutation kills for the gas reserves (docs/specs/hook-mutation-kills.md, Group 2).
/// Each sweep asks the same of every gas level near a boundary: the swap fails for gas, or it
/// gives the swapper what a swap with ample gas does. Never a quiet stop part way.
contract ArbitrageGasKillsTest is PartialWorld {
    function _sweep(uint256 from, uint256 to, uint256 step, Outcome memory ample) internal {
        uint256 settled;
        for (uint256 gas = from; gas <= to; gas += step) {
            Outcome memory out = _swap(gas);
            if (!out.ok) {
                assertTrue(_failedBefore(out), "a failure is for gas, before the swap");
                continue;
            }
            settled++;
            assertLe(out.received, ample.received + ample.received / 1e9, "a quiet stop");
        }
        assertGt(settled, 0, "the sweep reached a passing swap");
    }

    /// A regression guard, not a kill: G01, G04 and G07 stay alive under this sweep, since
    /// the reserves have more than a 64th of margin in this world. Whether the hook's own
    /// allowance or the swap's gas bounds the search is decided with the 64th a call holds
    /// back. With the allowance at its minimum and costly failing cycles ahead, gas just above
    /// the allowance must not stop the search quietly.
    function testGasAroundTheAllowanceNeverStopsTheSearchQuietly() public {
        _costlyLeaders();
        _stage(150, 0, 1_600_000);
        Outcome memory ample = _swap(30_000_000);
        assertTrue(ample.ok, "ample gas settles");
        uint256 stipend = hook.minimumGasLimit(1);
        _sweep(stipend, stipend + stipend / 32 + 800_000, 10_000, ample);
    }
}
