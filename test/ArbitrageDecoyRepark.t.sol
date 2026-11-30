// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { ArbitrageWorld } from "./utils/ArbitrageWorld.sol";
import { ArbitrageLogic } from "../src/arbitrage/ArbitrageLogic.sol";
import { PoolSwapTest } from "v4-core/test/PoolSwapTest.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { StateLibrary } from "v4-core/libraries/StateLibrary.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { Currency } from "v4-core/types/Currency.sol";

/// @dev Review PoC (M-A), adopted with its assertions (docs/specs/hook-logic-tools-round2.md,
/// round 2b, item 1). Without the sticky bench rule the backrun is skipped in 4 of the 6
/// swaps; with it, in at most 2, and rounds 3 to 5 capture it as full gas does.
///
/// Base world: `ArbitrageWorld` unchanged (SZR's market, `mainPool` leading, the hooked
/// SZR/USD `usdPool`, the WETH/USD connector).
/// The decoy is a second SZR/USD pool made by `_register(address(usd), 10000, price)`: fee
/// 1%, the world's `_config()` tick spacing (60), on the hook, tracked (`hook.track`) and made
/// a leader of the USD group (`_lead`), exactly as `_fakeVenueWithFee` makes one. It holds one
/// position only, 1e26 units in the 60 ticks on the side the hook's cycle would NOT trade
/// into, so it looks deep and every cycle against it fails. Before each swap it is re-parked
/// one spacing (60 ticks) from `usdPool`'s current tick rounded to 60, on the side where SZR
/// is cheaper in the decoy: inside the fee band (1% + usdPool's fee), so no gap shows before
/// the swap, and a gap shows after a 50k USD buy. Each round: park, buy 50,000 USD of SZR on
/// `usdPool` at the lowest passing gas, then `arb` as the swapper's own backrun.
contract ArbitrageDecoyReparkTest is ArbitrageWorld {
    uint256 internal constant BUY = 50_000e18;
    uint256 internal constant UNITS = 1e26;

    PoolKey internal decoy;
    int24 internal parked;
    bool internal placed;

    function _band(bool szrFirst, int24 tick, int256 units) internal {
        provider.modifyLiquidity(
            decoy,
            IPoolManager.ModifyLiquidityParams(
                szrFirst ? tick - 60 : tick, szrFirst ? tick : tick + 60, units, 0
            ),
            ""
        );
    }

    /// Free: the pool holds only its own one-sided position, which is lifted first, and an
    /// empty pool's price moves at no cost.
    function _park(int24 shift) internal {
        (uint160 root, int24 at,,) = StateLibrary.getSlot0(manager, usdPool.toId());
        if (!placed) decoy = _register(address(usd), 10000, root);
        bool szrFirst = Currency.unwrap(decoy.currency0) == address(szr);
        if (placed) _band(szrFirst, parked, -int256(UNITS));
        int24 tick = (at / 60) * 60 + (szrFirst ? -shift : shift) * 60;
        (uint160 current,,,) = StateLibrary.getSlot0(manager, decoy.toId());
        uint160 aim = TickMath.getSqrtPriceAtTick(tick);
        if (aim != current) {
            PoolSwapTest.TestSettings memory settings;
            swapper.swap(
                decoy, IPoolManager.SwapParams(aim < current, -1e30, aim), settings, ""
            );
        }
        _band(szrFirst, tick, int256(UNITS));
        parked = tick;
        placed = true;
    }

    /// 50,000 USD into `usdPool` for SZR, with `gas`.
    function _buy(uint256 gas) internal returns (bool ok) {
        bool zeroForOne = Currency.unwrap(usdPool.currency0) == address(usd);
        PoolSwapTest.TestSettings memory settings;
        IPoolManager.SwapParams memory params = IPoolManager.SwapParams(
            zeroForOne,
            -int256(BUY),
            zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        );
        (ok,) = address(swapper).call{ gas: gas }(
            abi.encodeCall(swapper.swap, (usdPool, params, settings, ""))
        );
    }

    function _passes(uint256 gas) internal returns (bool ok) {
        uint256 snap = vm.snapshotState();
        ok = _buy(gas);
        vm.revertToState(snap);
    }

    /// Plain bisection between 100k and 30M, to within 2k.
    function _lowest() internal returns (uint256) {
        uint256 high = 30_000_000;
        uint256 low = 100_000;
        while (high - low > 2_000) {
            uint256 mid = (low + high) / 2;
            if (_passes(mid)) high = mid;
            else low = mid;
        }
        return high;
    }

    /// The buy at `gas` in a snapshot: failed cycles, cycles that worked, and what an `arb`
    /// straight after takes (what the swapper's own backrun would).
    function _measure(uint256 gas)
        internal
        returns (uint256 failed, uint256 done, uint256 left)
    {
        uint256 snap = vm.snapshotState();
        vm.recordLogs();
        _buy(gas);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 index; index < logs.length; index++) {
            bytes32 topic = logs[index].topics[0];
            if (topic == ArbitrageLogic.CycleFailed.selector) failed++;
            if (topic == ArbitrageLogic.Arbitraged.selector) done++;
        }
        left = hook.arb(_id(usdPool));
        vm.revertToState(snap);
    }

    function testReparkLoop() public {
        usd.mint(address(this), 1e30);
        hook.setLimits(1, address(szr), 11_000_000, 10e18, 1.0001e18);
        uint256 kept;
        uint256 skipped;
        for (uint256 round; round < 6; round++) {
            _park(1);
            uint256 low = _lowest();
            (uint256 failed, uint256 done, uint256 left) = _measure(low);
            (uint256 failedFull, uint256 doneFull, uint256 leftFull) = _measure(30_000_000);
            emit log_named_uint("round", round);
            emit log_named_uint("  lowest gas", low);
            emit log_named_uint("  low: failed", failed);
            emit log_named_uint("  low: cycles", done);
            emit log_named_uint("  low: left for arb (SZR)", left / 1e18);
            emit log_named_uint("  full: failed", failedFull);
            emit log_named_uint("  full: cycles", doneFull);
            emit log_named_uint("  full: left (SZR)", leftFull / 1e18);
            kept += left;
            // Skipped: full gas ran the backrun and the lowest gas did not.
            if (doneFull > done) skipped++;
            if (round >= 3) {
                assertEq(done, doneFull, "a late round runs its cycle as full gas does");
                assertEq(left, leftFull, "and leaves what full gas leaves");
            }
            // The attacker's own round: the buy at the lowest gas, then their backrun.
            _buy(low);
            hook.arb(_id(usdPool));
        }
        emit log_named_uint("swaps whose backrun was skipped at the lowest gas, of 6", skipped);
        emit log_named_uint("TOTAL left to the swapper over 6 swaps (SZR)", kept / 1e18);
        assertLe(skipped, 2, "the sticky bench caps the skipped backruns");
    }
}
