// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexToken, IndexWorld } from "./utils/IndexWorld.sol";

/// @dev `docs/specs/index-pool-math-tests.md`, section B, without a reference: nobody gets
/// something for nothing. An outsider who starts and ends with no shares, after any run of
/// swaps of both kinds, joins, exits, donations and waits, never holds at least as much of
/// every token and more of one; cyclic paths never pay; and one trade split into many never
/// pays more than the single trade.
contract IndexPoolSafetyNothingTest is IndexWorld {
    uint256 internal constant STEPS = 16;

    address internal actor = makeAddr("actor");

    function _pool(uint256 kind) internal returns (IndexPool pool) {
        uint8[] memory places;
        uint256[] memory weights;
        if (kind == 0) {
            places = _pair(6, 18);
            weights = _weights(8e17, 2e17);
        }
        if (kind == 1) {
            places = new uint8[](3);
            (places[0], places[1], places[2]) = (0, 8, 18);
            weights = new uint256[](3);
            (weights[0], weights[1], weights[2]) = (5e17, 3e17, 2e17);
        }
        if (kind == 2) {
            places = new uint8[](8);
            weights = new uint256[](8);
            for (uint256 index; index < 8; index++) {
                places[index] = [6, 18, 8, 18, 0, 12, 18, 2][index];
                weights[index] = index == 0 ? 3e17 : 1e17;
            }
        }
        pool = _unstarted(places, weights);
        address[] memory list = pool.tokens();
        uint256[] memory amounts = new uint256[](list.length);
        for (uint256 index; index < list.length; index++) {
            amounts[index] = 1e6 * 10 ** IndexToken(list[index]).decimals();
        }
        pool.start(amounts, 1e24, FAR);
        _fundAll(actor, pool, 1e40);
    }

    /// Any run of an outsider's actions, on pools of 2, 3 and 8 tokens of mixed decimals.
    function testFuzzAnOutsiderNeverEndsAhead(uint256 seed, uint8 kind) public {
        IndexPool pool = _pool(kind % 3);
        address[] memory list = pool.tokens();
        uint256[] memory before = _held(list);
        for (uint256 step; step < STEPS; step++) {
            _act(pool, list, uint256(keccak256(abi.encode(seed, step))));
        }
        uint256 shares = pool.balanceOf(actor);
        vm.prank(actor);
        if (shares != 0) pool.exit(shares, _zeros(list.length), _none(), FAR);
        _assertNotAhead(before, _held(list));
    }

    function _act(IndexPool pool, address[] memory list, uint256 random) internal {
        uint256 n = list.length;
        uint256 a = random % n;
        uint256 b = (a + 1 + (random >> 8) % (n - 1)) % n;
        uint256 roll = (random >> 16) % 10;
        uint256 size = pool.balances()[roll < 3 ? a : b] / (10 ** ((random >> 24) % 9 + 1));
        vm.startPrank(actor);
        if (roll < 3) {
            try pool.swap(list[a], list[b], size, true, 0, actor, FAR) { } catch { }
        } else if (roll < 6) {
            try pool.swap(list[a], list[b], size, false, FAR, actor, FAR) { } catch { }
        } else if (roll < 7) {
            uint256 shares = pool.totalSupply() / (10 ** ((random >> 32) % 12 + 1)) + 1;
            try pool.join(shares, _maxes(n), FAR) { } catch { }
        } else if (roll < 8) {
            uint256 shares = pool.balanceOf(actor) / ((random >> 40) % 3 + 1);
            if (shares != 0) pool.exit(shares, _zeros(n), _none(), FAR);
        } else if (roll < 9) {
            try pool.donate(list[a], size + 1) { } catch { }
        } else {
            vm.warp(block.timestamp + (random >> 48) % 2 days);
        }
        vm.stopPrank();
    }

    /// A to B to C and back to A, each hop exact in or exact out as `kinds` says: never
    /// ahead.
    function testFuzzACycleNeverPays(uint256 amount, uint8 kinds, uint8 order) public {
        IndexPool pool = _pool(1);
        address[] memory list = pool.tokens();
        uint256 first = order % 3;
        address[3] memory path = [list[first], list[(first + 1) % 3], list[(first + 2) % 3]];
        uint256[] memory before = _held(list);
        uint256 balance = pool.balances()[first];
        amount = bound(amount, balance / 1e4, balance / 50);
        vm.startPrank(actor);
        uint256 carried = amount;
        for (uint256 hop; hop < 3; hop++) {
            address from = path[hop];
            address to = path[(hop + 1) % 3];
            if ((kinds >> hop) & 1 == 0) {
                (, carried) = pool.swap(from, to, carried, true, 0, actor, FAR);
            } else {
                (, uint256 out) = pool.quoteSwap(from, to, carried, true);
                (, carried) = pool.swap(from, to, out, false, FAR, actor, FAR);
            }
        }
        vm.stopPrank();
        _assertNotAhead(before, _held(list));
    }

    /// One exact-in trade against the same trade in `parts` pieces from the same state.
    function testFuzzSplittingATradeNeverPaysMore(uint256 amount, uint8 parts) public {
        IndexPool pool = _pool(0);
        address[] memory list = pool.tokens();
        uint256 count = bound(parts, 2, 20);
        amount = bound(amount, pool.balances()[0] / 1e6, pool.balances()[0] / 20);
        uint256 snapshot = vm.snapshotState();
        vm.prank(actor);
        (, uint256 whole) = pool.swap(list[0], list[1], amount, true, 0, actor, FAR);
        vm.revertToState(snapshot);
        uint256 pieces;
        uint256 spent;
        for (uint256 part; part < count; part++) {
            uint256 piece = part == count - 1 ? amount - spent : amount / count;
            vm.prank(actor);
            (, uint256 got) = pool.swap(list[0], list[1], piece, true, 0, actor, FAR);
            pieces += got;
            spent += piece;
        }
        assertLe(pieces, whole, "the pieces pay no more than the whole");
    }

    function _assertNotAhead(uint256[] memory before, uint256[] memory after_) internal pure {
        bool more;
        for (uint256 index; index < before.length; index++) {
            if (after_[index] < before[index]) return;
            if (after_[index] > before[index]) more = true;
        }
        assertFalse(more, "ended ahead in one token and behind in none");
    }

    function _held(address[] memory list) internal view returns (uint256[] memory held) {
        held = new uint256[](list.length);
        for (uint256 index; index < list.length; index++) {
            held[index] = IndexToken(list[index]).balanceOf(actor);
        }
    }
}
