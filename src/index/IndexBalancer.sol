// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { IUnlockCallback } from "v4-core/interfaces/callback/IUnlockCallback.sol";
import { StateLibrary } from "v4-core/libraries/StateLibrary.sol";
import { TransientStateLibrary } from "v4-core/libraries/TransientStateLibrary.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "v4-core/types/PoolId.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { IIndexHook } from "../interfaces/IIndexHook.sol";
import { IMetricPool, IMetricSwapCallback } from "../interfaces/metric/IMetricPool.sol";
import { V4Read } from "../arbitrage/lib/V4Read.sol";
import { IndexPool } from "./IndexPool.sol";
import { IndexPoolFactory } from "./IndexPoolFactory.sol";
import { Cycle, IndexCycle, IndexSizer } from "./IndexSizer.sol";
import { IndexMetric } from "./IndexMetric.sol";
import { IndexBalancerState } from "./IndexBalancerState.sol";
import { IndexSettings } from "./IndexSettings.sol";
import { IndexPlanner } from "./IndexPlanner.sol";

/// @notice The hook that keeps an index pool in line with outside prices. Before and after
/// every swap, and whenever a keeper asks, it trades the pool against plain Uniswap v4 pools
/// and Metric pools that price each token in one common token, the unit, and donates
/// everything the trade
/// earned to the same pool. It never borrows: it takes from the pool manager only what its
/// outside trades have just made it owed. It holds nothing between calls.
/// @dev Spec: `docs/specs/index-balancer.md`. Failure is silence, with one exception: before a
/// swap, a pool manager short of what it owes the balancer blocks the swap (`Blocked`), since
/// a drained pool manager is a way to switch the hook off and take the gap.
contract IndexBalancer is IndexBalancerState, IIndexHook, IUnlockCallback, IMetricSwapCallback {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using TransientStateLibrary for IPoolManager;

    /// With a first size: it, the whole gap, 1/2, 1/4, 1/8. Cut short with a seed `s`: four
    /// sizes spread by ratio from 2s to the whole gap. Cut short with none: 1/8, 1/4, 1/2,
    /// the whole gap. The last two run smallest first, in `_rising`.
    uint256 public constant TRIES = 5;
    /// @dev Marks a `spend` the plan left as a seed for the fallback sizes, not a size.
    uint256 internal constant SEED = 1 << 255;
    uint256 public constant BENCH_TIME = 3 minutes;
    uint256 public constant MAX_SHARE = IndexCycle.MAX_SHARE; // of a balance, in one cycle
    /// The most cycles one call runs: a cycle that spent all one cycle may is followed by
    /// another while the gap lasts.
    uint256 public constant MAX_CYCLES = 3;

    /// @dev Below this on entry nothing is tried, so a starved call returns instead of
    /// running out. Kept back after the work for clearing the re-entry flag.
    uint256 internal constant ENTRY_GAS = 100_000;
    uint256 internal constant EXIT_GAS = 10_000;
    uint256 internal constant WAD = V4Read.WAD;
    uint256 internal constant Q96 = V4Read.Q96;
    /// @dev The most Metric venues one call drops: every one a pair can have.
    uint256 internal constant MAX_DROPS = 2 * MAX_VENUES;
    /// @dev Stands in `refusedPair` once a refusal of the call was not quick.
    bytes32 internal constant NOT_QUICK = bytes32(type(uint256).max);
    uint256 internal constant ENTERED_SLOT = uint256(keccak256("IndexBalancer.entered"));
    /// @dev Who called: a keeper through `balance`, or the pool before or after a swap.
    uint256 internal constant KEEPER = 0;
    uint256 internal constant BEFORE = 1;
    uint256 internal constant AFTER = 2;
    /// @dev What an unlock this contract opens is for: a cycle, or crediting a payment that
    /// was already waiting to the swap's caller.
    uint256 internal constant CYCLE = 0;
    uint256 internal constant RELEASE = 1;

    IndexSizer public immutable sizer;
    address public immutable settings;
    address public immutable planner;

    /// The one Metric pool whose callback may be answered, only while the balancer is calling
    /// it, with what it is to be paid in and, for the cycle's first trade, a hash of the
    /// cycle it carries and what the index pool returned inside it.
    address internal transient metricPool;
    address internal transient metricInput;
    bool internal transient metricZero;
    bytes32 internal transient metricHash;
    uint256 internal transient metricReceived;
    /// For the reordered shape's exact output: what the index pool returned to pay Metric
    /// with (zero for any other swap). The cycle's second Metric venue, when a Metric-first
    /// cycle has one. And the tag the balancer's own `Lost` carries out of a Metric call:
    /// written before the call, so it survives the call's revert, and unseen by the Metric
    /// pool, which cannot read this contract's transient storage (it can learn the tag by
    /// probing the callback, which is worth it only for the set-aside of its own candidate).
    /// Only a revert carrying it is taken for the size losing; any other answer from inside
    /// Metric's call is Metric's.
    uint256 internal transient metricHeld;
    address internal transient metricInner;
    bytes32 internal transient lostTag;
    /// What stopped the last round's tries: a pool manager short of what it owed, or a
    /// Metric pool that would not trade.
    bool internal transient lastDrained;
    address internal transient lastRefused;
    /// The pair and gap of the first round this call whose Metric venue would not trade, so
    /// that a pair with nothing left to fall back on is set aside as if its tries had failed.
    bytes32 internal transient refusedPair;
    uint256 internal transient refusedWidth;
    address internal transient refusedToken;

    event Balanced(
        address indexed pool,
        address indexed pay,
        address indexed take,
        uint256 spend,
        uint256 profit
    );
    event SetAside(
        address indexed pool, address indexed pay, address indexed take, uint256 gap
    );

    /// @dev `metric_`, `settings_` and `planner_` are deployed first and passed in: with them
    /// inside, the balancer's creation code would pass the 49,152-byte limit. Both modules
    /// must share this balancer's pool manager, factory and reader, or they would check and
    /// price routes against other contracts.
    constructor(
        IPoolManager poolManager_,
        IndexPoolFactory factory_,
        IndexMetric metric_,
        IndexSettings settings_,
        IndexPlanner planner_
    ) IndexBalancerState(poolManager_, factory_, metric_) {
        if (address(poolManager_) == address(0)) revert ZeroAddress();
        if (address(factory_) == address(0)) revert ZeroAddress();
        if (address(metric_.factory()) == address(0)) revert ZeroAddress();
        if (settings_.poolManager() != poolManager_) revert WrongModule();
        if (settings_.factory() != factory_) revert WrongModule();
        if (settings_.metric() != metric_) revert WrongModule();
        if (planner_.poolManager() != poolManager_) revert WrongModule();
        if (planner_.factory() != factory_) revert WrongModule();
        if (planner_.metric() != metric_) revert WrongModule();
        sizer = new IndexSizer(poolManager_);
        settings = address(settings_);
        planner = address(planner_);
    }

    /// @dev Every call the balancer does not answer itself, the creator's settings and their
    /// views, runs in `IndexSettings` on this contract's storage.
    fallback() external {
        address module = settings;
        assembly {
            calldatacopy(0, 0, calldatasize())
            let ok := delegatecall(gas(), module, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            if iszero(ok) { revert(0, returndatasize()) }
            return(0, returndatasize())
        }
    }

    function beforeSwap(address sender, address tokenIn, address tokenOut) external {
        _enter(msg.sender, tokenIn, tokenOut, BEFORE, sender, type(uint256).max);
    }

    function afterSwap(
        address sender,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOut
    ) external {
        if (_quiet(msg.sender, tokenIn, tokenOut, amountIn, amountOut)) {
            return;
        }
        _enter(msg.sender, tokenIn, tokenOut, AFTER, sender, type(uint256).max);
    }

    /// @dev Whether the swap just made cannot have opened a gap the search after it would
    /// act on: the call before it, in this transaction, planned this pair in full and found
    /// it in line, and the swap moved the pool's price too little to open the floor. The
    /// record is only ever made by a pool's own `beforeSwap`, and is cleared when read.
    function _quiet(
        address pool,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOut
    ) internal returns (bool) {
        if (quietPair != keccak256(abi.encode(pool, tokenIn, tokenOut))) {
            return false;
        }
        quietPair = bytes32(0);
        uint256 move = _moved(pool, tokenIn, tokenOut, amountIn, amountOut);
        if (move == 0) return false;
        // The pool's price moved by at most `move`, so every gap grew to at most
        // `(1 + gap) × move − 1`, rounded up.
        uint256 most = FixedPointMathLib.fullMulDivUp(WAD + quietGap, move, WAD);
        return most < WAD + _floor(pool, limitSet[pool].minimumGap);
    }

    /// @dev At least the factor by which the swap moved the pool's price of the pair (WAD),
    /// or zero if that cannot be bounded. The balances before it are taken as now less what
    /// was paid in and now plus what was paid out: the protocol's cut of what was paid in
    /// left the pool, so the balance paid in is taken too low, which overstates the move.
    /// The weights cancel in the ratio of the two prices.
    function _moved(
        address pool,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOut
    ) internal view returns (uint256) {
        address[] memory list = IndexPool(pool).tokens();
        uint256[] memory held;
        try IndexPool(pool).balances() returns (uint256[] memory balances) {
            held = balances;
        } catch {
            return 0;
        }
        (uint256 nowIn, uint256 nowOut) = (0, 0);
        for (uint256 index; index < list.length; index++) {
            if (list[index] == tokenIn) nowIn = held[index];
            if (list[index] == tokenOut) nowOut = held[index];
        }
        if (nowIn <= amountIn) return 0;
        if (nowOut == 0) return 0;
        if (nowIn > type(uint128).max) return 0;
        if (nowOut > type(uint128).max) return 0;
        uint256 paid = FixedPointMathLib.fullMulDivUp(nowIn, WAD, nowIn - amountIn);
        uint256 sent = FixedPointMathLib.fullMulDivUp(nowOut + amountOut, WAD, nowOut);
        // A move past twice the price is never skipped, which keeps the product in range.
        if (paid > 2 * WAD) return 0;
        if (sent > 2 * WAD) return 0;
        return FixedPointMathLib.fullMulDivUp(paid, sent, WAD);
    }

    /// Balances one pair of `pool` now. Anyone may call it; it pays the caller nothing.
    function balance(address pool, address tokenA, address tokenB)
        external
        returns (uint256 profit)
    {
        return _enter(pool, tokenA, tokenB, KEEPER, address(0), type(uint256).max);
    }

    /// Balances every pair of `pool` now, one after another. Anyone may call it; it pays the
    /// caller nothing. `balanced` counts the pairs a cycle paid on.
    /// @dev Each pair gets at most the pool's `hookGas`, what a hooked swap would give it,
    /// so a pair that burns its allowance leaves the pairs after it theirs.
    /// ponytail: one pass in list order; add a start index if a pool's sweep outgrows a
    /// transaction.
    function sweep(address pool) external returns (uint256 balanced) {
        if (_entered()) return 0;
        if (!factory.isPool(pool)) return 0;
        if (IndexPool(pool).hook() != address(this)) return 0;
        address[] memory list = IndexPool(pool).tokens();
        uint256 cap = IndexPool(pool).hookGas();
        for (uint256 first; first < list.length; first++) {
            for (uint256 second = first + 1; second < list.length; second++) {
                if (gasleft() < ENTRY_GAS) return balanced;
                uint256 profit =
                    _enter(pool, list[first], list[second], KEEPER, address(0), cap);
                if (profit != 0) balanced++;
            }
        }
    }

    /// @dev The work of one call, run as a call to itself so that whatever goes wrong inside
    /// it is undone and goes no further. `drained` says the pool manager was short of what
    /// it owed the balancer, which the caller turns into `Blocked` before a swap. A Metric
    /// venue that quoted but would not trade is dropped for the rest of the call and the
    /// pair tried again with the next best venue. A cycle that paid and spent all one cycle
    /// may is followed by another the same way round, up to `MAX_CYCLES`, while gas lasts.
    function run(address pool, address tokenA, address tokenB, uint256 kind, address sender)
        external
        returns (uint256 profit, bool drained)
    {
        if (msg.sender != address(this)) revert NotSelf();
        // Transient storage outlives the call: an earlier hook call's record is not this one's.
        (refusedPair, metricLocked) = (bytes32(0), false);
        address[] memory skip = new address[](MAX_DROPS);
        assembly ("memory-safe") {
            mstore(skip, 0)
        }
        address want;
        uint256 cycles;
        for (uint256 round; round < MAX_DROPS + MAX_CYCLES; round++) {
            (uint256 earned, bool short, address failed) =
                _round(pool, tokenA, tokenB, kind, sender, skip, want);
            if (earned != 0) {
                (profit, cycles, want) = (profit + earned, cycles + 1, failed);
                if (!_again(want, cycles, kind)) return (profit, false);
                continue;
            }
            // Whatever stops a further cycle leaves what the ones before it paid standing.
            if (profit != 0) return (profit, false);
            if (failed == address(0)) return (0, short);
            if (skip.length == MAX_DROPS) {
                _asideRefused(pool, kind, skip);
                return (0, false);
            }
            // The array was made with room for every drop; only its length moves.
            assembly ("memory-safe") {
                let count := add(mload(skip), 1)
                mstore(skip, count)
                mstore(add(skip, mul(count, 0x20)), failed)
            }
        }
    }

    /// @dev Whether a cycle that paid is followed by another: only one that spent all one
    /// cycle may (`want` its `take`), up to `MAX_CYCLES`, and only with the gas for one more
    /// plan and try. Never before a swap: further cycles there would use up the pool's
    /// outflow for the window, and the swap itself could then be refused, undoing them; the
    /// call after the swap takes the rest.
    function _again(address want, uint256 cycles, uint256 kind) internal view returns (bool) {
        if (want == address(0)) return false;
        if (kind == BEFORE) return false;
        if (cycles == MAX_CYCLES) return false;
        return gasleft() >= SIZING_GAS + SIZING_RESERVE + ATTEMPT_GAS;
    }

    /// @dev One plan of the pair and its tries, with the Metric pools in `skip` left out.
    /// `failed` is a Metric pool that would not trade, when that is why the tries stopped;
    /// after a cycle that paid it is instead that cycle's `take` if it spent all one cycle
    /// may, and zero if not. `want`, once a cycle has paid this call, is its `take`: a
    /// further cycle runs only that way round and, failing, sets nothing aside.
    function _round(
        address pool,
        address tokenA,
        address tokenB,
        uint256 kind,
        address sender,
        address[] memory skip,
        address want
    ) internal returns (uint256 profit, bool drained, address failed) {
        Cycle memory cycle;
        uint256 width;
        {
            uint256 first;
            bool short;
            (cycle, width, first, short) = _plan(pool, tokenA, tokenB, skip, want);
            // A Metric venue of the pair read as locked: this call comes from inside a swap
            // on it, which would otherwise hide it. Treated as a drain: blocked before a swap
            // (H-2).
            if (metricLocked) return (0, true, address(0));
            // Too little gas to size every candidate: a failure that may be for want of gas,
            // so nothing is set aside, as when the tries run short.
            if (short) return (0, false, address(0));
            // The first try's size travels in `spend`, which each try then sets for itself.
            // A candidate whose walk was cut short under `minimumProfit` comes with the
            // walk's size in `spend` instead: a seed for the fallback sizes, never a try of
            // its own, marked as one.
            if (first != 0) cycle.spend = first;
            if (first == 0) cycle.spend = cycle.spend == 0 ? 0 : cycle.spend | SEED;
        }
        // A further cycle runs only the way round the first did: its profit is in one token.
        if (want != address(0)) {
            if (cycle.take != want) return (0, false, address(0));
        }
        if (!_worthTrying(cycle, width)) {
            if (want == address(0)) _nothing(pool, tokenA, tokenB, kind, skip);
            return (0, false, address(0));
        }
        address resync;
        {
            bool go;
            bool stuck;
            // A keeper has no payment to credit: it is not the payer.
            (resync, go, stuck) =
                _release(pool, cycle.unit, kind == KEEPER ? address(0) : sender);
            // A waiting payment that could not be sent back blocks before a swap (L-2).
            if (!go) return (0, stuck, address(0));
        }
        bool aside;
        (lastDrained, lastRefused) = (false, address(0));
        (profit, aside) = _tries(cycle);
        (drained, failed) = (lastDrained, lastRefused);
        _resync(resync);
        if (profit != 0) return (_balanced(cycle, profit), false, _capped(cycle));
        // After a cycle has paid this call, a failure sets nothing aside: the gap it left
        // is what the cycle that paid could not take, not a fault of the venues.
        if (want != address(0)) return (0, false, address(0));
        if (failed != address(0)) {
            _refusal(cycle, width, kind, failed, aside);
            return (0, false, failed);
        }
        // A keeper chooses its gas, so its failures set nothing aside, as with the arbitrage
        // hook's `arb`: otherwise a starved call could switch a pair off for swappers.
        if (!aside) return (0, drained, _unwitnessed(cycle, drained));
        if (kind == KEEPER) return (0, false, address(0));
        _setAside(cycle, width);
    }

    /// @dev Nothing worth trying, before any cycle has paid this call. Planned in full with
    /// nothing dropped and nothing tried before a swap, the pair leaves a record that may let
    /// the call after the swap return at once (`_quiet`).
    function _nothing(
        address pool,
        address tokenA,
        address tokenB,
        uint256 kind,
        address[] memory skip
    ) internal {
        _asideRefused(pool, kind, skip);
        if (kind != BEFORE) return;
        if (skip.length != 0) return;
        uint256 width = quietWidth;
        if (width == 0) return;
        quietPair = keccak256(abi.encode(pool, tokenA, tokenB));
        quietGap = width - 1;
    }

    /// @dev The `take` of a cycle that paid if it spent all one cycle may, else zero: the
    /// whole gap was more than the most one cycle takes, or the size it spent was that.
    function _capped(Cycle memory cycle) internal pure returns (address) {
        uint256 most = cycle.most;
        if (most == 0) return address(0);
        if (cycle.spend >= most) return cycle.take;
        return cycle.gap >= most ? cycle.take : address(0);
    }

    /// @dev What of `take` closes the whole gap in the index pool alone, no more than the
    /// most one cycle takes; both figured by the planner with the plan.
    function _whole(Cycle memory cycle) internal pure returns (uint256) {
        return cycle.gap > cycle.most ? cycle.most : cycle.gap;
    }

    /// @dev A pair whose Metric venue would not trade earlier this call, and whose token has
    /// no other venue left to try, is set aside as a pair whose tries failed. One whose other
    /// venues show no gap is in line with them, and nothing is set aside.
    function _asideRefused(address pool, uint256 kind, address[] memory skip) internal {
        bytes32 pair = refusedPair;
        if (pair == bytes32(0)) return;
        refusedPair = bytes32(0);
        if (pair == NOT_QUICK) return;
        if (kind == KEEPER) return;
        uint256[] storage routes = live[pool][refusedToken];
        for (uint256 index; index < routes.length; index++) {
            uint256 word = routes[index];
            if (word & METRIC_FLAG == 0) return;
            if (!_skipped(skip, address(uint160(word)))) return;
        }
        benches[pair] = Bench(_benchEnd(pool), uint192(refusedWidth));
        emit SetAside(pool, address(0), address(0), refusedWidth);
    }

    /// @dev A round whose Metric venue `failed` would not trade: `_try` takes only the
    /// cycle's own venues as refusing, so a token cannot name another. The first this call is
    /// recorded for `_asideRefused`, unless a refusal was not quick (`NOT_QUICK`). A venue of
    /// the cycle's own that refused `quick`ly (`_quick`: given a full try's gas and under
    /// half used), so not for want of gas, sets the cycle's candidate aside,
    /// as failed tries do, so that the swaps after this one do not size and try it again; it
    /// is still dropped for the rest of this call. Never on a keeper's call.
    function _refusal(
        Cycle memory cycle,
        uint256 width,
        uint256 kind,
        address failed,
        bool quick
    ) internal {
        // A refusal that was not quick may have been starved: the pair is not set aside for
        // want of any venue this call, whatever the others were.
        if (!quick) {
            refusedPair = NOT_QUICK;
            return;
        }
        if (refusedPair == bytes32(0)) {
            refusedPair = keccak256(abi.encode(cycle.pool, cycle.pay, cycle.take));
            refusedWidth = width;
            refusedToken = failed == cycle.sellPool ? cycle.take : cycle.pay;
        }
        if (kind == KEEPER) return;
        if (failed != cycle.sellPool) {
            if (failed != cycle.buyPool) return;
        }
        _setAside(cycle, width);
    }

    /// @dev A first round whose tries failed with nothing the balancer saw, the pool manager
    /// not short, and a Metric venue in the cycle: that venue, the pool of the cycle's first
    /// trade if it is on Metric, else its Metric buy pool, is dropped for the rest of the call
    /// as a refusal that was not quick is, nothing set aside, on a keeper's call too, so that
    /// the pair's other venues are planned next instead of the same candidate on every call.
    /// The drops are bounded by `MAX_DROPS`, and no cycle has paid yet in a first round.
    function _unwitnessed(Cycle memory cycle, bool drained) internal returns (address drop) {
        if (drained) return address(0);
        // A zero whole gap: not the same as "no try was made". A non-zero first size is still
        // tried once, and too little budget for any try still drops the Metric pool, which
        // is harmless.
        if (_whole(cycle) == 0) return address(0);
        drop = _firstPool(cycle);
        if (drop == address(0)) drop = cycle.buyPool;
        if (drop != address(0)) refusedPair = NOT_QUICK;
    }

    /// @dev Sets aside the cycle's candidate, its two venues, not the pair: a venue whose
    /// cycles fail does not keep the pair from its other venues.
    function _setAside(Cycle memory cycle, uint256 width) internal {
        bytes32 key =
            _candidateKey(cycle.pool, cycle.pay, cycle.take, cycle.sellRoute, cycle.buyRoute);
        benches[key] = Bench(_benchEnd(cycle.pool), uint192(width));
        emit SetAside(cycle.pool, cycle.pay, cycle.take, width);
    }

    /// @dev When a bench written now ends: `BENCH_TIME` from now, or the start of the pool's
    /// next outflow window if that is sooner, so that a token a failed cycle left at its
    /// floor is tried again as the window rolls over and its new allowance is not left to
    /// whoever else is there. The pool's own window length and arithmetic: its window is
    /// `timestamp / OUTFLOW_WINDOW`.
    function _benchEnd(address pool) internal view returns (uint64) {
        uint256 length = IndexPool(pool).OUTFLOW_WINDOW();
        uint256 boundary = (block.timestamp / length + 1) * length;
        uint256 until = block.timestamp + BENCH_TIME;
        return uint64(until < boundary ? until : boundary);
    }

    function _balanced(Cycle memory cycle, uint256 profit) internal returns (uint256) {
        emit Balanced(cycle.pool, cycle.pay, cycle.take, cycle.spend, profit);
        return profit;
    }

    /// @dev Whether a gap is wide enough and its pair not set aside, and the cycle's limit.
    function _worthTrying(Cycle memory cycle, uint256 width) internal view returns (bool) {
        if (width == 0) return false;
        Limits memory limits = limitSet[cycle.pool];
        if (width < _floor(cycle.pool, limits.minimumGap)) return false;
        Bench memory bench = benches[keccak256(abi.encode(cycle.pool, cycle.pay, cycle.take))];
        if (block.timestamp < bench.until) {
            if (width / BENCH_ESCAPE < bench.gap) return false;
        }
        cycle.minimumProfit = limits.minimumProfit;
        return true;
    }

    /// @dev Never a gap smaller than twice the pool's own fee. The balancer pays that fee on
    /// its pool leg, so a narrower gap would mostly be tried, lose and be set aside.
    function _floor(address pool, uint256 minimumGap) internal view returns (uint256 floor) {
        floor = IndexPool(pool).swapFee() * FEE_FLOOR / WAD;
        if (minimumGap > floor) floor = minimumGap;
    }

    /// @dev One try at one size, undone by the caller unless it pays.
    function attempt(Cycle calldata cycle) external returns (uint256, uint256) {
        if (msg.sender != address(this)) revert NotSelf();
        // A cycle whose outside trades are all on Metric never touches the pool manager.
        if (!_usesPoolManager(cycle)) return _cycle(cycle);
        // Inside someone else's unlock the pool manager cannot be unlocked again: the cycle
        // runs in the balancer's own name and ends with its balances back at zero.
        if (poolManager.isUnlocked()) return _cycle(cycle);
        return abi.decode(poolManager.unlock(abi.encode(CYCLE, cycle)), (uint256, uint256));
    }

    /// @dev Only the pool manager calls back, and only for an unlock this contract opened.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        if (abi.decode(data[:32], (uint256)) == CYCLE) {
            (, Cycle memory cycle) = abi.decode(data, (uint256, Cycle));
            (uint256 profit, uint256 spent) = _cycle(cycle);
            return abi.encode(profit, spent);
        }
        // A payment was waiting with the pool manager locked: settle it and send exactly
        // what it credited back to the swap's caller, who paid it.
        (, address asset, address payer) = abi.decode(data, (uint256, address, address));
        uint256 paid = poolManager.settle();
        poolManager.take(Currency.wrap(asset), payer, paid);
        return "";
    }

    /// @dev Only the Metric pool being called may ask to be paid, once, during that call, and
    /// only in the token it was given. The pool has already sent what it sold: for the
    /// cycle's first trade, the rest of the cycle runs here, paid for with that.
    function metricOmmSwapCallback(int256 amount0, int256 amount1, bytes calldata data)
        external
    {
        if (msg.sender != metricPool) revert NotMetric();
        if (msg.sender == address(0)) revert NotMetric();
        metricPool = address(0);
        address input = metricInput;
        bytes32 tag = lostTag;
        (int256 owed, int256 sent) = metricZero ? (amount0, amount1) : (amount1, amount0);
        if (owed <= 0) revert Incomplete();
        if (sent >= 0) revert Incomplete();
        // The reordered shape: the index pool returned too little to pay for the units, so
        // this size lost (Low-1).
        uint256 held = metricHeld;
        if (held != 0) {
            if (uint256(owed) > held) revert Lost(~tag);
        }
        if (data.length != 0) {
            if (keccak256(data) != metricHash) revert NotMetric();
            metricHash = bytes32(0);
            // The rest of the cycle, in a call to itself, so that its failure, the size losing,
            // reads as that and not as Metric's (L-1).
            try this.carry(abi.decode(data, (Cycle)), uint256(-sent)) returns (uint256 got) {
                metricReceived = got;
            } catch {
                _reraiseInner(abi.decode(data, (Cycle)).buyPool, tag);
            }
            if (metricReceived <= uint256(owed)) revert Lost(~tag);
        }
        SafeTransferLib.safeTransfer(input, msg.sender, uint256(owed));
    }

    /// The gap the next call would see for this pair, and which way it runs. For front ends.
    function gap(address pool, address tokenA, address tokenB)
        external
        returns (uint256 size_, bool aIsCheap)
    {
        if (!factory.isPool(pool)) return (0, false);
        Cycle memory cycle;
        (cycle, size_,,) = _plan(pool, tokenA, tokenB, new address[](0), address(0));
        aIsCheap = size_ != 0 && cycle.take == tokenA;
    }

    /// @dev The rest of a Metric-first cycle, run from Metric's callback.
    function carry(Cycle calldata cycle, uint256 amount) external returns (uint256) {
        if (msg.sender != address(this)) revert NotSelf();
        return _onward(cycle, amount, true);
    }

    /// @dev A failure inside a Metric-first cycle's own work, `carry` failing for any reason,
    /// an out-of-gas included, is `Lost(tag)`: not certain, since it is not the size losing
    /// (the two sites that are raise `Lost(~tag)`). The cycle's second Metric venue refusing
    /// is passed on as that.
    function _reraiseInner(address inner, bytes32 tag) internal pure {
        if (inner != address(0)) {
            if (_revertedWith(MetricFailed.selector, 36)) {
                if (_named() == inner) revert MetricFailed(inner);
            }
        }
        revert Lost(tag);
    }

    /// @dev The caller check and the re-entry flag, then the work in a call to itself whose
    /// failure is ignored. The one thing that can make it revert is a pool manager short of
    /// what it owes the balancer before a swap: then the pool refuses the swap.
    function _enter(
        address pool,
        address tokenA,
        address tokenB,
        uint256 kind,
        address sender,
        uint256 cap
    ) internal returns (uint256 profit) {
        // Only the call right after the before-swap call that made it may read the record.
        quietPair = bytes32(0);
        bool busy = _entered();
        if (busy) {
            if (kind != BEFORE) return 0;
        }
        if (!factory.isPool(pool)) return 0;
        if (IndexPool(pool).hook() != address(this)) return 0;
        // A swap in a pool of this hook made from inside a callback during a balancer call,
        // for instance by a token of another pool being balanced, would find the hook busy
        // and skip it: it is refused (H-1).
        if (busy) revert IIndexHook.Blocked();
        if (gasleft() < ENTRY_GAS) return 0;
        _setEntered(1);
        bool drained;
        uint256 allowance = gasleft() - EXIT_GAS;
        if (allowance > cap) allowance = cap;
        try this.run{ gas: allowance }(pool, tokenA, tokenB, kind, sender) returns (
            uint256 earned, bool short
        ) {
            (profit, drained) = (earned, short);
        } catch { }
        _setEntered(0);
        if (drained) {
            if (kind == BEFORE) revert IIndexHook.Blocked();
        }
    }

    /// @dev The arbitrage hook's `_release`, with the swap's caller as the payer. A token
    /// marked as being paid to the pool manager is never called unless the balancer trades
    /// it; one it trades is marked again afterwards (`resync`), and a payment already
    /// waiting in it is credited to the caller. `go` is false only when a payment is
    /// waiting and there is no caller to credit, in `balance`.
    function _release(address pool, address unit, address payer)
        internal
        returns (address resync, bool go, bool stuck)
    {
        address synced = Currency.unwrap(poolManager.getSyncedCurrency());
        if (synced == address(0)) return (address(0), true, false);
        // Not called: it could revert, burn gas or misreport. Its mark is lost when a cycle
        // marks its own token, and whoever set it has their own transaction fail later.
        if (synced != unit) {
            if (!_holds(pool, synced)) return (address(0), true, false);
        }
        uint256 held = SafeTransferLib.balanceOf(synced, address(poolManager));
        if (held <= poolManager.getSyncedReserves()) return (synced, true, false);
        if (payer == address(0)) return (address(0), false, false);
        // Unlocked, the payment is settled in the caller's name; one the pool manager will
        // not settle (more than it can count) blocks, as one that cannot be sent back does.
        // Locked, it is sent back in an unlock of its own, given `RELEASE_GAS` and no more:
        // a payer whose token spends the gas of its receiver's transfer fails it, and is
        // blocked, rather than burning the allowance of a search it would then skip.
        if (poolManager.isUnlocked()) {
            try poolManager.settleFor(payer) { }
            catch {
                return (address(0), false, true);
            }
        } else {
            try poolManager.unlock{ gas: RELEASE_GAS }(abi.encode(RELEASE, synced, payer)) { }
            catch {
                return (address(0), false, true);
            }
        }
        return (synced, true, false);
    }

    /// @dev Marks the caller's token again, so that anything it pays in later still counts.
    function _resync(address resync) internal {
        if (resync != address(0)) poolManager.sync(Currency.wrap(resync));
    }

    /// @dev With a first size, which the plan left in `spend`: that size, then the whole
    /// gap, a half, a quarter and an eighth. Cut short with a seed, marked in `spend`: sizes
    /// spread from twice the seed to the whole gap, smallest first. Cut short with no seed:
    /// the fractions, smallest first. Each try is a call that is undone unless it pays, in
    /// the manner of the arbitrage hook's `_attempt`. `aside` is true only when every try
    /// failed and at least one was certain and none was anything else (`_try`). A pool
    /// manager that could not pay what it owed stops the tries, as no smaller size changes
    /// that; so does a Metric pool that would not trade.
    /// Both are recorded in `lastDrained` and `lastRefused`.
    function _tries(Cycle memory cycle) internal returns (uint256, bool aside) {
        if (cycle.spend & SEED != 0) {
            return _rising(cycle, sizer.spread(_whole(cycle), cycle.spend & ~SEED));
        }
        uint256 whole = _whole(cycle);
        uint256 first = cycle.spend;
        // The walk said nothing of the best size: dust that makes large sizes dear must not
        // starve the small ones, so the smallest goes first.
        if (first == 0) return _rising(cycle, [whole >> 3, whole >> 2, whole >> 1, whole]);
        uint256 total = gasleft() > END_GAS ? gasleft() - END_GAS : 0;
        uint256 budget = total;
        bool smallest;
        // 1 once a try was certain, 2 once one was not.
        uint256 seen;
        for (uint256 number; number < TRIES; number++) {
            if (budget < ATTEMPT_GAS) return (0, false);
            uint256 amount = number == 0 ? first : whole >> (number - 1);
            if (amount == 0) continue;
            if (smallest) {
                if (number != TRIES - 1) continue;
            }
            // No try may use more than half the budget, so one that runs out of gas leaves
            // a full share for the next size.
            uint256 stipend = budget < total / 2 ? budget : total / 2;
            cycle.spend = amount;
            uint256 available = gasleft();
            (uint256 profit, bool sure) = _try(cycle, stipend);
            if (profit != 0) return (profit, false);
            uint256 used = available - gasleft();
            if (lastDrained) return (0, false);
            if (lastRefused != address(0)) return (0, _quick(used, stipend));
            seen |= sure ? 1 : 2;
            // Scheduling reads `used`, which a chain may understate (see `_rising`): it can
            // try a size it would have skipped, and the budget bounds that.
            budget = used < budget ? budget - used : 0;
            // A try that ran out of gas deep down leaves each frame above it a 64th, so it
            // used most but not all of its stipend: after one that had a full share, only
            // the smallest is tried. This decides what is tried, never what is set aside.
            if (used < stipend - stipend / 16) continue;
            if (stipend == total / 2) smallest = true;
        }
        return (0, seen == 1);
    }

    /// @dev `sizes`, smallest first, each a call undone unless it pays, a size equal to the
    /// one before it skipped. A try that used nearly all its stipend may have run out of gas,
    /// and every larger size costs more: the tries stop there and nothing is set aside.
    function _rising(Cycle memory cycle, uint256[4] memory sizes)
        internal
        returns (uint256, bool)
    {
        uint256 total = gasleft() > END_GAS ? gasleft() - END_GAS : 0;
        uint256 budget = total;
        uint256 last;
        // Only what the balancer itself saw sets a candidate aside (`_try`): a failed try
        // sets it aside only if it was certain, and any try that was not, whatever its
        // reason, keeps it from being set aside. Under EIP-8037 a frame that reverts is
        // handed its state gas back, so `used` of a try that ran out of gas deep down can be
        // far under its stipend: it is read here for scheduling only.
        // 1 once a try was certain, 2 once one was not.
        uint256 seen;
        for (uint256 index; index < sizes.length; index++) {
            if (budget < ATTEMPT_GAS) return (0, false);
            uint256 amount = sizes[index];
            if (amount == 0) continue;
            if (amount == last) continue;
            last = amount;
            uint256 stipend = budget < total / 2 ? budget : total / 2;
            cycle.spend = amount;
            uint256 available = gasleft();
            (uint256 profit, bool sure) = _try(cycle, stipend);
            if (profit != 0) return (profit, false);
            uint256 used = available - gasleft();
            if (lastDrained) return (0, false);
            if (lastRefused != address(0)) return (0, _quick(used, stipend));
            seen |= sure ? 1 : 2;
            budget = used < budget ? budget - used : 0;
            if (used >= stipend - stipend / 16) return (0, false);
        }
        return (0, seen == 1);
    }

    /// @dev Whether a refusal was the venue's own and not for want of gas. `_reraiseMetric`
    /// names the venue for any failure inside its call, an out-of-gas included, so this is
    /// the one place gas is asked about: the refused try was given `FULL_TRY_GAS` and used
    /// under half its stipend (one that ran out several frames down can leave more than the
    /// 16th a failed try may).
    function _quick(uint256 used, uint256 stipend) internal pure returns (bool) {
        if (stipend < FULL_TRY_GAS) return false;
        return used < stipend / 2;
    }

    /// @dev One try, undone unless it pays. A pool manager short of what it owes, or a
    /// Metric pool that would not trade, is recorded for the round.
    function _try(Cycle memory cycle, uint256 stipend) internal returns (uint256, bool) {
        try this.attempt{ gas: stipend }(cycle) returns (uint256 profit, uint256 spent) {
            cycle.spend = spent;
            return (profit, false);
        } catch {
            if (_drained()) lastDrained = true;
            // A token could revert with any name: only the cycle's own Metric venues are
            // taken as refusing, and any other name is a try that failed like any other.
            address named = _refused();
            if (named != cycle.sellPool) {
                if (named != cycle.buyPool) named = address(0);
            }
            lastRefused = named;
            // Certain: the balancer raised it itself in the try's own frames, so it cannot be
            // an out-of-gas. `Unprofitable`: the size lost after its legs returned (a Metric
            // sold size's loss arrives as it, `_reraiseMetric`). `Incomplete`: a v4 venue
            // filled less than asked, or an amount was past what Metric takes; one raised
            // inside a Metric call arrives as `MetricFailed`. `OutflowLimit`: the index pool
            // computed from its own balances that the size would take a token below its
            // floor, a figure no gas changes. Any other failure may hide an out-of-gas, in a
            // wrapper that did not look into what it called.
            bool sure = _revertedWith(Unprofitable.selector, 4);
            if (!sure) sure = _revertedWith(Incomplete.selector, 4);
            if (!sure) sure = _revertedWith(IndexPool.OutflowLimit.selector, 4);
            return (0, sure);
        }
    }

    /// @dev Sell `spend` of `take` for units and the units for `pay`, on v4 or Metric, swap
    /// all of that `pay` for `take` in the index pool, paying its fee as any swapper does, pay
    /// the `spend` of `take` owed, and donate what is left to the pool. Every leg is exact
    /// input, and nothing is taken from the pool manager that it does not already owe. When
    /// the first trade is on Metric the rest runs inside its callback and Metric is paid at
    /// the end of it.
    function _cycle(Cycle memory cycle) internal returns (uint256 profit, uint256) {
        uint256 open = poolManager.getNonzeroDeltaCount();
        bool onMetric = _firstPool(cycle) != address(0);
        uint256 received;
        if (!onMetric) received = _v4First(cycle);
        if (onMetric) {
            received = _secondOnV4(cycle) ? _metricLast(cycle) : _metricFirst(cycle);
        }
        if (received <= cycle.spend) revert Unprofitable();
        profit = received - cycle.spend;
        uint256 worth = FixedPointMathLib.fullMulDiv(
            FixedPointMathLib.fullMulDiv(profit, cycle.worth, Q96), cycle.worth, Q96
        );
        if (worth < cycle.minimumProfit) revert Unprofitable();
        if (!onMetric) _pay(cycle.take, cycle.spend);
        // Counted from the pool manager, never from a token's balance: nothing is left owed
        // either way in any token of the cycle.
        _settled(cycle.take, 0);
        _settled(cycle.pay, 0);
        if (cycle.pay != cycle.unit) _settled(cycle.unit, 0);
        SafeTransferLib.safeApprove(cycle.take, cycle.pool, profit);
        IndexPool(cycle.pool).donate(cycle.take, profit);
        SafeTransferLib.safeApprove(cycle.take, cycle.pool, 0);
        if (poolManager.getNonzeroDeltaCount() != open) revert V4Read.Unsettled();
        return (profit, cycle.spend);
    }

    /// @dev The first trade on v4: the `take` sold stays owed to the pool manager until the
    /// end of the cycle.
    function _v4First(Cycle memory cycle) internal returns (uint256) {
        PoolKey memory first = cycle.take != cycle.unit ? cycle.sell : cycle.buy;
        uint256 amount = _exactIn(first, cycle.take, cycle.spend, cycle.edge);
        return _onward(cycle, amount, false);
    }

    /// @dev The first trade on Metric, carrying the cycle into its callback, where any second
    /// trade is on Metric too: no pool manager balance is involved.
    function _metricFirst(Cycle memory cycle) internal returns (uint256) {
        bool zero = cycle.take != cycle.unit ? cycle.sellZero : cycle.buyZero;
        // Only the cycle's own second Metric venue may be named from inside this call.
        if (cycle.take != cycle.unit) metricInner = cycle.buyPool;
        _metricSwap(_firstPool(cycle), cycle.take, cycle.spend, zero, false, abi.encode(cycle));
        return metricReceived;
    }

    /// @dev Whether `take` is sold on Metric and the units sold for `pay` on v4.
    function _secondOnV4(Cycle memory cycle) internal pure returns (bool) {
        if (cycle.take == cycle.unit) return false;
        if (cycle.pay == cycle.unit) return false;
        return cycle.buyPool == address(0);
    }

    /// @dev Metric first, v4 second, run the other way round so that the take is outside
    /// Metric's call: the v4 trade on credit, the `pay` it leaves owed taken, the index pool,
    /// then exactly the units owed bought from Metric with `take`, and settled. A shortage
    /// at the take is then a drain, as anywhere else. The units are what Metric's reading
    /// gives for `spend`; `spend` becomes what Metric really asked.
    function _metricLast(Cycle memory cycle) internal returns (uint256 received) {
        uint256 units = sizer.metricOut(cycle.sellBook, cycle.take < cycle.unit, cycle.spend);
        // A reading that gives nothing for the size is the venue's failure: it is dropped.
        if (units == 0) revert MetricFailed(cycle.sellPool);
        uint256 amount = _exactIn(cycle.buy, cycle.unit, units, cycle.edge);
        _takeOwed(cycle.pay, amount);
        received = _poolLeg(cycle, amount);
        metricHeld = received;
        cycle.spend = _metricSwap(cycle.sellPool, cycle.take, units, cycle.sellZero, true, "");
        metricHeld = 0;
        _pay(cycle.unit, units);
    }

    /// @dev From the first trade's output, held or owed by the pool manager: the second
    /// trade if there is one, then the `pay` in hand, then the index pool.
    function _onward(Cycle memory cycle, uint256 amount, bool held) internal returns (uint256) {
        bool second = cycle.take != cycle.unit;
        if (second) second = cycle.pay != cycle.unit;
        if (second) (amount, held) = _second(cycle, amount, held);
        if (!held) _takeOwed(cycle.pay, amount);
        return _poolLeg(cycle, amount);
    }

    /// @dev Units for `pay`. Metric is paid from units in hand; v4 is paid from units in
    /// hand straight after, or nets against units the pool manager owes.
    function _second(Cycle memory cycle, uint256 amount, bool held)
        internal
        returns (uint256, bool)
    {
        if (cycle.buyPool != address(0)) {
            if (!held) _takeOwed(cycle.unit, amount);
            return
                (_metricSwap(cycle.buyPool, cycle.unit, amount, cycle.buyZero, false, ""), true);
        }
        uint256 out = _exactIn(cycle.buy, cycle.unit, amount, cycle.edge);
        if (held) _pay(cycle.unit, amount);
        return (out, false);
    }

    /// @dev A swap on Metric of exactly `amount` in, or exactly `amount` out (`exactOut`),
    /// filled in full or not at all. Returns what came out, or for an exact output what was
    /// paid in. Whatever goes wrong inside it, the callback's work included, is Metric's
    /// failure, named by the pool, and only fails the try.
    function _metricSwap(
        address pool,
        address input,
        uint256 amount,
        bool zero,
        bool exactOut,
        bytes memory data
    ) internal returns (uint256) {
        if (amount > uint256(uint128(type(int128).max))) revert Incomplete();
        (metricPool, metricInput, metricZero) = (pool, input, zero);
        metricHash = data.length != 0 ? keccak256(data) : bytes32(0);
        address inner = metricInner;
        metricInner = address(0);
        lostTag = keccak256(abi.encode(gasleft(), metricHash, pool));
        int128 specified = int128(uint128(amount));
        uint128 limit = zero ? 0 : type(uint128).max;
        int128 paid;
        int128 got;
        try IMetricPool(pool)
            .swap(
                address(this), zero, exactOut ? -specified : specified, limit, data, ""
            ) returns (
            int128 amount0, int128 amount1
        ) {
            (paid, got) = zero ? (amount0, amount1) : (amount1, amount0);
        } catch {
            _reraiseMetric(pool, inner);
        }
        // A pool that never asked to be paid did not trade, and a partial fill is Metric's
        // failure too.
        if (metricPool != address(0)) revert MetricFailed(pool);
        if (paid <= 0) revert MetricFailed(pool);
        if (got >= 0) revert MetricFailed(pool);
        // Negating the most negative amount would panic, and a panic is no refusal.
        if (got == type(int128).min) revert MetricFailed(pool);
        if (exactOut) {
            if (got != -specified) revert MetricFailed(pool);
            return uint256(uint128(paid));
        }
        if (paid != specified) revert MetricFailed(pool);
        return uint256(uint128(-got));
    }

    /// @dev The index pool leg: all of `amount` of `pay` in, exact input, at the pool's fee.
    /// The hook's call is not hooked again.
    function _poolLeg(Cycle memory cycle, uint256 amount) internal returns (uint256 received) {
        SafeTransferLib.safeApprove(cycle.pay, cycle.pool, amount);
        (, received) = IndexPool(cycle.pool)
            .swap(cycle.pay, cycle.take, amount, true, 0, address(this), block.timestamp);
        SafeTransferLib.safeApprove(cycle.pay, cycle.pool, 0);
    }

    /// @dev Pays what a v4 venue is owed, as the arbitrage hook pays Core's redemption:
    /// sync, transfer, settle, checking that exactly that much was credited.
    function _pay(address asset, uint256 amount) internal {
        poolManager.sync(Currency.wrap(asset));
        SafeTransferLib.safeTransfer(asset, address(poolManager), amount);
        if (poolManager.settle() != amount) revert V4Read.InvalidDelta();
    }

    function _exactIn(PoolKey memory venue, address input, uint256 amount, uint256 edge)
        internal
        returns (uint256 received)
    {
        bool zeroForOne = Currency.unwrap(venue.currency0) == input;
        (uint160 price,,,) = poolManager.getSlot0(venue.toId());
        uint160 limit = V4Read._limitFrom(price, zeroForOne, edge);
        uint256 spent;
        (spent, received) = V4Read._trade(poolManager, venue, input, -int256(amount), limit);
        if (spent != amount) revert Incomplete();
    }

    /// @dev What a failed Metric swap means. Only two answers of the balancer's own are
    /// passed on through Metric's call: the size losing, and the cycle's second Metric venue
    /// refusing. Everything else is this pool's failure. So nothing inside Metric's call can
    /// ever reach the caller as `Drained`.
    function _reraiseMetric(address pool, address inner) internal view {
        if (_revertedWith(Lost.selector, 36)) {
            bytes32 word = _word();
            if (word == lostTag) revert Lost(lostTag);
            // The size lost after its legs returned: certain, the balancer saw it (the
            // value is derived from the tag, which the Metric pool cannot read from this
            // contract's storage; it could learn it by probing the callback, which is worth
            // only its own candidate's set-aside).
            if (word == ~lostTag) revert Unprofitable();
        }
        if (inner != address(0)) {
            if (_revertedWith(MetricFailed.selector, 36)) {
                if (_named() == inner) revert MetricFailed(inner);
            }
        }
        revert MetricFailed(pool);
    }

    /// @dev The address argument of the last call's 36-byte revert.
    function _named() internal pure returns (address) {
        return address(uint160(uint256(_word())));
    }

    /// @dev The 32-byte argument of the last call's 36-byte revert.
    function _word() internal pure returns (bytes32 word) {
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            returndatacopy(ptr, 4, 32)
            word := mload(ptr)
        }
    }

    /// @dev The Metric pool of the cycle's first trade, zero if it is on v4. The first trade
    /// sells `take` for units, or, when `take` is the unit, units for `pay`.
    function _firstPool(Cycle memory cycle) internal pure returns (address) {
        return cycle.take != cycle.unit ? cycle.sellPool : cycle.buyPool;
    }

    function _usesPoolManager(Cycle memory cycle) internal pure returns (bool) {
        if (cycle.take != cycle.unit) {
            if (cycle.sellPool == address(0)) return true;
        }
        if (cycle.pay != cycle.unit) {
            if (cycle.buyPool == address(0)) return true;
        }
        return false;
    }

    /// @dev Exactly what the pool manager owes the balancer in `asset`, and no more.
    function _takeOwed(address asset, uint256 amount) internal {
        _settled(asset, int256(amount));
        _take(asset, amount);
    }

    /// @dev Only what the balancer is owed, checked against what the pool manager holds. A
    /// shortage reverts `Drained`: an honest pool manager always holds what it owes.
    function _take(address asset, uint256 amount) internal {
        V4Read._funded(poolManager, Currency.wrap(asset), amount, false);
        poolManager.take(Currency.wrap(asset), address(this), amount);
    }

    function _settled(address asset, int256 expected) internal view {
        int256 held = poolManager.currencyDelta(address(this), Currency.wrap(asset));
        if (held != expected) revert V4Read.Unsettled();
    }

    /// @dev The cheaper side of the pair and everything a try needs, with the cycle's gap
    /// as a price (WAD), the walk's size for it, and whether gas ran short of sizing every
    /// candidate, planned by `IndexPlanner` on this contract's storage. A failure in it is
    /// passed on unchanged, as it would be were the planning done here, except in a further
    /// round (`want` set): there it is nothing more to do, so that the cycles that paid stand.
    function _plan(
        address pool,
        address tokenA,
        address tokenB,
        address[] memory skip,
        address want
    ) internal returns (Cycle memory none, uint256, uint256, bool) {
        (bool ok, bytes memory data) = planner.delegatecall(
            abi.encodeCall(IndexPlanner.plan, (pool, tokenA, tokenB, skip, sizer))
        );
        if (!ok) {
            if (want != address(0)) return (none, 0, 0, false);
            assembly ("memory-safe") {
                revert(add(data, 0x20), mload(data))
            }
        }
        return abi.decode(data, (Cycle, uint256, uint256, bool));
    }

    /// @dev The Metric pool named by the last try's `MetricFailed`, or zero. Only the first
    /// 36 bytes of what the try returned are read.
    function _refused() internal pure returns (address) {
        if (_revertedWith(MetricFailed.selector, 36)) return _named();
        return address(0);
    }

    /// @dev Whether the last try failed because the pool manager was short of something it
    /// owed the balancer. That is a drain, not a fault of the pair, so it is never set aside.
    /// Only the first four bytes of what the try returned are read.
    function _drained() internal pure returns (bool) {
        return _revertedWith(V4Read.Drained.selector, 4);
    }

    function _entered() internal view returns (bool entered) {
        uint256 slot = ENTERED_SLOT;
        assembly ("memory-safe") {
            entered := tload(slot)
        }
    }

    function _setEntered(uint256 value) internal {
        uint256 slot = ENTERED_SLOT;
        assembly ("memory-safe") {
            tstore(slot, value)
        }
    }
}
