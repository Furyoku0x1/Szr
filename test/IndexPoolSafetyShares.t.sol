// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexToken, IndexWorld, MockIndexHook } from "./utils/IndexWorld.sol";

/// @dev `docs/specs/index-pool-math-tests.md`, sections C and D, what the earlier pool tests
/// did not already hold: many small joins against one, joining at dust and after a large
/// donation, and exits that nothing an outsider does can stop. Also the known limit of a
/// token whose balance falls by itself.
contract IndexPoolSafetySharesTest is IndexWorld {
    address internal holder = makeAddr("holder");

    function _plain() internal returns (IndexPool pool, address[] memory list) {
        pool = _unstarted(_pair(6, 18), _weights(6e17, 4e17));
        list = pool.tokens();
        uint256[] memory amounts = new uint256[](2);
        for (uint256 index; index < 2; index++) {
            amounts[index] = 1e6 * 10 ** IndexToken(list[index]).decimals();
        }
        pool.start(amounts, 1e24, FAR);
        _fundAll(holder, pool, 1e40);
    }

    /// `parts` joins of a share count pay at least what one join of their sum pays.
    function testFuzzManySmallJoinsNeverBeatOne(uint256 shares, uint8 parts) public {
        (IndexPool pool, address[] memory list) = _plain();
        uint256 count = bound(parts, 2, 30);
        shares = bound(shares, count, pool.totalSupply());
        uint256 snapshot = vm.snapshotState();
        uint256[] memory once = _paid(pool, list, shares, 1);
        vm.revertToState(snapshot);
        uint256[] memory many = _paid(pool, list, shares, count);
        for (uint256 index; index < 2; index++) {
            assertGe(many[index], once[index], "many joins pay no less");
        }
    }

    /// What `holder` pays for `shares` in `count` joins.
    function _paid(IndexPool pool, address[] memory list, uint256 shares, uint256 count)
        internal
        returns (uint256[] memory paid)
    {
        uint256[] memory before = _held(list);
        vm.startPrank(holder);
        for (uint256 part; part < count; part++) {
            uint256 piece =
                part == count - 1 ? shares - shares / count * (count - 1) : shares / count;
            pool.join(piece, _maxes(2), FAR);
        }
        vm.stopPrank();
        paid = new uint256[](2);
        uint256[] memory after_ = _held(list);
        for (uint256 index; index < 2; index++) {
            paid[index] = before[index] - after_[index];
        }
    }

    /// A pool exited down to its dead shares, then the same after a large donation has been
    /// released: a joiner who leaves at once gets back what they paid, to a raw unit.
    function testJoiningAtDustAndAfterADonationIsFair() public {
        for (uint256 run; run < 2; run++) {
            uint256 snapshot = vm.snapshotState();
            (IndexPool pool, address[] memory list) = _plain();
            pool.exit(pool.balanceOf(address(this)), _zeros(2), _none(), FAR);
            if (run == 1) {
                pool.donate(list[0], 1e12);
                vm.warp(block.timestamp + 4 days);
            }
            _joinAndLeave(pool, list, 7 * pool.DEAD_SHARES());
            vm.revertToState(snapshot);
        }
    }

    function _joinAndLeave(IndexPool pool, address[] memory list, uint256 shares) internal {
        uint256[] memory before = _held(list);
        vm.startPrank(holder);
        pool.join(shares, _maxes(2), FAR);
        uint256[] memory paid = _held(list);
        pool.exit(shares, _zeros(2), _none(), FAR);
        vm.stopPrank();
        uint256[] memory after_ = _held(list);
        for (uint256 index; index < 2; index++) {
            uint256 put = before[index] - paid[index];
            uint256 got = after_[index] - paid[index];
            assertLe(got, put, "no more than was paid");
            assertGe(got + 1, put, "less at most a raw unit");
        }
    }

    /// A hook that reverts or burns all its gas is never called by an exit, and the exit
    /// goes through.
    function testExitIgnoresABrokenHook() public {
        MockIndexHook.Mode[2] memory modes =
            [MockIndexHook.Mode.Revert, MockIndexHook.Mode.Burn];
        for (uint256 run; run < 2; run++) {
            MockIndexHook hook = new MockIndexHook();
            hook.setMode(modes[run]);
            IndexPool pool = _pool(_pair(6, 18), _equal(2), 1e6, address(hook), 1_000_000);
            pool.exit(pool.balanceOf(address(this)) / 2, _zeros(2), _none(), FAR);
        }
    }

    /// Swaps that trip the outflow limit stop swaps, not exits: every share still leaves.
    function testExitWorksWhileTheOutflowLimitIsTripped() public {
        (IndexPool pool, address[] memory list) = _plain();
        vm.startPrank(holder);
        bool tripped;
        for (uint256 step; step < 20; step++) {
            uint256 out = pool.balances()[1] / 5;
            try pool.swap(list[0], list[1], out, false, FAR, holder, FAR) { }
            catch {
                tripped = true;
                break;
            }
        }
        vm.stopPrank();
        assertTrue(tripped, "the limit was reached");
        pool.exit(pool.balanceOf(address(this)), _zeros(2), _none(), FAR);
        assertEq(pool.totalSupply(), pool.DEAD_SHARES(), "everyone out");
    }

    /// Known limit, outside the pool's promise: a token whose balance at the pool falls by
    /// itself (a negative rebase) leaves the last to exit short. Their exit of that token
    /// reverts; deferring it lets them leave with the rest, and the claim then fails.
    function testANegativeRebaseLeavesTheLastExitShort() public {
        (IndexPool pool, address[] memory list) = _plain();
        uint256 held = IndexToken(list[0]).balanceOf(address(pool));
        deal(list[0], address(pool), held / 2);
        uint256 shares = pool.balanceOf(address(this));
        vm.expectRevert();
        pool.exit(shares, _zeros(2), _none(), FAR);
        address[] memory deferring = new address[](1);
        deferring[0] = list[0];
        pool.exit(shares, _zeros(2), deferring, FAR);
        vm.expectRevert();
        pool.claim(list[0]);
    }

    function _held(address[] memory list) internal view returns (uint256[] memory held) {
        held = new uint256[](list.length);
        for (uint256 index; index < list.length; index++) {
            held[index] = IndexToken(list[index]).balanceOf(holder);
        }
    }
}
