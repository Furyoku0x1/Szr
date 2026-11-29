// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { Cycle, IndexSizer } from "../src/index/IndexSizer.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";

/// @dev Named gap of `docs/specs/index-test-gaps.md`: the fallback sizes under fuzz. A seed's
/// spread is in order, never above the whole gap, and never zero unless it is the whole
/// alone; and the first size that pays ends the tries.
contract IndexBalancerGapsFallbackTest is BalancerWorld {
    address internal token;
    address internal unit;
    IndexPool internal pool;

    function setUp() public override {
        super.setUp();
        address[] memory list = _two(18, 18);
        (token, unit) = (list[0], list[1]);
        pool = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
        PoolKey memory venue = _venue(token, unit, 1.05e18, DEEP, 3000);
        _attach(pool, unit, token, venue, 1e15, 0);
    }

    /// Over balances, weights and gaps a pool can have, and any seed.
    function testFuzzSpreadIsInOrderAndWithinTheWhole(
        uint256 seed,
        uint256 balanceTake,
        uint256 balancePay,
        uint256 weightTake,
        uint256 edge
    ) public view {
        Cycle memory cycle;
        cycle.balanceTake = bound(balanceTake, 1e6, 1e30);
        cycle.balancePay = bound(balancePay, 1e6, 1e30);
        cycle.weightTake = bound(weightTake, 1e16, 99e16);
        cycle.weightPay = 1e18 - cycle.weightTake;
        cycle.edge = bound(edge, 1e12, 3e18);
        uint256 whole = balancer.whole(cycle);
        uint256[4] memory sizes = balancer.spread(cycle, seed);
        assertEq(sizes[3], whole, "the whole last");
        assertLe(sizes[0], sizes[1], "in order");
        assertLe(sizes[1], sizes[2], "in order");
        assertLe(sizes[2], sizes[3], "in order");
        bool alone = seed == 0;
        if (seed > whole / 2) alone = true;
        if (alone) {
            assertEq(sizes[0] + sizes[1] + sizes[2], 0, "the whole alone");
            return;
        }
        assertEq(sizes[0], 2 * seed, "twice the seed first");
        assertGt(sizes[0], 0, "never zero");
    }

    /// A seed of exactly half the whole gap is spread, its first size the whole or a wei
    /// under it; and the two sizes between are rounded down, as the ratio is.
    function testSpreadAtHalfTheWholeAndItsRounding() public {
        (Cycle memory cycle,,,) = balancer.planned(address(pool), token, unit);
        uint256 whole = balancer.whole(cycle);
        uint256[4] memory sizes = balancer.spread(cycle, whole / 2);
        assertEq(sizes[0], 2 * (whole / 2), "half the whole is spread");
        uint256 low = 2 * (whole / 10);
        sizes = balancer.spread(cycle, whole / 10);
        uint256 ratio =
            FixedPointMathLib.cbrtWad(FixedPointMathLib.fullMulDiv(whole, 1e18, low));
        uint256 second = FixedPointMathLib.fullMulDiv(low, ratio, 1e18);
        assertEq(sizes[1], second, "the second, rounded down");
        assertEq(sizes[2], FixedPointMathLib.fullMulDiv(second, ratio, 1e18), "the third");
    }

    /// Over any seed under half the whole gap, the ratio of whole to twice the seed is
    /// rounded down before its cube root is taken: a wei more often moves the root.
    function testFuzzSpreadRatioRoundsDown(uint256 seed) public {
        (Cycle memory cycle,,,) = balancer.planned(address(pool), token, unit);
        uint256 whole = balancer.whole(cycle);
        seed = bound(seed, 1e9, whole / 2);
        uint256 low = 2 * seed;
        uint256 ratio =
            FixedPointMathLib.cbrtWad(FixedPointMathLib.fullMulDiv(whole, 1e18, low));
        uint256[4] memory sizes = balancer.spread(cycle, seed);
        assertEq(sizes[1], FixedPointMathLib.fullMulDiv(low, ratio, 1e18), "the second");
    }

    /// The whole gap is what of `take` the pool alone would pay out to close the gap: taken
    /// out against the pay that weighted maths asks, the pool's price of `take` rises by
    /// the square of one plus the cycle's edge.
    function testTheWholeGapClosesTheGapInThePool() public {
        (Cycle memory cycle,,,) = balancer.planned(address(pool), token, unit);
        uint256 whole = balancer.whole(cycle);
        uint256 grown =
            FixedPointMathLib.fullMulDiv(cycle.balanceTake, 1e18, cycle.balanceTake - whole);
        uint256 power = FixedPointMathLib.fullMulDiv(
            cycle.weightTake + cycle.weightPay, 1e18, cycle.weightPay
        );
        uint256 rise = uint256(FixedPointMathLib.powWad(int256(grown), int256(power)));
        uint256 wide = 1e18 + cycle.edge;
        assertApproxEqRel(rise, wide * wide / 1e18, 1e12, "the gap closed");
    }

    /// A gap too wide for one cycle is cut to what the pool pays out for the most a cycle
    /// may pay in, under a quarter of the balance taken.
    function testTheWholeGapIsCappedAtTheMostOneCycleTakes() public {
        address[] memory list = _two(18, 18);
        IndexPool wide = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
        _attach(wide, list[1], list[0], _venue(list[0], list[1], 4e18, DEEP, 3000), 1e15, 0);
        (Cycle memory cycle,,,) = balancer.planned(address(wide), list[0], list[1]);
        uint256 whole = balancer.whole(cycle);
        uint256 most = balancer.mostTaken(cycle);
        assertEq(whole, most, "capped");
        assertGt(most, 0, "something to take");
        assertLe(most, cycle.balanceTake / 4, "under a quarter of the balance");
    }

    /// A seed of half the whole gap spreads to sizes that collapse into one or two: each
    /// distinct size is tried once, every try failing at the donation.
    function testEqualSizesAreTriedOnce() public {
        vm.mockCall(
            address(balancer.sizer()),
            abi.encodeWithSelector(IndexSizer.size.selector),
            abi.encode(uint256(0), uint256(0), true)
        );
        (Cycle memory cycle,,,) = balancer.planned(address(pool), token, unit);
        uint256 seed = balancer.whole(cycle) / 2;
        vm.mockCall(
            address(balancer.sizer()),
            abi.encodeWithSelector(IndexSizer.size.selector),
            abi.encode(seed, uint256(0), true)
        );
        uint256[4] memory sizes = balancer.spread(cycle, seed);
        uint256 distinct;
        uint256 last;
        for (uint256 index; index < 4; index++) {
            if (sizes[index] == last) continue;
            (distinct, last) = (distinct + 1, sizes[index]);
        }
        assertLt(distinct, 4, "sizes collapse");
        vm.mockCallRevert(
            address(pool), abi.encodeWithSelector(IndexPool.donate.selector), "no"
        );
        vm.expectCall(
            address(balancer),
            abi.encodeWithSelector(IndexBalancer.attempt.selector),
            uint64(distinct)
        );
        assertEq(balancer.balance(address(pool), token, unit), 0, "every try failed");
    }

    /// Any seed on a deep venue, where every size up to the whole gap pays: the first size
    /// is the one that balances, and it is the only try.
    function testFuzzAProfitEndsTheTries(uint256 seed) public {
        // The walk answers `seed`, cut short and predicting nothing: the plan has a seed and
        // no first size.
        vm.mockCall(
            address(balancer.sizer()),
            abi.encodeWithSelector(IndexSizer.size.selector),
            abi.encode(uint256(0), uint256(0), true)
        );
        (Cycle memory cycle,,,) = balancer.planned(address(pool), token, unit);
        uint256 whole = balancer.whole(cycle);
        seed = bound(seed, 1e15, 2 * whole);
        vm.mockCall(
            address(balancer.sizer()),
            abi.encodeWithSelector(IndexSizer.size.selector),
            abi.encode(seed, uint256(0), true)
        );
        uint256 first;
        (cycle,, first,) = balancer.planned(address(pool), token, unit);
        assertEq(first, 0, "no first size");
        assertEq(cycle.spend, seed, "the seed");
        uint256[4] memory sizes = balancer.spread(cycle, seed);
        uint256 smallest = sizes[0] != 0 ? sizes[0] : sizes[3];
        vm.expectCall(
            address(balancer), abi.encodeWithSelector(IndexBalancer.attempt.selector), 1
        );
        vm.recordLogs();
        assertGt(balancer.balance(address(pool), token, unit), 0, "balanced");
        assertEq(_spend(vm.getRecordedLogs()), smallest, "the smallest size balanced");
    }

    function _spend(Vm.Log[] memory logs) internal pure returns (uint256 spend) {
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].topics[0] != IndexBalancer.Balanced.selector) continue;
            (spend,) = abi.decode(logs[index].data, (uint256, uint256));
        }
    }
}
