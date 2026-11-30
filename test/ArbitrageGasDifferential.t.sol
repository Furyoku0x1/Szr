// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console2 } from "forge-std/console2.sol";
import { ArbitrageGasDifferential } from "./utils/ArbitrageGasDifferential.sol";
import { ArbitrageFuzzLog, Totals } from "./utils/ArbitrageFuzzLog.sol";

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

    function _add(Totals memory totals, Report memory report) internal pure returns (bool) {
        totals.skipped[report.skipped]++;
        if (!report.valid) return false;
        totals.valid++;
        if (report.multi) totals.multi++;
        if (report.many) totals.many++;
        if (report.outside) totals.outside++;
        if (report.outside) {
            if (report.many) totals.outsideMany++;
        }
        if (report.edge) totals.edge++;
        if (report.costly) totals.costly++;
        if (report.layered) totals.layered++;
        if (report.ethHome) totals.ethHome++;
        if (report.twoTokens) totals.twoTokens++;
        if (report.costly) {
            totals.costlyCost += report.swapCost;
            if (report.swapCost > SWAP_GAS) totals.costlyOver++;
        }
        totals.p2Tagged += report.p2Tagged;
        if (report.e7) totals.e7Worlds++;
        if (report.e8) totals.e8Worlds++;
        totals.p1a += report.p1a;
        totals.p2 += report.p2;
        if (report.worst > totals.worst) totals.worst = report.worst;
        if (report.p1b != 0) {
            if (report.e7) totals.p1bE7++;
            else if (report.e8) totals.p1bE8++;
            else if (report.e1) totals.p1bE1++;
            else if (report.e2) totals.p1bE2++;
            else totals.p1bUntagged++;
        }
        return report.p1a + report.p1b + report.p2 + report.p2Tagged != 0;
    }

    function worldOnce(uint256 seed, bool adv, bool real) external returns (Report memory) {
        require(msg.sender == address(this), "self");
        return _world(seed, adv, real);
    }

    /// A dense world with costly swaps can need most of a test call's gas. One that does not
    /// fit in what the call has left is skipped (counted as such), not allowed to end the call.
    function _guarded(uint256 seed, bool adv, bool real)
        internal
        returns (Report memory report)
    {
        try this.worldOnce{ gas: gasleft() - 100_000_000 }(seed, adv, real) returns (
            Report memory done
        ) {
            return done;
        } catch {
            report.skipped = 4;
        }
    }

    /// `every` is how often a world gets the dense sweep: every world of a P2 test, one in four
    /// of a P1 test (`GAS_DIFF_DENSE` overrides it).
    function _loop(bool adv, bool real, uint256 every) internal {
        uint256 worlds = vm.envOr("GAS_DIFF_WORLDS", uint256(64));
        uint256 first = vm.envOr("GAS_DIFF_SEED", uint256(1));
        every = vm.envOr("GAS_DIFF_DENSE", every);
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
            dense = (first + index) % every == 0;
            if (dense) totals.denseWorlds++;
            uint256 snapshot = vm.snapshotState();
            uint256 before = gasleft();
            Report memory report = _guarded(first + index, adv, real);
            totals.gasUsed += before - gasleft();
            vm.revertToState(snapshot);
            if (_add(totals, report)) {
                ArbitrageFuzzLog.violation(
                    real, adv, first + index, report.tags, report.e7, report.text
                );
            }
        }
        ArbitrageFuzzLog.print(totals, adv, real, worlds);
        if (real) {
            if (!adv) {
                assertEq(totals.p1a + totals.p2, 0, "P1a or P2 fails in a realistic world");
                assertEq(totals.p1bUntagged, 0, "P1b fails in a realistic well-funded world");
                assertEq(totals.p1bE7, 0, "P1b in a six-round world: lowest equals full");
                assertEq(totals.p1bE8, 0, "E8 is gone: every round before a swap is required");
            }
        }
    }

    /// Realistic, well-funded: P1a, P2 and P1b are asserted (E7 worlds apart; E8 is gone).
    function testRealisticWellFunded() public {
        _loop(false, true, 4);
    }

    /// Realistic, adversarial: reported with the accepted-class tags.
    function testRealisticAdversarial() public {
        _loop(true, true, 4);
    }

    /// Stress, either way: the wide generator, reported and not asserted.
    function testStressWellFunded() public {
        _loop(false, false, 4);
    }

    function testStressAdversarial() public {
        _loop(true, false, 4);
    }

    /// The P2 tests: the dense sweep on every world. Realistic well-funded is asserted, apart
    /// from a failure whose swap costs more than `SWAP_GAS` alone (SWAPCOST).
    function testP2RealisticWellFunded() public {
        _loop(false, true, 1);
    }

    function testP2StressAdversarial() public {
        _loop(true, false, 1);
    }

    /// One realistic well-funded world per fuzz run, 64 runs by default (`--fuzz-runs` for
    /// more): the same assertions, with Foundry's own seed handling.
    /// forge-config: default.fuzz.runs = 64
    function testFuzzRealisticWellFunded(uint256 seed) public {
        if (gasleft() < 200_000_000) return;
        try this.replayOnce(bound(seed, 1, type(uint64).max), false, true) { }
        catch (bytes memory reason) {
            // A world too costly for what the fuzz run has left is dropped; any other revert,
            // an assertion included, is the test's own.
            bytes memory drop = abi.encodeWithSignature("Error(string)", HARNESS_OUT);
            if (keccak256(reason) == keccak256(drop)) {
                console2.log("dropped for the harness's gas, seed", seed);
                return;
            }
            assembly ("memory-safe") {
                revert(add(reason, 32), mload(reason))
            }
        }
    }

    function replayOnce(uint256 seed, bool adv, bool real) external {
        require(msg.sender == address(this), "self");
        _replay(seed, adv, real);
    }

    /// What a violation's printed replay calls: one world of one seed, asserted. A P1b
    /// violation in a world that used every round (E7) is not a failure.
    function _replay(uint256 seed, bool adv, bool real) internal {
        dense = true;
        Report memory report = _world(seed, adv, real);
        assertEq(report.p1a + report.p2, 0, report.text);
        assertFalse(report.e8, "E8 is gone: every round before a swap is required");
        assertEq(report.p1b, 0, report.text);
        assertEq(report.lowUnits, report.fullUnits, "the lowest gas runs every round");
    }
}
