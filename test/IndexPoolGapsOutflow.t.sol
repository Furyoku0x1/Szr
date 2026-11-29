// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexWorld } from "./utils/IndexWorld.sol";

/// @notice Outflow-window and donation-release rules that no earlier test held to
/// (mutation pass, `docs/specs/index-test-gaps.md`).
contract IndexPoolGapsOutflowTest is IndexWorld {
    /// Token 0 holds 2e24 against a supply of 1e24, so a level's balance and supply differ.
    function _rich() internal returns (IndexPool pool, address[] memory list) {
        pool = _unstarted(_same(18, 2), _equal(2));
        list = pool.tokens();
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 2e24;
        amounts[1] = 1e24;
        pool.start(amounts, 1e24, FAR);
    }

    /// Takes token 0 out, a fifth of its balance at a time, until it holds `target`.
    function _drainTo(IndexPool pool, address[] memory list, uint256 target) internal {
        while (pool.balances()[0] > target) {
            uint256 piece = pool.balances()[0] - target;
            uint256 fifth = pool.balances()[0] / 5;
            if (piece > fifth) piece = fifth;
            _swap(pool, list[1], list[0], piece, false);
        }
    }

    /// Token 0 rises from 2e24 to about 2.59e24 in one window. In the next, the previous level
    /// (2e24 for a supply of 1e24) bounds the fall: down to 1.41e24 passes, 1.39e24 does
    /// not, though the current level's floor (1.81e24) is already passed.
    function testPreviousLevelKeepsItsBalanceAndSupplyApart() public {
        (IndexPool pool, address[] memory list) = _rich();
        vm.warp(2 days);
        _swap(pool, list[0], list[1], 59e22, true);
        assertGe(pool.balances()[0], 258e22);
        vm.warp(3 days);
        _drainTo(pool, list, 141e22);
        vm.expectRevert(IndexPool.OutflowLimit.selector);
        _swap(pool, list[1], list[0], 2e22, false);
    }

    /// A window is 24 hours long: the last second of one still holds its level, and the
    /// first second of the next window opens a new one.
    function testWindowIsTwentyFourHours() public {
        IndexPool pool = _pool(_same(18, 2), _equal(2), 1e6, address(0), 0);
        address[] memory list = pool.tokens();
        vm.warp(1 days);
        uint256 start = pool.balances()[1];
        while (pool.balances()[1] > start * 72 / 100) {
            _swap(pool, list[0], list[1], pool.balances()[1] / 100, false);
        }
        uint256 piece = pool.balances()[1] / 20;
        vm.warp(2 days - 1);
        vm.expectRevert(IndexPool.OutflowLimit.selector);
        _swap(pool, list[0], list[1], piece, false);
        vm.warp(2 days);
        _swap(pool, list[0], list[1], piece, false);
    }

    /// A small donation touched every 30 seconds, each step rounding to nothing, still
    /// releases: the start only moves when something is released. Each release rounds
    /// down, so it runs a little behind the straight line's 97 for the hour.
    function testFrequentTouchesKeepTheReleaseOnTheLine() public {
        IndexPool pool = _pool(_same(18, 2), _equal(2), 1e6, address(0), 0);
        address[] memory list = pool.tokens();
        pool.donate(list[0], 10_000);
        assertEq(pool.unreleased(list[0]), 7000);
        for (uint256 step; step < 120; step++) {
            vm.warp(block.timestamp + 30);
            _swap(pool, list[0], list[1], 1e18, true);
        }
        uint256 released = 7000 - pool.unreleased(list[0]);
        assertGe(released, 50, "released along the way");
        assertLe(released, 97, "never ahead of the line");
    }

    /// What is due is rounded down: 700 kept over 259,200 seconds, 1,000 seconds on, is
    /// 2.7 due, so 698 is still held.
    function testDueRoundsDown() public {
        IndexPool pool = _pool(_same(18, 2), _equal(2), 1e6, address(0), 0);
        address[] memory list = pool.tokens();
        pool.donate(list[0], 1000);
        vm.warp(block.timestamp + 1000);
        assertEq(pool.unreleased(list[0]), 698);
    }
}
