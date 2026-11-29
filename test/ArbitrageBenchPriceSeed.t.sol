// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { ArbitrageFuzzWorld } from "./utils/ArbitrageFuzzWorld.sol";
import { ArbitrageLogic } from "../src/arbitrage/ArbitrageLogic.sol";
import { PoolSwapTest } from "v4-core/test/PoolSwapTest.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";

/// @dev The same root cause inside one search (docs/specs/hook-bench-price.md): seed 2110 of the
/// stress adversarial generator, whose swap's search declines the Core pair at gap 1.426
/// after the swap and benches it, while a later cycle of the same search sells into the pool.
contract ArbitrageBenchPriceSeedTest is ArbitrageFuzzWorld {
    function _swapOnce(Swap memory swap) internal {
        PoolSwapTest.TestSettings memory settings;
        swapper.swap(
            swap.pool,
            IPoolManager.SwapParams(
                swap.zeroForOne,
                -int256(swap.amount),
                swap.zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            ),
            settings,
            ""
        );
    }

    /// The swap's search fails the Core pair once and never tries it twice, and an `arb` right
    /// after it, with no warp, starts with the Core pair: the pool has moved since the failure,
    /// so the bench no longer applies. Before the fix the pair stayed shut for three minutes
    /// and the `arb` began with another cycle.
    function testSeed2110() public {
        shapesOn = false;
        Swap memory swap = _generate(2110, true, false);
        vm.recordLogs();
        _swapOnce(swap);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 failures;
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].topics[0] == ArbitrageLogic.CycleFailed.selector) failures++;
        }
        assertEq(failures, 1, "the Core pair failed once in the swap");
        vm.recordLogs();
        uint256 profit = hook.arb(_id(swap.pool));
        logs = vm.getRecordedLogs();
        assertGt(profit, 0, "arb earns");
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].topics[0] != ArbitrageLogic.Arbitraged.selector) continue;
            assertEq(logs[index].topics[2], bytes32(0), "its first cycle is against Core");
            return;
        }
        fail("no cycle");
    }
}
