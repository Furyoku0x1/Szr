// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexToken, IndexWorld } from "./utils/IndexWorld.sol";

/// @dev `docs/specs/index-pool-math-tests.md`, sections E and F, what the earlier pool tests
/// did not already hold: quotes equal swaps with 0- and 18-decimal tokens in one pool, a join
/// around a release earns no more than its time share, releases never exceed what was
/// donated, and the largest donations do not overflow the release's arithmetic.
contract IndexPoolSafetyEdgesTest is IndexWorld {
    address internal user = makeAddr("user");

    function _pool() internal returns (IndexPool pool, address[] memory list) {
        pool = _unstarted(_pair(0, 18), _weights(3e17, 7e17));
        list = pool.tokens();
        uint256[] memory amounts = new uint256[](2);
        for (uint256 index; index < 2; index++) {
            amounts[index] = 1e9 * 10 ** IndexToken(list[index]).decimals();
        }
        pool.start(amounts, 1e24, FAR);
        _fundAll(user, pool, 1e40);
    }

    /// Both kinds of quote, then the swap: the same numbers, in a pool of a 0-decimal and an
    /// 18-decimal token.
    function testFuzzQuotesAreWhatSwapsDo(uint256 amount, bool exactIn, bool zeroFirst) public {
        (IndexPool pool, address[] memory list) = _pool();
        (address tokenIn, address tokenOut) =
            zeroFirst ? (list[0], list[1]) : (list[1], list[0]);
        uint256 given = pool.balances()[exactIn == zeroFirst ? 0 : 1];
        _swapAsQuoted(pool, tokenIn, tokenOut, bound(amount, 1, given / 4), exactIn);
    }

    function _swapAsQuoted(
        IndexPool pool,
        address tokenIn,
        address tokenOut,
        uint256 amount,
        bool exactIn
    ) internal {
        uint256 limit = exactIn ? 0 : FAR;
        try pool.quoteSwap(tokenIn, tokenOut, amount, exactIn) returns (
            uint256 qIn, uint256 qOut
        ) {
            vm.prank(user);
            (uint256 amountIn, uint256 amountOut) =
                pool.swap(tokenIn, tokenOut, amount, exactIn, limit, user, FAR);
            assertEq(amountIn, qIn, "in as quoted");
            assertEq(amountOut, qOut, "out as quoted");
        } catch {
            vm.prank(user);
            vm.expectRevert();
            pool.swap(tokenIn, tokenOut, amount, exactIn, limit, user, FAR);
        }
    }

    /// A join a second before a release ends and an exit a second after: the joiner's gain
    /// in the donated token is no more than their share of what was released meanwhile.
    function testJoiningAroundAReleaseEarnsOnlyItsTimeShare() public {
        (IndexPool pool, address[] memory list) = _pool();
        pool.donate(list[1], 1e24);
        vm.warp(block.timestamp + 3 days - 1);
        uint256 unreleased = pool.unreleased(list[1]);
        uint256 shares = pool.totalSupply();
        uint256 before = IndexToken(list[1]).balanceOf(user);
        vm.startPrank(user);
        pool.join(shares, _maxes(2), FAR);
        uint256 paid = before - IndexToken(list[1]).balanceOf(user);
        vm.warp(block.timestamp + 2);
        pool.exit(shares, _zeros(2), _none(), FAR);
        vm.stopPrank();
        uint256 got = IndexToken(list[1]).balanceOf(user) - (before - paid);
        uint256 released = unreleased - pool.unreleased(list[1]);
        // Half the supply after the join: at most half of what was released, and a unit.
        if (got > paid) assertLe(got - paid, released / 2 + 1, "at most its time share");
    }

    /// Donations of any size at any times: what is released plus what is still held is
    /// exactly what was given less the cut, never more.
    function testFuzzReleasesNeverExceedTheDonations(uint256 seed) public {
        (IndexPool pool, address[] memory list) = _pool();
        uint256 start = pool.balances()[1];
        uint256 given;
        for (uint256 step; step < 12; step++) {
            uint256 random = uint256(keccak256(abi.encode(seed, step)));
            uint256 amount = random % 1e24 + 1;
            pool.donate(list[1], amount);
            given += amount - amount * pool.DONATION_CUT_BPS() / 10_000;
            vm.warp(block.timestamp + (random >> 128) % 2 days);
            uint256 released = pool.balances()[1] - start;
            assertEq(released + pool.unreleased(list[1]), given, "released and held add up");
        }
    }

    /// The largest donations the pool takes, up to its `uint128` bound, twice: the release's
    /// arithmetic does not overflow and its end stays within a period.
    function testTheLargestDonationsDoNotOverflowTheRelease() public {
        (IndexPool pool, address[] memory list) = _pool();
        uint256 room = type(uint128).max - pool.balances()[1];
        IndexToken(list[1]).mint(address(this), room);
        pool.donate(list[1], room / 2);
        vm.warp(block.timestamp + 1 days);
        uint256 left = type(uint128).max - pool.balances()[1] - pool.unreleased(list[1]);
        pool.donate(list[1], left);
        assertLe(pool.unreleased(list[1]), type(uint128).max, "held");
        vm.warp(block.timestamp + 3 days);
        assertEq(pool.unreleased(list[1]), 0, "all released within a period");
    }
}
