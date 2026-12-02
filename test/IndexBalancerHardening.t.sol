// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { StateLibrary } from "v4-core/libraries/StateLibrary.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "v4-core/types/PoolId.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { Cycle, IndexSizer } from "../src/index/IndexSizer.sol";
import { IndexMetric } from "../src/index/IndexMetric.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";
import { MockBinPool } from "./utils/metric/MockBinPool.sol";

/// @dev From `docs/specs/index-hardening.md`: a Metric reading with no liquidity has no price
/// (C1), the least tick spacing (C4), a Metric reading that gives nothing for the size (C5),
/// and that more hook gas never makes a swap revert.
contract IndexBalancerHardeningTest is BalancerWorld {
    using PoolIdLibrary for PoolKey;

    address internal token;
    address internal unit;
    IndexPool internal pool;
    PoolKey internal good;

    function setUp() public override {
        super.setUp();
        address[] memory list = _two(18, 18);
        (token, unit) = (list[0], list[1]);
        pool = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
    }

    // ------------------------------------------------------------------ gas

    /// The same hooked swap, with a gap open against a good venue, in pools given more and
    /// more hook gas: it never reverts for the hook's sake.
    function testMoreHookGasNeverMakesTheSwapRevert() public {
        uint32[10] memory gases = [
            uint32(150_000),
            300_000,
            500_000,
            700_000,
            1_000_000,
            1_500_000,
            2_000_000,
            3_000_000,
            4_200_000,
            5_200_000
        ];
        for (uint256 index; index < gases.length; index++) {
            uint256 snapshot = vm.snapshotState();
            address[] memory list = new address[](2);
            (list[0], list[1]) = (token, unit);
            IndexPool target = _create(list, _equal(2), FEE, address(balancer), gases[index]);
            IndexToken(token).approve(address(target), type(uint256).max);
            IndexToken(unit).approve(address(target), type(uint256).max);
            target.start(_amounts(1000e18, 1000e18), 1e24, FAR);
            good = _venue(token, unit, 1.05e18, DEEP, 3000);
            _attachRoutes(target, unit, token, _routes(good), 1e15, 0);
            try target.swap(unit, token, 1e18, true, 0, address(this), FAR) { }
            catch {
                revert("the swap reverted");
            }
            vm.revertToState(snapshot);
        }
    }

    // ------------------------------------------------------------------ C4

    /// An initialised venue of the token at 1.05 with tick spacing `spacing`, its fee
    /// telling it from the others.
    function _spaced(int24 spacing, uint24 fee) internal returns (PoolKey memory key) {
        (address low, address high) = token < unit ? (token, unit) : (unit, token);
        key = PoolKey(Currency.wrap(low), Currency.wrap(high), fee, 60, IHooks(address(0)));
        (uint160 price,,,) = StateLibrary.getSlot0(manager, key.toId());
        if (price == 0) {
            key = _venue(token, unit, 1.05e18, 0, fee);
            (price,,,) = StateLibrary.getSlot0(manager, key.toId());
        }
        key.tickSpacing = spacing;
        manager.initialize(key, price);
    }

    /// A venue of spacing 9 is refused when routes are set; 10 is accepted.
    function testSpacingUnderTenIsRefused() public {
        settings.setUnit(address(pool), unit);
        IndexBalancerState.Route[] memory nine = _routes(_spaced(9, 3000));
        IndexBalancerState.Route[] memory ten = _routes(_spaced(10, 500));
        vm.expectRevert(IndexBalancerState.SpacingTooSmall.selector);
        settings.setRoutes(address(pool), token, nine);
        settings.setRoutes(address(pool), token, ten);
    }

    /// A spacing-9 route stored before the rule, as an announced route waiting to apply, is
    /// refused when applied; the same route at spacing 10 applies.
    function testStoredSpacingUnderTenCannotBeApplied() public {
        _attach(pool, unit, token, _venue(token, unit, 1.05e18, DEEP, 3000), 1e15, 0);
        settings.setRoutes(address(pool), token, _routes(_spaced(10, 500)));
        (, uint256 readyAt) = settings.pendingRoutes(address(pool), token);
        assertGt(readyAt, 0, "announced");
        _spaced(9, 500);
        uint256 snapshot = vm.snapshotState();
        // Rewrite the announced word's spacing to 9, as a route stored before the rule.
        bytes32 list = keccak256(abi.encode(token, keccak256(abi.encode(address(pool), 2))));
        bytes32 first = keccak256(abi.encode(list));
        uint256 word = uint256(vm.load(address(balancer), first));
        uint256 spacingMask = uint256(type(uint24).max) << 184;
        assertEq((word & spacingMask) >> 184, 10, "the stored word");
        vm.store(address(balancer), first, bytes32((word & ~spacingMask) | uint256(9) << 184));
        vm.warp(readyAt);
        vm.expectRevert(IndexBalancerState.SpacingTooSmall.selector);
        settings.applyChange(address(pool), token);
        vm.revertToState(snapshot);
        vm.warp(readyAt);
        settings.applyChange(address(pool), token);
    }

    // ------------------------------------------------------------------ C1, Metric

    /// A Metric venue whose reading shows no liquidity has no price: the plan uses the v4
    /// venue though the Metric one quotes better.
    function testMetricVenueWithNoLiquidityHasNoPrice() public {
        MockBinPool metric = _metricVenue(token, unit, 1.08e18, 2000e18, true);
        good = _venue(token, unit, 1.05e18, DEEP, 3000);
        IndexBalancerState.Route[] memory routes = new IndexBalancerState.Route[](2);
        routes[0] = _metricRoutes(address(metric))[0];
        routes[1] = IndexBalancerState.Route(false, good, address(0));
        _attachRoutes(pool, unit, token, routes, 1e15, 0);
        address low = token < unit ? token : unit;
        uint256[5] memory book = balancer.metric().read(address(metric), low);
        (Cycle memory cycle,) = balancer.plan(address(pool), token, unit);
        assertEq(cycle.sellPool, address(metric), "with liquidity it prices best");
        book[2] = 0;
        vm.mockCall(
            address(balancer.metric()),
            abi.encodeCall(IndexMetric.read, (address(metric), low)),
            abi.encode(book)
        );
        (cycle,) = balancer.plan(address(pool), token, unit);
        assertEq(cycle.sellPool, address(0), "without, it has no price");
        assertEq(PoolId.unwrap(cycle.sell.toId()), PoolId.unwrap(good.toId()), "the v4 one");
    }

    // ------------------------------------------------------------------ C5

    /// The reordered shape (Metric sells `first`, v4 buys `second`) whose Metric reading
    /// gives nothing for the size: the Metric venue is dropped, the fallback v4 venue used,
    /// and nothing is set aside.
    function testMetricReadingZeroIsDroppedForTheFallback() public {
        address[] memory list = _two(18, 18);
        (address first, address second) = (list[0], list[1]);
        IndexPool other = _hookedAt(FULL_HOOK_GAS, list, _equal(2), _amounts(1000e18, 1000e18));
        MockBinPool metric = _metricVenue(first, unit, 1.06e18, 2000e18, true);
        PoolKey memory fallback_ = _venue(first, unit, 1.05e18, DEEP, 3000);
        IndexBalancerState.Route[] memory routes = new IndexBalancerState.Route[](2);
        routes[0] = _metricRoutes(address(metric))[0];
        routes[1] = IndexBalancerState.Route(false, fallback_, address(0));
        _attachRoutes(other, unit, first, routes, 1e15, 0);
        _attachRoutes(
            other, unit, second, _routes(_venue(second, unit, 1e18, DEEP, 3000)), 1e15, 0
        );
        vm.mockCall(
            address(balancer.sizer()),
            abi.encodeWithSelector(IndexSizer.metricOut.selector),
            abi.encode(uint256(0))
        );
        IndexToken(second).approve(address(other), type(uint256).max);
        vm.recordLogs();
        _swap(other, second, first, 1e18, true);
        assertGe(_assertInvariants(other), 1, "balanced through the fallback");
        uint256 price = _poolPrice(other, first, second);
        assertLt(_distance(price, 1.05e18), 0.01e18, "closed against the fallback");
        // The Metric venue whose reading gives nothing refused at once: its candidate alone
        // is set aside (lean spec, 4), never the fallback's nor the pair.
        _assertOnlyRefusingAside(other, second, first, 0);
        (uint64 until,) = balancer.benchedPair(address(other), first, second);
        assertEq(until, 0, "nothing set aside");
    }
}
