// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console2 } from "forge-std/console2.sol";
import { Vm } from "forge-std/Vm.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";
import { MockBinPool } from "./utils/metric/MockBinPool.sol";

/// @dev A pair whose Metric venues all refuse (`docs/specs/index-balancer-amsterdam.md`,
/// Tier H): `FULL_TRY_GAS` is 2.3M, so at the launch 6M the later rounds' refusals are tried
/// on less than a full try and are not quick. The venues are set aside one by one, the pair
/// is not, and each later swap pays for the plans again; from 7M every refusal is quick and
/// the pair is set aside, the later swap costing a fraction of the first.
contract IndexBalancerRefusalEndTest is BalancerWorld {
    address internal unit;
    address internal first;
    address internal second;
    IndexPool internal lastPool;

    function setUp() public override {
        super.setUp();
        unit = address(new IndexToken(18));
        _readyToken(unit);
        address[] memory list = _two(18, 18);
        (first, second) = (list[0], list[1]);
    }

    /// Three refusing Metric venues of `token` at `price`.
    function _refusing(IndexPool pool, address token, uint256 price) internal {
        IndexBalancerState.Route[] memory routes = new IndexBalancerState.Route[](3);
        for (uint256 index; index < 3; index++) {
            MockBinPool venue = _metricVenue(token, unit, price, 2000e18, true);
            venue.setSwitches(0, false, true, false);
            routes[index].metric = true;
            routes[index].pool = address(venue);
        }
        _attachRoutes(pool, unit, token, routes, 1e15, 0);
    }

    function _swapGas(IndexPool pool) internal returns (uint256 spent, uint256 asides) {
        vm.recordLogs();
        uint256 before = gasleft();
        pool.swap(second, first, 1e18, true, 0, address(this), FAR);
        spent = before - gasleft();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].emitter != address(balancer)) continue;
            if (logs[index].topics[0] == IndexBalancer.SetAside.selector) asides++;
        }
    }

    function _run(uint32 gas) internal returns (uint256 one, uint256 two, uint256 asides) {
        address[] memory list = new address[](2);
        (list[0], list[1]) = (first, second);
        IndexPool pool = _hookedAt(gas, list, _equal(2), _amounts(1000e18, 1000e18));
        lastPool = pool;
        _refusing(pool, first, 1.05e18);
        _refusing(pool, second, 1e18);
        IndexToken(second).approve(address(pool), type(uint256).max);
        (one, asides) = _swapGas(pool);
        (two,) = _swapGas(pool);
        console2.log("hook allowance, first swap gas, the swap after it", gas, one, two);
    }

    /// At 6M the venues are set aside one by one and the pair is not: the swap after pays
    /// about what the first did.
    function testAtSixMillionThePairIsNotSetAside() public {
        (uint256 one, uint256 two, uint256 asides) = _run(6_000_000);
        assertGe(asides, 1, "the venues are set aside as they refuse");
        assertGe(two, one / 3, "the pair is not set aside: the swap after pays for the plans");
    }

    /// From 7M every refusal is quick and the pair is set aside.
    function testAtSevenMillionThePairIsSetAside() public {
        (uint256 one, uint256 two,) = _run(7_000_000);
        assertLt(two, one / 3, "the pair is set aside: the swap after is cheap");
    }

    /// A pair set aside for want of any venue (`_asideRefused`) is benched until the pool's
    /// next outflow window at most (`docs/specs/index-balancer-amsterdam.md`, I1 and J4): a
    /// swap 60 seconds before the boundary ends its bench at the boundary, not 3 minutes on.
    function testAPairBenchEndsAtTheWindowBoundary() public {
        uint256 length = 24 hours;
        vm.warp(7 * length - 60);
        _run(7_000_000);
        (uint64 until,) = balancer.benchedPair(address(lastPool), second, first);
        // The pool's setup warps whole days, so the swap ran 60 seconds before a boundary.
        uint256 boundary = (block.timestamp / length + 1) * length;
        assertEq(block.timestamp + 60, boundary, "the swap ran 60 seconds before it");
        assertEq(until, boundary, "the pair is benched until the boundary");
    }
}
