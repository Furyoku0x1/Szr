// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ArbitrageHoleAheadBase } from "./ArbitrageHoleAhead.t.sol";
import { ArbitrageLogic } from "../src/arbitrage/ArbitrageLogic.sol";
import { PoolSwapTest } from "v4-core/test/PoolSwapTest.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";

/// @dev A bench applies at the price it was written at and lapses once the pool has moved
/// (docs/specs/hook-bench-price.md), on the empty focus pool of the stand-in world: every
/// swap in it moves its price, and its only cycle is a stand-in's, which always fails.
contract ArbitrageBenchPriceHoldTest is ArbitrageHoleAheadBase {
    function _emptyWorld() internal {
        _build(0);
        _unposition(centre - WIDTH, centre + WIDTH, BIG);
        PoolSwapTest.TestSettings memory settings;
        swapper.swap(
            mainPool,
            IPoolManager.SwapParams(false, -1e30, TickMath.getSqrtPriceAtTick(centre + 300)),
            settings,
            ""
        );
    }

    /// A swap in the empty pool. The search before it and the search after it each fail the
    /// stand-in once, the second because the swap moved the pool, and the bench written last
    /// holds at the price the swap left.
    function _benchedWorld() internal {
        _emptyWorld();
        _swapTo(false, -1e9, TickMath.getSqrtPriceAtTick(centre + 60));
    }

    function _benchWord() internal view returns (uint256) {
        bytes32 venue = _id(mainPool);
        uint256 buying = _bench(venue, true);
        return buying != 0 ? buying : _bench(venue, false);
    }

    /// Nothing has moved the pool, so `arb` does not try the pair again. It sets nothing aside
    /// itself, so a pair it tried would fail again each time.
    function testABenchHoldsAtAnUnchangedPrice() public {
        _benchedWorld();
        vm.recordLogs();
        hook.arb(_id(focus));
        assertEq(_count(ArbitrageLogic.CycleFailed.selector), 0, "the pair is not tried");
    }

    /// A stand-in's bench from an earlier search, seeded at the pool's current price: not
    /// sticky, so a price move frees it.
    function _seedBench() internal {
        _emptyWorld();
        _setBench(_id(mainPool), true, STANDIN_MARK | 0.1e18);
        _setBench(_id(mainPool), false, STANDIN_MARK | 0.1e18);
    }

    /// A swap that moves the pool is searched again: the search before it finds the bench in
    /// force (the pool is where it was written), and the search after it, at a new price, tries
    /// the pair once.
    function testASwapThatMovesThePoolTriesThePairAgain() public {
        _seedBench();
        vm.recordLogs();
        _swapTo(false, -1e9, TickMath.getSqrtPriceAtTick(centre + 120));
        assertEq(_count(ArbitrageLogic.CycleFailed.selector), 1, "tried once, after the swap");
    }

    /// A stand-in's bench lapses after a price move as well. The pool is moved with the market
    /// off, so that no search takes part, and `arb` then offers the stand-in again.
    function testAStandInBenchLapsesAfterAPriceMove() public {
        _seedBench();
        hook.setLimits(1, address(szr), 0, 10e18, 1.0001e18);
        _swapTo(false, -1e9, TickMath.getSqrtPriceAtTick(centre + 120));
        hook.setLimits(1, address(szr), 11_000_000, 10e18, 1.0001e18);
        vm.recordLogs();
        hook.arb(_id(focus));
        assertEq(_count(ArbitrageLogic.CycleFailed.selector), 1, "offered again at a new price");
    }

    /// A pair that fails again inside the window, at a new price, is set aside for the whole
    /// window: its bench is sticky and ignores the price. At `until` it is free again.
    function testAStickyBenchIgnoresThePriceUntilItEnds() public {
        // The swap fails the stand-in before it and again after it: the second is sticky.
        _benchedWorld();
        assertTrue(((_benchWord() >> 64) & STICKY_MARK) != 0, "sticky");
        vm.recordLogs();
        _swapTo(false, -1e9, TickMath.getSqrtPriceAtTick(centre + 120));
        assertEq(_count(ArbitrageLogic.CycleFailed.selector), 0, "not tried at a new price");
        uint256 until = uint40(_benchWord());
        vm.warp(until - 1);
        vm.recordLogs();
        hook.arb(_id(focus));
        assertEq(_count(ArbitrageLogic.CycleFailed.selector), 0, "still set aside");
        vm.warp(until);
        vm.recordLogs();
        hook.arb(_id(focus));
        assertEq(_count(ArbitrageLogic.CycleFailed.selector), 1, "free at until");
    }
}
