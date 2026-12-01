// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { console } from "forge-std/console.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { Cycle } from "../src/index/IndexSizer.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";
import { MockBinPool } from "./utils/metric/MockBinPool.sol";

/// @dev Named gaps of `docs/specs/index-test-gaps.md`, balancer side: venue choice at unequal
/// weights and between Metric and v4, and the walk's over-prediction when the paid token is
/// the heavy one.
contract IndexBalancerGapsChoiceTest is BalancerWorld {
    /// The walk's prediction over the realised profit, the paid token heavy. Measured on the
    /// fallback-size build: 3.49% over at 80/20, 3.61% at 95/5, 3.50% at 99/1.
    uint256 internal constant PREDICTION_CEILING = 1.04e18;

    address internal token;
    address internal unit;

    function setUp() public override {
        super.setUp();
        address[] memory list = _two(18, 18);
        (token, unit) = (list[0], list[1]);
    }

    // ------------------------------------------------------------------ unequal weights

    /// At 80/20 and 95/5, the token heavy and light, cheap and dear in the pool: of two
    /// venues for the token, the balancer chooses the one whose cycle realises more, which
    /// each alone measures.
    function testUnequalWeightsChooseTheVenueThatRealisesMore() public {
        uint256[2] memory heavies = [uint256(80e16), 95e16];
        for (uint256 run; run < 8; run++) {
            uint256 weight = run & 1 == 0 ? heavies[run >> 2] : 1e18 - heavies[run >> 2];
            bool cheap = run & 2 == 0;
            _chooseAt(weight, cheap);
        }
    }

    function _chooseAt(uint256 weight, bool cheap) internal {
        uint256 snapshot = vm.snapshotState();
        IndexPool pool = _weighted(weight);
        uint256 price = _poolPrice(pool, token, unit);
        // Better priced but shallow, against worse priced and deep.
        PoolKey memory near = _venue(token, unit, price * (cheap ? 106 : 94) / 100, 3e20, 500);
        PoolKey memory far = _venue(token, unit, price * (cheap ? 104 : 96) / 100, 1e22, 3000);
        uint256 alone = _realised(pool, _routes(near));
        uint256 other = _realised(pool, _routes(far));
        uint256 both = _realised(pool, _list(near, far));
        uint256 reversed = _realised(pool, _list(far, near));
        console.log("weight / cheap", weight, cheap ? 1 : 0);
        console.log("   near / far / both", alone, other, both);
        uint256 best = alone > other ? alone : other;
        assertGt(best, 0, "a venue pays");
        assertGe(both, best * 999 / 1000, "the venue that realises more");
        assertGe(reversed, best * 999 / 1000, "listed the other way round");
        vm.revertToState(snapshot);
    }

    /// A pool of the token and the unit at `weight` for the token, the token's price 1.
    function _weighted(uint256 weight) internal returns (IndexPool pool) {
        address[] memory list = new address[](2);
        (list[0], list[1]) = token < unit ? (token, unit) : (unit, token);
        bool tokenFirst = token < unit;
        uint256[] memory weights =
            tokenFirst ? _weights(weight, 1e18 - weight) : _weights(1e18 - weight, weight);
        uint256 tokens = 4000e18 * weight / 1e18;
        uint256 units = 4000e18 - tokens;
        uint256[] memory amounts =
            tokenFirst ? _amounts(tokens, units) : _amounts(units, tokens);
        pool = _hooked(list, weights, amounts);
    }

    /// What a keeper's balance captures with `routes` for the token, undone after.
    function _realised(IndexPool pool, IndexBalancerState.Route[] memory routes)
        internal
        returns (uint256 profit)
    {
        uint256 snapshot = vm.snapshotState();
        _attachRoutes(pool, unit, token, routes, 1e15, 0);
        profit = balancer.balance(address(pool), token, unit);
        vm.revertToState(snapshot);
    }

    function _list(PoolKey memory first, PoolKey memory second)
        internal
        pure
        returns (IndexBalancerState.Route[] memory routes)
    {
        routes = new IndexBalancerState.Route[](2);
        routes[0] = IndexBalancerState.Route(false, first, address(0));
        routes[1] = IndexBalancerState.Route(false, second, address(0));
    }

    // ------------------------------------------------------------------ Metric and v4

    /// A Metric venue and a v4 venue for the same token, each listed first: the one whose
    /// cycle realises more is chosen. Metric's bin is deep and better priced in one world,
    /// shallow in the other.
    function testMetricAgainstV4ChoosesTheOneThatRealisesMore() public {
        uint104[2] memory reserves = [uint104(2000e18), 5e18];
        for (uint256 run; run < 2; run++) {
            uint256 snapshot = vm.snapshotState();
            IndexPool pool = _weighted(5e17);
            MockBinPool bin = _metricVenue(token, unit, 1.06e18, reserves[run], token < unit);
            IndexBalancerState.Route memory metric = _metricRoutes(address(bin))[0];
            IndexBalancerState.Route memory v4 =
                _routes(_venue(token, unit, 1.05e18, DEEP, 3000))[0];
            uint256 onMetric = _realised(pool, _one(metric));
            uint256 onV4 = _realised(pool, _one(v4));
            uint256 metricFirst = _realised(pool, _both(metric, v4));
            uint256 v4First = _realised(pool, _both(v4, metric));
            console.log("reserve", reserves[run]);
            console.log("   metric / v4 / listed both ways", onMetric, onV4);
            console.log("  ", metricFirst, v4First);
            uint256 best = onMetric > onV4 ? onMetric : onV4;
            assertGt(best, 0, "a venue pays");
            assertGe(metricFirst, best * 999 / 1000, "Metric listed first");
            assertGe(v4First, best * 999 / 1000, "v4 listed first");
            vm.revertToState(snapshot);
        }
    }

    function _one(IndexBalancerState.Route memory route)
        internal
        pure
        returns (IndexBalancerState.Route[] memory routes)
    {
        routes = new IndexBalancerState.Route[](1);
        routes[0] = route;
    }

    function _both(
        IndexBalancerState.Route memory first,
        IndexBalancerState.Route memory second
    ) internal pure returns (IndexBalancerState.Route[] memory routes) {
        routes = new IndexBalancerState.Route[](2);
        (routes[0], routes[1]) = (first, second);
    }

    // ------------------------------------------------------------------ over-prediction

    /// When the token paid in is the heavy one, the walk's index leg over-states the pool's
    /// payout. Its prediction for the cycle that runs is held to a little above what was
    /// measured, so a change that widens the error fails.
    function testOverPredictionWithTheHeavyTokenPaidIsBounded() public {
        uint256[3] memory heavies = [uint256(80e16), 95e16, 99e16];
        for (uint256 run; run < heavies.length; run++) {
            uint256 snapshot = vm.snapshotState();
            // The unit is paid in: the token is cheap on its venue, the unit is the heavy
            // side.
            IndexPool pool = _weighted(1e18 - heavies[run]);
            uint256 price = _poolPrice(pool, token, unit);
            _attachRoutes(
                pool,
                unit,
                token,
                _routes(_venue(token, unit, price * 14 / 10, DEEP, 3000)),
                0,
                0
            );
            (Cycle memory cycle,, uint256 first,) = balancer.planned(address(pool), token, unit);
            assertEq(cycle.pay, unit, "the heavy token is paid");
            (, uint256 predicted,) = balancer.sizer().size(cycle);
            vm.recordLogs();
            uint256 total = balancer.balance(address(pool), token, unit);
            // A gap this wide takes more than one cycle may (lean spec, 3): the first cycle
            // runs the walk's size and is the one its prediction is held to.
            (uint256 spend, uint256 realised) = _first(vm.getRecordedLogs());
            assertEq(spend, first, "the walk's size ran");
            assertGt(realised, 0, "earns");
            assertGe(total, realised, "the cycles after it add");
            uint256 ratio = predicted * 1e18 / realised;
            console.log("heavy / predicted over realised (WAD)", heavies[run], ratio);
            assertLe(ratio, PREDICTION_CEILING, "over-prediction widened");
            vm.revertToState(snapshot);
        }
    }

    /// The spend and profit of the call's first cycle.
    function _first(Vm.Log[] memory logs) internal pure returns (uint256, uint256) {
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].topics[0] != IndexBalancer.Balanced.selector) continue;
            return abi.decode(logs[index].data, (uint256, uint256));
        }
        return (0, 0);
    }
}
