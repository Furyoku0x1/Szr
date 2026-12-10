// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexPoolsSwapsKit } from "./utils/IndexPoolsSwapsKit.sol";

/// @notice `claim` (deferred exits) and `payProtocol` are contract-wide: what they pay is the
/// sum over every pool, and neither can take a pool's stored balance or another holder's
/// deferred amount.
contract IndexPoolsContractWideTest is IndexPoolsSwapsKit {
    using FixedPointMathLib for uint256;

    address[] internal list;
    uint256 internal poolA;
    uint256 internal poolB;
    address internal mallory = makeAddr("mallory");

    function setUp() public override {
        super.setUp();
        list = _tokens(_pair(18, 18));
        poolA = _evenPool(list, 100_000);
        poolB = _poolWithTokens(list, _weights(6e17, 4e17), _units(80_000, 80_000), FEE);
        _fundAll(alice, list, 1e30);
        _fundAll(bob, list, 1e30);
        _fundAll(mallory, list, 1e30);
    }

    function _join(address who, uint256 id, uint256 shares) internal {
        vm.prank(who);
        pools.join(id, shares, _maxes(2), FAR);
    }

    function _exitDeferring(address who, uint256 id, uint256 shares, address token)
        internal
        returns (uint256 deferredNow)
    {
        address[] memory one = new address[](1);
        one[0] = token;
        uint256 before = pools.deferred(who, token);
        vm.prank(who);
        pools.exit(id, shares, _zeros(2), one, FAR);
        return pools.deferred(who, token) - before;
    }

    // ---------------------------------------------------------------- claim

    function testDeferredFromTwoPoolsAddUp() public {
        _join(alice, poolA, 1e22);
        _join(alice, poolB, 2e22);
        _join(bob, poolA, 5e21);
        uint256 fromA = _exitDeferring(alice, poolA, 1e22, list[0]);
        uint256 fromB = _exitDeferring(alice, poolB, 2e22, list[0]);
        uint256 bobs = _exitDeferring(bob, poolA, 5e21, list[0]);
        assertGt(fromA, 0);
        assertGt(fromB, 0);
        assertEq(pools.deferred(alice, list[0]), fromA + fromB, "the two add up");
        assertEq(pools.deferred(bob, list[0]), bobs, "another holder's is its own");
        uint256 held = _balanceOf(list[0], alice);
        uint256[] memory storedA = pools.balances(poolA);
        uint256[] memory storedB = pools.balances(poolB);
        vm.prank(alice);
        assertEq(pools.claim(list[0]), fromA + fromB);
        assertEq(_balanceOf(list[0], alice), held + fromA + fromB);
        assertEq(pools.deferred(alice, list[0]), 0);
        assertEq(pools.deferred(bob, list[0]), bobs, "bob's is untouched");
        assertEq(
            abi.encode(pools.balances(poolA)), abi.encode(storedA), "no pool's stored moved"
        );
        assertEq(abi.encode(pools.balances(poolB)), abi.encode(storedB));
        vm.prank(alice);
        assertEq(pools.claim(list[0]), 0, "once only");
        assertEq(_balanceOf(list[0], alice), held + fromA + fromB);
    }

    function testClaimToARecipientAndItsRefusals() public {
        _join(alice, poolA, 1e22);
        uint256 amount = _exitDeferring(alice, poolA, 1e22, list[1]);
        vm.startPrank(alice);
        vm.expectRevert(IndexPoolsState.InvalidRecipient.selector);
        pools.claim(list[1], address(0));
        vm.expectRevert(IndexPoolsState.InvalidRecipient.selector);
        pools.claim(list[1], address(pools));
        assertEq(pools.claim(list[1], mallory), amount);
        vm.stopPrank();
        assertEq(_balanceOf(list[1], mallory), 1e30 + amount);
    }

    /// A deferred exit never calls the token, so a paused token cannot stop the holder from
    /// leaving; the claim waits for the token, and still pays all of it after.
    function testPausedTokenDelaysOnlyTheClaim() public {
        _join(alice, poolA, 1e22);
        IndexToken(list[0]).setPaused(true);
        uint256 amount = _exitDeferring(alice, poolA, 1e22, list[0]);
        assertGt(amount, 0);
        vm.prank(alice);
        vm.expectRevert(SafeTransferLib.TransferFailed.selector);
        pools.claim(list[0]);
        assertEq(pools.deferred(alice, list[0]), amount, "kept");
        vm.prank(mallory);
        assertEq(pools.claim(list[0]), 0, "nothing owed to mallory, nothing called");
        IndexToken(list[0]).setPaused(false);
        vm.prank(alice);
        assertEq(pools.claim(list[0]), amount);
    }

    // ---------------------------------------------------------------- payProtocol

    function _cut(uint256 amountIn) internal view returns (uint256) {
        return amountIn.mulWadUp(FEE) * pools.PROTOCOL_CUT_BPS() / 10_000;
    }

    function testProtocolIsPaidTheSumOfCutsFromEveryPool() public {
        uint256 expected;
        _swapSingle(poolA, list[0], list[1], 1000e18, true);
        expected += _cut(1000e18);
        _swapSingle(poolB, list[0], list[1], 2500e18, true);
        expected += _cut(2500e18);
        _swapSingle(poolB, list[0], list[1], 700e18, true);
        expected += _cut(700e18);
        pools.donate(poolA, list[0], 10_000e18);
        expected += 3000e18;
        pools.donate(poolB, list[0], 1e20);
        expected += 3e19;
        assertEq(pools.owed(list[0]), expected, "one figure for the token");
        assertEq(pools.owed(list[1]), 0, "the other token has none");
        uint256 held = _balanceOf(list[0], protocol);
        vm.prank(mallory);
        assertEq(pools.payProtocol(list[0]), expected, "anyone may call it");
        assertEq(_balanceOf(list[0], protocol), held + expected, "and it goes to the protocol");
        assertEq(pools.owed(list[0]), 0);
        assertEq(pools.payProtocol(list[0]), 0, "once only");
        assertEq(_balanceOf(list[0], protocol), held + expected);
        assertEq(_balanceOf(list[0], mallory), 1e30, "the caller gains nothing");
    }

    function testPayProtocolWithNothingOwedMovesNothing() public {
        IndexToken(list[0]).setPaused(true);
        assertEq(pools.payProtocol(list[0]), 0, "no transfer, so a paused token cannot stop it");
        assertEq(pools.payProtocol(list[1]), 0);
    }

    // ---------------------------------------------------------------- neither takes stored

    /// An account with nothing deferred and a contract full of other people's money gets
    /// nothing from `claim` or `payProtocol`, in either form.
    function testStrangersTakeNothingWithClaimOrPayProtocol() public {
        _join(alice, poolA, 1e22);
        _exitDeferring(alice, poolA, 5e21, list[0]);
        _swapSingle(poolA, list[0], list[1], 1000e18, true);
        uint256 vault = _balanceOf(list[0], address(pools));
        uint256 theirs = pools.deferred(alice, list[0]);
        uint256[] memory stored = pools.balances(poolA);
        vm.startPrank(mallory);
        assertEq(pools.claim(list[0]), 0);
        assertEq(pools.claim(list[0], mallory), 0);
        assertEq(pools.claim(list[1]), 0);
        vm.stopPrank();
        assertEq(_balanceOf(list[0], mallory), 1e30);
        assertEq(_balanceOf(list[0], address(pools)), vault);
        assertEq(pools.deferred(alice, list[0]), theirs);
        assertEq(abi.encode(pools.balances(poolA)), abi.encode(stored));
    }

    /// After the protocol and every deferred exit are paid, every holder of every pool can
    /// still take all their shares out: neither call touched what a pool keeps.
    function testEveryoneStillLeavesAfterClaimsAndPayments() public {
        _join(alice, poolA, 1e22);
        _join(bob, poolB, 2e22);
        _exitDeferring(alice, poolA, 4e21, list[0]);
        _exitDeferring(bob, poolB, 8e21, list[0]);
        _swapSingle(poolA, list[0], list[1], 3000e18, true);
        _swapSingle(poolB, list[1], list[0], 2000e18, true);
        pools.donate(poolB, list[0], 1e21);
        pools.payProtocol(list[0]);
        pools.payProtocol(list[1]);
        vm.prank(alice);
        pools.claim(list[0]);
        vm.prank(bob);
        pools.claim(list[0]);
        uint256 shareA = _share(poolA).balanceOf(alice);
        uint256 shareB = _share(poolB).balanceOf(bob);
        vm.prank(alice);
        pools.exit(poolA, shareA, _zeros(2), _none(), FAR);
        vm.prank(bob);
        pools.exit(poolB, shareB, _zeros(2), _none(), FAR);
        uint256 mineA = _share(poolA).balanceOf(address(this));
        uint256 mineB = _share(poolB).balanceOf(address(this));
        pools.exit(poolA, mineA, _zeros(2), _none(), FAR);
        pools.exit(poolB, mineB, _zeros(2), _none(), FAR);
        address[] memory holders = new address[](0);
        _assertSolvent(list[0], holders);
        _assertSolvent(list[1], holders);
    }

    // ---------------------------------------------------------------- the whole ledger

    function _fullSolvent(address token) internal view {
        address[] memory who = new address[](5);
        who[0] = address(this);
        who[1] = alice;
        who[2] = bob;
        who[3] = mallory;
        who[4] = pools.DEAD();
        uint256 recorded = pools.owed(token);
        for (uint256 id = 1; id <= pools.poolCount(); id++) {
            recorded += _stored(id, token) + pools.unreleased(id, token);
            for (uint256 k; k < who.length; k++) {
                recorded += pools.earned(id, who[k])[_idx(id, token)];
            }
        }
        for (uint256 k; k < who.length; k++) {
            recorded += pools.deferred(who[k], token);
        }
        assertGe(_balanceOf(token, address(pools)), recorded, "invariant 1: solvent");
    }

    function _idx(uint256 id, address token) internal view returns (uint256) {
        address[] memory own = pools.tokens(id);
        for (uint256 index; index < own.length; index++) {
            if (own[index] == token) return index;
        }
        revert("token");
    }

    function _act(uint256 roll, uint256 seed) internal {
        address who = roll % 3 == 0 ? alice : bob;
        uint256 id = (seed % 2 == 0) ? poolA : poolB;
        uint256 kind = roll % 7;
        if (kind == 0) _join(who, id, 1e21 + seed % 1e21);
        if (kind == 1) _exitSome(who, id, seed);
        if (kind == 2) {
            _swapSingle(id, list[seed % 2], list[1 - seed % 2], 100e18 + seed % 900e18, true);
        }
        if (kind == 3) pools.donate(id, list[seed % 2], 1e18 + seed % 1e20);
        if (kind == 4) {
            vm.prank(who);
            pools.claim(list[seed % 2]);
        }
        if (kind == 5) pools.payProtocol(list[seed % 2]);
        if (kind == 6) vm.warp(block.timestamp + seed % (2 * pools.DONATION_RELEASE()));
    }

    function _exitSome(address who, uint256 id, uint256 seed) internal {
        uint256 held = _share(id).balanceOf(who);
        if (held == 0) return;
        _exitDeferring(who, id, held / 2 + 1, list[seed % 2]);
    }

    /// Random joins, exits that defer, swaps, donations, claims and payments over two pools
    /// that share both tokens: after every step the contract holds everything it owes.
    function testFuzzTheLedgerStaysSolvent(uint256 seed) public {
        for (uint256 step; step < 14; step++) {
            uint256 roll = uint256(keccak256(abi.encode(seed, step)));
            _act(roll, roll >> 128);
            _fullSolvent(list[0]);
            _fullSolvent(list[1]);
        }
    }
}
