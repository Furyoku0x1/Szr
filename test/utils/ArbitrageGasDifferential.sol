// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { ArbitrageFuzzWorld } from "./ArbitrageFuzzWorld.sol";
import { TestAsset } from "./TestAsset.sol";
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
///  - P2: no gas above the lowest passing one fails.
/// The distribution of the P1b difference over every passing level is reported, not asserted.
abstract contract ArbitrageGasDifferential is ArbitrageFuzzWorld {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    uint256 internal constant FULL = 32_000_000;
    uint256 internal constant LEVELS = 20;
    uint256 internal constant K = 2;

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
        bool e1;
        bool e2;
        /// The full-gas search before the swap used all `MAX_ROUNDS` rounds, so the swapper's
        /// gain partly measures the parity of the cycle count (accepted class E7).
        bool e7;
        /// The full-gas search before the swap used more than three covered units and the
        /// lowest-gas one exactly three (accepted class E8).
        bool e8;
        uint256 low;
        uint256 passes;
        uint256 p1a;
        uint256 p1b;
        uint256 p2;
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
        uint256 before = TestAsset(output).balanceOf(address(this));
        _coolAll(swap.pool);
        vm.recordLogs();
        out.ok = _call(swap, gas);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (diff) out.many = _searchedMany(vm.stopAndReturnStateDiff());
        if (!out.ok) return out;
        out.gain = int256(TestAsset(output).balanceOf(address(this))) - int256(before);
        (out.root,,,) = manager.getSlot0(swap.pool.toId());
        _firstCycle(logs, out);
    }

    /// What the hook did around the swapper's own swap: its first cycle before it, and how
    /// many cycles ran before and after it, and how many failed.
    function _firstCycle(Vm.Log[] memory logs, Outcome memory out) internal view {
        bytes32 swapper32 = bytes32(uint256(uint160(address(swapper))));
        bool filled;
        // A follow emits nothing: a new centre in the events is one. A follow that ends the
        // search, with no cycle after it, is not counted: the search may have stopped for gas.
        bytes32 centre;
        for (uint256 index; index < logs.length; index++) {
            Vm.Log memory entry = logs[index];
            if (entry.emitter == address(manager)) {
                if (entry.topics[0] == IPoolManager.Swap.selector) {
                    if (entry.topics[2] == swapper32) {
                        filled = true;
                    }
                }
            }
            if (entry.emitter != address(hook)) continue;
            if (entry.topics[0] == ArbitrageLogic.CycleFailed.selector) {
                out.failed++;
                if (!filled) {
                    out.failedBefore++;
                    out.units++;
                }
            }
            if (entry.topics[0] != ArbitrageLogic.Arbitraged.selector) continue;
            if (filled) {
                out.afterwards++;
                continue;
            }
            out.before++;
            out.units++;
            if (entry.topics[1] != centre) {
                if (centre != bytes32(0)) out.units++;
                centre = entry.topics[1];
            }
            if (out.first) continue;
            out.first = true;
            out.venue = entry.topics[2];
            (out.buying, out.profit) = abi.decode(entry.data, (bool, uint256));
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

    /// The least gas, to within a sixty-fourth, at which the swap passes.
    function _lowest(Swap memory swap) internal returns (uint256) {
        uint256 lo = 150_000;
        uint256 hi = FULL;
        while (hi - lo > hi / 64) {
            uint256 mid = (lo + hi) / 2;
            if (_passes(swap, mid)) hi = mid;
            else lo = mid;
        }
        return hi;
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
        report.multi = swap.kind != 0;
        uint256 world = vm.snapshotState();
        Outcome memory full = this.runOnce(swap, FULL, true);
        report.many = full.many;
        vm.revertToState(world);
        report.e7 = full.before + full.failedBefore >= hook.MAX_ROUNDS();
        if (!full.ok) {
            report.skipped = 3;
            return report;
        }
        report.valid = true;
        uint256 minimum = hook.minimumProfit(swap.market, swap.home);
        report.low = _lowest(swap);
        Outcome memory low = _run(swap, report.low);
        vm.revertToState(world);
        report.e8 = full.units > 3 && low.units == 3;
        report.passes = 1;
        _p1a(full, low, report);
        _p1b(swap, full, low, minimum, report);
        _sweep(swap, full, world, report);
        if (report.p1a + report.p1b + report.p2 == 0) return report;
        report.text = string.concat(report.text, _replayText(seed, adv, real, mode));
    }

    /// Gas from the lowest up to full: each must pass, and each one's gain is tallied.
    function _sweep(Swap memory swap, Outcome memory full, uint256 world, Report memory report)
        internal
    {
        for (uint256 index = 1; index <= LEVELS; index++) {
            uint256 gas = _level(report.low, index);
            Outcome memory step = _run(swap, gas);
            vm.revertToState(world);
            if (!step.ok) {
                report.p2++;
                report.text =
                    string.concat(report.text, "P2: fails at ", vm.toString(gas), ". ");
                continue;
            }
            report.passes++;
            int256 gain = _value(swap, step.gain - full.gain, full.root);
            if (gain > report.worst) report.worst = gain;
        }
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
        report.text = string.concat(
            report.text,
            "P1a: the first cycle differs at the lowest gas ",
            vm.toString(report.low),
            ". "
        );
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
            "P1b: the swapper keeps ",
            vm.toString(gain),
            " against a minimum of ",
            vm.toString(minimum),
            " at gas ",
            vm.toString(report.low),
            "; cycles before the swap: ",
            vm.toString(full.before),
            " at full gas, ",
            vm.toString(low.before),
            " at the lowest; after it: ",
            vm.toString(full.afterwards),
            " and ",
            vm.toString(low.afterwards),
            ". "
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
        return string.concat(
            "\nREPLAY (paste into ",
            mode,
            "):\n    function testReplay",
            vm.toString(seed),
            "() public { _replay(",
            vm.toString(seed),
            ", ",
            adv ? "true" : "false",
            ", ",
            real ? "true" : "false",
            "); }\n"
        );
    }
}
