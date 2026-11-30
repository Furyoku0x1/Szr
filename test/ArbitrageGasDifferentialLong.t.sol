// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { PoolSwapTest } from "v4-core/test/PoolSwapTest.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { ArbitrageLogic } from "../src/arbitrage/ArbitrageLogic.sol";
import { ArbitrageGasDifferential } from "./utils/ArbitrageGasDifferential.sol";

/// @dev The replays of the differential fuzzer: the pinned worlds of earlier rules, and the
/// long run's seeds for the E8 and E7 counting (docs/specs/hook-logic-tools-round2.md, round 2b,
/// item 4). Those seeds were all E8: a cycle, a cycle, then a follow that ended the search
/// at three units while full gas ran on. Every round before a swap is now required
/// (docs/specs/hook-required-all-rounds.md), so none is E8 and none keeps a gain beyond
/// `K * minimumProfit`; the two where full gas used six rounds are still E7. The worlds are
/// the long run's, drawn without the round-2 shapes.
contract ArbitrageGasDifferentialLongTest is ArbitrageGasDifferential {
    function build(uint256 seed, bool adv, bool real) external returns (Swap memory) {
        require(msg.sender == address(this), "self");
        return _generate(seed, adv, real);
    }

    function _world(uint256 seed, bool adv, bool real) internal returns (Report memory report) {
        try this.build(seed, adv, real) returns (Swap memory swap) {
            return _differential(swap, seed, adv, real, "ArbitrageGasDifferentialLongTest");
        } catch {
            report.skipped = 1;
        }
    }

    /// Whether a swap at `gas` reverted with the hook's own `InsufficientGas`. The pool
    /// manager wraps a hook's error, so look for its selector inside the data. State is put
    /// back.
    function _failsForGas(Swap memory swap, uint256 gas) internal returns (bool found) {
        uint256 snapshot = vm.snapshotState();
        _coolAll(swap.pool);
        PoolSwapTest.TestSettings memory settings;
        (bool ok, bytes memory data) = address(swapper).call{ gas: gas }(
            abi.encodeCall(
                swapper.swap,
                (
                    swap.pool,
                    IPoolManager.SwapParams(
                        swap.zeroForOne,
                        -int256(swap.amount),
                        swap.zeroForOne
                            ? TickMath.MIN_SQRT_PRICE + 1
                            : TickMath.MAX_SQRT_PRICE - 1
                    ),
                    settings,
                    ""
                )
            )
        );
        vm.revertToState(snapshot);
        if (ok) return false;
        bytes4 wanted = ArbitrageLogic.InsufficientGas.selector;
        for (uint256 index; index + 4 <= data.length; index++) {
            bytes4 word;
            assembly ("memory-safe") {
                word := mload(add(add(data, 32), index))
            }
            if (word == wanted) return true;
        }
    }

    /// A seed's world must settle at `passes` with what full gas gives the swapper, and the
    /// gas it used to settle at, `failed`, must now fail for gas. Each replay is a world the
    /// differential fuzzer found a swapper keeping a second gap in, before the rule changed;
    /// `failed` is where it settled under the three-unit rule.
    function _pinLowest(uint256 seed, uint256 passes, uint256 failed) internal {
        // These were found before the round-2 shapes, and are pinned to the older worlds.
        shapesOn = false;
        Swap memory swap = this.build(seed, false, true);
        uint256 world = vm.snapshotState();
        Outcome memory full = this.runOnce(swap, FULL, false);
        vm.revertToState(world);
        Outcome memory kept = this.runOnce(swap, passes, false);
        vm.revertToState(world);
        assertTrue(kept.ok, "it settles at the lowest gas");
        assertEq(kept.gain, full.gain, "with what full gas gives");
        assertTrue(_failsForGas(swap, failed), "the old lowest gas now fails for gas");
    }

    /// Replay 1940's world goes through `searchMany`, whose empty round used to end the
    /// required rule before the follow (docs/specs/hook-required-three-cycles.md, amendment).
    /// Under the three-unit rule it settled from 5,997,460; every round is required now.
    function testReplay1940FollowCountsAsACoveredCycle() public {
        _pinLowest(1940, 6_268_496, 5_997_460);
    }

    /// Replay 2128 and 3566179306157907288: one full cycle used to end the rule before a swap,
    /// and then three units did. They settled from 5,188,769 and 4,939,941.
    function testReplay2128EveryRoundIsRequired() public {
        _pinLowest(2128, 5_407_597, 5_188_769);
    }

    function testReplay3566EveryRoundIsRequired() public {
        _pinLowest(3566179306157907288, 4_952_148, 4_939_941);
    }

    /// Replay 16448720777911385: a cycle, a follow and a cycle covered three units, so the
    /// lowest gas passed while full gas went on to a fourth, and the swapper kept 0.082 WETH
    /// (class E8, docs/specs/hook-logic-properties.md). Every round is required now: the world
    /// is no longer E8 and the swapper keeps nothing beyond `K * minimumProfit`.
    function testReplayE8() public {
        shapesOn = false;
        Report memory report = _world(16448720777911385, false, true);
        assertTrue(report.valid, "the world builds");
        assertEq(report.p1a + report.p2, 0, report.text);
        assertFalse(report.e8, "no longer E8");
        assertEq(report.p1b, 0, report.text);
    }

    /// The Phase 3 reviewer's two-book generator (`twoBook`): an outside market, always swapped
    /// in the connecting pool of two stablecoins. Seed 100008 (well-funded): at the lowest gas
    /// it used to run three cycles and stop quietly, where full gas ran four cycles and two
    /// follows; now it runs what full gas runs.
    function testReplayTwoBook100008IsNoLongerE8() public {
        shapesOn = false;
        twoBook = true;
        Report memory report = _world(100008, false, false);
        assertTrue(report.valid, "the world builds");
        assertEq(report.p1a + report.p2, 0, report.text);
        assertFalse(report.e8, "no longer E8");
        assertEq(report.p1b, 0, report.text);
    }

    /// Seed 100021 (adversarial): at the lowest gas it used to run two cycles and a follow,
    /// which leaves nothing in the events, where full gas ran on.
    function testReplayTwoBook100021IsNoLongerE8() public {
        shapesOn = false;
        twoBook = true;
        Report memory report = _world(100021, true, false);
        assertTrue(report.valid, "the world builds");
        assertEq(report.p1a + report.p2, 0, report.text);
        assertFalse(report.e8, "no longer E8");
        assertEq(report.p1b, 0, report.text);
    }

    function _pinLong(uint256 seed, bool adv, bool sixRounds) internal {
        dense = true;
        // The long run's worlds were drawn before the round-2 shapes.
        shapesOn = false;
        Swap memory swap = this.build(seed, adv, true);
        Report memory report =
            _differential(swap, seed, adv, true, "ArbitrageGasDifferentialTest");
        assertTrue(report.valid, "the world builds");
        assertEq(report.p1a + report.p2, 0, report.text);
        assertFalse(report.e8, "no longer E8");
        assertEq(report.e7, sixRounds, "E7 when full gas used six rounds");
        assertEq(report.p1b, 0, report.text);
        assertEq(report.lowUnits, report.fullUnits, "the lowest gas runs every round");
    }

    function testReplayLong1526606IsNoLongerE8() public {
        _pinLong(1526606, false, false);
    }

    function testReplayLong1163105IsNoLongerE8() public {
        _pinLong(1163105, false, false);
    }

    function testReplayLong1386980IsNoLongerE8() public {
        _pinLong(1386980, false, false);
    }

    function testReplayLongFuzzWorldIsNoLongerE8() public {
        _pinLong(3964575328370781812, false, false);
    }

    function testReplayLong1380285AdversarialIsNoLongerE8() public {
        _pinLong(1380285, true, false);
    }

    function testReplayLong1076816IsNoLongerE8ButE7() public {
        _pinLong(1076816, false, true);
    }

    function testReplayLong1399590IsNoLongerE8ButE7() public {
        _pinLong(1399590, false, true);
    }
}
