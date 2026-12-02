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
import { MockBinPool } from "./utils/metric/MockBinPool.sol";

/// @dev Survivors of the mutation pass of `docs/specs/index-test-gaps.md` at the checks after
/// a Metric swap, against hostile Metric pools, and at a v4 venue's partial fill.
contract IndexBalancerGapsHostileTest is BalancerWorld {
    address internal unit;

    function setUp() public override {
        super.setUp();
        unit = address(new IndexToken(18));
        _readyToken(unit);
    }

    /// A coin priced on a Metric pool that bids best and a deep v4 venue beside it, Metric
    /// planned first.
    function _beside() internal returns (IndexPool pool, address coin, MockBinPool metric) {
        coin = address(new IndexToken(18));
        _readyToken(coin);
        address[] memory list = new address[](2);
        (list[0], list[1]) = coin < unit ? (coin, unit) : (unit, coin);
        pool = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
        metric = _metricVenue(coin, unit, 1.06e18, 2000e18, true);
        IndexBalancerState.Route[] memory both = new IndexBalancerState.Route[](2);
        both[0] = _routes(_venue(coin, unit, 1.04e18, DEEP, 3000))[0];
        both[1] = _metricRoutes(address(metric))[0];
        _attachRoutes(pool, unit, coin, both, 1e15, 0);
        (Cycle memory cycle,) = balancer.plan(address(pool), coin, unit);
        assertEq(cycle.sellPool, address(metric), "Metric planned first");
    }

    /// A Metric pool that sends its output and never calls back is Metric failing: it is
    /// dropped, untouched, and the pair balanced on v4 in the same call.
    function testAPoolThatNeverCallsBackIsDropped() public {
        (IndexPool pool, address coin, MockBinPool metric) = _beside();
        metric.setLies(true, false, false);
        uint256 mid = metric.mid();
        vm.recordLogs();
        assertGt(balancer.balance(address(pool), coin, unit), 0, "balanced on v4");
        assertEq(metric.mid(), mid, "Metric untouched");
        _assertInvariants(pool);
    }

    /// A Metric pool that trades in full but reports nothing paid out is Metric failing.
    function testAPoolReportingNothingPaidOutIsDropped() public {
        (IndexPool pool, address coin, MockBinPool metric) = _beside();
        metric.setLies(false, false, true);
        uint256 mid = metric.mid();
        vm.recordLogs();
        assertGt(balancer.balance(address(pool), coin, unit), 0, "balanced on v4");
        assertEq(metric.mid(), mid, "Metric untouched");
        _assertInvariants(pool);
    }

    /// In the reordered shape, where Metric is asked for an exact output, a pool reporting
    /// nothing taken in is Metric failing: it is dropped and, the coin having no other
    /// venue, the pair is set aside as one whose Metric venues refused.
    function testAPoolReportingNothingTakenIsDroppedInTheReorderedShape() public {
        address[] memory list = _two(18, 18);
        IndexPool pool = _hookedAt(FULL_HOOK_GAS, list, _equal(2), _amounts(1000e18, 1000e18));
        MockBinPool metric = _metricVenue(list[0], unit, 1.03e18, 2000e18, true);
        metric.setLies(false, true, false);
        _attachRoutes(pool, unit, list[0], _metricRoutes(address(metric)), 1e15, 0);
        PoolKey memory key = _venue(list[1], unit, 1e18, DEEP, 3000);
        _attachRoutes(pool, unit, list[1], _routes(key), 1e15, 0);
        (Cycle memory cycle, uint256 width) = balancer.plan(address(pool), list[0], list[1]);
        assertEq(cycle.buyPool, address(0), "Metric, then v4");
        IndexToken(list[1]).approve(address(pool), type(uint256).max);
        // Under 6M the refusal before the swap is under a full try (`FULL_TRY_GAS`), so not
        // quick: nothing is set aside there. The after-swap search has more gas, its refusal
        // is quick, and the pair is announced with the gap the swap left, below the planned.
        if (FULL_HOOK_GAS < 6_000_000) {
            vm.recordLogs();
            _swap(pool, list[1], list[0], 1e17, true);
            Vm.Log[] memory logs = vm.getRecordedLogs();
            uint256 pairs;
            for (uint256 index; index < logs.length; index++) {
                if (logs[index].emitter != address(balancer)) continue;
                if (logs[index].topics[0] != IndexBalancer.SetAside.selector) continue;
                if (logs[index].topics[2] != bytes32(0)) continue;
                pairs++;
                assertLt(abi.decode(logs[index].data, (uint256)), width, "the gap after");
            }
            assertEq(pairs, 1, "the pair, once");
            return;
        }
        vm.expectEmit(true, true, true, true, address(balancer));
        emit IndexBalancer.SetAside(address(pool), address(0), address(0), width);
        _swap(pool, list[1], list[0], 1e17, true);
    }

    /// A v4 venue too shallow to take the whole gap within the cycle's price limit fills
    /// part of it: that try fails, a smaller size stands, and nothing is left behind.
    function testAPartialFillOnV4FailsTheTry() public {
        _partial(1.05e18, 1e20);
    }

    /// The same at a gap so wide that the part filled would pay for the whole spend: the
    /// try still fails, as nothing may be left owed at its end.
    function testAPartialFillThatWouldPayStillFails() public {
        _partial(3e18, 1e20);
    }

    function _partial(uint256 price, uint128 depth) internal {
        address coin = address(new IndexToken(18));
        _readyToken(coin);
        address[] memory list = new address[](2);
        (list[0], list[1]) = coin < unit ? (coin, unit) : (unit, coin);
        IndexPool pool = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
        _attachRoutes(pool, unit, coin, _routes(_venue(coin, unit, price, depth, 3000)), 0, 0);
        vm.mockCallRevert(
            address(balancer.sizer()), abi.encodeWithSelector(IndexSizer.size.selector), ""
        );
        (Cycle memory cycle,) = balancer.plan(address(pool), coin, unit);
        uint256 whole = balancer.whole(cycle);
        vm.mockCall(
            address(balancer.sizer()),
            abi.encodeWithSelector(IndexSizer.size.selector),
            abi.encode(whole, uint256(1e18), false)
        );
        vm.recordLogs();
        assertGt(balancer.balance(address(pool), coin, unit), 0, "a smaller size stood");
        uint256 stood = _stood(vm.getRecordedLogs());
        assertGt(stood, 0, "balanced");
        assertLt(stood, whole, "not the whole, which filled in part");
        _assertClean(pool);
    }

    function _stood(Vm.Log[] memory logs) internal pure returns (uint256 spend) {
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].topics[0] != IndexBalancer.Balanced.selector) continue;
            (spend,) = abi.decode(logs[index].data, (uint256, uint256));
        }
    }
}
