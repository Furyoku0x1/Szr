// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console2 } from "forge-std/console2.sol";
import { Vm } from "forge-std/Vm.sol";
import { ArbitrageLogic } from "../src/arbitrage/ArbitrageLogic.sol";
import { ArbitrageGasDifferential } from "./utils/ArbitrageGasDifferential.sol";
import { PoolId, PoolIdLibrary } from "v4-core/types/PoolId.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";

/// @dev P1c of the differential gas fuzzer (docs/specs/hook-bench-price.md, review L-4): the
/// gap a swap leaves in its pool. An `arb` right after the lowest-gas swap may find at most `K`
/// times the minimum profit more than the same `arb` after the full-gas swap. A world is tagged
/// like P1b's (E7, E8, E1, E2). The sum of the `arb`'s profits is exact in SZR's market and in
/// mixed units in an outside market's, so an outside market's world is reported and not
/// asserted. Realistic well-funded worlds report it (see `testP1cRealisticWellFunded`).
/// `GAS_DIFF_WORLDS` and `GAS_DIFF_SEED` work as in `ArbitrageGasDifferentialTest`.
contract ArbitrageGasDifferentialArbTest is ArbitrageGasDifferential {
    using PoolIdLibrary for PoolKey;

    struct Tally {
        uint256 ran;
        uint256 valid;
        uint256 dropped;
        uint256 violations;
        uint256 untagged;
        uint256 e7;
        uint256 e8;
        uint256 e10;
        uint256 e1;
        uint256 e2;
        uint256 outside;
        int256 worst;
    }

    function build(uint256 seed, bool adv, bool real) external returns (Swap memory) {
        require(msg.sender == address(this), "self");
        return _generate(seed, adv, real);
    }

    /// The swap at `gas`, then an `arb` on its pool in the same state: what the arb earns.
    function _left(Swap memory swap, uint256 gas) internal returns (uint256 left) {
        _coolAll(swap.pool);
        if (!_call(swap, gas)) return 0;
        vm.recordLogs();
        try hook.arb(PoolId.unwrap(swap.pool.toId())) { } catch { }
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].topics[0] != ArbitrageLogic.Arbitraged.selector) continue;
            (, uint256 gained) = abi.decode(logs[index].data, (bool, uint256));
            left += gained;
        }
    }

    function _isE8(Outcome memory full, Outcome memory low) internal pure returns (bool) {
        if (full.units <= 3) return false;
        return low.covered == 3;
    }

    /// E10 (docs/specs/hook-logic-properties.md): the search before the swap and the swapper's
    /// output are the same at both gas levels, and the lowest-gas search after the swap stopped
    /// after its required attempt, however many cycles it ran first (a cycle or a failed try;
    /// a pending follow is no event). Gas is what stopped it: the output is the same, so the
    /// only difference is how far the search got.
    function _isE10(Outcome memory full, Outcome memory low) internal pure returns (bool) {
        if (low.units != full.units) return false;
        if (low.before != full.before) return false;
        if (low.failedBefore != full.failedBefore) return false;
        if (low.venue != full.venue) return false;
        return low.gain == full.gain;
    }

    function _one(uint256 seed, bool adv, bool real, Tally memory tally) internal {
        Swap memory swap = this.build(seed, adv, real);
        if (swap.amount == 0) return;
        uint256 world = vm.snapshotState();
        Outcome memory full = this.runOnce(swap, FULL, false);
        vm.revertToState(world);
        if (!full.ok) return;
        tally.valid++;
        uint256 gas = _lowest(swap);
        Outcome memory low = _run(swap, gas);
        vm.revertToState(world);
        uint256 control = _left(swap, FULL);
        vm.revertToState(world);
        uint256 left = _left(swap, gas);
        vm.revertToState(world);
        uint256 minimum = hook.minimumProfit(swap.market, swap.home);
        if (left <= control + K * minimum) return;
        tally.violations++;
        int256 excess = int256(left) - int256(control);
        if (excess > tally.worst) tally.worst = excess;
        if (swap.market != 1) {
            tally.outside++;
        } else if (_isE10(full, low)) {
            tally.e10++;
        } else if (full.afterUnits >= hook.MAX_ROUNDS()) {
            tally.e7++;
        } else if (_isE8(full, low)) {
            tally.e8++;
        } else if (tagE1) {
            tally.e1++;
        } else if (tagE2) {
            tally.e2++;
        } else {
            tally.untagged++;
            console2.log("P1c untagged: seed", seed, "left", left);
            console2.log("control", control, "minimum", minimum);
        }
    }

    function worldOnce(uint256 seed, bool adv, bool real) external {
        require(msg.sender == address(this), "self");
        Tally memory tally;
        _one(seed, adv, real, tally);
        revert Result(tally);
    }

    error Result(Tally tally);

    function _loop(bool adv, bool real) internal returns (Tally memory) {
        return _loop(
            vm.envOr("GAS_DIFF_SEED", uint256(1)),
            vm.envOr("GAS_DIFF_WORLDS", uint256(32)),
            adv,
            real
        );
    }

    function _loop(uint256 first, uint256 worlds, bool adv, bool real)
        internal
        returns (Tally memory tally)
    {
        for (uint256 index; index < worlds; index++) {
            if (gasleft() < 200_000_000) break;
            uint256 used;
            assembly ("memory-safe") {
                used := mload(0x40)
            }
            if (used > 20_000_000) break;
            tally.ran++;
            uint256 snapshot = vm.snapshotState();
            try this.worldOnce{ gas: gasleft() - 100_000_000 }(first + index, adv, real) { }
            catch (bytes memory reason) {
                _add(tally, reason);
            }
            vm.revertToState(snapshot);
        }
        console2.log(real ? "P1c REALISTIC" : "P1c STRESS", adv ? "adversarial" : "well-funded");
        console2.log("  worlds asked for", worlds, "run", tally.ran);
        console2.log("  not run (memory or gas guard)", worlds - tally.ran);
        console2.log("  worlds valid", tally.valid);
        console2.log("  dropped for the harness's gas", tally.dropped);
        console2.log("  P1c violations", tally.violations, "untagged", tally.untagged);
        console2.log("  E7", tally.e7, "E8", tally.e8);
        console2.log("  E10", tally.e10);
        console2.log("  E1", tally.e1, "E2", tally.e2);
        console2.log("  outside markets (reported)", tally.outside);
        console2.log("  worst excess", uint256(tally.worst < 0 ? int256(0) : tally.worst));
    }

    function _add(Tally memory total, bytes memory reason) internal pure {
        if (reason.length < 4) {
            total.dropped++;
            return;
        }
        bytes4 selector;
        assembly ("memory-safe") {
            selector := mload(add(reason, 32))
        }
        if (selector != Result.selector) {
            total.dropped++;
            return;
        }
        bytes memory body = new bytes(reason.length - 4);
        for (uint256 index; index < body.length; index++) {
            body[index] = reason[index + 4];
        }
        Tally memory one = abi.decode(body, (Tally));
        total.valid += one.valid;
        total.violations += one.violations;
        total.untagged += one.untagged;
        total.e7 += one.e7;
        total.e8 += one.e8;
        total.e10 += one.e10;
        total.e1 += one.e1;
        total.e2 += one.e2;
        total.outside += one.outside;
        if (one.worst > total.worst) total.worst = one.worst;
    }

    /// Realistic, well-funded: asserted, apart from E7, E8 and E10 worlds and outside markets.
    function testP1cRealisticWellFunded() public {
        Tally memory tally = _loop(false, true);
        assertEq(tally.untagged, 0, "P1c fails in a realistic well-funded world");
    }

    /// Realistic, adversarial, and the stress generators: reported.
    function testP1cRealisticAdversarial() public {
        _loop(true, true);
    }

    function testP1cStressAdversarial() public {
        _loop(true, false);
    }

    /// Seed 11 leaves 21,590 SZR after a lowest-gas swap against 1,830 after a full-gas one:
    /// the after-swap rule stopping at its one required attempt, class E10 (the user, 2026-11-29).
    function testP1cSeed11IsE10() public {
        Tally memory tally = _loop(11, 1, false, true);
        assertEq(tally.violations, 1, "the excess is seen");
        assertEq(tally.e10, 1, "and tagged E10");
        assertEq(tally.untagged, 0, "and nothing else");
    }
}
