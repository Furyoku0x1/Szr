// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console } from "forge-std/console.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexToken, IndexWorld } from "./utils/IndexWorld.sol";

/// @dev `docs/specs/index-audit-ready.md`, section 4: `start` refuses a growth index under
/// `MIN_START_INDEX`, and the smallest allowed starts still clear it.
contract IndexPoolStartIndexTest is IndexWorld {
    uint256 internal constant FLOOR = 1e12;

    /// The smallest start the pool allows, each amount a thousand times its minimum balance
    /// and `MIN_START_SHARES` shares, for 6- and 18-decimal tokens and weights from 1/99 to
    /// equal, clears the floor.
    function testSmallestStartsClearTheFloor() public {
        uint8[2][3] memory places = [[uint8(18), 18], [uint8(6), 6], [uint8(6), 18]];
        uint256[3] memory light = [uint256(1e16), 1e17, 5e17];
        for (uint256 pair; pair < places.length; pair++) {
            for (uint256 weight; weight < light.length; weight++) {
                for (uint256 flip; flip < 2; flip++) {
                    uint256 index = _smallest(places[pair], light[weight], flip == 1);
                    console.log("decimals, light weight, index", places[pair][0], light[weight]);
                    console.log("   ", places[pair][1], index);
                    assertGe(index, FLOOR, "the smallest start clears the floor");
                }
            }
        }
    }

    /// One whole token of each of two 18-decimal tokens: about 1e36 over the shares. A
    /// percent fewer shares than 1e24 starts; a percent more is refused.
    function testAStartJustAboveTheFloorPassesAndJustUnderIsRefused() public {
        IndexPool pool = _unstarted(_same(18, 2), _equal(2));
        uint256 snapshot = vm.snapshotState();
        pool.start(_amounts2(1e18, 1e18), 99e22, FAR);
        assertGe(pool.growthIndex(), FLOOR, "above the floor");
        vm.revertToState(snapshot);
        vm.expectRevert(IndexPool.InvalidShares.selector);
        pool.start(_amounts2(1e18, 1e18), 101e22, FAR);
    }

    /// The floor holds at `start` only, the known limit the spec records: exited down to its
    /// dead shares a pool's index is near the floor again, and a join from there doubles it.
    /// Two 18-decimal tokens at one each and 99e22 shares, then every creator share out,
    /// then 99e22 back in.
    function testTheFloorHoldsAtTheStartOnly() public {
        IndexPool pool = _unstarted(_same(18, 2), _equal(2));
        pool.start(_amounts2(1e18, 1e18), 99e22, FAR);
        assertEq(pool.growthIndex(), 1_010_101_010_100, "at the start");
        pool.exit(pool.balanceOf(address(this)), _zeros(2), _none(), FAR);
        uint256[] memory left = pool.balances();
        assertEq(left[0], 2, "two wei left");
        assertEq(left[1], 2, "two wei left");
        assertEq(pool.growthIndex(), 1_000_000_000_000, "exited to the dead shares");
        pool.join(99e22, _maxes(2), FAR);
        assertEq(pool.growthIndex(), 1_999_999_999_999, "joined again");
    }

    /// The review's coarse starts (N-4) are refused: a million whole 18-decimal tokens with
    /// the most shares, a thousand of two 6-decimal tokens with the most shares, and 1e38
    /// shares on a thousand tokens each.
    function testTheReviewsCoarseStartsAreRefused() public {
        uint256 most = type(uint128).max;
        IndexPool pool = _unstarted(_same(18, 2), _equal(2));
        vm.expectRevert(IndexPool.InvalidShares.selector);
        pool.start(_amounts2(1e24, 1e24), most, FAR);
        pool = _unstarted(_same(6, 2), _equal(2));
        vm.expectRevert(IndexPool.InvalidShares.selector);
        pool.start(_amounts2(1000e6, 1000e6), most, FAR);
        pool = _unstarted(_same(18, 2), _equal(2));
        vm.expectRevert(IndexPool.InvalidShares.selector);
        pool.start(_amounts2(1000e18, 1000e18), 1e38, FAR);
    }

    function _amounts2(uint256 first, uint256 second) internal pure returns (uint256[] memory) {
        return _weights(first, second);
    }

    /// Starts a pool of two tokens of `places` decimals, the lighter weight `light` on the
    /// first token or, `flip`ped, the second, at its smallest amounts and shares.
    function _smallest(uint8[2] memory places, uint256 light, bool flip)
        internal
        returns (uint256)
    {
        uint256 snapshot = vm.snapshotState();
        uint256[] memory weights =
            flip ? _weights(1e18 - light, light) : _weights(light, 1e18 - light);
        IndexPool pool = _unstarted(_pair(places[0], places[1]), weights);
        address[] memory list = pool.tokens();
        uint256[] memory amounts = new uint256[](2);
        for (uint256 index; index < 2; index++) {
            amounts[index] = 1000 * _minimum(IndexToken(list[index]).decimals());
        }
        pool.start(amounts, pool.MIN_START_SHARES(), FAR);
        uint256 value = pool.growthIndex();
        vm.revertToState(snapshot);
        return value;
    }

    /// `MIN_BALANCE` in a token's own decimals, or one raw unit when that is larger.
    function _minimum(uint8 decimals) internal pure returns (uint256) {
        uint256 scale = 10 ** (18 - decimals);
        if (scale >= 1e6) return 1;
        return 1e6 / scale;
    }
}
