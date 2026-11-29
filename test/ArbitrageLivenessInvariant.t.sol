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
import { Currency } from "v4-core/types/Currency.sol";

/// @dev The handler of the liveness suite (docs/specs/hook-logic-properties.md, P3 to P5).
/// It is the conservation handler (so P4's accounting is the same code) plus swaps at the
/// full 32M gas in a well-funded world, each followed in the same call by `arb` on the
/// swapped pool.
contract LivenessHandler is ConservationHandler, ArbitrageCooling {
    using PoolIdLibrary for PoolKey;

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
    /// The last violation with rounds to spare: pool, profit, minimum, the arb's cycles and
    /// the token's slot (after the swap's own were read, the two lists below are the arb's).
    uint256[6] public p3Spare;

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
                if (entry.topics[0] != SzrCore.SzrDonated.selector) continue;
                if (entry.topics[1] != bytes32(uint256(uint160(address(hook))))) continue;
                lastProfit[address(szr)] += abi.decode(entry.data, (uint256));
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

    function _clearProfit() internal {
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
        if (_hookedSwap(which, zeroForOne, amountSeed) == type(uint256).max) return;
        Hooked memory chosen = hooked[which];
        address[TOKENS] memory seen = _tokens();
        for (uint256 index; index < TOKENS; index++) {
            swapProfit[seen[index]] = lastProfit[seen[index]];
        }
        // E7: a search of the swap spent all its rounds (cycles, failed tries and follows).
        bool roundsUsed = lastBefore >= ROUNDS;
        if (lastAfter >= ROUNDS) roundsUsed = true;
        p3Swaps++;
        if (roundsUsed) p3E7Swaps++;
        _coolWorld();
        Watch memory watch = _begin();
        try hook.arb(PoolId.unwrap(chosen.pool.toId())) { }
        catch {
            arbReverts++;
        }
        _end(watch);
        _judge(chosen.market, which, roundsUsed);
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
        return failed ? type(uint256).max : 0;
    }

    /// The arb that followed must have earned no more than twice the market's minimum in
    /// any one token. Whether the swap's own searches used all their rounds is recorded, so
    /// the residual `MAX_ROUNDS` leaves can be told from any other.
    function _judge(uint256 market, uint256 which, bool roundsUsed) internal {
        address[TOKENS] memory list = _tokens();
        for (uint256 index; index < TOKENS; index++) {
            uint256 profit = lastProfit[list[index]];
            if (profit == 0) continue;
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
        bytes4[] memory selectors = new bytes4[](14);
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
    function invariant_noGapLeftAfterAFullGasSwap() public view {
        assertEq(handler.p3Over(), 0, "arb earned more than the bound after a swap");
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
        console2.log("E7 swaps", handler.p3E7Swaps(), "of", handler.p3Swaps());
        console2.log("E7 violations", handler.p3E7(), "worst per mille", handler.p3E7Worst());
        console2.log("worst residual per mille of minimum", handler.p3Worst());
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
}
