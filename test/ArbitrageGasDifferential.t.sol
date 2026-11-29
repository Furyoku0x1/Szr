// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console2 } from "forge-std/console2.sol";
import { ArbitrageGasDifferential } from "./utils/ArbitrageGasDifferential.sol";

/// @dev The differential gas fuzzer over the default token order
/// (docs/specs/hook-logic-properties.md, tool 2a). `GAS_DIFF_WORLDS` sets how many worlds a
/// call covers (64 by default, as many as its gas allows) and `GAS_DIFF_SEED` the first seed,
/// so a long run is the same test with a bigger number. A violation prints its seed and a
/// ready replay.
///
/// Two generators. Realistic worlds keep to what a live chain sustains: pools within 0.3% of
/// each other, pre-trades up to 1,000 units, SZR's pool 1 to 10 times above NAV. Stress worlds
/// are the wide generator (3% offsets, 20,000-unit trades, pools at 0.1 to 10 times NAV) and are
/// reported, never asserted. Realistic well-funded worlds are the asserted ones: P1a, P2 and
/// P1b, except for P1b in worlds that used all `MAX_ROUNDS` at full gas (class E7), which are
/// counted on their own. Swaps are in ordinary pools, or in a connecting pool or a pool of two
/// chosen tokens, which open a book in each token (`searchMany`).
contract ArbitrageGasDifferentialTest is ArbitrageGasDifferential {
    /// External so that a world that cannot be built (a limit it refuses, a token it ran out
    /// of) is skipped, not counted.
    function build(uint256 seed, bool adv, bool real) external returns (Swap memory) {
        require(msg.sender == address(this), "self");
        return _generate(seed, adv, real);
    }

    function _world(uint256 seed, bool adv, bool real) internal returns (Report memory report) {
        try this.build(seed, adv, real) returns (Swap memory swap) {
            if (swap.amount == 0) {
                report.skipped = 2;
                return report;
            }
            return _differential(swap, seed, adv, real, "ArbitrageGasDifferentialTest");
        } catch {
            report.skipped = 1;
            return report;
        }
    }

    /// What a run of worlds adds up to. A P1b violation is counted once, under E7 if the world
    /// used every round, else E1 or E2 if the generator tagged it, else untagged.
    struct Totals {
        uint256 ran;
        uint256 valid;
        uint256 multi;
        uint256 many;
        uint256 e7Worlds;
        uint256 p1a;
        uint256 p2;
        uint256 p1bUntagged;
        uint256 p1bE1;
        uint256 p1bE2;
        uint256 p1bE7;
        uint256 gasUsed;
        int256 worst;
        uint256[4] skipped;
    }

    function _add(Totals memory totals, Report memory report) internal pure returns (bool) {
        totals.skipped[report.skipped]++;
        if (!report.valid) return false;
        totals.valid++;
        if (report.multi) totals.multi++;
        if (report.many) totals.many++;
        if (report.e7) totals.e7Worlds++;
        totals.p1a += report.p1a;
        totals.p2 += report.p2;
        if (report.worst > totals.worst) totals.worst = report.worst;
        if (report.p1b != 0) {
            if (report.e7) totals.p1bE7++;
            else if (report.e1) totals.p1bE1++;
            else if (report.e2) totals.p1bE2++;
            else totals.p1bUntagged++;
        }
        return report.p1a + report.p1b + report.p2 != 0;
    }

    function _loop(bool adv, bool real) internal {
        uint256 worlds = vm.envOr("GAS_DIFF_WORLDS", uint256(64));
        uint256 first = vm.envOr("GAS_DIFF_SEED", uint256(1));
        Totals memory totals;
        for (uint256 index; index < worlds; index++) {
            // A test call has a gas limit of its own. A world needs room for several swaps at
            // 32M each, so a call runs as many worlds as that allows; more are another call,
            // with `GAS_DIFF_SEED` moved on.
            if (gasleft() < 200_000_000) break;
            // Nor does a call have unlimited memory, which the logs of every world fill.
            uint256 used;
            assembly ("memory-safe") {
                used := mload(0x40)
            }
            if (used > 20_000_000) break;
            totals.ran++;
            uint256 snapshot = vm.snapshotState();
            uint256 before = gasleft();
            Report memory report = _world(first + index, adv, real);
            totals.gasUsed += before - gasleft();
            vm.revertToState(snapshot);
            if (_add(totals, report)) {
                console2.log(real ? "REALISTIC" : "STRESS", adv ? "ADVERSARIAL" : "WELL-FUNDED");
                console2.log("seed", first + index, "tags:", report.tags);
                console2.log(report.e7 ? "E7 (all rounds used)" : "not E7");
                console2.log(report.text);
            }
        }
        _print(totals, adv, real, worlds);
        if (real) {
            if (!adv) {
                assertEq(totals.p1a + totals.p2, 0, "P1a or P2 fails in a realistic world");
                assertEq(totals.p1bUntagged, 0, "P1b fails in a realistic well-funded world");
            }
        }
    }

    function _print(Totals memory totals, bool adv, bool real, uint256 worlds) internal pure {
        console2.log(real ? "REALISTIC" : "STRESS", adv ? "adversarial" : "well-funded");
        console2.log("  worlds valid", totals.valid, "attempted", totals.ran);
        console2.log("  asked for", worlds, "unbuildable", totals.skipped[1]);
        console2.log("  no input", totals.skipped[2], "fails at full gas", totals.skipped[3]);
        console2.log("  swaps in connecting or two-token pools", totals.multi);
        console2.log("  worlds that made a searchMany", totals.many);
        console2.log("  worlds that used every round (E7)", totals.e7Worlds);
        console2.log("  P1a", totals.p1a, "P2", totals.p2);
        console2.log("  P1b untagged", totals.p1bUntagged, "E7", totals.p1bE7);
        console2.log("  P1b E1", totals.p1bE1, "E2", totals.p1bE2);
        console2.log("  gas per world (EVM)", totals.gasUsed / (totals.ran + 1));
        console2.log(
            "  worst gain from less gas, in profit-token wei",
            uint256(totals.worst < 0 ? int256(0) : totals.worst)
        );
    }

    /// Realistic, well-funded: P1a, P2 and P1b are asserted (E7 worlds apart).
    function testRealisticWellFunded() public {
        _loop(false, true);
    }

    /// Realistic, adversarial: reported with the accepted-class tags.
    function testRealisticAdversarial() public {
        _loop(true, true);
    }

    /// Stress, either way: the wide generator, reported and not asserted.
    function testStressWellFunded() public {
        _loop(false, false);
    }

    function testStressAdversarial() public {
        _loop(true, false);
    }

    /// One realistic well-funded world per fuzz run, 64 runs by default (`--fuzz-runs` for
    /// more): the same assertions, with Foundry's own seed handling.
    /// forge-config: default.fuzz.runs = 64
    function testFuzzRealisticWellFunded(uint256 seed) public {
        if (gasleft() < 200_000_000) return;
        _replay(bound(seed, 1, type(uint64).max), false, true);
    }

    /// What a violation's printed replay calls: one world of one seed, asserted. A P1b
    /// violation in a world that used every round (E7) is not a failure.
    function _replay(uint256 seed, bool adv, bool real) internal {
        Report memory report = _world(seed, adv, real);
        assertEq(report.p1a + report.p2, 0, report.text);
        if (!report.e7) assertEq(report.p1b, 0, report.text);
    }
}
