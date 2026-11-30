// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { ArbitrageFuzzWorld } from "./ArbitrageFuzzWorld.sol";
import { ArbitrageFuzzLog } from "./ArbitrageFuzzLog.sol";
import { ArbitrageApi } from "../../src/arbitrage/ArbitrageApi.sol";
import { ArbitrageHook } from "../../src/ArbitrageHook.sol";
import { SearchManyPart } from "../../src/arbitrage/ArbitrageSearchMany.sol";
import { ArbitrageLogic } from "../../src/arbitrage/ArbitrageLogic.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { PoolSwapTest } from "v4-core/test/PoolSwapTest.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { StateLibrary } from "v4-core/libraries/StateLibrary.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { PoolIdLibrary } from "v4-core/types/PoolId.sol";
import { Currency } from "v4-core/types/Currency.sol";

/// @dev The differential gas fuzzer (docs/specs/hook-logic-properties.md, tool 2a). From one
/// world and one hooked swap it runs the swap at the transaction's gas limit, finds the lowest
/// gas at which the swap passes by binary search, and sweeps about twenty levels between the
/// two, each from a snapshot of the same state. Then it checks, for that swap:
///  - P1a: the first cycle of the search before the swap, at full gas, also runs at the lowest
///    gas, with the same venue and direction and a profit within 1%;
///  - P1b: the swapper's output at the lowest gas, valued in the market's profit token at the
///    swapped pool's price after the full-gas swap, is at most `K` times the minimum profit
///    more than at full gas;
///  - P1c, in `ArbitrageGasDifferentialArbTest`: an `arb` right after the lowest-gas swap finds
///    at most `K` times the minimum profit more than after the full-gas swap;
///  - P2: no gas above the lowest passing one fails.
/// The distribution of the P1b difference over every passing level is reported, not asserted.
///
/// P2 is not assumed when the lowest gas is found (docs/specs/hook-logic-tools-round2.md, T1):
/// the bisection finds a passing level, a walk down in steps of 10k looks for a lower passing
/// band under a failing one, and a dense sweep in 10k steps runs from the lowest to 600k above
/// it and around `gasForSwap`. Every level above the lowest pass must pass; a failure whose
/// swap costs more than `SWAP_GAS` on its own is tagged SWAPCOST and reported, not asserted.
abstract contract ArbitrageGasDifferential is ArbitrageFuzzWorld {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    uint256 internal constant FULL = 32_000_000;
    /// The covered units the hook requires before a swap: `FAILURES_COVERED + 1`.
    uint256 internal constant REQUIRED = 6;
    uint256 internal constant LEVELS = 20;
    uint256 internal constant K = 2;
    /// The dense sweep's step, and what the swap itself is allowed to cost before the hook's
    /// own reserve is too small for it (the hook's `SWAP_GAS`).
    string internal constant HARNESS_OUT = "the harness is out of gas";
    uint256 internal constant STEP = 10_000;
    uint256 internal constant SWAP_GAS = 800_000;
    /// Whether the world being run gets the dense sweep (see the loop in the test).
    bool internal dense;
    /// How far below the bisection's answer `_lowest` walks, in steps of `STEP`.
    uint256 internal lowestWindow = 600_000;
    /// The dense sweep's step. A world whose probes cost most of a test call's gas widens it.
    uint256 internal sweepStep = STEP;

    /// What one swap at one gas did.
    struct Outcome {
        bool ok;
        int256 gain;
        bool first;
        bytes32 venue;
        bool buying;
        uint256 profit;
        uint160 root;
        uint256 before;
        uint256 afterwards;
        uint256 failed;
        uint256 failedBefore;
        /// Covered units of the search before the swap: cycles, failed cycles and follows.
        uint256 units;
        /// `units` without a pending follow past the hook's required six: a search that has
        /// covered six units stops quietly, so a follow after them is not known to have run.
        uint256 covered;
        /// The same count for the search after the swap, which also ends on a pending follow.
        uint256 afterUnits;
        /// Bit `n` is set when the run's covered unit number `n` (counting from zero) was a
        /// follow seen in the events.
        uint256 followed;
        /// The run made a multi-book search (`searchMany`); looked for only when asked.
        bool many;
    }

    /// What one world found. A violation is described in `text`, with its replay.
    struct Report {
        bool valid;
        /// Why a world was skipped: 1 it could not be built, 2 nothing to swap, 3 the swap
        /// fails even at full gas.
        uint256 skipped;
        /// The swap was in a connecting pool or a pool of two chosen tokens.
        bool multi;
        /// The full-gas run made a multi-book search (`searchMany`).
        bool many;
        /// An outside market's world, which always counts in more than one token.
        bool outside;
        /// The shapes of T2 and T3 the generator drew.
        bool edge;
        bool costly;
        bool layered;
        bool ethHome;
        bool twoTokens;
        bool e1;
        bool e2;
        /// The full-gas search before the swap used all `MAX_ROUNDS` rounds, so the swapper's
        /// gain partly measures the parity of the cycle count (accepted class E7).
        bool e7;
        /// The full-gas search before the swap used more than the six required units and the
        /// lowest-gas one exactly six. It cannot happen now that every round is required; the
        /// tag stays to show it (class E8, docs/specs/hook-required-all-rounds.md).
        bool e8;
        /// Covered units before the swap at full gas and at the lowest passing gas.
        uint256 fullUnits;
        uint256 lowUnits;
        uint256 low;
        uint256 passes;
        uint256 p1a;
        uint256 p1b;
        uint256 p2;
        /// P2 failures whose swap costs more than `SWAP_GAS` alone (tag SWAPCOST): reported.
        uint256 p2Tagged;
        uint256 swapCost;
        uint256 bandFirst;
        uint256 bandLast;
        int256 worst;
        string tags;
        string text;
    }

    /// Every account a swap touches is made cold, the five modules and tokens included.
    function _coolAll(PoolKey memory pool) internal {
        ArbitrageHook entry = ArbitrageHook(payable(address(hook)));
        address[17] memory touched = [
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
            address(coin),
            address(dai),
            Currency.unwrap(pool.currency0),
            Currency.unwrap(pool.currency1)
        ];
        for (uint256 index; index < touched.length; index++) {
            vm.cool(touched[index]);
        }
    }

    function _call(Swap memory swap, uint256 gas) internal returns (bool ok) {
        // A call is given at most 63/64 of what is left, and a swap that got less than it was
        // asked for would look like a P2 failure. The world is dropped instead.
        require(gasleft() / 64 * 63 > gas + 1_000_000, HARNESS_OUT);
        PoolSwapTest.TestSettings memory settings;
        IPoolManager.SwapParams memory params = IPoolManager.SwapParams(
            swap.zeroForOne,
            -int256(swap.amount),
            swap.zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        );
        (ok,) = address(swapper).call{ gas: gas }(
            abi.encodeCall(swapper.swap, (swap.pool, params, settings, ""))
        );
    }

    /// The swap at `gas`, from the state as it stands, which the caller restores afterwards.
    /// It runs as a call of its own, so that the memory its logs take is given back.
    function _run(Swap memory swap, uint256 gas) internal returns (Outcome memory) {
        return this.runOnce(swap, gas, false);
    }

    function runOnce(Swap memory swap, uint256 gas, bool diff)
        external
        returns (Outcome memory out)
    {
        require(msg.sender == address(this), "self");
        if (diff) vm.startStateDiffRecording();
        address output =
            Currency.unwrap(swap.zeroForOne ? swap.pool.currency1 : swap.pool.currency0);
        uint256 before = _balance(output);
        _coolAll(swap.pool);
        vm.recordLogs();
        out.ok = _call(swap, gas);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (diff) out.many = _searchedMany(vm.stopAndReturnStateDiff());
        if (!out.ok) return out;
        out.gain = int256(_balance(output)) - int256(before);
        (out.root,,,) = manager.getSlot0(swap.pool.toId());
        _firstCycle(logs, out, _members(swap));
    }

    /// The venues each chosen token's book can hold (its groups' leaders), to tell the books of
    /// a multi-book search apart: `Arbitraged` carries no token. SZR's market has one book, and
    /// an empty list there stands for every venue.
    function _members(Swap memory swap) internal view returns (bytes32[][] memory members) {
        if (swap.market == 1) return new bytes32[][](1);
        address[] memory chosen = hook.tokensOf(swap.market);
        members = new bytes32[][](chosen.length);
        for (uint256 token; token < chosen.length; token++) {
            address[] memory partners = hook.groupsOf(swap.market, chosen[token]);
            bytes32[] memory all = new bytes32[](partners.length * 3);
            uint256 count;
            for (uint256 group; group < partners.length; group++) {
                bytes32[] memory list =
                    hook.leadersOf(swap.market, chosen[token], partners[group]);
                for (uint256 index; index < list.length; index++) {
                    all[count++] = list[index];
                }
            }
            assembly ("memory-safe") {
                mstore(all, count)
            }
            members[token] = all;
        }
    }

    function _isMember(bytes32[] memory list, bytes32 venue) internal pure returns (bool) {
        // No list (SZR's market) or a venue that is Core: any book may hold it.
        if (list.length == 0) return true;
        if (venue == bytes32(0)) return true;
        for (uint256 index; index < list.length; index++) {
            if (list[index] == venue) return true;
        }
        return false;
    }

    /// Where each book's search stands: its centre, and the venue of its last cycle.
    struct Track {
        bytes32[] centre;
        bytes32[] last;
    }

    /// Which book a cycle belongs to, and whether it follows an earlier cycle of that book: its
    /// centre is the venue the book last traded against. A book's first cycle sets its centre.
    function _attribute(
        Track memory track,
        bytes32[][] memory members,
        bytes32 centre,
        bytes32 venue
    ) internal pure returns (bool follows) {
        uint256 count = track.centre.length;
        uint256 pick = count;
        // A book already centred here, then one that last traded against this pool, then a
        // book not yet started: the first that holds the venue.
        for (uint256 index; index < count; index++) {
            if (!_isMember(members[index], venue)) continue;
            if (track.centre[index] == centre) {
                pick = index;
                break;
            }
        }
        if (pick == count) {
            for (uint256 index; index < count; index++) {
                if (!_isMember(members[index], venue)) continue;
                if (track.last[index] != centre) continue;
                pick = index;
                follows = true;
                break;
            }
        }
        if (pick == count) {
            for (uint256 index; index < count; index++) {
                if (!_isMember(members[index], venue)) continue;
                if (track.centre[index] != bytes32(0)) continue;
                pick = index;
                break;
            }
        }
        // Nothing fits (a book the world did not list): the first book, moved.
        if (pick == count) pick = 0;
        track.centre[pick] = centre;
        track.last[pick] = venue;
    }

    /// What the hook did around the swapper's own swap: its first cycle before it, and how
    /// many cycles ran before and after it, and how many failed. Covered units are counted as
    /// the hook counts them: cycles tried before the swap, failed ones too, and follows (a
    /// cycle whose centre is the last venue of that book's previous cycle). A follow that finds
    /// nothing leaves no event, so a cycle against a pool that is the last one of its phase
    /// counts one pending follow, as `_seen` of the liveness handler does.
    function _firstCycle(Vm.Log[] memory logs, Outcome memory out, bytes32[][] memory members)
        internal
        view
    {
        bytes32 swapper32 = bytes32(uint256(uint160(address(swapper))));
        bool filled;
        bool pending;
        Track memory track = Track(new bytes32[](members.length), new bytes32[](members.length));
        for (uint256 index; index < logs.length; index++) {
            Vm.Log memory entry = logs[index];
            if (entry.emitter == address(manager)) {
                if (entry.topics[0] == IPoolManager.Swap.selector) {
                    if (entry.topics[2] == swapper32) {
                        out.covered = out.units;
                        if (pending) {
                            out.followed |= 1 << out.units;
                            out.units++;
                            if (out.covered < REQUIRED) out.covered++;
                        }
                        pending = false;
                        filled = true;
                        track =
                            Track(new bytes32[](members.length), new bytes32[](members.length));
                    }
                }
            }
            if (entry.emitter != address(hook)) continue;
            if (entry.topics[0] == ArbitrageLogic.CycleFailed.selector) {
                out.failed++;
                if (filled) out.afterUnits++;
                else out.failedBefore++;
                if (!filled) out.units++;
            }
            if (entry.topics[0] != ArbitrageLogic.Arbitraged.selector) continue;
            bool follows = _attribute(track, members, entry.topics[1], entry.topics[2]);
            pending = entry.topics[2] != bytes32(0);
            if (filled) {
                out.afterwards++;
                out.afterUnits += follows ? 2 : 1;
                continue;
            }
            out.before++;
            if (follows) {
                out.followed |= 1 << out.units;
                out.units++;
            }
            out.units++;
            if (out.first) continue;
            out.first = true;
            out.venue = entry.topics[2];
            (out.buying, out.profit) = abi.decode(entry.data, (bool, uint256));
        }
        if (pending) {
            if (filled) out.afterUnits++;
        }
    }

    /// The output valued in the market's profit token, at the swapped pool's price after the
    /// full-gas swap (`root`).
    function _value(Swap memory swap, int256 amount, uint160 root)
        internal
        view
        returns (int256)
    {
        address output =
            Currency.unwrap(swap.zeroForOne ? swap.pool.currency1 : swap.pool.currency0);
        if (output == swap.home) return amount;
        bool holds = Currency.unwrap(swap.pool.currency0) == swap.home;
        if (Currency.unwrap(swap.pool.currency1) == swap.home) holds = true;
        // A pool without the profit token is valued at parity, as the worlds start near it.
        if (!holds) return amount;
        uint256 square = FixedPointMathLib.fullMulDiv(root, root, 1 << 64);
        uint256 size = amount < 0 ? uint256(-amount) : uint256(amount);
        bool homeFirst = Currency.unwrap(swap.pool.currency0) == swap.home;
        uint256 valued = homeFirst
            ? FixedPointMathLib.fullMulDiv(size, 1 << 128, square)
            : FixedPointMathLib.fullMulDiv(size, square, 1 << 128);
        return amount < 0 ? -int256(valued) : int256(valued);
    }

    // ----- the search for the lowest gas, and the sweep -----

    function _passes(Swap memory swap, uint256 gas) internal returns (bool ok) {
        uint256 snapshot = vm.snapshotState();
        ok = _run(swap, gas).ok;
        vm.revertToState(snapshot);
    }

    /// A level the bisection found passing, then a walk down in steps of 10k over a fixed
    /// window of 600k: the lowest pass is the lowest passing level seen. The bisection assumes
    /// P2; the walk finds a lower passing band under a failing one, however wide the failing
    /// stretch between them.
    function _lowest(Swap memory swap) internal returns (uint256 gas) {
        uint256 lo = 150_000;
        uint256 hi = FULL;
        while (hi - lo > hi / 64) {
            uint256 mid = (lo + hi) / 2;
            if (_passes(swap, mid)) hi = mid;
            else lo = mid;
        }
        gas = hi;
        for (uint256 down = STEP; down <= lowestWindow; down += STEP) {
            if (hi < 150_000 + down) break;
            if (_passes(swap, hi - down)) gas = hi - down;
        }
    }

    function _level(uint256 low, uint256 index) internal pure returns (uint256) {
        uint256 span = uint256(FixedPointMathLib.lnWad(int256(FULL * 1e18 / low)));
        uint256 step = uint256(FixedPointMathLib.expWad(int256(span * index / (LEVELS + 1))));
        return low * step / 1e18;
    }

    /// One world, one swap: everything above. Leaves the state as it was found.
    function _differential(
        Swap memory swap,
        uint256 seed,
        bool adv,
        bool real,
        string memory mode
    ) internal returns (Report memory report) {
        report.tags = tags;
        report.e1 = tagE1;
        report.e2 = tagE2;
        report.edge = tagEdge;
        report.costly = tagCostly;
        report.layered = tagLayered;
        report.ethHome = tagEthHome;
        report.twoTokens = tagTwoTokens;
        report.multi = swap.kind != 0;
        report.outside = swap.market != 1;
        uint256 world = vm.snapshotState();
        Outcome memory full = this.runOnce(swap, FULL, true);
        report.many = full.many;
        vm.revertToState(world);
        report.e7 = full.units >= hook.MAX_ROUNDS();
        if (!full.ok) {
            report.skipped = 3;
            return report;
        }
        report.valid = true;
        uint256 minimum = hook.minimumProfit(swap.market, swap.home);
        report.low = _lowest(swap);
        Outcome memory low = _run(swap, report.low);
        vm.revertToState(world);
        // The lowest-gas run stopped at the required count while full gas ran on. A pending
        // follow past it is counted in `units` but not in `covered`, so equal units are no E8.
        report.e8 = full.units > REQUIRED && low.covered == REQUIRED;
        if (low.units >= full.units) report.e8 = false;
        report.fullUnits = full.units;
        report.lowUnits = low.units;
        report.passes = 1;
        _p1a(full, low, report);
        _p1b(swap, full, low, minimum, report);
        _sweep(swap, full, world, report);
        _tagSwapCost(swap, minimum, world, report);
        if (report.p1a + report.p1b + report.p2 + report.p2Tagged == 0) return report;
        report.text = string.concat(report.text, _replayText(seed, adv, real, mode));
    }

    /// One level above the lowest pass: it must pass, and its gain is tallied.
    function _check(
        Swap memory swap,
        uint256 gas,
        Outcome memory full,
        uint256 world,
        Report memory report
    ) internal {
        if (gas <= report.low) return;
        if (gas > FULL) return;
        Outcome memory step = _run(swap, gas);
        vm.revertToState(world);
        if (!step.ok) {
            if (report.p2 == 0) report.bandFirst = gas;
            if (gas < report.bandFirst) report.bandFirst = gas;
            if (gas > report.bandLast) report.bandLast = gas;
            report.p2++;
            return;
        }
        report.passes++;
        int256 gain = _value(swap, step.gain - full.gain, full.root);
        if (gain > report.worst) report.worst = gain;
    }

    /// Gas from the lowest up to full: the log-spaced levels, and, in a dense world, every 10k
    /// from the lowest to 600k above it and from 300k under `gasForSwap` to 600k over it.
    function _sweep(Swap memory swap, Outcome memory full, uint256 world, Report memory report)
        internal
    {
        for (uint256 index = 1; index <= LEVELS; index++) {
            _check(swap, _level(report.low, index), full, world, report);
        }
        if (!dense) return;
        uint256 top = report.low + 600_000;
        for (uint256 gas = report.low + sweepStep; gas <= top; gas += sweepStep) {
            _check(swap, gas, full, world, report);
        }
        uint256 reserve = hook.gasForSwap(swap.market);
        uint256 from = reserve > 300_000 ? reserve - 300_000 : 0;
        // What the first range covered is not run twice.
        if (from <= top) from = top + sweepStep;
        for (uint256 gas = from; gas <= reserve + 600_000; gas += sweepStep) {
            _check(swap, gas, full, world, report);
        }
    }

    /// What the swap costs alone, with the market switched off, measured for a costly world
    /// and for any with a P2 failure. A failure in a swap that costs more than the hook's
    /// `SWAP_GAS` reserve is tagged SWAPCOST, not asserted.
    function _tagSwapCost(
        Swap memory swap,
        uint256 minimum,
        uint256 world,
        Report memory report
    ) internal {
        if (report.p2 == 0) {
            if (!report.costly) return;
        }
        uint64 edge = hook.market(swap.market).minimumEdge;
        if (swap.market != 1) vm.prank(team);
        hook.setLimits(swap.market, swap.home, 0, uint128(minimum), edge);
        _coolAll(swap.pool);
        uint256 start = gasleft();
        _call(swap, FULL);
        report.swapCost = start - gasleft();
        vm.revertToState(world);
        if (report.p2 == 0) return;
        report.text = string.concat(
            report.text,
            ArbitrageFuzzLog.band(report.bandFirst, report.bandLast, report.p2, report.swapCost)
        );
        if (report.swapCost <= SWAP_GAS) return;
        report.p2Tagged = report.p2;
        report.p2 = 0;
        report.text = string.concat(report.text, "SWAPCOST. ");
    }

    function _searchedMany(Vm.AccountAccess[] memory accesses) internal view returns (bool) {
        bytes4 many = SearchManyPart.searchMany.selector;
        for (uint256 index; index < accesses.length; index++) {
            if (accesses[index].account != address(hook)) continue;
            if (accesses[index].data.length < 4) continue;
            if (bytes4(accesses[index].data) == many) return true;
        }
        return false;
    }

    function _p1a(Outcome memory full, Outcome memory low, Report memory report) internal view {
        if (!full.first) return;
        bool same = low.first;
        if (same) same = low.venue == full.venue;
        if (same) same = low.buying == full.buying;
        if (same) same = _within(low.profit, full.profit);
        if (same) return;
        report.p1a++;
        report.text = string.concat(report.text, ArbitrageFuzzLog.p1a(report.low));
    }

    function _p1b(
        Swap memory swap,
        Outcome memory full,
        Outcome memory low,
        uint256 minimum,
        Report memory report
    ) internal view {
        int256 gain = _value(swap, low.gain - full.gain, full.root);
        if (gain > report.worst) report.worst = gain;
        if (gain <= int256(K * minimum)) return;
        report.p1b++;
        report.text = string.concat(
            report.text,
            ArbitrageFuzzLog.p1b(
                gain,
                minimum,
                report.low,
                [full.before, low.before, full.afterwards, low.afterwards]
            )
        );
    }

    function _within(uint256 one, uint256 other) internal pure returns (bool) {
        uint256 gap = one > other ? one - other : other - one;
        return gap * 100 <= other;
    }

    function _replayText(uint256 seed, bool adv, bool real, string memory mode)
        internal
        pure
        returns (string memory)
    {
        return ArbitrageFuzzLog.replay(seed, adv, real, mode);
    }
}
