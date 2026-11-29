// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console2 } from "forge-std/console2.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { Cycle } from "../src/index/IndexSizer.sol";
import { StuffedWorld } from "./IndexBalancerStuffed.t.sol";

/// @dev The worlds of `docs/specs/index-fallback-sizes.md` beside the sweeps: a small seed,
/// held to the committed build's capture; one where only the whole gap pays, and a residual
/// tried largest first, both measured and never held to a bar. Kept apart from
/// `IndexBalancerStuffed.t.sol` for Foundry's contract size limit.
contract IndexBalancerStuffedSeedsTest is StuffedWorld {
    /// The small-seed worlds: A's venue bids 1.5, a gap of half, with forty dust rungs.
    uint256 internal constant WIDE_PRICE = 1.5e18;
    uint256 internal constant WIDE_RUNGS = 40;
    /// Deep enough that the best size is near the whole gap, yet the walk's seed stays a
    /// small part of it, so the third spread size falls well short of the best.
    uint128 internal constant WIDE_DEEP = 4e21;

    /// What the committed build (`37ffabb`) captured on the first swap of the small-seed
    /// world, 8.56e18, less a tenth.
    uint256 internal constant SMALL_SEED_FLOOR = 7.704e18;

    /// What a small-seed world's sizes pay, read with no minimum, and its plan once the
    /// minimum is set.
    struct Probe {
        uint256 seed;
        uint256[4] spread;
        uint256 below;
        uint256 pays;
        uint256 best;
        uint256 most;
        uint256 least;
        uint256 first;
        uint256 planSeed;
        uint256 captured;
    }

    /// Small seed: A's stuffed venue priced for a wide gap, so the walk stops after a few
    /// rungs with a seed far smaller than the best size. The minimum is set just above what
    /// sixteen times the seed pays, as quoted, and a larger size pays more. The plan has no
    /// first size and a seed, and the sizes spread from twice the seed to the whole reach the
    /// best: the first swap captures at least `SMALL_SEED_FLOOR`.
    function testSmallSeed() public {
        Probe memory probe = _smallSeed(0, STUFFED_DEPTH, "small-seed");
        assertEq(probe.first, 0, "no first size");
        assertGt(probe.planSeed, 0, "a seed");
        assertGt(probe.most, probe.least, "a larger size pays over the minimum");
        assertGe(probe.captured, SMALL_SEED_FLOOR, "the first swap captures");
    }

    /// As the small seed on a venue of `WIDE_DEEP`, the minimum just above what the third
    /// spread size pays, so only a larger size, the whole gap among the tries, could pay.
    /// Logged, not asserted.
    function testSmallSeedOnlyTheWhole() public {
        _smallSeed(1, WIDE_DEEP, "small-seed-whole");
    }

    /// Builds the world with no minimum to read the seed, the sizes and what they pay, then
    /// again with the minimum just above what sixteen times the seed (`kind` 0) or the third
    /// spread size (`kind` 1) pays, reads the plan and runs two swaps.
    function _smallSeed(uint256 kind, uint128 depth, string memory name)
        internal
        returns (Probe memory probe)
    {
        probe = _probe(kind, depth);
        _logProbe(probe, name);
        _wideWorld(HIGH_GAS, probe.least, depth);
        Cycle memory cycle;
        (cycle,, probe.first,) = balancer.planned(address(pool), a, b);
        // The planner leaves a cut-short candidate's seed in `spend`.
        probe.planSeed = cycle.spend;
        _look(string.concat("STUFF-PLAN name=", name));
        string memory head =
            string.concat("STUFF name=", name, " min=", vm.toString(probe.least));
        probe.captured = _row(_head(head, "", HIGH_GAS, WIDE_RUNGS))[0];
        (uint64 until,) = balancer.benchedPair(address(pool), b, a);
        console2.log(string.concat("STUFF-SMALL benchedFor=", vm.toString(_left(until))));
    }

    function _probe(uint256 kind, uint128 depth) internal returns (Probe memory probe) {
        uint256 snapshot = vm.snapshotState();
        _wideWorld(HIGH_GAS, 0, depth);
        Cycle memory cycle;
        (cycle,, probe.seed,) = balancer.planned(address(pool), a, b);
        uint256 whole = balancer.whole(cycle);
        probe.spread = balancer.spread(cycle, probe.seed);
        probe.below = kind == 0 ? 16 * probe.seed : probe.spread[2];
        if (probe.below > whole) probe.below = whole;
        probe.pays = _worth(cycle, _cycleProfit(pool, cycle, probe.below));
        (probe.best, probe.most) = _reference(pool, cycle, whole);
        probe.most = _worth(cycle, probe.most);
        probe.least = probe.pays + probe.pays / 100 + 1;
        vm.revertToState(snapshot);
    }

    function _logProbe(Probe memory probe, string memory name) internal pure {
        string memory sizes = string.concat(
            "STUFF-SMALL name=",
            name,
            " seed=",
            vm.toString(probe.seed),
            " spread=",
            _four(probe.spread),
            " underMin=",
            vm.toString(probe.below)
        );
        string memory paid = string.concat(
            " underMinPaysUnits=",
            vm.toString(probe.pays),
            " bestSize=",
            vm.toString(probe.best)
        );
        string memory rest = string.concat(
            " bestPaysUnits=",
            vm.toString(probe.most),
            " min=",
            vm.toString(probe.least),
            " qualifies=",
            vm.toString(probe.most > probe.least ? 1 : 0)
        );
        console2.log(string.concat(sizes, paid, rest));
    }

    function _four(uint256[4] memory list) internal pure returns (string memory) {
        return string.concat(
            vm.toString(list[0]),
            ",",
            vm.toString(list[1]),
            ",",
            vm.toString(list[2]),
            ",",
            vm.toString(list[3])
        );
    }

    /// Residual largest-first: the stuffed venue of 50 and 60 rungs with `minimumProfit`
    /// just under the cut-short walk's prediction, so the candidate has a first size and
    /// today's largest-first loop runs if it fails. At 4.2M a third swap shows whether a
    /// burn on the second repeats. Logged, not asserted.
    function testResidualLargestFirst() public {
        uint256[2] memory counts = [uint256(50), 60];
        uint32[2] memory gases = [LOW_GAS, HIGH_GAS];
        for (uint256 count; count < counts.length; count++) {
            uint256 snapshot = vm.snapshotState();
            _stuffedWorld(HIGH_GAS, 0, STUFFED_DEPTH, counts[count]);
            (Cycle memory cycle,,,) = balancer.planned(address(pool), a, b);
            _cool();
            (, uint256 predicted,) = balancer.sizer().size{ gas: WALK_GAS }(cycle);
            uint256 least = _worth(cycle, predicted) * 99 / 100;
            vm.revertToState(snapshot);
            string memory head = string.concat("STUFF name=residual min=", vm.toString(least));
            for (uint256 gas; gas < gases.length; gas++) {
                snapshot = vm.snapshotState();
                _stuffedWorld(gases[gas], least, STUFFED_DEPTH, counts[count]);
                _row(_head(head, "", gases[gas], counts[count]));
                if (gases[gas] == LOW_GAS) _third(counts[count]);
                vm.revertToState(snapshot);
            }
            snapshot = vm.snapshotState();
            _stuffedWorld(HIGH_GAS, least, STUFFED_DEPTH, counts[count]);
            _look(string.concat("STUFF-PLAN name=residual rungs=", vm.toString(counts[count])));
            vm.revertToState(snapshot);
        }
    }

    /// A third hooked swap after a row's two, logged.
    function _third(uint256 rungs) internal {
        Outcome memory three = _measure();
        console2.log(
            string.concat(
                "STUFF-RESIDUAL hookGas=4.2M rungs=",
                vm.toString(rungs),
                " swap3=",
                vm.toString(three.profit),
                " aside3=",
                vm.toString(three.aside),
                " gas3=",
                vm.toString(three.gas)
            )
        );
    }

    function _left(uint64 until) internal view returns (uint256) {
        if (until <= vm.getBlockTimestamp()) return 0;
        return until - vm.getBlockTimestamp();
    }

    /// `_stuffedWorld` with `WIDE_RUNGS` rungs on a venue of `depth`, A bid at `WIDE_PRICE`.
    function _wideWorld(uint32 gas, uint256 least, uint128 depth) internal {
        _poolWith(gas);
        honestB = _venue(b, u, 1e18, DEEP, 3000);
        PoolKey memory deep = _bare(a, WIDE_PRICE, 3000);
        int24 top = TickMath.maxUsableTick(SPACING);
        _add(deep, -top, top, depth);
        _ladder(deep, WIDE_RUNGS, WEI_DUST, true);
        assertEq(_initialised(deep, WIDE_RUNGS + 1, true), WIDE_RUNGS + 1, "the rungs");
        _attachRoutes(pool, u, a, _routes(deep), 1e15, least);
        _listOne(b, honestB);
        _assertLeast(least);
    }
}
