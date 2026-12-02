// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { StateLibrary } from "v4-core/libraries/StateLibrary.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "v4-core/types/PoolId.sol";
import { SizingWalk } from "../arbitrage/lib/SizingWalk.sol";
import { V4Read } from "../arbitrage/lib/V4Read.sol";
import { IndexPool } from "./IndexPool.sol";
import { IndexPoolFactory } from "./IndexPoolFactory.sol";
import { Cycle, IndexCycle, IndexSizer } from "./IndexSizer.sol";
import { IndexMetric } from "./IndexMetric.sol";
import { IndexBalancerState } from "./IndexBalancerState.sol";

/// @notice The index balancer's planning: which way a pair's gap runs, how wide it is, and
/// the venues a cycle closing it would use. The balancer reaches this code by delegatecall,
/// so it runs on the balancer's storage; called directly it reads its own, which is empty,
/// and plans nothing. Kept apart so the balancer fits in 24,576 bytes.
contract IndexPlanner is IndexBalancerState {
    using PoolIdLibrary for PoolKey;

    /// A token's best venue each way: what one unit of it sells for (`bid`, square-root
    /// units per token after fees), what one unit buys of it (`ask`, square-root tokens per
    /// unit after fees), the mid price of the `bid` venue, and the two routes.
    struct Quote {
        uint256 bid;
        uint256 ask;
        uint256 worth;
        uint256 bidRoute;
        uint256 askRoute;
        uint256[5] bidBook;
        uint256[5] askBook;
    }

    /// Both tokens' routes and what was read of each: a v4 state word, a Metric reading,
    /// and for a v4 venue that was read its pool id.
    struct Readings {
        uint256[] routes;
        address[] owners;
        bytes32[] words;
        uint256[5][] books;
        bytes32[] ids;
    }

    /// Every candidate cycle of a pair and the one chosen so far. `read` is every route's
    /// reading, `tokenA`'s routes being the first `countA`. `bestA` and `bestB` are each
    /// token's best prices, for the widest gap. `listA` and `listB` hold one quote per route
    /// of each token in the creator's order, or the unit's own price alone, built only when
    /// some pair may clear the floor. `base` is the cycle laid out with `tokenA` taken,
    /// before any venue. `listed` counts the candidates that cleared the floor, and `sized`
    /// those this plan sized. `chosen` is the candidate predicting most, `value` its
    /// prediction counted in `tokenA` at the index pool's price, `amount` its size and
    /// `width` its gap; `cut` is the best of those whose sizing was cut short, by prediction
    /// (`cutValue`, counted as `value` is) and then by gap (`cutWidth`).
    struct Search {
        Cycle base;
        Quote bestA;
        Quote bestB;
        Quote[] listA;
        Quote[] listB;
        IndexSizer sizer;
        uint256 floor;
        uint256 minimumProfit;
        uint256 rateBA;
        uint256 rateAB;
        uint256 listed;
        uint256 sized;
        bool short;
        uint256 value;
        uint256 amount;
        uint256 width;
        Cycle chosen;
        uint256 cutValue;
        uint256 cutWidth;
        Cycle cut;
        Readings read;
        uint256 countA;
    }

    /// @dev The arbitrage hook's square-root gap beyond which a venue is broken, not cheap.
    /// The edge is the cycle's square-root rate less one, so the cycle's price ratio is
    /// `(1 + edge)²`: at 4 that is 25x, a price gap of 24.
    uint256 internal constant MAX_EDGE = 4e18;
    uint256 internal constant WAD = V4Read.WAD;
    uint256 internal constant Q96 = V4Read.Q96;
    uint256 internal constant Q192 = V4Read.Q192;
    uint256 internal constant MAX_CYCLE_RATE = SizingWalk.MAX_CYCLE_RATE;
    /// @dev The most a Metric price read may use. A real read costs about 104,000 the first
    /// time in a transaction.
    uint256 internal constant METRIC_READ_GAS = 300_000;
    /// @dev A v4 pool's in-range liquidity sits this many slots after its state word.
    uint256 internal constant LIQUIDITY_OFFSET = 3;

    constructor(IPoolManager poolManager_, IndexPoolFactory factory_, IndexMetric metric_)
        IndexBalancerState(poolManager_, factory_, metric_)
    { }

    /// @notice The cycle the walk predicts pays most, at least the pool's `minimumProfit`,
    /// with its gap as a price (WAD) and the walk's size for it (`first`), the Metric pools in
    /// `skip` left out. With none, the widest-gapped candidate whose sizing was cut short,
    /// with no size, for the fallback sizes. A candidate whose sizing was complete and
    /// predicts too little is dead: if every candidate is dead or set aside, nothing is
    /// planned. With no candidate at all, the widest gap, under the floor, as a reading.
    /// `short` when gas ran out before every candidate was sized: then nothing is planned and
    /// nothing set aside.
    function plan(
        address pool,
        address tokenA,
        address tokenB,
        address[] memory skip,
        IndexSizer sizer
    ) external returns (Cycle memory cycle, uint256 found, uint256 first, bool short) {
        quietWidth = 0;
        address unit = units[pool];
        if (unit == address(0)) return (cycle, 0, 0, false);
        if (tokenA == tokenB) return (cycle, 0, 0, false);
        cycle.pool = pool;
        cycle.unit = unit;
        cycle.take = tokenA;
        cycle.pay = tokenB;
        if (!_state(cycle)) return (cycle, 0, 0, false);
        Search memory search = _quotes(cycle, skip);
        search.sizer = sizer;
        _choose(search);
        if (search.short) return (cycle, 0, 0, true);
        if (search.chosen.pool != address(0)) {
            return (_figured(search.chosen), search.width, search.amount, false);
        }
        if (search.cut.pool != address(0)) {
            return (_figured(search.cut), search.cutWidth, 0, false);
        }
        if (search.listed != 0) return (cycle, 0, 0, false);
        uint256 reading = _orient(cycle, search.bestA, search.bestB);
        if (reading != 0) _figured(cycle);
        return (cycle, reading, 0, false);
    }

    /// @dev The limits of a cycle that is to be tried, kept with it for the balancer: what
    /// it may take out in one cycle, and what closes the whole gap.
    function _figured(Cycle memory cycle) internal pure returns (Cycle memory) {
        cycle.most = IndexCycle._mostTaken(cycle);
        cycle.gap = IndexCycle._gapTaken(cycle);
        return cycle;
    }

    /// @dev Turns a cycle laid out with `tokenA` taken out the way its gap runs, if either
    /// way has one, and gives it its venues.
    function _orient(Cycle memory cycle, Quote memory quoteA, Quote memory quoteB)
        internal
        pure
        returns (uint256)
    {
        uint256 rateBA =
            _root(cycle.balanceTake * cycle.weightPay, cycle.balancePay * cycle.weightTake);
        uint256 rateAB =
            _root(cycle.balancePay * cycle.weightTake, cycle.balanceTake * cycle.weightPay);
        (uint256 gapA,) = _gap(rateBA, quoteA.bid, quoteB.ask);
        (uint256 gapB,) = _gap(rateAB, quoteB.bid, quoteA.ask);
        if (gapA == 0) {
            if (gapB == 0) return 0;
        }
        if (gapA > gapB) return _lay(cycle, false, rateBA, quoteA, quoteB);
        return _lay(cycle, true, rateAB, quoteB, quoteA);
    }

    /// @dev Lays out a cycle with `tokenA` taken, or `swapped` round, on the venues of
    /// `taken` and `paid`, and returns its gap. `rate` is the pool's for that way round.
    function _lay(
        Cycle memory cycle,
        bool swapped,
        uint256 rate,
        Quote memory taken,
        Quote memory paid
    ) internal pure returns (uint256 found) {
        if (swapped) {
            (cycle.take, cycle.pay) = (cycle.pay, cycle.take);
            (cycle.balanceTake, cycle.balancePay) = (cycle.balancePay, cycle.balanceTake);
            (cycle.weightTake, cycle.weightPay) = (cycle.weightPay, cycle.weightTake);
        }
        (found, cycle.edge) = _gap(rate, taken.bid, paid.ask);
        cycle.rate = rate;
        _venues(cycle, taken, paid);
    }

    /// @dev Sizes the candidates in the creator's order, by the sum of the two routes'
    /// positions; at each sum `tokenA` taken before `tokenB`, then the selling route's
    /// position lowest first. With a Metric venue locked the call is a drain, and nothing
    /// is sized.
    function _choose(Search memory search) internal {
        if (metricLocked) return;
        Cycle memory base = search.base;
        search.rateBA =
            _root(base.balanceTake * base.weightPay, base.balancePay * base.weightTake);
        search.rateAB =
            _root(base.balancePay * base.weightTake, base.balanceTake * base.weightPay);
        // In line both ways at the best prices, every pair is: nothing more is read. The
        // floor is read only past that.
        if (_under(search.rateBA, search.bestA.bid, search.bestB.ask, 1)) {
            if (_under(search.rateAB, search.bestB.bid, search.bestA.ask, 1)) {
                return _quiet(search);
            }
        }
        _limits(search);
        if (_under(search.rateBA, search.bestA.bid, search.bestB.ask, search.floor)) {
            if (_under(search.rateAB, search.bestB.bid, search.bestA.ask, search.floor)) {
                return _quiet(search);
            }
        }
        (Readings memory read, uint256 countA) = (search.read, search.countA);
        search.listA = _list(base.take, base.unit, read, 0, countA, search.bestA);
        search.listB =
            _list(base.pay, base.unit, read, countA, read.routes.length, search.bestB);
        if (search.listA.length == 0) return;
        if (search.listB.length == 0) return;
        uint256 sums = search.listA.length + search.listB.length - 1;
        for (uint256 sum; sum < sums; sum++) {
            for (uint256 sell; sell <= sum; sell++) {
                _candidate(search, false, sell, sum - sell);
            }
            for (uint256 sell; sell <= sum; sell++) {
                _candidate(search, true, sell, sum - sell);
            }
        }
    }

    /// @dev Records that the pair is in line past any doubt, every pair of its venues under
    /// the floor both ways, with its widest gap either way, for the balancer's check after a
    /// swap. A pool price outside the band the arithmetic is safe in is no such reading: a
    /// small move could bring it back with a gap.
    function _quiet(Search memory search) internal {
        if (search.rateBA == 0) return;
        if (search.rateAB == 0) return;
        (uint256 one,) = _gap(search.rateBA, search.bestA.bid, search.bestB.ask);
        (uint256 other,) = _gap(search.rateAB, search.bestB.bid, search.bestA.ask);
        quietWidth = (one > other ? one : other) + 1;
    }

    /// @dev Sizes one candidate if its gap clears the floor and escapes its benches. Gas too
    /// short to size it stops the search: a comparison cut short never picks a venue.
    function _candidate(Search memory search, bool swapped, uint256 sell, uint256 buy)
        internal
        view
    {
        if (search.short) return;
        Quote[] memory taken = swapped ? search.listB : search.listA;
        Quote[] memory paid = swapped ? search.listA : search.listB;
        if (sell >= taken.length) return;
        if (buy >= paid.length) return;
        uint256 rate = swapped ? search.rateAB : search.rateBA;
        (uint256 width,) = _gap(rate, taken[sell].bid, paid[buy].ask);
        if (width == 0) return;
        if (width < search.floor) return;
        search.listed++;
        if (_benched(search.base, swapped, width, taken[sell].bidRoute, paid[buy].askRoute)) {
            return;
        }
        // A pair of venues cannot show a gap both ways round, so a plan has at most nine
        // candidates and this never leaves one out.
        if (search.sized == MAX_SIZED) return;
        if (gasleft() < SIZING_GAS + SIZING_RESERVE) {
            search.short = true;
            return;
        }
        search.sized++;
        Cycle memory cycle = _copy(search.base);
        _lay(cycle, swapped, rate, taken[sell], paid[buy]);
        _size(search, cycle, width, swapped);
    }

    /// @dev Whether the candidate is set aside, by its own bench or by its pair's, and its
    /// gap does not escape it, as `_worthTrying` reads a bench. Read before the candidate is
    /// laid out, so that a set-aside candidate costs little.
    function _benched(
        Cycle memory base,
        bool swapped,
        uint256 width,
        uint256 sellRoute,
        uint256 buyRoute
    ) internal view returns (bool) {
        (address pay, address take) = swapped ? (base.take, base.pay) : (base.pay, base.take);
        bytes32 own = _candidateKey(base.pool, pay, take, sellRoute, buyRoute);
        if (_keeps(benches[own], width)) return true;
        return _keeps(benches[keccak256(abi.encode(base.pool, pay, take))], width);
    }

    function _keeps(Bench memory bench, uint256 width) internal view returns (bool) {
        if (block.timestamp >= bench.until) return false;
        return width / BENCH_ESCAPE < bench.gap;
    }

    /// @dev One sizing. A prediction worth at least `minimumProfit` is kept if it is the
    /// most so far. Otherwise a sizing that failed or was cut short leaves the candidate to
    /// the fallback sizes (`_keepCut`); a complete one leaves it dead.
    function _size(Search memory search, Cycle memory cycle, uint256 width, bool swapped)
        internal
        view
    {
        uint256 amount;
        uint256 predicted;
        bool cut = true;
        try search.sizer.size{ gas: SIZING_GAS }(cycle) returns (
            uint256 found, uint256 more, bool short
        ) {
            (amount, predicted, cut) = (found, more, short);
        } catch { }
        // `tokenB`'s profit counted in `tokenA` at the index pool's own price, never a venue's.
        uint256 value = predicted;
        if (swapped) {
            value = FixedPointMathLib.fullMulDiv(
                FixedPointMathLib.fullMulDiv(predicted, search.rateBA, Q96), search.rateBA, Q96
            );
        }
        if (!_enough(cycle, predicted, search.minimumProfit)) {
            // A walk cut short gives its size as a seed for the fallback sizes, in `spend`.
            cycle.spend = amount;
            if (cut) _keepCut(search, cycle, width, value);
            return;
        }
        if (search.chosen.pool != address(0)) {
            if (value <= search.value) return;
        }
        (search.value, search.amount) = (value, amount);
        (search.width, search.chosen) = (width, cycle);
    }

    /// @dev Keeps a candidate whose sizing was cut short if it predicts more than the one kept,
    /// or as much with a wider gap: a wide quoted gap alone never outranks a prediction.
    function _keepCut(Search memory search, Cycle memory cycle, uint256 width, uint256 value)
        internal
        pure
    {
        if (search.cut.pool != address(0)) {
            if (value < search.cutValue) return;
            if (value == search.cutValue) {
                if (width <= search.cutWidth) return;
            }
        }
        (search.cutValue, search.cutWidth, search.cut) = (value, width, cycle);
    }

    /// @dev Whether a prediction is above zero and worth at least `minimumProfit`, counted in
    /// units as the balancer's `_cycle` counts a profit.
    function _enough(Cycle memory cycle, uint256 predicted, uint256 minimumProfit)
        internal
        pure
        returns (bool)
    {
        if (predicted == 0) return false;
        uint256 worth = FixedPointMathLib.fullMulDiv(
            FixedPointMathLib.fullMulDiv(predicted, cycle.worth, Q96), cycle.worth, Q96
        );
        return worth >= minimumProfit;
    }

    /// @dev Whether no pair of venues one way round can have a gap of `floor`: the best
    /// prices that way give a narrower one. A gap of zero because the best prices are broken
    /// (past `MAX_CYCLE_RATE` or `MAX_EDGE`) says nothing of the other pairs, so it is not.
    function _under(uint256 rate, uint256 bid, uint256 ask, uint256 floor)
        internal
        pure
        returns (bool)
    {
        (uint256 width,) = _gap(rate, bid, ask);
        if (width != 0) return width < floor;
        if (rate == 0) return true;
        if (bid == 0) return true;
        if (ask == 0) return true;
        uint256 half = FixedPointMathLib.fullMulDiv(rate, bid, Q96);
        if (half > MAX_CYCLE_RATE) return false;
        return FixedPointMathLib.fullMulDiv(half, ask, Q96) <= Q96;
    }

    /// @dev A new cycle with the pair's state and no venue.
    function _copy(Cycle memory base) internal pure returns (Cycle memory cycle) {
        (cycle.pool, cycle.unit) = (base.pool, base.unit);
        (cycle.take, cycle.pay) = (base.take, base.pay);
        (cycle.balanceTake, cycle.balancePay) = (base.balanceTake, base.balancePay);
        (cycle.weightTake, cycle.weightPay) = (base.weightTake, base.weightPay);
    }

    /// @dev The balancer's floor, twice the pool's fee or the creator's `minimumGap` if more,
    /// and the creator's `minimumProfit`.
    function _limits(Search memory search) internal view {
        address pool = search.base.pool;
        Limits memory limits = limitSet[pool];
        uint256 floor = IndexPool(pool).swapFee() * FEE_FLOOR / WAD;
        if (limits.minimumGap > floor) floor = limits.minimumGap;
        (search.floor, search.minimumProfit) = (floor, limits.minimumProfit);
    }

    function _venues(Cycle memory cycle, Quote memory taken, Quote memory paid) internal pure {
        uint256 sell = taken.bidRoute;
        uint256 buy = paid.askRoute;
        if (sell & METRIC_FLAG == 0) cycle.sell = _key(cycle.take, cycle.unit, sell);
        if (sell & METRIC_FLAG != 0) {
            (cycle.sellPool, cycle.sellBook) = (address(uint160(sell)), taken.bidBook);
            // Its input is `take`: the pool's token0 when the route's token is.
            cycle.sellZero = sell & TOKEN_FIRST != 0;
        }
        if (buy & METRIC_FLAG == 0) cycle.buy = _key(cycle.pay, cycle.unit, buy);
        if (buy & METRIC_FLAG != 0) {
            (cycle.buyPool, cycle.buyBook) = (address(uint160(buy)), paid.askBook);
            // Its input is the unit: the pool's token0 when the route's token is not.
            cycle.buyZero = buy & TOKEN_FIRST == 0;
        }
        cycle.worth = taken.worth;
        cycle.askRate = paid.ask;
        (cycle.sellRoute, cycle.buyRoute) = (sell, buy);
    }

    /// @dev The two tokens' balances and weights, `take` as laid out being `tokenA`. A
    /// balance too large for the sizing arithmetic, or a pool that cannot be read, is
    /// nothing to balance.
    function _state(Cycle memory cycle) internal view returns (bool) {
        address[] memory list = IndexPool(cycle.pool).tokens();
        uint256 indexA = list.length;
        uint256 indexB = list.length;
        for (uint256 index; index < list.length; index++) {
            if (list[index] == cycle.take) indexA = index;
            if (list[index] == cycle.pay) indexB = index;
        }
        if (indexA == list.length) return false;
        if (indexB == list.length) return false;
        // `balances` refuses to be read while the pool is mid-swap.
        try IndexPool(cycle.pool).balances() returns (uint256[] memory held) {
            (cycle.balanceTake, cycle.balancePay) = (held[indexA], held[indexB]);
        } catch {
            return false;
        }
        uint256[] memory weights = IndexPool(cycle.pool).weights();
        (cycle.weightTake, cycle.weightPay) = (weights[indexA], weights[indexB]);
        if (cycle.balanceTake == 0) return false;
        if (cycle.balancePay == 0) return false;
        if (cycle.balanceTake > type(uint128).max) return false;
        return cycle.balancePay <= type(uint128).max;
    }

    /// @dev Both tokens' venues: every v4 venue's price and liquidity in one call to the pool
    /// manager, and each Metric venue by its own call.
    function _quotes(Cycle memory base, address[] memory skip)
        internal
        returns (Search memory search)
    {
        (address pool, address unit) = (base.pool, base.unit);
        (address tokenA, address tokenB) = (base.take, base.pay);
        uint256[] memory routesA = tokenA == unit ? new uint256[](0) : live[pool][tokenA];
        uint256[] memory routesB = tokenB == unit ? new uint256[](0) : live[pool][tokenB];
        uint256 countA = routesA.length;
        Readings memory read;
        read.routes = new uint256[](countA + routesB.length);
        read.owners = new address[](read.routes.length);
        for (uint256 index; index < read.routes.length; index++) {
            bool isA = index < countA;
            read.owners[index] = isA ? tokenA : tokenB;
            read.routes[index] = isA ? routesA[index] : routesB[index - countA];
        }
        _prices(read, unit, skip);
        search.base = base;
        search.bestA = _best(tokenA, unit, read, 0, countA);
        search.bestB = _best(tokenB, unit, read, countA, read.routes.length);
        (search.read, search.countA) = (read, countA);
    }

    /// @dev One quote per route from `start` to `end`, each its own venue both ways, or the
    /// unit's own price alone. With one route or none to choose from, `best` is the list.
    function _list(
        address token,
        address unit,
        Readings memory read,
        uint256 start,
        uint256 end,
        Quote memory best
    ) internal pure returns (Quote[] memory list) {
        // The unit's own price, or a token's one route, is its best quote already.
        bool one = end - start == 1;
        if (token == unit) one = true;
        if (one) {
            list = new Quote[](1);
            list[0] = best;
            return list;
        }
        list = new Quote[](end - start);
        for (uint256 index = start; index < end; index++) {
            _consider(list[index - start], read, index, token < unit);
        }
    }

    /// @dev Every route's price as a v4 state word, each Metric route's whole reading, and
    /// each v4 route's id. A Metric venue dropped earlier in this call has no price.
    function _prices(Readings memory read, address unit, address[] memory skip) internal {
        uint256 count = read.routes.length;
        read.words = new bytes32[](count);
        read.books = new uint256[5][](count);
        read.ids = new bytes32[](count);
        bytes32[] memory slots = new bytes32[](2 * count);
        uint256 plain;
        for (uint256 index; index < count; index++) {
            uint256 word = read.routes[index];
            if (word & METRIC_FLAG != 0) {
                if (_skipped(skip, address(uint160(word)))) continue;
                read.words[index] =
                    _metricWord(read.owners[index], unit, word, read.books[index]);
                continue;
            }
            PoolId id = _key(read.owners[index], unit, word).toId();
            read.ids[index] = PoolId.unwrap(id);
            bytes32 slot = StateLibrary._getPoolStateSlot(id);
            slots[plain++] = slot;
            slots[plain++] = bytes32(uint256(slot) + LIQUIDITY_OFFSET);
        }
        _fill(read, slots, plain);
    }

    /// @dev The v4 venues' state words and liquidity, read in one call, in the order their
    /// ids were set. A venue with no liquidity in range has no price.
    function _fill(Readings memory read, bytes32[] memory slots, uint256 plain) internal view {
        if (plain == 0) return;
        assembly ("memory-safe") {
            mstore(slots, plain)
        }
        bytes32[] memory loaded = poolManager.extsload(slots);
        uint256 next;
        for (uint256 index; index < read.words.length; index++) {
            if (read.ids[index] == bytes32(0)) continue;
            uint256 state = uint256(loaded[next]);
            uint256 liquidity = uint128(uint256(loaded[next + 1]));
            next += 2;
            uint256 price = uint160(state);
            if (liquidity == 0) continue;
            if (price == 0) continue;
            read.words[index] = bytes32(state);
        }
    }

    /// @dev A Metric venue read as a v4 state word (its price, and its fee where a v4 pool
    /// keeps its own), with the whole reading kept for sizing. No price if the read fails or
    /// shows no liquidity.
    function _metricWord(address token, address unit, uint256 word, uint256[5] memory book)
        internal
        returns (bytes32)
    {
        address low = token < unit ? token : unit;
        try metric.read{ gas: METRIC_READ_GAS }(address(uint160(word)), low) returns (
            uint256[5] memory answer
        ) {
            for (uint256 index; index < 5; index++) {
                book[index] = answer[index];
            }
            if (answer[2] == 0) return bytes32(0);
            return bytes32(answer[0] | answer[1] << 208);
        } catch {
            if (_revertedWith(IndexMetric.Locked.selector, 4)) metricLocked = true;
            return bytes32(0);
        }
    }

    /// @dev The arbitrage hook's comparison of prices after fees: the best venue each way,
    /// of either kind, among the routes from `start` to `end`. The unit is its own price,
    /// and needs no venue.
    function _best(
        address token,
        address unit,
        Readings memory read,
        uint256 start,
        uint256 end
    ) internal pure returns (Quote memory quote) {
        if (token == unit) {
            (quote.bid, quote.ask, quote.worth) = (Q96, Q96, Q96);
            return quote;
        }
        for (uint256 index = start; index < end; index++) {
            _consider(quote, read, index, token < unit);
        }
    }

    /// @dev Keeps the route at `index` as the quote's bid or ask venue if it is better.
    function _consider(Quote memory quote, Readings memory read, uint256 index, bool first)
        internal
        pure
    {
        (uint256 rate, uint24 fee, uint24 levy) = V4Read._unpack(read.words[index], first);
        if (rate == 0) return;
        uint256 keep = V4Read._keepFast(V4Read._swapFee(fee, levy));
        uint256 bid = FixedPointMathLib.fullMulDiv(rate, keep, WAD);
        uint256 ask = FixedPointMathLib.fullMulDiv(Q192 / rate, keep, WAD);
        if (bid > quote.bid) {
            (quote.bid, quote.bidRoute, quote.worth) = (bid, read.routes[index], rate);
            quote.bidBook = read.books[index];
        }
        if (ask > quote.ask) {
            (quote.ask, quote.askRoute) = (ask, read.routes[index]);
            quote.askBook = read.books[index];
        }
    }

    /// @dev A cycle's gap from its three square-root rates: as a price for the comparison
    /// with `minimumGap`, and as a square root for the legs' price limits.
    function _gap(uint256 rate, uint256 bid, uint256 ask)
        internal
        pure
        returns (uint256 priceGap, uint256 edge)
    {
        if (rate == 0) return (0, 0);
        if (bid == 0) return (0, 0);
        if (ask == 0) return (0, 0);
        uint256 half = FixedPointMathLib.fullMulDiv(rate, bid, Q96);
        if (half > MAX_CYCLE_RATE) return (0, 0);
        uint256 cycleRate = FixedPointMathLib.fullMulDiv(half, ask, Q96);
        if (cycleRate <= Q96) return (0, 0);
        edge = FixedPointMathLib.fullMulDiv(cycleRate - Q96, WAD, Q96);
        if (edge > MAX_EDGE) return (0, 0);
        priceGap = FixedPointMathLib.fullMulDiv(edge, 2 * WAD + edge, WAD);
    }

    /// @dev `sqrt(numerator / denominator)` as a Q96 square-root price, or zero outside the
    /// band the pricing arithmetic is safe in.
    function _root(uint256 numerator, uint256 denominator) internal pure returns (uint256) {
        if (denominator == 0) return 0;
        if (numerator / denominator >= 1 << 64) return 0;
        uint256 root =
            FixedPointMathLib.sqrt(FixedPointMathLib.fullMulDiv(numerator, Q192, denominator));
        if (root < V4Read.MIN_RATE) return 0;
        if (root > V4Read.MAX_RATE) return 0;
        return root;
    }
}
