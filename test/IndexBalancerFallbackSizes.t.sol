// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { console } from "forge-std/console.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { Cycle, IndexSizer } from "../src/index/IndexSizer.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";

/// @dev Stands in for a pool's `donate`: burns gas until `keep` is left, then reverts, so a
/// try fails as late as it can while leaving its frames that much.
contract DonateBurner {
    uint256 internal immutable keep;

    constructor(uint256 keep_) {
        keep = keep_;
    }

    fallback() external {
        while (gasleft() > keep) { }
        revert("burnt");
    }
}

/// @dev The fallback sizes of `docs/specs/index-fallback-sizes.md`: the order of the no-seed
/// fractions, the spread of a seed, and the most gas four rising tries can use.
contract IndexBalancerFallbackSizesTest is BalancerWorld {
    address internal token;
    address internal unit;
    IndexPool internal pool;
    PoolKey internal venue;

    function setUp() public override {
        super.setUp();
        address[] memory list = _two(18, 18);
        (token, unit) = (list[0], list[1]);
        pool = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
        venue = _venue(token, unit, 1.05e18, DEEP, 3000);
        _attach(pool, unit, token, venue, 1e15, 0);
    }

    /// With no seed the fractions run smallest first: on a deep venue every one pays, so the
    /// eighth, tried first, is the one that balances. Tried whole first, the whole would.
    function testNoSeedTriesTheEighthFirst() public {
        _noSizing();
        (Cycle memory cycle,, uint256 first,) = balancer.planned(address(pool), token, unit);
        assertEq(first, 0, "no first size");
        assertEq(cycle.spend, 0, "no seed");
        uint256 whole = balancer.whole(cycle);
        assertGt(whole >> 3, 0, "an eighth to try");
        vm.recordLogs();
        assertGt(balancer.balance(address(pool), token, unit), 0, "balanced");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 spend;
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].topics[0] != IndexBalancer.Balanced.selector) continue;
            (spend,) = abi.decode(logs[index].data, (uint256, uint256));
        }
        assertEq(spend, whole >> 3, "the eighth balanced");
    }

    /// The seed's spread: twice the seed, two sizes between in equal ratios, the whole gap;
    /// in order and never above the whole. A seed above half the whole, or none, leaves only
    /// the whole.
    function testSpreadOfASeed() public {
        (Cycle memory cycle,,,) = balancer.planned(address(pool), token, unit);
        uint256 whole = balancer.whole(cycle);
        assertGt(whole, 1e6, "a whole gap");
        _assertOnlyTheWhole(balancer.spread(cycle, 0), whole);
        _assertOnlyTheWhole(balancer.spread(cycle, whole / 2 + 1), whole);
        _assertOnlyTheWhole(balancer.spread(cycle, whole), whole);
        _assertOnlyTheWhole(balancer.spread(cycle, 1 << 254), whole);
        // A ratio of eight from twice the seed to the whole: a ratio of two between sizes.
        uint256[4] memory sizes = balancer.spread(cycle, whole / 16);
        assertEq(sizes[0], 2 * (whole / 16), "twice the seed");
        assertApproxEqRel(sizes[1], 2 * sizes[0], 1e9, "the second");
        assertApproxEqRel(sizes[2], 4 * sizes[0], 1e9, "the third");
        assertEq(sizes[3], whole, "the whole");
        uint256[6] memory seeds =
            [uint256(1), whole / 1000, whole / 16, whole / 3, whole / 2, 7];
        for (uint256 index; index < seeds.length; index++) {
            _assertInOrder(balancer.spread(cycle, seeds[index]), whole);
        }
    }

    /// The most gas four rising tries can use: each fails at a donation that burns all but
    /// a little more than the sixteenth of its stipend that marks a try as possibly out of
    /// gas, so none stops the tries. As the pool's own `beforeSwap` with 5,200,000 gas.
    function testGasOfRisingTriesJustUnderTheLine() public {
        _noSizing();
        DonateBurner burner = new DonateBurner(160_000);
        vm.mockFunction(
            address(pool), address(burner), abi.encodeWithSelector(IndexPool.donate.selector)
        );
        vm.prank(address(pool));
        uint256 before = gasleft();
        balancer.beforeSwap{ gas: 5_200_000 }(address(this), token, unit);
        console.log("rising tries just under the line, beforeSwap", before - gasleft());
        (uint64 until,) = balancer.benchedPair(address(pool), unit, token);
        console.log("set aside", until > block.timestamp ? 1 : 0);
    }

    /// A sizing that fails: every candidate is cut short with no seed.
    function _noSizing() internal {
        vm.mockCallRevert(
            address(balancer.sizer()), abi.encodeWithSelector(IndexSizer.size.selector), "no"
        );
    }

    function _assertOnlyTheWhole(uint256[4] memory sizes, uint256 whole) internal pure {
        assertEq(sizes[0], 0, "no first");
        assertEq(sizes[1], 0, "no second");
        assertEq(sizes[2], 0, "no third");
        assertEq(sizes[3], whole, "the whole");
    }

    function _assertInOrder(uint256[4] memory sizes, uint256 whole) internal pure {
        assertLe(sizes[0], sizes[1], "first after second");
        assertLe(sizes[1], sizes[2], "second after third");
        assertLe(sizes[2], sizes[3], "third after the whole");
        assertEq(sizes[3], whole, "the whole last");
    }
}
