// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IndexMath } from "../src/index/IndexMath.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexPoolsSwapsKit } from "./utils/IndexPoolsSwapsKit.sol";

/// @notice The outflow limit of `IndexPool`, ported to the singleton: every case of
/// `IndexPoolGapsOutflow` and of the outflow tests in `IndexPool.t.sol` and
/// `IndexPoolSafetyShares.t.sol`, with the donation release over `DONATION_RELEASE` into
/// `feesPerShare`. The limit is per pool and per token, even when pools share a token.
contract IndexPoolsOutflowTest is IndexPoolsSwapsKit {
    function _out(uint256 id, address tokenIn, address tokenOut, uint256 amount) internal {
        _swapSingle(id, tokenIn, tokenOut, amount, false);
    }

    /// Sells `tokenIn` for `tokenOut` in shrinking pieces until the outflow limit stops it.
    function _drain(uint256 id, address tokenIn, address tokenOut) internal {
        uint256 share = 250_000;
        while (share != 0) {
            uint256 piece = pools.balances(id)[_at(id, tokenIn)] * share / 1e6;
            IndexPools.Step[] memory steps = _one(_step(id, tokenIn, tokenOut, piece, true));
            try pools.swap(steps, address(this), FAR) { }
            catch (bytes memory reason) {
                // At a steep weight a big piece can also hit the 30% limit on what it takes.
                bytes4 error = _selector(reason);
                if (error != IndexMath.MaxOutRatio.selector) {
                    assertEq(error, IndexPoolsState.OutflowLimit.selector);
                }
                share /= 2;
            }
        }
    }

    function _at(uint256 id, address token) internal view returns (uint256) {
        address[] memory own = pools.tokens(id);
        for (uint256 index; index < own.length; index++) {
            if (own[index] == token) return index;
        }
        revert("token");
    }

    /// One token collapses: traders sell it for every other until the limit stops them.
    function _collapse(uint8[] memory places, uint256[] memory weights, uint256 units)
        internal
    {
        uint256 id = _pool(places, weights, units, address(0), 0);
        address[] memory list = pools.tokens(id);
        uint256[] memory start = pools.balances(id);
        for (uint256 index = 1; index < list.length; index++) {
            _drain(id, list[0], list[index]);
        }
        uint256[] memory end = pools.balances(id);
        for (uint256 index = 1; index < list.length; index++) {
            assertGe(end[index] * 100, start[index] * 70, "per share");
            assertLe(end[index] * 100, start[index] * 71, "reached the floor");
        }
    }

    function _onePercent(uint256 id) internal view returns (uint256) {
        return pools.balances(id)[0] / 100;
    }

    function _expectOutflow(uint256 id, address tokenIn, address tokenOut, uint256 amount)
        internal
    {
        vm.expectRevert(IndexPoolsState.OutflowLimit.selector);
        pools.quoteSwap(id, tokenIn, tokenOut, amount, true);
    }

    // ---------------------------------------------------------------- the GapsOutflow cases

    /// Token 0 holds 2e24 against a supply of 1e24, so a level's balance and supply differ.
    function _rich() internal returns (uint256 id, address[] memory list) {
        list = _tokens(_same(18, 2));
        id = _create(list, _equal(2), FEE, address(0), 0);
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 2e24;
        amounts[1] = 1e24;
        _fund(address(this), list, amounts);
        pools.start(id, amounts, 1e24, FAR);
        _fundAll(address(this), list, 1e40);
    }

    function _drainTo(uint256 id, address[] memory list, uint256 target) internal {
        while (pools.balances(id)[0] > target) {
            uint256 piece = pools.balances(id)[0] - target;
            uint256 fifth = pools.balances(id)[0] / 5;
            if (piece > fifth) piece = fifth;
            _out(id, list[1], list[0], piece);
        }
    }

    /// Token 0 rises from 2e24 to about 2.59e24 in one window. In the next, the previous level
    /// (2e24 for a supply of 1e24) bounds the fall: down to 1.41e24 passes, 1.39e24 does
    /// not, though the current level's floor (1.81e24) is already passed.
    function testPreviousLevelKeepsItsBalanceAndSupplyApart() public {
        (uint256 id, address[] memory list) = _rich();
        vm.warp(2 days);
        _swapSingle(id, list[0], list[1], 59e22, true);
        assertGe(pools.balances(id)[0], 258e22);
        vm.warp(3 days);
        _drainTo(id, list, 141e22);
        vm.expectRevert(IndexPoolsState.OutflowLimit.selector);
        pools.swap(_one(_step(id, list[1], list[0], 2e22, false)), address(this), FAR);
    }

    /// A window is 24 hours long: the last second of one still holds its level, and the
    /// first second of the next window opens a new one.
    function testWindowIsTwentyFourHours() public {
        uint256 id = _pool(_same(18, 2), _equal(2), 1e6, address(0), 0);
        address[] memory list = pools.tokens(id);
        vm.warp(1 days);
        uint256 start = pools.balances(id)[1];
        while (pools.balances(id)[1] > start * 72 / 100) {
            _out(id, list[0], list[1], pools.balances(id)[1] / 100);
        }
        uint256 piece = pools.balances(id)[1] / 20;
        vm.warp(2 days - 1);
        vm.expectRevert(IndexPoolsState.OutflowLimit.selector);
        pools.swap(_one(_step(id, list[0], list[1], piece, false)), address(this), FAR);
        vm.warp(2 days);
        _out(id, list[0], list[1], piece);
    }

    /// A small donation touched frequently, each step releasing nothing or little, still
    /// releases: the start only moves when something is released. Each release rounds down,
    /// so it runs a little behind the straight line, never ahead of it.
    function testFrequentTouchesKeepTheReleaseOnTheLine() public {
        uint256 id = _pool(_same(18, 2), _equal(2), 1e6, address(0), 0);
        address[] memory list = pools.tokens(id);
        uint256 period = pools.DONATION_RELEASE();
        uint256 stepSize = period / 120;
        pools.donate(id, list[0], 10_000);
        pools.donate(id, list[1], 100);
        assertEq(pools.unreleased(id, list[0]), 7000);
        assertEq(pools.unreleased(id, list[1]), 70);
        for (uint256 step; step < 119; step++) {
            vm.warp(block.timestamp + stepSize);
            _swapSingle(id, list[0], list[1], 1e18, true);
        }
        uint256 elapsed = 119 * stepSize;
        uint256 released = 7000 - pools.unreleased(id, list[0]);
        uint256 line = uint256(7000) * elapsed / period;
        assertLe(released, line, "never ahead of the line");
        assertGe(released + 119, line, "no more than a unit per touch behind");
        // Token 1 (70 units over 120 steps) hits `due == 0` on roughly half the touches.
        uint256 releasedSmall = 70 - pools.unreleased(id, list[1]);
        uint256 lineSmall = uint256(70) * elapsed / period;
        assertGt(releasedSmall, 0, "sub-unit touches still release");
        assertLe(releasedSmall, lineSmall, "small donation never ahead of the line");
        assertGe(releasedSmall + 2, lineSmall, "small donation stays on the line");
        vm.warp(block.timestamp + period - elapsed);
        assertEq(pools.unreleased(id, list[0]), 0, "all of it after the release period");
        assertEq(pools.unreleased(id, list[1]), 0, "small donation fully released");
    }

    /// What is due is rounded down: 700 kept over `DONATION_RELEASE`, one-sixth on, is 116.67
    /// due, so 584 is still held.
    function testDueRoundsDown() public {
        uint256 id = _pool(_same(18, 2), _equal(2), 1e6, address(0), 0);
        address[] memory list = pools.tokens(id);
        pools.donate(id, list[0], 1000);
        vm.warp(block.timestamp + pools.DONATION_RELEASE() / 6);
        assertEq(pools.unreleased(id, list[0]), 584);
    }

    // ---------------------------------------------------------------- collapse to the floor

    function testOutflowLimitAtEqualFifths() public {
        _collapse(_same(18, 5), _equal(5), 1e6);
    }

    function testOutflowLimitAtEightyTwenty() public {
        _collapse(_pair(18, 18), _weights(8e17, 2e17), 1e6);
        _collapse(_pair(18, 18), _weights(2e17, 8e17), 1e6);
    }

    /// Smaller balances: at 99/1 reaching the floor takes about 2e15 times the 1% token's
    /// balance, which from 1e24 would pass the `type(uint128).max` cap first.
    function testOutflowLimitAtNinetyNineToOne() public {
        _collapse(_pair(18, 18), _weights(99e16, 1e16), 1e3);
        _collapse(_pair(18, 18), _weights(1e16, 99e16), 1e3);
    }

    // ---------------------------------------------------------------- the mark and the window

    /// Deposits and withdrawals leave the mark where it was, other pairs carry on, and the
    /// next window starts afresh.
    function testOutflowMarkAndWindow() public {
        uint256 id = _pool(_same(18, 3), _even(3), 1e6, address(0), 0);
        address[] memory list = pools.tokens(id);
        _drain(id, list[0], list[1]);
        // Token 1 is at its floor: any more out fails, but token 1 in still works.
        _expectOutflow(id, list[0], list[1], _onePercent(id));
        _swapSingle(id, list[1], list[2], 1e18, true);
        _swapSingle(id, list[0], list[2], 1e18, true);
        pools.join(id, pools.totalSupply(id), _maxes(3), FAR);
        _expectOutflow(id, list[0], list[1], _onePercent(id));
        pools.exit(id, pools.totalSupply(id) / 3, _zeros(3), _none(), FAR);
        _expectOutflow(id, list[0], list[1], _onePercent(id));
        // Two windows on, neither level applies any more and a full 30% is open again.
        vm.warp((block.timestamp / 1 days + 2) * 1 days);
        _swapSingle(id, list[0], list[1], _onePercent(id), true);
    }

    /// Swaps that trip the outflow limit stop swaps, not exits: every share still leaves.
    function testExitWorksWhileTheOutflowLimitIsTripped() public {
        uint256 id = _pool(_same(18, 2), _equal(2), 1e6, address(0), 0);
        address[] memory list = pools.tokens(id);
        bool tripped;
        for (uint256 step; step < 20; step++) {
            uint256 out = pools.balances(id)[1] / 5;
            IndexPools.Step[] memory steps = _one(_step(id, list[0], list[1], out, false));
            try pools.swap(steps, address(this), FAR) { }
            catch {
                tripped = true;
                break;
            }
        }
        assertTrue(tripped, "the limit was reached");
        uint256 mine = _share(id).balanceOf(address(this));
        pools.exit(id, mine, _zeros(2), _none(), FAR);
        assertEq(pools.totalSupply(id), pools.DEAD_SHARES(), "everyone out");
    }

    // ---------------------------------------------------------------- the attack on the level

    /// The review's proof of concept (finding 1): swap X in, record a level with a dust swap
    /// out, swap back. The level was recorded at the first swap in, before the inflow, so
    /// later swaps out are no more restricted than before.
    function testElevatedLevelNoLongerBlocksOutflow() public {
        uint256 id = _pool(_same(18, 2), _equal(2), 1e6, address(0), 0);
        vm.warp((block.timestamp / 1 days + 1) * 1 days);
        _inflateAndPin(id);
        _takeXDownTo(id, 75e22);
    }

    /// The same move across a boundary: inflate in the last second of one window, record
    /// in the first second of the next, swap back. The previous window's level is the one
    /// from before the inflow.
    function testElevatedLevelAcrossABoundaryNoLongerBlocks() public {
        uint256 id = _pool(_same(18, 2), _equal(2), 1e6, address(0), 0);
        address[] memory list = pools.tokens(id);
        vm.warp((block.timestamp / 1 days + 1) * 1 days - 1);
        _fundAll(alice, list, 1e30);
        vm.startPrank(alice);
        pools.swap(_one(_step(id, list[0], list[1], 25e22, true)), alice, FAR);
        pools.swap(_one(_step(id, list[0], list[1], 17e22, true)), alice, FAR);
        vm.warp(block.timestamp + 1);
        pools.swap(_one(_step(id, list[1], list[0], 1e12, true)), alice, FAR);
        _swapBackToFloor(id, alice);
        vm.stopPrank();
        _takeXDownTo(id, 75e22);
    }

    function _inflateAndPin(uint256 id) internal {
        address[] memory list = pools.tokens(id);
        _fundAll(alice, list, 1e30);
        vm.startPrank(alice);
        pools.swap(_one(_step(id, list[0], list[1], 25e22, true)), alice, FAR);
        pools.swap(_one(_step(id, list[0], list[1], 17e22, true)), alice, FAR);
        pools.swap(_one(_step(id, list[1], list[0], 1e12, true)), alice, FAR);
        _swapBackToFloor(id, alice);
        vm.stopPrank();
    }

    function _swapBackToFloor(uint256 id, address attacker) internal {
        address[] memory list = pools.tokens(id);
        uint256 balance = pools.balances(id)[0];
        uint256 floor = balance * 70 / 100;
        uint256 half = (balance - floor) / 2;
        pools.swap(_one(_step(id, list[1], list[0], half, false)), attacker, FAR);
        uint256 rest = pools.balances(id)[0] - floor - 1e15;
        pools.swap(_one(_step(id, list[1], list[0], rest, false)), attacker, FAR);
    }

    /// Anyone can still buy X down to `target` (from 1e24), far below the inflated floor.
    function _takeXDownTo(uint256 id, uint256 target) internal {
        address[] memory list = pools.tokens(id);
        while (pools.balances(id)[0] > target) {
            uint256 piece = pools.balances(id)[0] - target;
            if (piece > 5e22) piece = 5e22;
            _out(id, list[1], list[0], piece);
        }
        assertLe(pools.balances(id)[0], target);
    }

    // ---------------------------------------------------------------- the two levels

    /// The bound itself: a token that rose from B to about 1.4B per share in one window may
    /// fall to 0.7B in the next, 30% below the lower level, and no further.
    function testRiseThenFallIsBoundByTheLowerLevel() public {
        uint256 id = _pool(_same(18, 3), _even(3), 1e6, address(0), 0);
        address[] memory list = pools.tokens(id);
        vm.warp((block.timestamp / 1 days + 1) * 1 days);
        uint256 start = pools.balances(id)[1];
        _swapSingle(id, list[1], list[2], 25e22, true);
        _swapSingle(id, list[1], list[2], 15e22, true);
        assertGe(pools.balances(id)[1] * 100, start * 139);
        vm.warp(block.timestamp + 1 days);
        _drain(id, list[0], list[1]);
        assertGe(pools.balances(id)[1] * 100, start * 70, "no further than 70% of B");
        assertLe(pools.balances(id)[1] * 1000, start * 705, "down to 70% of B");
    }

    /// A token drained 30% in one window may fall a further 30%, to 49% of where it began,
    /// in the next, and no further.
    function testDrainOverTwoWindowsStopsAtFortyNinePercent() public {
        uint256 id = _pool(_same(18, 3), _even(3), 1e6, address(0), 0);
        address[] memory list = pools.tokens(id);
        vm.warp((block.timestamp / 1 days + 1) * 1 days);
        uint256 start = pools.balances(id)[1];
        _drain(id, list[0], list[1]);
        assertLe(pools.balances(id)[1] * 1000, start * 705);
        vm.warp(block.timestamp + 1 days);
        _drain(id, list[0], list[1]);
        assertGe(pools.balances(id)[1] * 100, start * 49, "no further than 49%");
        assertLe(pools.balances(id)[1] * 1000, start * 495, "down to 49%");
    }

    /// A level two windows old is not used: after a full drain, a skipped window, the token
    /// can fall another 30% from where it was left.
    function testLevelTwoWindowsOldIsIgnored() public {
        uint256 id = _pool(_same(18, 3), _even(3), 1e6, address(0), 0);
        address[] memory list = pools.tokens(id);
        uint256 start = pools.balances(id)[1];
        _drain(id, list[0], list[1]);
        uint256 drained = pools.balances(id)[1];
        assertLe(drained * 100, start * 71);
        vm.warp((block.timestamp / 1 days + 2) * 1 days);
        _drain(id, list[0], list[1]);
        assertLe(pools.balances(id)[1] * 100, drained * 71, "fell 30% from the newer level");
        assertGe(pools.balances(id)[1] * 100, drained * 70);
    }
}
