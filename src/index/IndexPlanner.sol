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
import { Cycle } from "./IndexSizer.sol";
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

    /// @notice The cheaper side of the pair and everything a try needs, with the cycle's gap
    /// as a price (WAD), the Metric pools in `skip` left out. Zero when there is no gap or
    /// nothing to read.
    function plan(address pool, address tokenA, address tokenB, address[] memory skip)
        external
        returns (Cycle memory cycle, uint256 found)
    {
        address unit = units[pool];
        if (unit == address(0)) return (cycle, 0);
        if (tokenA == tokenB) return (cycle, 0);
        cycle.pool = pool;
        cycle.unit = unit;
        cycle.take = tokenA;
        cycle.pay = tokenB;
        if (!_state(cycle)) return (cycle, 0);
        (Quote memory quoteA, Quote memory quoteB) = _quotes(pool, tokenA, tokenB, unit, skip);
        found = _orient(cycle, quoteA, quoteB);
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
        (uint256 gapA, uint256 edgeA) = _gap(rateBA, quoteA.bid, quoteB.ask);
        (uint256 gapB, uint256 edgeB) = _gap(rateAB, quoteB.bid, quoteA.ask);
        if (gapA == 0) {
            if (gapB == 0) return 0;
        }
        if (gapA > gapB) {
            (cycle.edge, cycle.rate) = (edgeA, rateBA);
            _venues(cycle, quoteA, quoteB);
            return gapA;
        }
        (cycle.take, cycle.pay) = (cycle.pay, cycle.take);
        (cycle.balanceTake, cycle.balancePay) = (cycle.balancePay, cycle.balanceTake);
        (cycle.weightTake, cycle.weightPay) = (cycle.weightPay, cycle.weightTake);
        (cycle.edge, cycle.rate) = (edgeB, rateAB);
        _venues(cycle, quoteB, quoteA);
        return gapB;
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
    function _quotes(
        address pool,
        address tokenA,
        address tokenB,
        address unit,
        address[] memory skip
    ) internal returns (Quote memory quoteA, Quote memory quoteB) {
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
        quoteA = _best(tokenA, unit, read, 0, countA);
        quoteB = _best(tokenB, unit, read, countA, read.routes.length);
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
