// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ArbitrageWorld } from "./utils/ArbitrageWorld.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { PoolSwapTest } from "v4-core/test/PoolSwapTest.sol";

/// @dev A bench lapses once the pool's price has moved (docs/specs/hook-bench-price.md): the
/// swapped pool has deep liquidity in one direction and thin in the other, so the cycle the
/// search before the swap benched is a different one once the swap has moved the price.
abstract contract ArbitrageBenchPriceBase is ArbitrageWorld {
    PoolKey internal focus;

    /// The real minimum profit, 10 SZR.
    uint128 internal constant MINIMUM = 10e18;

    /// `thin` full-range units, and `deep` units in a range that ends one tick ahead of the
    /// price in the direction the hook would buy SZR.
    function _world(uint256 thin, uint256 deep) internal {
        // The market is off while the world is built.
        hook.setLimits(1, address(szr), 0, MINIMUM, 1e18);
        bool szrFirst = address(szr) < address(usd);
        uint160 start = szrFirst
            ? TickMath.getSqrtPriceAtTick(-60) - 1e20
            : TickMath.getSqrtPriceAtTick(60) + 1e20;
        focus = _register(address(usd), 500, start);
        _provide(focus, thin);
        provider.modifyLiquidity(
            focus,
            IPoolManager.ModifyLiquidityParams(
                szrFirst ? int24(-6000) : int24(60),
                szrFirst ? int24(-60) : int24(6000),
                int256(deep),
                0
            ),
            ""
        );
        hook.setLimits(1, address(szr), 11_000_000, MINIMUM, 1e18);
    }

    /// Every other pool of the world scaled up by `k`, so the focus is well funded next to it.
    function _scale(uint256 k) internal {
        deal(address(szr), address(this), szr.balanceOf(address(this)) + k * 12e24);
        backing.mint(address(this), k * 1e26);
        usd.mint(address(this), k * 1e26);
        if (k == 1) return;
        _provide(mainPool, (k - 1) * 1e25);
        _provide(usdPool, (k - 1) * poolUnits);
        bool wethFirst = address(backing) < address(usd);
        PoolKey memory route = PoolKey(
            Currency.wrap(wethFirst ? address(backing) : address(usd)),
            Currency.wrap(wethFirst ? address(usd) : address(backing)),
            3_000,
            60,
            IHooks(address(0))
        );
        _provide(route, (k - 1) * 50_000_000e18);
    }

    /// What a sale into the focus leaves the Core, with the hook's own searches after the swap
    /// and then an `arb` straight after, with no time warp, against a hook that is off during
    /// the sale and runs one `arb` (which sets no bench).
    function _shares(uint256 sale) internal returns (uint256 hooked, uint256 control) {
        uint256 start = vm.snapshotState();
        uint256 inventory = core.unreleasedSupply();
        hook.setLimits(1, address(szr), 0, MINIMUM, 1e18);
        _trade(focus, address(szr), sale);
        hook.setLimits(1, address(szr), 11_000_000, MINIMUM, 1e18);
        hook.arb(_id(focus));
        control = core.unreleasedSupply() - inventory;
        vm.revertToState(start);
        _trade(focus, address(szr), sale);
        hook.arb(_id(focus));
        hooked = core.unreleasedSupply() - inventory;
    }
}

/// @dev M-1: at the 10 SZR minimum, in a world meeting the well-funded rule, the focus as the
/// only venue. The swap, the search after it and an `arb` straight after take at least 90% of
/// what a hook with no bench takes.
contract ArbitrageBenchPriceTest is ArbitrageBenchPriceBase {
    /// The whole world scaled by 17, the swapped pool's full range a tenth of its in-range
    /// liquidity.
    function testTheTenthWorldIsNotHiddenByABench() public {
        _scale(17);
        _untrack(usdPool);
        _world(5e22 * 17, 4.5e23 * 17);
        (uint256 hooked, uint256 control) = _shares(8e20 * 17);
        assertGt(control, 0, "a gap worth taking");
        assertGe(hooked * 100, control * 90, "at least 90% of the control");
    }

    /// A pool at 1% full range, the world scaled by 10.
    function testTheHundredthWorldIsNotHiddenByABench() public {
        _scale(10);
        _untrack(usdPool);
        _world(5e22 * 10, 4.95e24 * 10);
        (uint256 hooked, uint256 control) = _shares(5e21 * 10);
        assertGt(control, 0, "a gap worth taking");
        assertGe(hooked * 100, control * 90, "at least 90% of the control");
    }

    /// Within one search a bench holds however the price moves. A fake venue makes the pair
    /// fail in the search before the sale, which is the pool's last price; the sale moves the
    /// pool, so the search after it tries the pair once more, and a working cycle of that
    /// search then moves the pool again. The pair is not tried a third time.
    function testAPairFailsOnceInASearchWhateverItsCyclesMove() public {
        _fakeVenue(21_960, 1e22);
        vm.recordLogs();
        _trade(usdPool, address(szr), 50_000e18);
        assertEq(_failures(), 2, "one failure in each search");
    }

    /// The 1% world with sales that stay inside the starting tick: a bench's tick would not
    /// lapse, the price does. The swap and an `arb` right after capture the control's gap.
    function testASaleInsideTheTickIsNotHiddenByABench() public {
        uint256[2] memory sales = [uint256(2_000e18), 2_400e18];
        for (uint256 index; index < 2; index++) {
            uint256 start = vm.snapshotState();
            _scale(10);
            _untrack(usdPool);
            _world(5e22 * 10, 4.95e24 * 10);
            (uint256 hooked, uint256 control) = _shares(sales[index]);
            assertGt(control, 0, "a gap worth taking");
            assertGe(hooked * 100, control * 90, "at least 90% of the control");
            vm.revertToState(start);
        }
    }

    /// M-C: a standing decoy, a venue that looks like a gap and cannot be traded, costs at most
    /// two failures in all over several swaps in one window: one before the first swap, one
    /// after it at the new price, which makes its bench sticky.
    function testAStandingDecoyCostsTwoFailuresPerWindow() public {
        _fakeVenue(21_960, 1e22);
        vm.recordLogs();
        for (uint256 index; index < 5; index++) {
            _trade(usdPool, address(szr), 5_000e18);
            _trade(usdPool, address(usd), 2_000e18);
        }
        assertLe(_failures(), 2, "two failures in all");
    }

    /// Two hooked swaps in one top-level call (review L-3): the second swap's search does not
    /// take the first swap's bench for its own. The first swap is too small to move the price,
    /// so it fails the decoy once, and its bench is not sticky. The second moves the price, and
    /// its search after it must try the pair again, which a stale search number would hide.
    function testASecondSwapInOneCallDoesNotInheritTheFirstsBench() public {
        _fakeVenue(21_960, 1e22);
        vm.recordLogs();
        (bool ok,) = address(this).call(abi.encodeCall(this.twoSwaps, ()));
        assertTrue(ok, "both swaps");
        assertEq(_failures(), 2, "once for the first swap, once after the second");
    }

    function twoSwaps() external {
        _trade(usdPool, address(szr), 1);
        _trade(usdPool, address(szr), 5_000e18);
    }

    /// The least gas, found by bisection from below the stated `gasForSwap`, at which a sale
    /// into the swapped pool passes, to within 1%. State is left as it was.
    function _lowestPassing(uint256 amount) internal returns (uint256 hi) {
        hi = hook.gasForSwap(1);
        uint256 lo = 300_000;
        while (hi - lo > hi / 100) {
            uint256 mid = (lo + hi) / 2;
            uint256 snapshot = vm.snapshotState();
            (bool ok,) = _sale(mid, amount);
            vm.revertToState(snapshot);
            if (ok) hi = mid;
            else lo = mid;
        }
    }

    function _sale(uint256 gas, uint256 amount) internal returns (bool ok, bytes memory data) {
        bool zeroForOne = address(szr) < address(usd);
        PoolSwapTest.TestSettings memory settings;
        (ok, data) = address(swapper).call{ gas: gas }(
            abi.encodeCall(
                swapper.swap,
                (
                    usdPool,
                    IPoolManager.SwapParams(
                        zeroForOne,
                        -int256(amount),
                        zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
                    ),
                    settings,
                    ""
                )
            )
        );
    }

    /// M-A: a decoy parked again before each of six swaps, each at the lowest gas that passes.
    /// Without the rate limit every search after a swap spends its one required attempt on
    /// the decoy and the backrun is skipped. With it the backrun is skipped in at most two of
    /// the six, and from the third on the swap takes it as at full gas.
    function testAParkedDecoyDoesNotSkipTheBackrunAfterTheSecondSwap() public {
        PoolKey memory decoy = _fakeVenue(21_960, 1e22);
        bool szrFirst = Currency.unwrap(decoy.currency0) == address(szr);
        uint256 skipped;
        for (uint256 index; index < 6; index++) {
            int24 park = szrFirst
                ? int24(-21_960 - int24(uint24(index + 1)))
                : int24(21_960 + int24(uint24(index + 1)));
            PoolSwapTest.TestSettings memory settings;
            swapper.swap(
                decoy,
                IPoolManager.SwapParams(szrFirst, -1e30, TickMath.getSqrtPriceAtTick(park)),
                settings,
                ""
            );
            uint256 gas = _lowestPassing(50_000e18);
            uint256 inventory = core.unreleasedSupply();
            (bool ok,) = _sale(gas, 50_000e18);
            assertTrue(ok, "the swap passes");
            bool taken = core.unreleasedSupply() > inventory;
            if (!taken) skipped++;
            if (index >= 2) assertTrue(taken, "from the third swap on the backrun is taken");
        }
        assertLe(skipped, 2, "the backrun is skipped at most twice");
    }
}
