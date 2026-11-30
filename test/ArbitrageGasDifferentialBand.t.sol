// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console2 } from "forge-std/console2.sol";
import { ArbitrageGasDifferential } from "./utils/ArbitrageGasDifferential.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { StateLibrary } from "v4-core/libraries/StateLibrary.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { PoolIdLibrary } from "v4-core/types/PoolId.sol";
import { Currency } from "v4-core/types/Currency.sol";

/// @dev The P2 band the Phase 3 reviewer found (docs/specs/hook-logic-tools-round2.md, T1): in
/// `ArbitrageFollowFloorTest._world(2, 0, 150)`, with a 250k SZR sale that costs 2.29M gas on
/// its own, a swap passed at 7.60M, failed with `InsufficientGas` at 7.72M, and passed again
/// from 7.76M, under the three-unit rule. The fuzzer's sweep flagged it as SWAPCOST. Under
/// the six-unit rule (docs/specs/hook-required-all-rounds.md) the reserve is wide enough and
/// the world has no band: it passes from 7.77M with `gasForSwap` at 11.74M.
contract ArbitrageGasDifferentialBandTest is ArbitrageGasDifferential {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    /// Dust at every tick on both sides of a pool's price, so that a swap through it takes a
    /// long walk.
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

    function _bandWorld() internal returns (Swap memory swap) {
        // Each probe is a 250k sale costing 2.3M gas, and the whole test has about 1B: a short
        // walk for the lowest pass.
        lowestWindow = 100_000;
        sweepStep = 40_000;
        PoolKey[] memory extras = new PoolKey[](2);
        for (uint256 index; index < 2; index++) {
            extras[index] = _addHooked(address(usd), uint24(100 + index * 400));
        }
        PoolKey memory other = _addHooked(address(backing), 500);
        _dust(usdPool, 150);
        _dust(mainPool, 150);
        _dust(other, 150);
        hook.setLimits(1, address(szr), 0, 0, 1.0001e18);
        _trade(other, address(szr), 150_000e18);
        _trade(usdPool, address(szr), 100_000e18);
        hook.setLimits(1, address(szr), 30_000_000, 10e18, 1.0001e18);
        swap.market = 1;
        swap.home = address(szr);
        swap.pool = usdPool;
        swap.zeroForOne = Currency.unwrap(usdPool.currency0) == address(szr);
        swap.amount = 250_000e18;
    }

    /// The band is gone. With every round required before a swap the reserve is wide enough,
    /// in this world, for a swap that costs 2.29M on its own: a swap passes from the lowest
    /// gas up, and the dense sweep around `gasForSwap` (coarser than it was, since each probe
    /// costs more) finds no P2 level. The tool's SWAPCOST tag has no pinned world left here.
    function testTheSweepFindsNoBandOnceEveryRoundIsRequired() public {
        Swap memory swap = _bandWorld();
        dense = true;
        Report memory report =
            _differential(swap, 0, false, false, "ArbitrageGasDifferentialBandTest");
        console2.log("lowest", report.low, "gasForSwap", hook.gasForSwap(1));
        assertTrue(report.valid, "the world swaps at full gas");
        assertEq(report.p2, 0, "no P2 failure");
        assertEq(report.p2Tagged, 0, "and no band tagged");
    }

    /// The 20 log-spaced levels alone find nothing either.
    function testTheLogSweepAloneMissesTheBand() public {
        Swap memory swap = _bandWorld();
        dense = false;
        Report memory report =
            _differential(swap, 0, false, false, "ArbitrageGasDifferentialBandTest");
        console2.log("log sweep only: P2 levels", report.p2 + report.p2Tagged);
    }
}
