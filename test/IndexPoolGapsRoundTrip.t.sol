// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IndexMath } from "../src/index/IndexMath.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexToken, IndexWorld } from "./utils/IndexWorld.sol";

/// @notice Round-trip properties of a pool under fuzz, at any fee, weights and decimals the
/// bounds allow (spec `docs/specs/index-test-gaps.md`, named gaps, pool side).
contract IndexPoolGapsRoundTripTest is IndexWorld {
    using FixedPointMathLib for uint256;

    address internal alice = makeAddr("alice");

    /// A pair at weights 20/80 to 80/20, 6 or 18 decimals each, at any allowed fee. The
    /// bounds keep both legs of every round trip inside the 30% and outflow limits.
    function _fuzzPool(uint256 seed) internal returns (IndexPool pool) {
        uint256 weight = bound(seed % 1e18, 2e17, 8e17);
        uint8 first = (seed >> 64) % 2 == 0 ? 6 : 18;
        uint8 second = (seed >> 65) % 2 == 0 ? 6 : 18;
        uint256 fee = bound(seed >> 128, 1e13, 1e17);
        pool = _create(
            _tokens(_pair(first, second)), _weights(weight, 1e18 - weight), fee, address(0), 0
        );
        uint256[] memory units = new uint256[](2);
        units[0] = 1e6;
        units[1] = 3e6;
        _start(pool, units, 1e24);
        _fundAll(address(this), pool, 1e40);
    }

    function _amount(uint256 amount, uint256 balance) internal pure returns (uint256) {
        return bound(amount, balance / 1e8, balance / 100);
    }

    /// Exact in there, then back with each kind: the trader never ends with more of
    /// either token.
    function testFuzzSwapThereAndBackNeverProfits(uint256 seed, uint256 amount, bool exactBack)
        public
    {
        IndexPool pool = _fuzzPool(seed);
        address[] memory list = pool.tokens();
        uint256 a = _balanceOf(list[0], address(this));
        uint256 b = _balanceOf(list[1], address(this));
        uint256 paid = _amount(amount, pool.balances()[0]);
        (, uint256 got) = _swap(pool, list[0], list[1], paid, true);
        if (exactBack) {
            _swap(pool, list[1], list[0], paid, false);
        } else {
            _swap(pool, list[1], list[0], got, true);
        }
        assertLe(_balanceOf(list[0], address(this)), a, "token 0");
        assertLe(_balanceOf(list[1], address(this)), b, "token 1");
    }

    /// Exact out there, then back with each kind.
    function testFuzzExactOutThereAndBackNeverProfits(
        uint256 seed,
        uint256 amount,
        bool exactBack
    ) public {
        IndexPool pool = _fuzzPool(seed);
        address[] memory list = pool.tokens();
        uint256 a = _balanceOf(list[0], address(this));
        uint256 b = _balanceOf(list[1], address(this));
        uint256 wanted = _amount(amount, pool.balances()[1]);
        (uint256 paid,) = _swap(pool, list[0], list[1], wanted, false);
        if (exactBack) {
            _swap(pool, list[1], list[0], paid, false);
        } else {
            _swap(pool, list[1], list[0], wanted, true);
        }
        assertLe(_balanceOf(list[0], address(this)), a, "token 0");
        assertLe(_balanceOf(list[1], address(this)), b, "token 1");
    }

    /// A join and a full exit at once, with a donation part released and swaps made before
    /// it, never returns more of any token than was paid.
    function testFuzzJoinThenExitNeverProfits(uint256 seed, uint256 shares, uint256 wait)
        public
    {
        IndexPool pool = _fuzzPool(seed);
        address[] memory list = pool.tokens();
        _swap(pool, list[0], list[1], pool.balances()[0] / 37, true);
        pool.donate(list[1], pool.balances()[1] / 13);
        vm.warp(block.timestamp + bound(wait, 0, 4 days));
        shares = bound(shares, 1, 1e27);
        _fundAll(alice, pool, 1e40);
        uint256 a = _balanceOf(list[0], alice);
        uint256 b = _balanceOf(list[1], alice);
        vm.startPrank(alice);
        pool.join(shares, _maxes(2), FAR);
        pool.exit(shares, _zeros(2), _none(), FAR);
        vm.stopPrank();
        assertLe(_balanceOf(list[0], alice), a, "token 0");
        assertLe(_balanceOf(list[1], alice), b, "token 1");
        assertEq(pool.balanceOf(alice), 0);
    }

    /// What a swap charges is split exactly: the protocol's 15% of the fee to `owed`, the
    /// rest to the pool's balance, and the pool's tokens move by what was paid and sent.
    /// The fee is worked out here from the formulas: exact in, `amount × fee` rounded up;
    /// exact out, the rest of what was paid over the fee-free amount, which is the same rate
    /// of the total.
    function testFuzzFeeAndCutAddUpToWhatWasCharged(uint256 seed, uint256 amount, bool exactIn)
        public
    {
        IndexPool pool = _fuzzPool(seed);
        address[] memory list = pool.tokens();
        uint256 given = _amount(amount, pool.balances()[exactIn ? 0 : 1]);
        uint256[] memory before = pool.balances();
        uint256 held0 = _balanceOf(list[0], address(pool));
        uint256 held1 = _balanceOf(list[1], address(pool));
        uint256 free = exactIn ? 0 : _freeIn(pool, given);
        (uint256 paid, uint256 got) = _swap(pool, list[0], list[1], given, exactIn);
        uint256 fee = exactIn ? given.mulWadUp(pool.swapFee()) : paid - free;
        if (!exactIn) {
            assertEq(fee, free.fullMulDivUp(pool.swapFee(), 1e18 - pool.swapFee()), "rate");
        }
        uint256 cut = fee * 1500 / 10_000;
        assertEq(pool.owed(list[0]), cut, "cut");
        assertEq(pool.owed(list[1]), 0, "no cut on the way out");
        assertEq(pool.balances()[0], before[0] + paid - cut, "kept");
        assertEq(pool.balances()[1], before[1] - got, "sent");
        assertEq(_balanceOf(list[0], address(pool)), held0 + paid, "held in");
        assertEq(_balanceOf(list[1], address(pool)), held1 - got, "held out");
    }

    /// The fee-free amount in for an exact-out swap of `wanted` of token 1, from the maths.
    function _freeIn(IndexPool pool, uint256 wanted) internal view returns (uint256) {
        address[] memory list = pool.tokens();
        uint256[] memory weights = pool.weights();
        uint256[] memory held = pool.balances();
        uint256 scale0 = 10 ** (18 - IndexToken(list[0]).decimals());
        uint256 scale1 = 10 ** (18 - IndexToken(list[1]).decimals());
        uint256 needed = IndexMath.inGivenExactOut(
            held[0] * scale0, weights[0], held[1] * scale1, weights[1], wanted * scale1
        );
        return needed.divUp(scale0);
    }
}
