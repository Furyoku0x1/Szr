// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexToken, IndexWorld } from "./utils/IndexWorld.sol";

/// @notice Start, join, exit and claim rules that no earlier test held to (mutation pass,
/// `docs/specs/index-test-gaps.md`).
contract IndexPoolGapsSharesTest is IndexWorld {
    address internal alice = makeAddr("alice");

    function _two() internal pure returns (uint256[] memory amounts) {
        amounts = new uint256[](2);
        amounts[0] = 1e21;
        amounts[1] = 1e21;
    }

    function _one(address token) internal pure returns (address[] memory list) {
        list = new address[](1);
        list[0] = token;
    }

    // ---------------------------------------------------------------- start

    function testStartRefusesTooFewAmounts() public {
        IndexPool pool = _unstarted(_same(18, 2), _equal(2));
        uint256[] memory one = new uint256[](1);
        one[0] = 1e21;
        vm.expectRevert(IndexPool.LengthMismatch.selector);
        pool.start(one, 1e24, FAR);
    }

    function testStartRefusesAPassedDeadline() public {
        IndexPool pool = _unstarted(_same(18, 2), _equal(2));
        vm.expectRevert(IndexPool.Expired.selector);
        pool.start(_two(), 1e24, block.timestamp - 1);
        pool.start(_two(), 1e24, block.timestamp);
    }

    function testStartEmits() public {
        IndexPool pool = _unstarted(_same(18, 2), _equal(2));
        vm.expectEmit(address(pool));
        emit IndexPool.Started(address(this), 1e24, _two());
        pool.start(_two(), 1e24, FAR);
    }

    // ---------------------------------------------------------------- join

    function testJoinRefusesZeroSharesAndShortLimits() public {
        IndexPool pool = _pool(_same(18, 2), _equal(2), 1e6, address(0), 0);
        vm.expectRevert(IndexPool.ZeroAmount.selector);
        pool.join(0, _maxes(2), FAR);
        // One limit for two tokens would mint shares paid for in one token only.
        vm.expectRevert(IndexPool.LengthMismatch.selector);
        pool.join(1e21, _maxes(1), FAR);
    }

    function testJoinEmits() public {
        IndexPool pool = _pool(_same(18, 2), _equal(2), 1e6, address(0), 0);
        uint256[] memory amounts = pool.previewJoin(1e21);
        vm.expectEmit(address(pool));
        emit IndexPool.Joined(address(this), 1e21, amounts);
        pool.join(1e21, _maxes(2), FAR);
    }

    // ---------------------------------------------------------------- exit

    function testExitRefusesZeroSharesAndShortLimits() public {
        IndexPool pool = _pool(_same(18, 2), _equal(2), 1e6, address(0), 0);
        vm.expectRevert(IndexPool.ZeroAmount.selector);
        pool.exit(0, _zeros(2), _none(), FAR);
        // One limit for two tokens would burn the shares and pay out one token only.
        vm.expectRevert(IndexPool.LengthMismatch.selector);
        pool.exit(1e21, _zeros(1), _none(), FAR);
    }

    /// An exit is paid on the balances with every released donation in, as its preview
    /// says, so a holder leaving takes its share of what was released while it held.
    function testExitPaysTheReleasedDonation() public {
        IndexPool pool = _pool(_same(18, 2), _equal(2), 1e6, address(0), 0);
        address[] memory list = pool.tokens();
        pool.transfer(alice, 1e23);
        pool.donate(list[0], 1e23);
        vm.warp(block.timestamp + 3 days);
        uint256[] memory expected = pool.previewExit(1e23);
        // A tenth of the shares, a tenth of the 70% kept of the donation on top.
        assertEq(expected[0], 1e23 + 7e21);
        vm.prank(alice);
        pool.exit(1e23, _zeros(2), _none(), FAR);
        assertEq(_balanceOf(list[0], alice), expected[0]);
        assertEq(_balanceOf(list[1], alice), expected[1]);
    }

    /// A token whose share of an exit rounds to nothing is not called at all, so a paused
    /// token cannot stop a small exit.
    function testExitSkipsATokenThatPaysNothing() public {
        IndexPool pool = _pool(_pair(6, 18), _equal(2), 1e6, address(0), 0);
        address[] memory list = pool.tokens();
        address six = IndexToken(list[0]).decimals() == 6 ? list[0] : list[1];
        IndexToken(six).setPaused(true);
        uint256[] memory amounts = pool.previewExit(1);
        pool.exit(1, _zeros(2), _none(), FAR);
        assertEq(amounts[six == list[0] ? 0 : 1], 0, "six-decimal share rounds to nothing");
    }

    function testExitEmitsTheDeferMask() public {
        IndexPool pool = _pool(_same(18, 2), _equal(2), 1e6, address(0), 0);
        address[] memory list = pool.tokens();
        uint256[] memory amounts = pool.previewExit(1e21);
        vm.expectEmit(address(pool));
        emit IndexPool.Exited(address(this), 1e21, amounts, 2);
        pool.exit(1e21, _zeros(2), _one(list[1]), FAR);
    }

    /// Deferring the same token twice adds up; deferring two tokens records both.
    function testDeferredAmountsAddUp() public {
        IndexPool pool = _pool(_same(18, 2), _equal(2), 1e6, address(0), 0);
        address[] memory list = pool.tokens();
        uint256 first = pool.previewExit(1e21)[0];
        pool.exit(1e21, _zeros(2), _one(list[0]), FAR);
        uint256 second = pool.previewExit(2e21)[0];
        pool.exit(2e21, _zeros(2), list, FAR);
        assertEq(pool.deferred(address(this), list[0]), first + second);
        assertGt(pool.deferred(address(this), list[1]), 0, "both deferred");
        uint256 before = _balanceOf(list[0], address(this));
        assertEq(pool.claim(list[0]), first + second);
        assertEq(_balanceOf(list[0], address(this)) - before, first + second);
    }

    // ---------------------------------------------------------------- claim

    /// A claim of nothing calls no token, so a paused token is no obstacle to it.
    function testClaimOfNothingCallsNoToken() public {
        IndexPool pool = _pool(_same(18, 2), _equal(2), 1e6, address(0), 0);
        address[] memory list = pool.tokens();
        IndexToken(list[0]).setPaused(true);
        vm.recordLogs();
        assertEq(pool.claim(list[0]), 0);
        assertEq(vm.getRecordedLogs().length, 0, "no event");
    }

    function testClaimEmits() public {
        IndexPool pool = _pool(_same(18, 2), _equal(2), 1e6, address(0), 0);
        address[] memory list = pool.tokens();
        pool.exit(1e21, _zeros(2), _one(list[0]), FAR);
        uint256 amount = pool.deferred(address(this), list[0]);
        vm.expectEmit(address(pool));
        emit IndexPool.Claimed(address(this), list[0], address(this), amount);
        pool.claim(list[0]);
    }
}
