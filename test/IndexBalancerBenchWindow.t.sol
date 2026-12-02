// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IndexPool } from "../src/index/IndexPool.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";

/// @dev A bench never outlives the pool's outflow window (`docs/specs/index-balancer-
/// amsterdam.md`, I1; the review of 2026-12-01, finding 1). Three capped cycles leave the
/// cheap token at its floor with a gap still open; a call 60 seconds before the window's
/// boundary (the cycles 120 seconds before it, so that their donations have not yet been
/// released) is refused by the pool's outflow limit and sets the candidate aside. Without the
/// change the bench ran 120 seconds into the next window, whose fresh allowance then went to
/// whoever else was there and a keeper's call earned nothing.
contract IndexBalancerBenchWindowTest is BalancerWorld {
    address internal token;
    address internal unit;
    IndexPool internal pool;

    function setUp() public override {
        super.setUp();
        address[] memory list = _two(18, 18);
        (token, unit) = (list[0], list[1]);
        pool = _hookedAt(FULL_HOOK_GAS, list, _equal(2), _amounts(1000e18, 1000e18));
        _attach(pool, unit, token, _venue(token, unit, 3e18, DEEP, 3000), 1e15, 0);
    }

    function testABenchEndsAtTheWindowBoundary() public {
        uint256 length = pool.OUTFLOW_WINDOW();
        vm.warp(11 * length - 120);
        vm.prank(address(pool));
        balancer.afterSwap{ gas: FULL_HOOK_GAS }(address(this), unit, token, 0, 0);
        uint256 boundary = 11 * length;
        vm.warp(boundary - 60);
        vm.prank(address(pool));
        balancer.beforeSwap{ gas: FULL_HOOK_GAS }(address(this), unit, token);
        (uint64 until,) = balancer.benchedPair(address(pool), unit, token);
        assertEq(until, boundary, "set aside until the window's boundary, not 3 minutes");
        // At the boundary the new window's allowance is the pool's: a keeper captures.
        vm.warp(boundary);
        assertGt(balancer.balance(address(pool), token, unit), 0, "a keeper captures");
    }

    /// A bench written exactly at a window's start runs its full 3 minutes: the next
    /// boundary is a whole window away.
    function testABenchWrittenExactlyAtABoundaryRunsItsFullTime() public {
        uint256 length = pool.OUTFLOW_WINDOW();
        vm.warp(11 * length);
        vm.mockCall(
            address(pool),
            abi.encodeWithSelector(IndexPool.swap.selector),
            abi.encode(uint256(1), uint256(1))
        );
        vm.prank(address(pool));
        balancer.beforeSwap{ gas: FULL_HOOK_GAS }(address(this), unit, token);
        (uint64 until,) = balancer.benchedPair(address(pool), unit, token);
        assertEq(until, 11 * length + 3 minutes, "the full bench time");
    }

    /// One second before a boundary the bench ends in one second.
    function testABenchWrittenOneSecondBeforeABoundaryEndsAtIt() public {
        uint256 length = pool.OUTFLOW_WINDOW();
        vm.warp(11 * length - 1);
        vm.mockCall(
            address(pool),
            abi.encodeWithSelector(IndexPool.swap.selector),
            abi.encode(uint256(1), uint256(1))
        );
        vm.prank(address(pool));
        balancer.beforeSwap{ gas: FULL_HOOK_GAS }(address(this), unit, token);
        (uint64 until,) = balancer.benchedPair(address(pool), unit, token);
        assertEq(until, 11 * length, "ends at the boundary");
    }
}
