// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { Cycle, IndexSizer } from "../src/index/IndexSizer.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";

/// @dev The prototype of `docs/specs/index-venue-choice.md`: a cycle's venues are the
/// candidate the sizing walk predicts pays most, not the best quoted price.
contract IndexBalancerChoiceTest is BalancerWorld {
    address internal token;
    address internal unit;

    function setUp() public override {
        super.setUp();
        address[] memory list = _two(18, 18);
        (token, unit) = (list[0], list[1]);
    }

    function _pool(uint256 tokens, uint256 units, uint32 gas)
        internal
        returns (IndexPool pool)
    {
        address[] memory list = new address[](2);
        (list[0], list[1]) = token < unit ? (token, unit) : (unit, token);
        pool = _create(list, _equal(2), FEE, address(balancer), gas);
        IndexToken(token).approve(address(pool), type(uint256).max);
        IndexToken(unit).approve(address(pool), type(uint256).max);
        uint256[] memory amounts =
            token < unit ? _amounts(tokens, units) : _amounts(units, tokens);
        pool.start(amounts, 1e24, FAR);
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

    function _setAside(Vm.Log[] memory logs) internal pure returns (bool) {
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].topics[0] == IndexBalancer.SetAside.selector) return true;
        }
        return false;
    }

    /// One candidate is sized once, by the planner, and the balancer does not size again.
    function testOneCandidateIsSizedOnce() public {
        IndexPool pool = _pool(1000e18, 1000e18, HOOK_GAS);
        _attachRoutes(
            pool, unit, token, _routes(_venue(token, unit, 1.05e18, DEEP, 3000)), 0, 0
        );
        vm.expectCall(
            address(balancer.sizer()), abi.encodeWithSelector(IndexSizer.size.selector), 1
        );
        assertGt(balancer.balance(address(pool), token, unit), 0, "balanced");
    }

    /// Two deep venues, the better priced one listed first and 1/400th as deep: the walk
    /// predicts more for the other, which is chosen.
    function testTheVenuePredictingMoreIsChosen() public {
        IndexPool pool = _pool(1000e18, 1000e18, HOOK_GAS);
        PoolKey memory priced = _venue(token, unit, 1.06e18, DEEP / 400, 500);
        PoolKey memory deep = _venue(token, unit, 1.05e18, DEEP, 3000);
        uint256 snapshot = vm.snapshotState();
        _attachRoutes(pool, unit, token, _routes(priced), 0, 0);
        (Cycle memory cycle,,,) = balancer.planned(address(pool), token, unit);
        (, uint256 fromPriced,) = balancer.sizer().size(cycle);
        vm.revertToState(snapshot);
        _attachRoutes(pool, unit, token, _routes(deep), 0, 0);
        (cycle,,,) = balancer.planned(address(pool), token, unit);
        (, uint256 fromDeep,) = balancer.sizer().size(cycle);
        vm.revertToState(snapshot);
        assertGt(fromDeep, fromPriced, "the deep venue predicts more");
        _attachRoutes(pool, unit, token, _list(priced, deep), 0, 0);
        uint256 first;
        (cycle,, first,) = balancer.planned(address(pool), token, unit);
        assertEq(cycle.sell.fee, 3000, "the venue predicting more");
        (uint256 amount,,) = balancer.sizer().size(cycle);
        assertEq(first, amount, "its walk's size");
        assertGt(balancer.balance(address(pool), token, unit), 0, "balanced");
        assertLt(_distance(_poolPrice(pool, token, unit), 1.05e18), 0.01e18, "closed");
    }

    /// A thin venue quoting the better price is not chosen: the whole gap is closed through
    /// the deep one, and nothing is set aside.
    function testThinBetterPricedVenueIsNotChosen() public {
        IndexPool pool = _pool(1000e18, 1000e18, HOOK_GAS);
        PoolKey memory deep = _venue(token, unit, 1.05e18, DEEP, 3000);
        PoolKey memory thin = _venue(token, unit, 1.08e18, 1e17, 500);
        _attachRoutes(pool, unit, token, _list(thin, deep), 0, 0);
        (Cycle memory cycle,,,) = balancer.planned(address(pool), token, unit);
        assertEq(cycle.sell.fee, 3000, "the deep venue");
        vm.recordLogs();
        _swap(pool, unit, token, 1e18, true);
        assertFalse(_setAside(vm.getRecordedLogs()), "nothing set aside");
        assertLt(_distance(_poolPrice(pool, token, unit), 1.05e18), 0.01e18, "closed");
    }

    /// A thin venue priced past `MAX_EDGE`'s 25x has the best quoted price, and its cycle
    /// has no gap: the deep venue's cycle is still a candidate, and the gap is closed.
    function testThinVenuePricedBeyondTheEdgeLimitHidesNothing() public {
        IndexPool pool = _pool(1000e18, 1000e18, HOOK_GAS);
        PoolKey memory deep = _venue(token, unit, 1.05e18, DEEP, 3000);
        PoolKey memory thin = _venue(token, unit, 100e18, 1e17, 500);
        _attachRoutes(pool, unit, token, _list(thin, deep), 0, 0);
        vm.recordLogs();
        _swap(pool, unit, token, 1e18, true);
        assertFalse(_setAside(vm.getRecordedLogs()), "nothing set aside");
        assertLt(_distance(_poolPrice(pool, token, unit), 1.05e18), 0.01e18, "closed");
    }

    /// Hook gas too short to size both candidates plans nothing and sets nothing aside:
    /// across a sweep of hook gas, the first-listed venue, which a comparison cut short
    /// after one sizing would pick, is never traded, and some calls were too short to
    /// trade at all. With full gas the pair is balanced on the second.
    function testGasTooShortToSizeEveryCandidatePlansNothing() public {
        uint256 short;
        for (uint32 gas = 300_000; gas <= 1_200_000; gas += 20_000) {
            uint256 snapshot = vm.snapshotState();
            IndexPool pool = _pool(1000e18, 1000e18, gas);
            PoolKey memory one = _venue(token, unit, 1.05e18, DEEP, 3000);
            PoolKey memory two = _venue(token, unit, 1.06e18, DEEP, 500);
            _attachRoutes(pool, unit, token, _list(one, two), 0, 0);
            (uint256 priceOne, uint256 priceTwo) =
                (_venuePrice(one, token), _venuePrice(two, token));
            vm.recordLogs();
            _swap(pool, unit, token, 1e18, true);
            assertFalse(_setAside(vm.getRecordedLogs()), "nothing set aside");
            assertEq(_venuePrice(one, token), priceOne, "a comparison cut short");
            if (_venuePrice(two, token) == priceTwo) short++;
            vm.revertToState(snapshot);
        }
        assertGt(short, 0, "some calls too short");
        IndexPool full = _pool(1000e18, 1000e18, HOOK_GAS);
        _attachRoutes(
            full,
            unit,
            token,
            _list(
                _venue(token, unit, 1.05e18, DEEP, 3000),
                _venue(token, unit, 1.06e18, DEEP, 500)
            ),
            0,
            0
        );
        _swap(full, unit, token, 1e18, true);
        assertLt(_distance(_poolPrice(full, token, unit), 1.06e18), 0.01e18, "balanced");
    }

    /// The two ways round are compared in one token at the pool's price, 4 units a token.
    /// Taking the token predicts fewer raw wei than taking units, but more value, so it is
    /// chosen whichever token is named first.
    function testTheWaysRoundAreComparedAtThePoolsPrice() public {
        IndexPool pool = _pool(250e18, 1000e18, HOOK_GAS);
        PoolKey memory high = _venue(token, unit, 4.32e18, DEEP, 3000);
        PoolKey memory low = _venue(token, unit, 3.8e18, DEEP, 500);
        uint256 snapshot = vm.snapshotState();
        _attachRoutes(pool, unit, token, _routes(high), 0, 0);
        (Cycle memory cycle,,,) = balancer.planned(address(pool), token, unit);
        assertEq(cycle.take, token, "high: the token is taken");
        (, uint256 tokens,) = balancer.sizer().size(cycle);
        vm.revertToState(snapshot);
        _attachRoutes(pool, unit, token, _routes(low), 0, 0);
        (cycle,,,) = balancer.planned(address(pool), token, unit);
        assertEq(cycle.take, unit, "low: units are taken");
        (, uint256 units,) = balancer.sizer().size(cycle);
        vm.revertToState(snapshot);
        assertGt(units, tokens, "raw, taking units predicts more");
        assertLt(units, 4 * tokens, "at the pool's price, taking the token pays more");
        _attachRoutes(pool, unit, token, _list(low, high), 0, 0);
        (cycle,,,) = balancer.planned(address(pool), token, unit);
        assertEq(cycle.take, token, "token named first");
        assertEq(cycle.sell.fee, 3000, "on the high venue");
        (cycle,,,) = balancer.planned(address(pool), unit, token);
        assertEq(cycle.take, token, "units named first");
        assertEq(cycle.sell.fee, 3000, "on the high venue");
    }
}
