// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexToken, IndexWorld } from "./utils/IndexWorld.sol";

/// @dev The balance cap: no token's balance in a pool, stored and still to be released, may
/// pass `type(uint128).max` by any way in, and nothing stops money leaving a pool at it.
contract IndexPoolCapTest is IndexWorld {
    uint256 internal constant MAX = type(uint128).max;
    uint256 internal constant SHARES = 1e24;
    uint256 internal constant OTHER = 1e24;

    function testStartIsCapped() public {
        IndexPool pool = _unstarted(_same(18, 2), _equal(2));
        vm.expectRevert(IndexPool.BalanceTooHigh.selector);
        pool.start(_two(MAX + 1, OTHER), SHARES, FAR);
        pool.start(_two(MAX, OTHER), SHARES, FAR);
        assertEq(pool.balances()[0], MAX, "at the limit");
    }

    /// At a third of the limit, joining twice the supply brings exactly the limit in. A
    /// one-wei donation still being released puts the same join one wei over.
    function testJoinIsCapped() public {
        IndexPool pool = _startedAt(MAX / 3);
        uint256 snapshot = vm.snapshotState();
        pool.donate(pool.tokens()[0], 1);
        vm.expectRevert(IndexPool.BalanceTooHigh.selector);
        pool.join(2 * SHARES, _maxes(2), FAR);
        vm.revertToState(snapshot);
        pool.join(2 * SHARES, _maxes(2), FAR);
        assertEq(pool.balances()[0], MAX, "at the limit");
    }

    function testDonateIsCapped() public {
        IndexPool pool = _startedAt(MAX - 1e30);
        address token = pool.tokens()[0];
        vm.expectRevert(IndexPool.BalanceTooHigh.selector);
        pool.donate(token, 1e30 + 1);
        pool.donate(token, 1e30);
        vm.warp(block.timestamp + pool.DONATION_RELEASE());
        assertEq(pool.balances()[0] + pool.owed(token), MAX, "at the limit");
    }

    /// The review's case: a donation of about 3.8e73 is refused where it is made.
    function testHugeDonationIsRefused() public {
        IndexPool pool = _startedAt(1e24);
        address token = pool.tokens()[0];
        IndexToken(token).mint(address(this), 3.8e73);
        vm.expectRevert(IndexPool.BalanceTooHigh.selector);
        pool.donate(token, 3.8e73);
        pool.growthIndex();
    }

    /// The token paid in is capped, counting what is still to be released.
    function testSwapInIsCapped() public {
        IndexPool pool = _startedAt(MAX - 2e30);
        address[] memory list = pool.tokens();
        pool.donate(list[0], 1e30);
        uint256 room = MAX - pool.balances()[0] - pool.unreleased(list[0]);
        uint256 donationCut = pool.owed(list[0]);
        vm.expectRevert(IndexPool.BalanceTooHigh.selector);
        pool.swap(list[0], list[1], room + 1, true, 0, address(this), FAR);
        pool.swap(list[0], list[1], room, true, 0, address(this), FAR);
        // Everything paid in is held, the swap's own cut being owed to the protocol.
        uint256 held = pool.balances()[0] + pool.unreleased(list[0]);
        assertEq(held + pool.owed(list[0]) - donationCut, MAX, "at the limit");
        // The other way, paying the token at its cap out, is never refused for it.
        pool.swap(list[1], list[0], 1e18, true, 0, address(this), FAR);
    }

    /// A pool at the limit can always be left: an exit, a deferred claim and the protocol's
    /// payout all work.
    function testMoneyLeavesAPoolAtTheLimit() public {
        IndexPool pool = _startedAt(MAX / 3);
        pool.join(2 * SHARES, _maxes(2), FAR);
        address[] memory list = pool.tokens();
        assertEq(pool.balances()[0], MAX, "at the limit");
        address[] memory deferring = new address[](1);
        deferring[0] = list[0];
        uint256 before = IndexToken(list[0]).balanceOf(address(this));
        pool.exit(SHARES, _zeros(2), deferring, FAR);
        uint256 owed = pool.deferred(address(this), list[0]);
        assertGt(owed, 0, "deferred");
        assertEq(pool.claim(list[0]), owed, "claimed");
        assertEq(IndexToken(list[0]).balanceOf(address(this)), before + owed, "paid");
        pool.exit(pool.balanceOf(address(this)), _zeros(2), _none(), FAR);
        assertEq(pool.totalSupply(), pool.DEAD_SHARES(), "all out");
    }

    function _startedAt(uint256 first) internal returns (IndexPool pool) {
        pool = _unstarted(_same(18, 2), _equal(2));
        pool.start(_two(first, OTHER), SHARES, FAR);
    }

    function _two(uint256 first, uint256 second) internal pure returns (uint256[] memory list) {
        list = new uint256[](2);
        (list[0], list[1]) = (first, second);
    }
}
