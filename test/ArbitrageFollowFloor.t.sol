// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ArbitrageFollowRuleTest } from "./ArbitrageFollowRule.t.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { PoolIdLibrary } from "v4-core/types/PoolId.sol";
import { StateLibrary } from "v4-core/libraries/StateLibrary.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";

/// @dev The floor a follow computes (docs/specs/hook-mutation-kills.md, L04, Y16, L20): more
/// gas never fails a swap that less passed, whether the book followed onto is shorter or longer
/// than the first. `ArbitrageFollowRuleTest`'s world, with leaders added to either group.
contract ArbitrageFollowFloorTest is ArbitrageFollowRuleTest {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    /// Dust at every tick on both sides of a pool's price, so that a cycle through it takes a
    /// long walk and costs close to its whole budget.
    function _dust(PoolKey memory pool, int24 count) internal {
        (, int24 tick,,) = manager.getSlot0(pool.toId());
        int24 base = tick / 60 * 60;
        for (int24 step = -count; step < count; step++) {
            provider.modifyLiquidity(
                pool,
                IPoolManager.ModifyLiquidityParams(
                    base + step * 60, base + (step + 1) * 60, int256(1e12), 0
                ),
                ""
            );
        }
    }

    function _world(uint256 usdExtra, uint256 wethExtra) internal {
        _world(usdExtra, wethExtra, 0);
    }

    function _world(uint256 usdExtra, uint256 wethExtra, int24 dust) internal {
        for (uint256 index; index < usdExtra; index++) {
            _addHooked(address(usd), uint24(100 + index * 400));
        }
        PoolKey memory second = _addHooked(address(backing), 500);
        for (uint256 index; index < wethExtra; index++) {
            _addHooked(address(backing), uint24(100 + index * 50));
        }
        if (dust != 0) {
            _dust(usdPool, dust);
            _dust(mainPool, dust);
            _dust(second, dust);
        }
        hook.setLimits(1, address(szr), 0, 0, 1.0001e18);
        _trade(second, address(szr), 150_000e18);
        _trade(usdPool, address(szr), 100_000e18);
        // An allowance far above what the swap brings, so the swap's own gas bounds the search.
        hook.setLimits(1, address(szr), 30_000_000, 10e18, 1.0001e18);
        vm.recordLogs();
    }

    /// From the lowest passing gas to `gasForSwap`, in small steps, nothing fails above a
    /// level that passed, and `gasForSwap` itself settles.
    function _sweepNeverFailsAbovePassing() internal {
        uint256 low = 300_000;
        uint256 high = 12_000_000;
        (bool ok,,) = _run(high);
        assertTrue(ok, "ample gas settles");
        while (high - low > 2_000) {
            uint256 mid = (low + high) / 2;
            (ok,,) = _run(mid);
            if (ok) high = mid;
            else low = mid;
        }
        uint256 reserve = hook.gasForSwap(1);
        assertLt(high, reserve, "the lowest gas is below gasForSwap");
        // The test's own gas allows a limited number of swaps.
        uint256 step = (reserve - high) / 90;
        if (step < 8_000) step = 8_000;
        for (uint256 gas = high; gas <= reserve; gas += step) {
            (ok,,) = _run(gas);
            assertTrue(ok, "more gas never fails");
        }
    }

    /// The first book is longer than the book followed onto.
    function testFollowOntoAShorterBookNeverFailsAbovePassingGas() public {
        _world(2, 0);
        _sweepNeverFailsAbovePassing();
    }

    /// The first book is shorter than the book followed onto.
    function testFollowOntoALongerBookNeverFailsAbovePassingGas() public {
        _world(0, 2);
        _sweepNeverFailsAbovePassing();
    }

    /// With every cycle close to its budget, a cycle begun on a floor that is too low would
    /// leave too little for the swap and the search after it.
    function testFollowWithCostlyCyclesNeverFailsAbovePassingGas() public {
        _world(2, 0, 150);
        _sweepNeverFailsAbovePassing();
    }

    function testFollowOntoALongerBookWithCostlyCyclesNeverFailsAbovePassingGas() public {
        _world(0, 2, 150);
        _sweepNeverFailsAbovePassing();
    }
}
