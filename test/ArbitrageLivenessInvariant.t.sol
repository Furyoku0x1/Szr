// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { console2 } from "forge-std/console2.sol";
import { MarketsWorld } from "./ArbitrageMarkets.t.sol";
import { ConservationHandler } from "./ArbitrageConservationInvariant.t.sol";
import { TestAsset } from "./utils/TestAsset.sol";
import { ArbitrageCooling } from "./utils/ArbitrageCooling.sol";
import { ArbitrageApi } from "../src/arbitrage/ArbitrageApi.sol";
import { ArbitrageLogic } from "../src/arbitrage/ArbitrageLogic.sol";
import { SzrCore } from "../src/SzrCore.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { PoolSwapTest } from "v4-core/test/PoolSwapTest.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "v4-core/types/PoolId.sol";
import { StateLibrary } from "v4-core/libraries/StateLibrary.sol";
import { Currency } from "v4-core/types/Currency.sol";

/// @dev The handler of the liveness suite (docs/specs/hook-logic-properties.md, P3 to P5).
/// It is the conservation handler (so P4's accounting is the same code) plus swaps at the
/// full 32M gas in a well-funded world, each followed in the same call by `arb` on the
/// swapped pool.
contract LivenessHandler is ConservationHandler, ArbitrageCooling {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    struct Hooked {
        PoolKey pool;
        uint256 market;
    }

    uint256 internal constant FULL_GAS = 32_000_000;
    uint256 internal constant ROUNDS = 6;
    uint256 internal constant TOKENS = 3;

    Hooked[] internal hooked;

    // P3 ghosts.
    uint256 public fullSwaps;
    uint256 public fullReverts;
    uint256 public arbReverts;
    uint256 public p3Checks;
    uint256 public p3Over;
    /// E11 (docs/specs/hook-logic-properties.md): in SZR's market, a residual over the bound
    /// after a swap whose own search retired a profit through Core, which moved NAV, so that the
    /// `arb` right after opened against Core. Counted and not asserted.
    uint256 public p3E11;
    /// Of the swaps judged, those in SZR's market whose search retired after its fill and moved
    /// NAV, the share that makes E11 possible.
    uint256 public p3Retired;
    /// E7, the round-cap residual: violations after a swap whose search used all its rounds,
    /// measured and not asserted. How many swaps were E7, of all the swaps judged, and the
    /// largest residual in thousandths of the minimum.
    uint256 public p3E7;
    uint256 public p3E7Swaps;
    uint256 public p3Swaps;
    uint256 public p3E7Worst;
    mapping(address asset => uint256 amount) internal swapProfit;
    /// The largest profit left, in thousandths of the minimum, and what it was in.
    uint256 public p3Worst;
    address public p3WorstToken;
    uint256 public p3WorstPool;
    /// BENCH (review M-1, fixed by `docs/specs/hook-bench-price.md`): a residual over the bound
    /// that only a warp past `BENCH_TIME` shows. Counted, with the worst in thousandths of the
    /// minimum and the last one's pool, profit and minimum. The market-wide `sweep` also
    /// reaches gaps that no swap made, so those are only reported.
    uint256 public p3Bench;
    /// Of those, the ones the `arb` on the swapped pool alone found, when the `arb` right
    /// after the swap had rounds to spare: asserted to be none.
    uint256 public p3BenchArb;
    /// How many of those were left out because the `arb` right after the swap used all its
    /// rounds (E7), so that the skip is visible in the report.
    uint256 public p3BenchArbSkipped;
    /// E12 (docs/specs/hook-bench-price.md, Phase 4): of the residuals the `arb` after the lapse
    /// found, those on a pair whose bench was in force at the P3 `arb` and was sticky or still
    /// matched the pool's price. Counted and reported, not asserted.
    uint256 public p3BenchE12;
    /// Per token, whether such a bench was in force on the swapped pool at the P3 `arb`.
    bool[TOKENS] internal benchE12;
    uint256 public p3BenchWorst;
    uint256[3] public p3BenchLast;
    /// Range edges the handler put in: a deep one-sided stretch of liquidity ending at a hooked
    /// pool's price.
    uint256 public edges;
    /// The last violation with rounds to spare: pool, profit, minimum, the arb's cycles and
    /// the token's slot (after the swap's own were read, the two lists below are the arb's).
    uint256[6] public p3Spare;
    /// What an `arb` on the swapped pool, and the same `arb` after a warp past `BENCH_TIME`,
    /// could already collect before the swap, per token: a gap the swap neither made nor
    /// priced (an earlier `donate` opening the main pool against Core, say). P3 and the bench
    /// check judge only what the swap's `arb` earns beyond it.
    uint256[TOKENS] internal baseArb;
    uint256[TOKENS] internal baseWarp;
    /// Swaps left unjudged because a pool in the swapped pool's book held a full range under
    /// a tenth of the swapped pool's in-range liquidity (not well-funded), the tokens that
    /// had a baseline, and the largest baseline in thousandths of the minimum.
    uint256 public p3NotFunded;
    /// Off only in the replay that shows the baseline at work in a world the gate would skip.
    bool public gated = true;
    uint256 public p3Baselines;
    uint256 public p3BaselineWorst;

    // The call distribution, read from events (see `_seen`).
    uint256 public follows;
    uint256 public multiBook;
    uint256 public searches;
    uint256 public roundsHits;

    // What the last call logged.
    uint256 internal lastCycles;
    /// The cycles of a swap's search before its fill and after it, apart.
    uint256 internal lastBefore;
    uint256 internal lastAfter;
    /// What the last call retired through Core after the swapper's fill, and the venue of its
    /// first cycle (zero is Core).
    uint256 internal lastRetiredAfter;
    bytes32 internal lastFirstVenue;
    bool internal lastFirstSeen;
    /// Whether the last swap moved NAV.
    bool internal swapMovedNav;
    mapping(address asset => uint256 amount) internal lastProfit;

    constructor(ArbitrageApi arbitrage, PoolSwapTest swaps_, uint256 outsideId)
        ConservationHandler(arbitrage, swaps_, outsideId)
    { }

    /// Every account a swap or an arb touches goes cold again before it.
    function _coolWorld() internal {
        address[] memory accounts = new address[](5 + assets.length);
        accounts[0] = address(hook);
        accounts[1] = address(manager);
        accounts[2] = address(core);
        accounts[3] = address(swapper);
        accounts[4] = core.liquidity();
        for (uint256 index; index < assets.length; index++) {
            accounts[5 + index] = assets[index];
        }
        _coolAll(accounts);
    }

    // The transient storage canary: see `testTransientStorageIsOnlyClearedBetweenCalls`.
    function plant() external {
        assembly ("memory-safe") {
            tstore(0x7a, 42)
        }
    }

    function peek() external view returns (uint256 seen) {
        assembly ("memory-safe") {
            seen := tload(0x7a)
        }
    }

    function plantAndRevert() external returns (uint256 seen) {
        assembly ("memory-safe") {
            tstore(0x7a, 42)
        }
        uint256 snapshot = vm.snapshotState();
        vm.revertToState(snapshot);
        assembly ("memory-safe") {
            seen := tload(0x7a)
        }
    }

    function addHooked(PoolKey calldata pool, uint256 market) external {
        hooked.push(Hooked(pool, market));
    }

    function hookedCount() external view returns (uint256) {
        return hooked.length;
    }

    // ---- what a call logged ----

    function _tokens() internal view returns (address[TOKENS] memory list) {
        list = [address(szr), address(weth), assets[2]];
    }

    /// The profit by token, in the market's own terms: SZR retired at Core, or paid out.
    /// "Follows" are searches that centred on more than one pool, so the hook looked again
    /// from a venue it had traded against. "Multi-book" searches earned in two tokens.
    function _seen(Vm.Log[] memory logs) internal override {
        _clearProfit();
        lastCycles = 0;
        lastBefore = 0;
        lastAfter = 0;
        bool filled;
        bytes32 phaseCentre;
        bytes32 first;
        bool moved;
        // A cycle against a venue can lead to a follow that then finds nothing to trade and
        // emits nothing: counted when the phase ends, unless a new centre counted it first.
        bool pending;
        for (uint256 index; index < logs.length; index++) {
            Vm.Log memory entry = logs[index];
            if (entry.emitter == address(manager)) {
                if (entry.topics[0] != IPoolManager.Swap.selector) continue;
                if (entry.topics[2] == bytes32(uint256(uint160(address(swapper))))) {
                    if (pending) _round(false);
                    pending = false;
                    filled = true;
                    phaseCentre = bytes32(0);
                }
                continue;
            }
            if (entry.emitter == address(core)) {
                _retired(entry, filled);
                continue;
            }
            if (entry.emitter != address(hook)) continue;
            if (entry.topics[0] == ArbitrageLogic.ProfitPaid.selector) {
                (uint256 amount,) = abi.decode(entry.data, (uint256, uint256));
                lastProfit[address(uint160(uint256(entry.topics[2])))] += amount;
            }
            if (entry.topics[0] == ArbitrageLogic.CycleFailed.selector) {
                // A failed try is a round too.
                if (filled) lastAfter++;
                else lastBefore++;
                continue;
            }
            if (entry.topics[0] != ArbitrageLogic.Arbitraged.selector) continue;
            lastCycles++;
            if (!lastFirstSeen) lastFirstVenue = entry.topics[2];
            lastFirstSeen = true;
            if (filled) lastAfter++;
            else lastBefore++;
            if (first == bytes32(0)) first = entry.topics[1];
            if (entry.topics[1] != first) moved = true;
            // A follow emits nothing and is a round. A new centre in the event stream is the
            // stand-in: it can over-count when an exchanged plan names the venue as the
            // pool, and under-count a follow that then finds nothing to trade.
            if (entry.topics[1] != phaseCentre) {
                if (phaseCentre != bytes32(0)) {
                    if (filled) lastAfter++;
                    else lastBefore++;
                }
                phaseCentre = entry.topics[1];
                pending = false;
            }
            if (entry.topics[2] != bytes32(0)) pending = true;
        }
        if (pending) _round(filled);
        if (lastCycles == 0) return;
        searches++;
        if (moved) follows++;
        if (lastBefore >= ROUNDS) roundsHits++;
        if (lastAfter >= ROUNDS) roundsHits++;
        if (_earners() > 1) multiBook++;
    }

    /// How many tokens the last call earned in.
    function _earners() internal view returns (uint256 earning) {
        address[TOKENS] memory list = _tokens();
        for (uint256 index; index < TOKENS; index++) {
            if (lastProfit[list[index]] != 0) earning++;
        }
    }

    /// What Core retired for the hook: it is the market's profit, and after the fill it is the
    /// swap's own search retiring (E11).
    function _retired(Vm.Log memory entry, bool filled) internal {
        if (entry.topics[0] != SzrCore.SzrDonated.selector) return;
        if (entry.topics[1] != bytes32(uint256(uint160(address(hook))))) return;
        uint256 amount = abi.decode(entry.data, (uint256));
        lastProfit[address(szr)] += amount;
        if (filled) lastRetiredAfter += amount;
    }

    function _clearProfit() internal {
        lastRetiredAfter = 0;
        lastFirstSeen = false;
        address[TOKENS] memory list = _tokens();
        for (uint256 index; index < TOKENS; index++) {
            lastProfit[list[index]] = 0;
        }
    }

    /// One round, in the phase before the swap's fill or after it.
    function _round(bool filled) internal {
        if (filled) lastAfter++;
        else lastBefore++;
    }

    // ---- P3: a full-gas swap leaves no material gap ----

    function swapFull(uint256 poolSeed, bool zeroForOne, uint256 amountSeed) external {
        uint256 which = poolSeed % hooked.length;
        Hooked memory chosen = hooked[which];
        bool funded = _wellFunded(chosen.market, PoolId.unwrap(chosen.pool.toId()));
        if (funded) _baseline(chosen.market, PoolId.unwrap(chosen.pool.toId()));
        if (_hookedSwap(which, zeroForOne, amountSeed) == type(uint256).max) return;
        address[TOKENS] memory seen = _tokens();
        for (uint256 index; index < TOKENS; index++) {
            swapProfit[seen[index]] = lastProfit[seen[index]];
        }
        // The edge can grow the swapped pool's in-range liquidity past what the book holds.
        if (funded) funded = _wellFunded(chosen.market, PoolId.unwrap(chosen.pool.toId()));
        if (!funded) {
            p3NotFunded++;
            return;
        }
        // E7: a search of the swap spent all its rounds (cycles, failed tries and follows).
        bool roundsUsed = lastBefore >= ROUNDS;
        if (lastAfter >= ROUNDS) roundsUsed = true;
        p3Swaps++;
        if (roundsUsed) p3E7Swaps++;
        bool retired = lastRetiredAfter != 0;
        if (retired) retired = swapMovedNav;
        if (retired) retired = chosen.market == 1;
        if (retired) p3Retired++;
        _coolWorld();
        Watch memory watch = _begin();
        try hook.arb(PoolId.unwrap(chosen.pool.toId())) { }
        catch {
            arbReverts++;
        }
        _end(watch);
        // E11: the swap retired and moved NAV, and the `arb` opened against Core.
        bool e11 = retired;
        if (e11) e11 = lastFirstSeen;
        if (e11) e11 = lastFirstVenue == bytes32(0);
        // The `arb` itself used all its rounds (E7): what it leaves is the round cap's, not a
        // bench's, and a second `arb` after the warp would only take the rest.
        bool arbRounds = lastBefore >= ROUNDS;
        _judge(chosen.market, which, roundsUsed, e11);
        _readBenches(chosen.market, PoolId.unwrap(chosen.pool.toId()));
        (uint256[TOKENS] memory byArb, uint256[TOKENS] memory bySweep) =
            _afterWarp(chosen.market, PoolId.unwrap(chosen.pool.toId()));
        _judgeBench(chosen.market, which, byArb, bySweep, arbRounds);
    }

    /// The well-funded rule of the spec: every pool in the swapped pool's book (the leaders of
    /// every group of the market, in each token profit is counted in) holds a full-range
    /// position of at least a tenth of the swapped pool's in-range liquidity. The liquidity
    /// at the lowest usable tick is the full range's, as only full ranges start there.
    function setGated(bool on) external {
        gated = on;
    }

    function _wellFunded(uint256 market, bytes32 poolId) internal view returns (bool) {
        if (!gated) return true;
        uint256 need = manager.getLiquidity(PoolId.wrap(poolId)) / 10;
        int24 low = TickMath.minUsableTick(60);
        address[TOKENS] memory list = _tokens();
        for (uint256 index; index < TOKENS; index++) {
            address[] memory partners = hook.groupsOf(market, list[index]);
            for (uint256 group; group < partners.length; group++) {
                bytes32[] memory ids = hook.leadersOf(market, list[index], partners[group]);
                for (uint256 leader; leader < ids.length; leader++) {
                    (uint128 gross,) = manager.getTickLiquidity(PoolId.wrap(ids[leader]), low);
                    if (gross < need) return false;
                }
            }
        }
        return true;
    }

    /// What the `arb` on the swapped pool can collect before the swap, now and after the lapse:
    /// a gap that was open before the swap and that the swap's own search is not asked to close.
    /// It runs in snapshots, which also undo the ghosts it writes, so the run's own sequence is
    /// unchanged: the answers are carried out in memory and stored after the revert.
    function _baseline(uint256 market, bytes32 poolId) internal {
        uint256 stamp = block.timestamp;
        uint256 snapshot = vm.snapshotState();
        uint256[TOKENS] memory now_ = _collectable(poolId);
        vm.revertToState(snapshot);
        snapshot = vm.snapshotState();
        vm.warp(stamp + hook.BENCH_TIME() + 1);
        uint256[TOKENS] memory later = _collectable(poolId);
        vm.revertToState(snapshot);
        vm.warp(stamp);
        baseArb = now_;
        baseWarp = later;
        address[TOKENS] memory list = _tokens();
        for (uint256 index; index < TOKENS; index++) {
            uint256 minimum = hook.minimumProfit(market, list[index]);
            if (minimum == 0) continue;
            if (now_[index] == 0) continue;
            p3Baselines++;
            uint256 per = now_[index] * 1000 / minimum;
            if (per > p3BaselineWorst) p3BaselineWorst = per;
        }
    }

    function _collectable(bytes32 poolId) internal returns (uint256[TOKENS] memory total) {
        address[TOKENS] memory list = _tokens();
        _coolWorld();
        Watch memory watch = _begin();
        try hook.arb(poolId) { } catch { }
        _end(watch);
        for (uint256 index; index < TOKENS; index++) {
            total[index] = lastProfit[list[index]];
        }
    }

    function _excess(uint256 total, uint256 base) internal pure returns (uint256) {
        return total > base ? total - base : 0;
    }

    /// Whether, as they stand now (before the warp), a bench on any pair of the swapped pool in
    /// each token is in force and is sticky or marks the pool's current price: the E12 forms.
    /// The layout is the hook's: `benched` is slot 15, `{uint40 until; uint24 mark; uint192
    /// gap}`, with the sticky flag at bit 190 of the gap.
    function _readBenches(uint256 market, bytes32 poolId) internal {
        (uint160 price,,,) = manager.getSlot0(PoolId.wrap(poolId));
        address[TOKENS] memory list = _tokens();
        for (uint256 index; index < TOKENS; index++) {
            bool found;
            for (uint256 venue; venue <= pools.length; venue++) {
                bytes32 venueId =
                    venue == 0 ? bytes32(0) : PoolId.unwrap(pools[venue - 1].toId());
                for (uint256 side; side < 2; side++) {
                    bytes32 key = keccak256(
                        abi.encode(market, list[index], poolId, venueId, side == 0)
                    );
                    uint256 word = uint256(
                        vm.load(address(hook), keccak256(abi.encode(key, uint256(15))))
                    );
                    if (uint40(word) <= block.timestamp) continue;
                    if ((word >> 64) & (1 << 190) != 0) found = true;
                    if (uint24(word >> 40) == uint24(price)) found = true;
                }
            }
            benchE12[index] = found;
        }
    }

    /// What an `arb` on the swapped pool and a `sweep` of its market earn once `BENCH_TIME` has
    /// passed, so a bench that hid a gap no longer does. It runs in a snapshot, which also
    /// undoes the ghosts it writes, so the run's own sequence is unchanged: the answer is
    /// carried out in memory.
    function _afterWarp(uint256 market, bytes32 poolId)
        internal
        returns (uint256[TOKENS] memory got, uint256[TOKENS] memory swept)
    {
        uint256 stamp = block.timestamp;
        uint256 snapshot = vm.snapshotState();
        vm.warp(stamp + hook.BENCH_TIME() + 1);
        address[TOKENS] memory list = _tokens();
        _coolWorld();
        Watch memory watch = _begin();
        try hook.arb(poolId) { } catch { }
        _end(watch);
        for (uint256 index; index < TOKENS; index++) {
            got[index] = lastProfit[list[index]];
        }
        _coolWorld();
        watch = _begin();
        for (uint256 index; index < TOKENS; index++) {
            try hook.sweep(market, list[index]) { } catch { }
        }
        _end(watch);
        for (uint256 index; index < TOKENS; index++) {
            swept[index] = lastProfit[list[index]];
        }
        vm.revertToState(snapshot);
        vm.warp(stamp);
    }

    /// The same bound as P3. A token over it after the warp that was not before it is BENCH.
    function _judgeBench(
        uint256 market,
        uint256 which,
        uint256[TOKENS] memory byArb,
        uint256[TOKENS] memory bySweep,
        bool arbRounds
    ) internal {
        address[TOKENS] memory list = _tokens();
        for (uint256 index; index < TOKENS; index++) {
            uint256 minimum = hook.minimumProfit(market, list[index]);
            if (minimum == 0) continue;
            uint256 limit = 2 * minimum;
            if (swapProfit[list[index]] / 500 > limit) limit = swapProfit[list[index]] / 500;
            if (_excess(lastProfit[list[index]], baseArb[index]) > limit) continue;
            // The arb names the swapped pool; the sweep also reaches gaps nobody's swap made.
            byArb[index] = _excess(byArb[index], baseWarp[index]);
            if (byArb[index] > limit) {
                if (arbRounds) p3BenchArbSkipped++;
                else if (benchE12[index]) p3BenchE12++;
                else p3BenchArb++;
            }
            uint256 later = byArb[index] + bySweep[index];
            if (later <= limit) continue;
            p3Bench++;
            uint256 per = later * 1000 / minimum;
            if (per > p3BenchWorst) p3BenchWorst = per;
            p3BenchLast = [which, later, minimum];
        }
    }

    /// The range-edge shape of `docs/specs/hook-logic-tools-round2.md` (T2): in about a
    /// quarter of its calls, deep liquidity one-sided to a hooked pool's price, which a
    /// bench written by the search before a swap can hide a backrun on (review M-1).
    function edge(uint256 poolSeed, uint256 seed) external {
        if (seed % 4 != 0) return;
        PoolKey memory pool = hooked[poolSeed % hooked.length].pool;
        (, int24 tick,,) = manager.getSlot0(pool.toId());
        int24 base = tick / 60 * 60;
        if (tick < 0) {
            if (tick % 60 != 0) base -= 60;
        }
        bool above = (seed >> 8) % 2 == 1;
        uint256 units = [uint256(5e24), 1e25, 2e25][(seed >> 16) % 3];
        int24 lower = above ? base : base - 6_000;
        int24 upper = above ? base + 6_060 : base + 60;
        try provider.modifyLiquidity(
            pool, IPoolManager.ModifyLiquidityParams(lower, upper, int256(units), 0), ""
        ) {
            edges++;
        } catch { }
    }

    /// One swap at the transaction limit; the pool pays what it pays. Returns max if it
    /// reverted, which is counted.
    function _hookedSwap(uint256 which, bool zeroForOne, uint256 amountSeed)
        internal
        returns (uint256)
    {
        PoolKey memory pool = hooked[which].pool;
        address input = Currency.unwrap(zeroForOne ? pool.currency0 : pool.currency1);
        uint256 amount = bound(amountSeed, 1e15, 100_000e18);
        uint256 held = TestAsset(input).balanceOf(address(this));
        if (amount > held / 4) amount = held / 4;
        if (amount == 0) return type(uint256).max;
        IPoolManager.SwapParams memory params = IPoolManager.SwapParams(
            zeroForOne,
            -int256(amount),
            zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        );
        PoolSwapTest.TestSettings memory settings;
        _coolWorld();
        Watch memory watch = _begin();
        bool failed;
        try swapper.swap{ gas: FULL_GAS }(pool, params, settings, "") {
            fullSwaps++;
        } catch {
            fullReverts++;
            failed = true;
        }
        _end(watch);
        swapMovedNav =
            core.backingAmount() * watch.supply != watch.backing * core.activeSupply();
        return failed ? type(uint256).max : 0;
    }

    /// The arb that followed must have earned no more than twice the market's minimum in
    /// any one token. Whether the swap's own searches used all their rounds is recorded, so
    /// the residual `MAX_ROUNDS` leaves can be told from any other.
    function _judge(uint256 market, uint256 which, bool roundsUsed, bool e11) internal {
        address[TOKENS] memory list = _tokens();
        for (uint256 index; index < TOKENS; index++) {
            if (lastProfit[list[index]] == 0) continue;
            // Only what the swap left beyond what was collectable before it.
            uint256 profit = _excess(lastProfit[list[index]], baseArb[index]);
            uint256 minimum = hook.minimumProfit(market, list[index]);
            if (minimum == 0) continue;
            p3Checks++;
            uint256 per = profit * 1000 / minimum;
            if (per > p3Worst) {
                p3Worst = per;
                p3WorstToken = list[index];
                p3WorstPool = which;
            }
            // The amended bound: the larger of twice the minimum and 0.2% of what the swap's
            // own searches earned in that token.
            uint256 limit = 2 * minimum;
            if (swapProfit[list[index]] / 500 > limit) limit = swapProfit[list[index]] / 500;
            if (profit <= limit) continue;
            if (roundsUsed) {
                p3E7++;
                if (per > p3E7Worst) p3E7Worst = per;
                continue;
            }
            if (e11) {
                p3E11++;
                continue;
            }
            p3Over++;
            p3Spare = [which, profit, minimum, lastBefore, lastAfter, index];
        }
    }

    // ---- P5: no state leaks between decisions ----

    /// Hooked swaps on several pools in this one call, then a fresh `arb` on every hooked
    /// pool, each from the same state, still in this call. What each earned is returned.
    function sequenceAndMeasure(uint256 seed) external returns (uint256[] memory) {
        for (uint256 step; step < 4; step++) {
            uint256 random = uint256(keccak256(abi.encode(seed, step)));
            _hookedSwap(random % hooked.length, random >> 8 & 1 == 1, random >> 16);
        }
        return _measure();
    }

    /// The same arbs from the same state in a call of their own, where transient storage
    /// starts empty.
    function measureFresh() external returns (uint256[] memory) {
        return _measure();
    }

    function _measure() internal returns (uint256[] memory out) {
        out = new uint256[](hooked.length * TOKENS);
        address[TOKENS] memory list = _tokens();
        for (uint256 which; which < hooked.length; which++) {
            uint256 snapshot = vm.snapshotState();
            _coolWorld();
            vm.recordLogs();
            try hook.arb(PoolId.unwrap(hooked[which].pool.toId())) { } catch { }
            Vm.Log[] memory logs = vm.getRecordedLogs();
            uint256[TOKENS] memory got = _profits(logs, list);
            vm.revertToState(snapshot);
            for (uint256 index; index < TOKENS; index++) {
                out[which * TOKENS + index] = got[index];
            }
        }
    }

    function _profits(Vm.Log[] memory logs, address[TOKENS] memory list)
        internal
        view
        returns (uint256[TOKENS] memory got)
    {
        for (uint256 index; index < logs.length; index++) {
            Vm.Log memory entry = logs[index];
            if (entry.emitter == address(core)) {
                if (entry.topics[0] != SzrCore.SzrDonated.selector) continue;
                if (entry.topics[1] != bytes32(uint256(uint160(address(hook))))) continue;
                got[0] += abi.decode(entry.data, (uint256));
            }
            if (entry.emitter != address(hook)) continue;
            if (entry.topics[0] != ArbitrageLogic.ProfitPaid.selector) continue;
            (uint256 amount,) = abi.decode(entry.data, (uint256, uint256));
            address asset = address(uint160(uint256(entry.topics[2])));
            for (uint256 slot = 1; slot < TOKENS; slot++) {
                if (asset == list[slot]) got[slot] += amount;
            }
        }
    }

    /// The market's minimum for the token at `index` of a measurement.
    function minimumAt(uint256 index) external view returns (uint256) {
        address[TOKENS] memory list = _tokens();
        return hook.minimumProfit(hooked[index / TOKENS].market, list[index % TOKENS]);
    }
}

contract ArbitrageLivenessInvariantTest is MarketsWorld {
    LivenessHandler internal handler;
    uint256 internal coreExcess;
    /// P5's measurements, kept for the run's report.
    uint256 internal leakChecks;
    uint256 internal leakMaterial;

    function setUp() public override {
        super.setUp();
        // The launch regime: SZR's pool a little under NAV, so Core is worth using.
        _poolAtNavRatio(0.95e18);
        _widenBooks();
        handler = LivenessHandler(
            deployCode(
                "ArbitrageLivenessInvariant.t.sol:LivenessHandler",
                abi.encode(hook, swapper, id)
            )
        );
        handler.addPool(mainPool);
        handler.addPool(usdPool);
        handler.addPool(first);
        handler.addPool(second);
        handler.addPool(publicPool);
        handler.addPool(extraSzr);
        handler.addPool(third);
        handler.addPool(cross);
        handler.addPool(dollars);
        handler.addHooked(usdPool, 1);
        handler.addHooked(extraSzr, 1);
        handler.addHooked(first, id);
        handler.addHooked(second, id);
        handler.addHooked(third, id);
        handler.addHooked(cross, id);
        handler.addHooked(dollars, id);
        handler.addAsset(address(szr));
        handler.addAsset(address(backing));
        handler.addAsset(address(usd));
        handler.addAsset(address(coin));
        backing.mint(address(handler), 10_000_000e18);
        usd.mint(address(handler), 10_000_000e18);
        coin.mint(address(handler), 10_000_000e18);
        szr.transfer(address(handler), szr.balanceOf(address(this)));
        coreExcess = backing.balanceOf(address(core)) - core.reserveCash();
        targetContract(address(handler));
        bytes4[] memory selectors = new bytes4[](16);
        selectors[0] = handler.swapFull.selector;
        selectors[1] = handler.swapFull.selector;
        selectors[2] = handler.swapFull.selector;
        selectors[3] = handler.swapFull.selector;
        selectors[4] = handler.swapFull.selector;
        selectors[5] = handler.swap.selector;
        selectors[6] = handler.stake.selector;
        selectors[7] = handler.unstake.selector;
        selectors[8] = handler.arb.selector;
        selectors[9] = handler.sweep.selector;
        selectors[10] = handler.donate.selector;
        selectors[11] = handler.elapse.selector;
        selectors[12] = handler.borrow.selector;
        selectors[13] = handler.repay.selector;
        selectors[14] = handler.edge.selector;
        selectors[15] = handler.edge.selector;
        targetSelector(FuzzSelector(address(handler), selectors));
    }

    /// The pools the handler will use, beyond the world's own: a second SZR pool of USD and
    /// a third and a cross pool in the outside market, so that there are groups, up to three
    /// leaders, and a search that earns in two tokens.
    function _widenBooks() internal {
        PoolKey memory extra = _addHooked(address(usd), 500);
        extraSzr = extra;
        third = _create(address(backing), address(coin), 10_000);
        _lead(address(backing), address(coin), _list3(_id(first), _id(second), _id(third)));
        cross = _create(address(backing), address(usd), 1_000);
        dollars = _create(address(coin), address(usd), 3_000);
        vm.startPrank(team);
        hook.addVenue(id, publicPool);
        hook.setConnector(id, dollars, true);
        hook.setConnector(id, first, true);
        vm.stopPrank();
        _lead(address(backing), address(usd), _list(_id(publicPool), _id(cross)));
        _lead(address(usd), address(coin), _list(_id(dollars)));
        _lead(address(usd), address(backing), _list(_id(publicPool), _id(cross)));
        _limits(address(usd), 1e15);
    }

    PoolKey internal extraSzr;
    PoolKey internal third;
    PoolKey internal cross;
    PoolKey internal dollars;

    function _list3(bytes32 one, bytes32 two, bytes32 three)
        internal
        pure
        returns (bytes32[] memory list)
    {
        list = new bytes32[](3);
        list[0] = one;
        list[1] = two;
        list[2] = three;
    }

    // ---- P3 ----

    /// After a hooked swap at 32M gas, `arb` on the same pool in the same call earns at most
    /// the larger of twice the market's minimum and 0.2% of what the swap's own searches
    /// earned, in each token (the spec's amended bound). A swap with a search that used all
    /// its rounds (E7) is excluded and measured: `afterInvariant` reports its rate and size.
    /// A residual after a swap in SZR's market that retired a profit and moved NAV, where the
    /// `arb` opened against Core, is E11: counted and reported, not asserted.
    function invariant_noGapLeftAfterAFullGasSwap() public view {
        assertEq(handler.p3Over(), 0, "arb earned more than the bound after a swap");
    }

    /// M-1 is fixed: once the bench's three minutes have lapsed, the `arb` on the swapped pool
    /// finds no more than the P3 bound, since a bench no longer hides a gap the price has moved
    /// off. The market-wide `sweep` figure stays a report (`afterInvariant`).
    function invariant_noBenchedGapIsLeftForTheArbAfterTheLapse() public view {
        assertEq(handler.p3BenchArb(), 0, "the arb after the lapse found a benched gap");
    }

    function invariant_theFollowUpArbNeverReverts() public view {
        assertEq(handler.arbReverts(), 0, "the arb after a swap reverted");
    }

    function invariant_aFullGasSwapNeverFails() public view {
        assertEq(handler.fullReverts(), 0, "a swap at 32M gas reverted");
    }

    // ---- P4, as in ArbitrageConservationInvariantTest ----

    function invariant_theHookHoldsNothing() public view {
        assertFalse(handler.hookHeld(), "the hook held a token or a claim");
    }

    function invariant_swappersGetExactlyThePoolsResult() public view {
        assertFalse(handler.swapMismatch(), "a swapper's balance moved by other than its delta");
        assertFalse(handler.pastLimit(), "a hookless pool filled past the price limit");
    }

    function invariant_navNeverFalls() public view {
        assertFalse(handler.navFell(), "NAV fell");
    }

    function invariant_profitIsAccountedFor() public view {
        assertEq(handler.earned(), handler.donated() + handler.paid(), "profit and what moved");
        assertEq(
            backing.balanceOf(treasury),
            handler.marketShare(address(backing)) + handler.marketShare(address(0)),
            "the market's WETH"
        );
        assertEq(usd.balanceOf(treasury), handler.marketShare(address(usd)), "the market's USD");
        assertEq(usd.balanceOf(desk), handler.protocolShare(address(usd)), "the protocol's USD");
        assertEq(
            backing.balanceOf(address(core)) - core.reserveCash(),
            coreExcess + handler.protocolShare(address(backing))
                + handler.protocolShare(address(0)),
            "the protocol's WETH reached Core"
        );
    }

    // ---- P5, and the run's report ----

    /// Two measurements of the same world state: arbs in the call that ran the swaps, with
    /// everything transient still set, and arbs in a call of their own after it. Nothing a
    /// swap leaves in transient storage may change what a later decision earns.
    function afterInvariant() public {
        console2.log("full-gas swaps", handler.fullSwaps(), "reverted", handler.fullReverts());
        console2.log("searches", handler.searches(), "cycles", handler.cycles());
        console2.log("Core redemptions", handler.redeemCycles(), "follows", handler.follows());
        console2.log("multi-book", handler.multiBook(), "rounds hit", handler.roundsHits());
        console2.log("arbs", handler.arbs(), "sweeps", handler.sweeps());
        console2.log("P3 checked", handler.p3Checks(), "over the bound", handler.p3Over());
        console2.log("E11 residuals", handler.p3E11(), "retiring swaps", handler.p3Retired());
        console2.log("E7 swaps", handler.p3E7Swaps(), "of", handler.p3Swaps());
        console2.log("E7 violations", handler.p3E7(), "worst per mille", handler.p3E7Worst());
        console2.log("worst residual per mille of minimum", handler.p3Worst());
        console2.log("not well-funded", handler.p3NotFunded());
        console2.log(
            "baselines", handler.p3Baselines(), "worst per mille", handler.p3BaselineWorst()
        );
        console2.log("range edges", handler.edges(), "BENCH residuals", handler.p3Bench());
        console2.log("BENCH by the arb alone", handler.p3BenchArb());
        console2.log("BENCH by the arb alone, skipped for E7", handler.p3BenchArbSkipped());
        console2.log("BENCH (E12)", handler.p3BenchE12());
        console2.log("BENCH worst per mille of minimum", handler.p3BenchWorst());
        for (uint256 round; round < 3; round++) {
            uint256 seed = uint256(keccak256(abi.encode(block.timestamp, round, address(this))));
            uint256[] memory same = handler.sequenceAndMeasure(seed);
            uint256[] memory fresh = handler.measureFresh();
            _compare(same, fresh, seed);
        }
        console2.log("P5 compared", leakChecks, "material differences", leakMaterial);
        assertEq(leakMaterial, 0, "a decision changed with state left from earlier swaps");
    }

    function _compare(uint256[] memory same, uint256[] memory fresh, uint256 seed) internal {
        for (uint256 index; index < same.length; index++) {
            uint256 high = same[index] > fresh[index] ? same[index] : fresh[index];
            if (high == 0) continue;
            uint256 low = same[index] > fresh[index] ? fresh[index] : same[index];
            leakChecks++;
            // Under the market's minimum nothing is ever taken, so a difference of one
            // minimum is a decision that sat on the threshold, not a leak.
            if (high - low <= handler.minimumAt(index)) continue;
            if ((high - low) * 100 <= high) continue;
            leakMaterial++;
            console2.log("P5 seed", seed, "index", index);
            console2.log("same call", same[index], "fresh call", fresh[index]);
        }
    }

    // ---- the handler reaches what it is meant to ----

    /// An E7 replay (the round-cap residual): the last swap, on the outside market's WETH/USD
    /// pool, spent all its rounds, counting cycles, failed tries and follows (5 cycles and a
    /// follow or more), and an `arb` right after earned about 161 WETH against a minimum of
    /// 0.001 WETH. It is tagged E7, so the invariant excludes it; this test asserts the tag.
    function testReplayOfAResidualAfterAFullGasSwap() public {
        handler.swap(25e24, false, 4, 8_388_608, 15_000);
        handler.swapFull(4_000_000, false, 11_510);
        handler.sweep(1e40);
        handler.swapFull(
            110632437529740239364550315114184773648011795001688651946896306371112813042421,
            true,
            1606938044258990275541962092341162602522202993782792835301376
        );
        handler.swapFull(10_218, false, 167);
        console2.log("E7 violations", handler.p3E7(), "worst per mille", handler.p3E7Worst());
        assertGt(handler.p3E7(), 0, "tagged E7");
        assertEq(handler.p3Over(), 0, "and nothing else");
    }

    /// P5's two measurements are only different if transient storage is cleared between
    /// calls and is not undone by a state revert inside one: both are checked here.
    function testTransientStorageIsOnlyClearedBetweenCalls() public {
        handler.plant();
        assertEq(handler.peek(), 0, "cleared between the test's calls");
        assertEq(handler.plantAndRevert(), 42, "kept through a revert inside a call");
    }

    /// In a scripted run, swaps at full gas reach cycles, Core redemptions, follows and
    /// searches that earn in two tokens (the invariants are worth little if they cannot).
    function testTheHandlerReachesTheHooksPaths() public {
        for (uint256 round; round < 12; round++) {
            handler.swapFull(round, round % 2 == 0, 20_000e18 + round * 7e18);
            handler.swapFull(round + 1, round % 3 == 0, 60_000e18 + round);
            handler.swap(0, round % 2 == 0, 3e21 + round, 1_000_000, 9_000);
            handler.arb(round);
        }
        console2.log("cycles", handler.cycles(), "Core redemptions", handler.redeemCycles());
        console2.log("follows", handler.follows(), "multi-book", handler.multiBook());
        assertGt(handler.cycles(), 0, "cycles");
        assertGt(handler.redeemCycles(), 0, "Core redemptions");
        assertGt(handler.follows(), 0, "follows");
        assertGt(handler.multiBook(), 0, "multi-book searches");
        assertEq(handler.fullReverts(), 0, "full-gas swaps");
        assertFalse(handler.hookHeld());
        assertEq(handler.earned(), handler.donated() + handler.paid());
    }

    /// The check after the warp runs in a snapshot: time and the handler's own counts are as
    /// they were, and the range edge is placed on its own quarter of calls.
    function testTheBenchWarpLeavesTheRunUnchanged() public {
        uint256 stamp = block.timestamp;
        handler.swapFull(3, true, 40_000e18);
        handler.swapFull(4, false, 20_000e18);
        assertEq(block.timestamp, stamp, "time is not moved on");
        assertEq(handler.arbs(), 0, "the warp's arb is not counted as the run's");
        assertEq(handler.sweeps(), 0, "nor its sweep");
        handler.edge(1, 1);
        assertEq(handler.edges(), 0, "no edge on a call outside the quarter");
        handler.edge(1, 4);
        assertEq(handler.edges(), 1, "an edge on one inside it");
    }

    /// E11 (docs/specs/hook-logic-properties.md, round 2b item 5): the two long-run failures of
    /// `invariant_noGapLeftAfterAFullGasSwap`, replayed. In SZR's market the search after a swap
    /// retires its profit once its last round is done, NAV rises a few tenths of a percent, and
    /// the next `arb` opens against Core. The fixtures are the shrunk call sequences of the fuzz
    /// seeds 1 and 424242 (60 runs of depth 4000) as handler calldata, one call per line, taken
    /// at the 14 selectors the handler had then. Each replay is about 3 billion gas, more than a
    /// test call may use by default, so the tests do nothing unless `E11_REPLAY` is set and the
    /// run is given a limit: `E11_REPLAY=1 forge test --gas-limit 90000000000000 --match-test
    /// testReplayE11`. Each must tag exactly one E11 residual and leave none over the bound.
    function _replayE11(string memory path) internal {
        if (!vm.envOr("E11_REPLAY", false)) return;
        string[] memory lines = vm.split(vm.readFile(path), "\n");
        for (uint256 index; index < lines.length; index++) {
            if (bytes(lines[index]).length == 0) continue;
            (bool ok,) = address(handler).call(vm.parseBytes(lines[index]));
            assertTrue(ok, "a replayed call reverted");
        }
        assertEq(handler.p3Over(), 0, "a residual is left over the bound");
        assertEq(handler.p3E11(), 1, "the residual is tagged E11");
    }

    function testReplayE11Seed1() public {
        _replayE11("test/fixtures/liveness-e11-seed1.txt");
    }

    function testReplayE11Seed424242() public {
        _replayE11("test/fixtures/liveness-e11-seed424242.txt");
    }

    function _replayCalls(string memory path) internal {
        string[] memory lines = vm.split(vm.readFile(path), "\n");
        for (uint256 index; index < lines.length; index++) {
            if (bytes(lines[index]).length == 0) continue;
            (bool ok,) = address(handler).call(vm.parseBytes(lines[index]));
            assertTrue(ok, "a replayed call reverted");
        }
    }

    /// A known limit of P3 with the well-funded gate off, documented and not fixed. In the
    /// 45-call failure of `invariant_noGapLeftAfterAFullGasSwap` an earlier `donate` raised NAV
    /// and opened the main pool against Core, and a swap on the second SZR pool moved that pool
    /// so that the `arb` after it followed out of the swap's book to that old gap (136 SZR
    /// against a bound of 20). The `arb` before the swap did not reach it, so the baseline is
    /// 0 and the swap is charged for it: one violation. With the gate on (the next test) the
    /// sequence is not well-funded and is not judged.
    function testKnownLimitP3ChargesAFollowsOutOfBookGapWithTheGateOff() public {
        handler.setGated(false);
        _replayCalls("test/fixtures/liveness-p3-baseline-45.txt");
        assertEq(handler.p3Over(), 1, "the old gap is charged to the swap");
    }

    /// The same sequence with the gate on: the edges put it out of well-funded mode, and the
    /// swaps are reported and not judged.
    function testReplayOfThatSequenceIsNotWellFunded() public {
        _replayCalls("test/fixtures/liveness-p3-baseline-45.txt");
        assertGt(handler.p3NotFunded(), 0, "some swaps are not well-funded");
        assertEq(handler.p3Over(), 0, "nothing over the bound");
    }

    /// The persisted 27-call failure of the bench check, replayed: an `arb` after the lapse
    /// found a gap in outside market 2 with no bench in force.
    function testReplayOfABenchGapThatOpenedBeforeTheSwap() public {
        _replayCalls("test/fixtures/liveness-bench-27.txt");
        assertEq(handler.p3BenchArb(), 0, "the arb after the lapse found a gap");
        assertEq(handler.p3Over(), 0, "over the bound");
    }
}
