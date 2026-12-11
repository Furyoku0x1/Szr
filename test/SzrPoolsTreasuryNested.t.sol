// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console } from "forge-std/console.sol";
import { PoolsTreasuryWorld } from "./utils/PoolsTreasuryWorld.sol";
import { TestAsset } from "./utils/TestAsset.sol";
import { INestedIndexPools } from "./utils/IndexPoolsNestedWorld.sol";
import { TreasuryPoolsRoutes } from "../src/treasury/TreasuryPoolsRoutes.sol";
import { IndexMath } from "../src/index/IndexMath.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";

/// @dev A cut paid in an inner pool's share: it reaches the treasury, earns the inner pool's
/// fees, and leaves only through the outer pool's INDEX hop or `exitIndex`.
contract SzrPoolsTreasuryNestedTest is PoolsTreasuryWorld {
    uint256 internal idB;
    address internal shareB;
    uint256 internal idA;
    address internal shareA;
    address internal low;
    address internal high;

    function setUp() public override {
        super.setUp();
        (idB, shareB, idA, shareA) = _nested();
        (low, high) = _sorted(address(coin), address(usdg));
    }

    function _swap(uint256 id, address tokenIn, address tokenOut, uint256 amount) internal {
        IndexPools.Step[] memory steps = new IndexPools.Step[](1);
        steps[0] = IndexPools.Step(id, tokenIn, tokenOut, amount, true, 0);
        pools.swap(steps, address(this), FAR);
    }

    /// Sells B's share into A until the pools owe a cut in B's share, and pays it.
    function _cut() internal returns (uint256 paid) {
        for (uint256 index; index < 4; index++) {
            _swap(idA, shareB, address(backing), 1_000e18);
        }
        assertGt(pools.owed(shareB), 0);
        paid = pools.payProtocol(shareB);
        assertEq(TestAsset(shareB).balanceOf(address(treasury)), paid, "the cut is here");
    }

    function _feesOnB() internal {
        _swap(idB, address(coin), address(usdg), 1_000e18);
        _swap(idB, address(usdg), address(coin), 1_000e18);
    }

    function test_aShareCutIsSoldThroughTheOuterPool() public {
        uint256 paid = _cut();
        _mark();
        (uint256 backed, uint256 fee) =
            treasury.back(shareB, paid, _route(_indexHop(shareA, address(backing))), 1, FAR);
        assertGt(backed + fee, 0);
        _assertBacked(backed, fee);
        assertEq(TestAsset(shareB).balanceOf(address(treasury)), 0, "all sold");
        assertEq(TestAsset(shareB).allowance(address(treasury), address(pools)), 0, "approval");
    }

    function test_aStrangersCollectIndexPaysTheInnerPoolsFeesToTheTreasuryOnly() public {
        _cut();
        _feesOnB();
        uint256[] memory earned = pools.earned(idB, address(treasury));
        assertGt(earned[0], 0);
        assertGt(earned[1], 0);
        uint256 lowBefore = TestAsset(low).balanceOf(address(treasury));
        uint256 highBefore = TestAsset(high).balanceOf(address(treasury));
        vm.prank(alice);
        uint256[] memory paid = treasury.collectIndex(idB, _list(low, high));
        assertEq(paid[0], earned[0]);
        assertEq(paid[1], earned[1]);
        assertEq(TestAsset(low).balanceOf(address(treasury)), lowBefore + earned[0]);
        assertEq(TestAsset(high).balanceOf(address(treasury)), highBefore + earned[1]);
        assertEq(TestAsset(low).balanceOf(alice), 0, "stranger got nothing");
        assertEq(TestAsset(high).balanceOf(alice), 0, "stranger got nothing");
        assertEq(pools.earned(idB, address(treasury))[0], 0);
    }

    /// The INDEX hop's pull of the share leaves the treasury's earned fees with it.
    function test_sellingTheShareKeepsTheFeesItEarned() public {
        uint256 paid = _cut();
        _feesOnB();
        uint256[] memory earned = pools.earned(idB, address(treasury));
        assertGt(earned[0], 0);
        treasury.back(shareB, paid, _route(_indexHop(shareA, address(backing))), 1, FAR);
        uint256[] memory kept = pools.earned(idB, address(treasury));
        assertEq(kept[0], earned[0], "kept");
        assertEq(kept[1], earned[1], "kept");
        uint256[] memory collected = treasury.collectIndex(idB, _list(low, high));
        assertEq(collected[0], earned[0]);
    }

    function test_exitIndexTurnsTheCutIntoTheInnerTokens() public {
        uint256 paid = _cut();
        uint256[] memory preview = pools.previewExit(idB, paid);
        vm.prank(alice);
        vm.expectRevert(TreasuryPoolsRoutes.NotManager.selector);
        treasury.exitIndex(idB, paid, new uint256[](2), new address[](0), FAR);
        treasury.exitIndex(idB, paid, preview, new address[](0), FAR);
        assertEq(TestAsset(shareB).balanceOf(address(treasury)), 0);
        assertEq(TestAsset(low).balanceOf(address(treasury)), preview[0]);
        assertEq(TestAsset(high).balanceOf(address(treasury)), preview[1]);
    }

    function test_claimIndexPaysADeferredExitTokenToTheTreasury() public {
        uint256 paid = _cut();
        treasury.exitIndex(idB, paid, new uint256[](2), _list(address(coin)), FAR);
        uint256 deferred = pools.deferred(address(treasury), address(coin));
        assertGt(deferred, 0);
        assertEq(coin.balanceOf(address(treasury)), 0, "deferred, not paid");
        assertGt(usdg.balanceOf(address(treasury)), 0, "the other token is paid");
        vm.prank(alice);
        assertEq(treasury.claimIndex(address(coin)), deferred);
        assertEq(coin.balanceOf(address(treasury)), deferred);
        assertEq(coin.balanceOf(alice), 0);
        assertEq(pools.deferred(address(treasury), address(coin)), 0);
    }

    /// The outer pool's cap on its share input binds: one swap may bring at most 30% of what
    /// the pool holds of that share (`MaxInRatio`), so a large cut cannot be sold at once.
    /// (The uint128 balance cap, `BalanceTooHigh`, cannot bind on a share: what the outer pool
    /// holds plus the sale is at most the share's supply, itself at most 2^128 - 1.)
    /// `exitIndex` still works.
    function test_aSaleTheOuterPoolRefusesCanStillBeExited() public {
        TestAsset(shareB).transfer(address(treasury), 500_000e18);
        vm.expectRevert(IndexMath.MaxInRatio.selector);
        treasury.back(shareB, 500_000e18, _route(_indexHop(shareA, address(backing))), 1, FAR);
        assertEq(TestAsset(shareB).allowance(address(treasury), address(pools)), 0);
        treasury.exitIndex(idB, 500_000e18, new uint256[](2), new address[](0), FAR);
        assertEq(TestAsset(shareB).balanceOf(address(treasury)), 0);
        assertEq(coin.balanceOf(address(treasury)), 50_000e18, "half of B");
        assertEq(usdg.balanceOf(address(treasury)), 50_000e18, "half of B");
    }

    /// The pool manager is a registered venue: a v4 hop pays shares out of it to the treasury, and
    /// the next hop sells them into the outer pool in the same route.
    function test_aV4HopPayingSharesOutThenAnIndexHopOnThatShareSucceeds() public {
        assertTrue(pools.isVenue(address(manager)));
        TestAsset(shareB).approve(address(provider), type(uint256).max);
        PoolKey memory key = _v4Pool(address(coin), shareB);
        TreasuryPoolsRoutes.Hop[] memory route =
            _route(_v4Hop(key, shareB), _indexHop(shareA, address(backing)));
        (uint256 backed, uint256 fee) = _back(coin, 100e18, route);
        assertGt(backed + fee, 0);
        _assertBacked(backed, fee);
        assertEq(TestAsset(shareB).balanceOf(address(treasury)), 0);
        assertEq(TestAsset(shareB).allowance(address(treasury), address(pools)), 0);
        assertEq(coin.allowance(address(treasury), address(pools)), 0);
    }
}

/// @dev The gas of `back` through one INDEX hop on a nested pool as large as the pools allow:
/// two 8-token inner pools sharing 3 tokens under an outer pool of both shares and WETH (16
/// fee tokens), fees on every inner token first, every address made cold. No hook. Printed,
/// and checked against the 16,777,216 transaction cap; run on both profiles.
contract SzrPoolsTreasuryNestedGasTest is PoolsTreasuryWorld {
    uint256 internal constant CAP = 16_777_216;

    address[] internal all;
    address internal shareOne;
    address internal shareA;

    function _sortedAssets(uint256 count) internal returns (address[] memory list) {
        list = new address[](count);
        for (uint256 index; index < count; index++) {
            TestAsset made = new TestAsset();
            made.mint(address(this), 1e40);
            made.approve(address(pools), type(uint256).max);
            list[index] = address(made);
            all.push(address(made));
        }
        for (uint256 index = 1; index < count; index++) {
            address moving = list[index];
            uint256 at = index;
            while (at > 0) {
                if (list[at - 1] < moving) break;
                list[at] = list[at - 1];
                at--;
            }
            list[at] = moving;
        }
    }

    function _slice(address[] memory list, uint256 from)
        internal
        pure
        returns (address[] memory)
    {
        address[] memory out = new address[](8);
        for (uint256 index; index < 8; index++) {
            out[index] = list[from + index];
        }
        return out;
    }

    function _same(uint256 count, uint256 value) internal pure returns (uint256[] memory out) {
        out = new uint256[](count);
        for (uint256 index; index < count; index++) {
            out[index] = value;
        }
    }

    function _inner(address[] memory list) internal returns (uint256 id, address share) {
        id = pools.create("B", "B", list, _same(8, 1.25e17), FEE, address(0));
        pools.start(id, _same(8, 1_000_000e18), 1e24, FAR);
        share = pools.pool(id).share;
        TestAsset(share).approve(address(pools), type(uint256).max);
        all.push(share);
    }

    /// Every token of the pool is the input of one swap, so each earns a fee.
    function _feesOn(uint256 id, address[] memory list) internal {
        for (uint256 index; index < 8; index++) {
            IndexPools.Step[] memory steps = new IndexPools.Step[](1);
            steps[0] = IndexPools.Step(id, list[index], list[(index + 1) % 8], 1e20, true, 0);
            pools.swap(steps, address(this), FAR);
        }
    }

    function _three(address a, address b, address c) internal pure returns (address[] memory) {
        address[] memory list = new address[](3);
        (list[0], list[1], list[2]) = (a, b, c);
        for (uint256 index = 1; index < 3; index++) {
            address moving = list[index];
            uint256 at = index;
            while (at > 0) {
                if (list[at - 1] < moving) break;
                list[at] = list[at - 1];
                at--;
            }
            list[at] = moving;
        }
        return list;
    }

    address internal one;
    address internal two;
    uint256 internal idOuter;
    address[] internal list;

    /// The rig, with fees on every inner token after the outer pool last synced, and the
    /// treasury holding 1,000 of the first inner share and 100,000 of the outer share.
    function _rig() internal {
        list = _sortedAssets(13);
        uint256 idOne;
        uint256 idTwo;
        (idOne, one) = _inner(_slice(list, 0));
        (idTwo, two) = _inner(_slice(list, 5));
        address[] memory outer = _three(one, two, address(backing));
        uint256[] memory weights = new uint256[](3);
        (weights[0], weights[1], weights[2]) = (3e17, 3e17, 4e17);
        idOuter = pools.create("A", "A", outer, weights, FEE, address(0));
        pools.start(idOuter, _same(3, 100_000e18), 1e24, FAR);
        assertEq(INestedIndexPools(address(pools)).feeTokens(idOuter).length, 16);
        shareA = pools.pool(idOuter).share;
        TestAsset(one).transfer(address(treasury), 1_000e18);
        TestAsset(shareA).transfer(address(treasury), 100_000e18);
        _feesOn(idOne, _slice(list, 0));
        _feesOn(idTwo, _slice(list, 5));
    }

    function _coolAll() internal {
        for (uint256 index; index < all.length; index++) {
            vm.cool(all[index]);
        }
        vm.cool(address(pools));
        vm.cool(pools.aux());
        vm.cool(address(treasury));
        vm.cool(address(backing));
        vm.cool(shareA);
    }

    function _measure(bytes memory data, string memory label) internal returns (uint256 used) {
        _coolAll();
        uint256 start = gasleft();
        (bool ok,) = address(treasury).call(data);
        used = start - gasleft();
        assertTrue(ok, label);
        console.log(label, used);
        assertLt(used, CAP, "under the transaction cap");
    }

    function test_gasOfBackThroughTheLargestNestedPool() public {
        _rig();
        TreasuryPoolsRoutes.Hop[] memory route = _route(_indexHop(shareA, address(backing)));
        _measure(
            abi.encodeCall(treasury.back, (one, 1_000e18, route, 1, FAR)),
            "back, nested INDEX hop, 8+8 inner tokens, 16 fee tokens:"
        );
    }

    /// One inner share for the other, then the other for WETH: both inner pools are synced.
    function test_gasOfBackSyncingBothInnerPools() public {
        _rig();
        TreasuryPoolsRoutes.Hop[] memory route =
            _route(_indexHop(shareA, two), _indexHop(shareA, address(backing)));
        _measure(
            abi.encodeCall(treasury.back, (one, 1_000e18, route, 1, FAR)),
            "back, two INDEX hops syncing both 8-token inner pools:"
        );
    }

    function test_gasOfExitIndexOnTheLargestNestedPool() public {
        _rig();
        _measure(
            abi.encodeCall(
                treasury.exitIndex,
                (idOuter, 100_000e18, new uint256[](3), new address[](0), FAR)
            ),
            "exitIndex, outer pool of 16 fee tokens:"
        );
    }

    function test_gasOfCollectIndexOfAllSixteenFeeTokens() public {
        _rig();
        address[] memory feeTokens = INestedIndexPools(address(pools)).feeTokens(idOuter);
        _measure(
            abi.encodeCall(treasury.collectIndex, (idOuter, feeTokens)),
            "collectIndex, all 16 fee tokens:"
        );
    }
}
