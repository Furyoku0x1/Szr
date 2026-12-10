// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexPoolsSwapsKit } from "./utils/IndexPoolsSwapsKit.sol";

/// @notice The outflow limit in the singleton: per pool and per token even when pools share a
/// token, exact at its edge, and at the largest balances.
contract IndexPoolsOutflowSharedTest is IndexPoolsSwapsKit {
    uint256 internal constant MAX = type(uint128).max;

    /// Takes `tokenOut` out of pool `id` in exact-out pieces of a tenth until the next piece is
    /// refused by the limit, then returns.
    function _drainOut(uint256 id, address tokenIn, address tokenOut) internal {
        uint256 piece = pools.balances(id)[_idx(id, tokenOut)] / 10;
        while (piece >= 2e6) {
            IndexPools.Step[] memory steps = _one(_step(id, tokenIn, tokenOut, piece, false));
            try pools.swap(steps, address(this), FAR) { }
            catch {
                piece /= 2;
            }
        }
    }

    function _idx(uint256 id, address token) internal view returns (uint256) {
        address[] memory own = pools.tokens(id);
        for (uint256 index; index < own.length; index++) {
            if (own[index] == token) return index;
        }
        revert("token");
    }

    function _refused(uint256 id, address tokenIn, address tokenOut, uint256 amount) internal {
        vm.expectRevert(IndexPoolsState.OutflowLimit.selector);
        pools.quoteSwap(id, tokenIn, tokenOut, amount, false);
    }

    /// Pool A is drained to its floor. Pool B holds the same token and is not held back by A's
    /// level: it can still give up its own 30%. The limit is per pool.
    function testTheLimitIsPerPoolWhenPoolsShareATokenPair() public {
        address[] memory list = _tokens(_pair(18, 18));
        uint256 poolA = _evenPool(list, 100_000);
        uint256 poolB = _evenPool(list, 100_000);
        _drainOut(poolA, list[0], list[1]);
        uint256 floor = pools.balances(poolA)[1];
        assertLe(floor * 100, 100_000e18 * 71);
        _refused(poolA, list[0], list[1], 1e20);
        uint256 beforeB = pools.balances(poolB)[1];
        _swapSingle(poolB, list[0], list[1], 5000e18, false);
        assertEq(pools.balances(poolB)[1], beforeB - 5000e18, "B was free to trade");
        _drainOut(poolB, list[0], list[1]);
        assertLe(pools.balances(poolB)[1] * 100, 100_000e18 * 71, "B reached its own floor");
        assertEq(pools.balances(poolA)[1], floor, "A did not move");
    }

    /// Within one pool the limit is per token: one token at its floor leaves the others open.
    function testTheLimitIsPerTokenInOnePool() public {
        address[] memory list = _tokens(_same(18, 3));
        uint256 id = _evenPool(list, 100_000);
        _drainOut(id, list[0], list[1]);
        _refused(id, list[0], list[1], 1e20);
        uint256 beforeThird = pools.balances(id)[2];
        _swapSingle(id, list[0], list[2], 5000e18, false);
        assertEq(pools.balances(id)[2], beforeThird - 5000e18, "token 2 is still open");
        _drainOut(id, list[0], list[2]);
        uint256 start = 100_000e18;
        assertLe(pools.balances(id)[2] * 100, start * 71);
        assertLe(pools.balances(id)[1] * 100, start * 71);
    }

    /// Join and exit leave the mark: after both, the floor is the same fraction of the pool.
    function testJoinAndExitNeitherLiftNorLowerTheFloor() public {
        address[] memory list = _tokens(_pair(18, 18));
        uint256 id = _evenPool(list, 100_000);
        _swapSingle(id, list[0], list[1], 1e6 * 1e12, false);
        _drainOut(id, list[0], list[1]);
        uint256 supply = pools.totalSupply(id);
        // Doubling the pool by a join lets nothing more out in proportion.
        pools.join(id, supply, _maxes(2), FAR);
        uint256 stored = pools.balances(id)[1];
        uint256 probe = stored / 50;
        _refused(id, list[0], list[1], probe);
        // Leaving with half the shares moves the floor down with the pool, not past it.
        pools.exit(id, supply, _zeros(2), _none(), FAR);
        _refused(id, list[0], list[1], pools.balances(id)[1] / 50);
    }

    /// Exits of every holder, and of the creator, are never blocked by the limit.
    function testExitIsNeverCountedAsOutflow() public {
        address[] memory list = _tokens(_pair(18, 18));
        uint256 id = _evenPool(list, 100_000);
        uint256 mine = _share(id).balanceOf(address(this));
        _swapSingle(id, list[0], list[1], 1e6 * 1e12, false);
        pools.exit(id, mine / 2, _zeros(2), _none(), FAR);
        pools.exit(id, mine / 2, _zeros(2), _none(), FAR);
        assertEq(_share(id).balanceOf(address(this)), 0);
    }

    // ---------------------------------------------------------------- the edge, to the unit

    /// The least stored balance of the out token that passes is `ceil(70% x level balance x
    /// supply / level supply)`: that balance passes, one less is refused. The level is
    /// recorded by the first swap of the window; the supply is raised by a join afterwards,
    /// so the level's supply and the supply now differ.
    function testTheFloorIsExactToTheUnit() public {
        for (uint256 k; k < 3; k++) {
            _floorAt([uint256(1e30), 1e36, MAX / 4][k]);
        }
    }

    function _floorAt(uint256 base) internal {
        address[] memory list = _tokens(_pair(18, 18));
        uint256[] memory raw = new uint256[](2);
        uint256 outIndex = 1;
        raw[0] = base;
        raw[1] = base / 10;
        uint256 id = _rawPool(list, raw, base / 10);
        uint256 levelBalance = pools.balances(id)[outIndex];
        uint256 levelSupply = pools.totalSupply(id);
        // The first swap of the window records the level, before it changes anything.
        _swapSingle(id, list[0], list[1], 1e6, false);
        pools.join(id, levelSupply / 2, _maxes(2), FAR);
        uint256 supply = pools.totalSupply(id);
        uint256 stored = pools.balances(id)[outIndex];
        _swapSingle(id, list[0], list[1], stored / 10, false);
        uint256 least = FixedPointMathLib.divUp(
            FixedPointMathLib.fullMulDivUp(levelBalance * 70, supply, levelSupply), 100
        );
        uint256 now_ = pools.balances(id)[outIndex];
        assertGt(now_, least);
        (, uint256 out) = pools.quoteSwap(id, list[0], list[1], now_ - least, false);
        assertEq(out, now_ - least, "the least balance passes");
        vm.expectRevert(IndexPoolsState.OutflowLimit.selector);
        pools.quoteSwap(id, list[0], list[1], now_ - least + 1, false);
    }

    // ---------------------------------------------------------------- the largest balances

    /// The out token starts at `type(uint128).max`, the other at half, supply at the maximum.
    /// Drained by exact-out swaps to exactly `ceil(70% x max)` it passes; one smallest trade
    /// further is refused. Zero- and eighteen-decimal tokens.
    function _drainToTheFloor(uint8 outDecimals) internal {
        address[] memory list = _tokens(_pair(0, 18));
        uint256 outIndex = _decimalsOf(list[0]) == outDecimals ? 0 : 1;
        uint256[] memory raw = new uint256[](2);
        raw[outIndex] = MAX;
        raw[1 - outIndex] = MAX / 2;
        uint256 id = _rawPool(list, raw, MAX);
        uint256 floor = FixedPointMathLib.divUp(MAX * 70, 100);
        address tokenIn = list[1 - outIndex];
        address tokenOut = list[outIndex];
        while (pools.balances(id)[outIndex] > floor) {
            uint256 piece = pools.balances(id)[outIndex] - floor;
            uint256 tenth = pools.balances(id)[outIndex] / 10;
            if (piece > tenth) piece = tenth;
            _swapSingle(id, tokenIn, tokenOut, piece, false);
        }
        assertEq(pools.balances(id)[outIndex], floor, "exactly at the floor");
        uint256 smallest = outDecimals == 0 ? 1 : 1e6;
        vm.expectRevert(IndexPoolsState.OutflowLimit.selector);
        pools.quoteSwap(id, tokenIn, tokenOut, smallest, false);
    }

    function _decimalsOf(address token) internal view returns (uint8) {
        (bool ok, bytes memory data) = token.staticcall(abi.encodeWithSignature("decimals()"));
        assertTrue(ok);
        return abi.decode(data, (uint8));
    }

    function testOutflowAtTheLargestZeroDecimalBalance() public {
        _drainToTheFloor(0);
    }

    function testOutflowAtTheLargestEighteenDecimalBalance() public {
        _drainToTheFloor(18);
    }

    // ---------------------------------------------------------------- donations and the limit

    /// A donation raises no stored balance, so it cannot lift a floor either: releasing it
    /// moves `feesPerShare` only.
    function testDonationsNeverMoveTheLevelOrStored() public {
        address[] memory list = _tokens(_pair(18, 18));
        uint256 id = _evenPool(list, 100_000);
        _swapSingle(id, list[0], list[1], 1e6 * 1e12, false);
        uint256[] memory before = pools.balances(id);
        pools.donate(id, list[1], 50_000e18);
        vm.warp(block.timestamp + pools.DONATION_RELEASE() + 1);
        assertEq(pools.unreleased(id, list[1]), 0, "donation fully released");
        assertEq(pools.balances(id)[1], before[1], "stored is still what swaps left");
        assertGt(pools.feesPerShare(id, list[1]), 0, "the donation went into the fees");
        _drainOut(id, list[0], list[1]);
        assertLe(
            pools.balances(id)[1] * 100, 100_000e18 * 71, "floor unchanged by the donation"
        );
    }
}
