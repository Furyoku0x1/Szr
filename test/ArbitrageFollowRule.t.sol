// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { ArbitrageWorld } from "./utils/ArbitrageWorld.sol";
import { TestAsset } from "./utils/TestAsset.sol";
import { ArbitrageHook } from "../src/ArbitrageHook.sol";
import { ArbitrageLogic } from "../src/arbitrage/ArbitrageLogic.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { PoolSwapTest } from "v4-core/test/PoolSwapTest.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";

/// @dev The amendment of `docs/specs/hook-required-three-cycles.md`, one book: the empty round
/// that leads to a follow counts as one covered cycle, so the required rule is not over before
/// the follow's read and the cycles after it.
contract ArbitrageFollowRuleTest is ArbitrageWorld {
    uint256 internal constant SWAP = 50_000e18;

    /// One book (the USD pool and the leaders it prices). The first cycle is a full one
    /// against the main pool, the first leader of the WETH group; the round after it finds
    /// nothing left, and the search follows onto the main pool's book, where the group's
    /// second leader holds a gap.
    function _stage() internal returns (PoolKey memory second) {
        second = _addHooked(address(backing), 500);
        hook.setLimits(1, address(szr), 0, 0, 1.0001e18);
        _trade(second, address(szr), 150_000e18);
        _trade(usdPool, address(szr), 100_000e18);
        hook.setLimits(1, address(szr), uint32(hook.minimumGasLimit(1)), 10e18, 1.0001e18);
        vm.recordLogs();
    }

    /// Every account a swap touches goes cold, so that the gas a run needs does not depend on
    /// the runs before it in the same test.
    function _coolEverything() internal {
        ArbitrageHook entry = ArbitrageHook(payable(address(hook)));
        address[15] memory touched = [
            address(manager),
            address(hook),
            entry.searchModule(),
            entry.manyModule(),
            entry.cycleModule(),
            entry.sizerModule(),
            entry.adminModule(),
            address(core),
            address(locker),
            address(swapper),
            address(szr),
            address(backing),
            address(usd),
            address(this),
            address(provider)
        ];
        for (uint256 index; index < touched.length; index++) {
            vm.cool(touched[index]);
        }
    }

    function _run(uint256 gas) internal returns (bool ok, uint256 before, uint256 received) {
        uint256 snapshot = vm.snapshotState();
        vm.getRecordedLogs();
        bool zeroForOne = Currency.unwrap(usdPool.currency0) == address(szr);
        address output = Currency.unwrap(zeroForOne ? usdPool.currency1 : usdPool.currency0);
        uint256 held = TestAsset(output).balanceOf(address(this));
        _coolEverything();
        PoolSwapTest.TestSettings memory settings;
        (ok,) = address(swapper).call{ gas: gas }(
            abi.encodeCall(
                swapper.swap,
                (
                    usdPool,
                    IPoolManager.SwapParams(
                        zeroForOne,
                        -int256(SWAP),
                        zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
                    ),
                    settings,
                    ""
                )
            )
        );
        received = TestAsset(output).balanceOf(address(this)) - held;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 fills;
        for (uint256 i; i < logs.length; i++) {
            bytes32 topic = logs[i].topics[0];
            if (logs[i].emitter == address(manager)) {
                if (topic != IPoolManager.Swap.selector) continue;
                if (address(uint160(uint256(logs[i].topics[2]))) == address(swapper)) fills++;
                continue;
            }
            if (logs[i].emitter != address(hook)) continue;
            if (topic != ArbitrageLogic.Arbitraged.selector) continue;
            if (fills == 0) before++;
        }
        vm.revertToState(snapshot);
    }

    /// Cycle, empty round, follow: the follow is one of the three covered units, so a swap
    /// that settles before the swap has run the first cycle and the one after the follow, not
    /// just the first. Full gas runs a third as well. With the empty round ending the rule
    /// instead, the lowest gas that settles stops after the first cycle, with the gap left to
    /// the swapper.
    function testFollowAfterAnEmptyRoundIsCovered() public {
        _stage();
        (bool ok, uint256 ample,) = _run(30_000_000);
        assertTrue(ok, "ample gas settles");
        assertEq(ample, 3, "full gas runs a third cycle");
        uint256 low = 300_000;
        uint256 high = 8_000_000;
        while (high - low > 10_000) {
            uint256 mid = (low + high) / 2;
            (ok,,) = _run(mid);
            if (ok) high = mid;
            else low = mid;
        }
        (bool settled, uint256 before,) = _run(high);
        assertTrue(settled, "the lowest gas settles");
        assertEq(before, 2, "after the cycle and the one past the follow");
        (settled,,) = _run(low);
        assertFalse(settled, "less gas fails");
    }
}
