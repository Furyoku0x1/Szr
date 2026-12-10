// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { IndexPoolsNestedWorld } from "./utils/IndexPoolsNestedWorld.sol";

/// @notice Item 3 tests for `docs/specs/index-nested.md`: every outbound path paying `S_B`
/// settles the recipient on B before `poolsMove` so paid-out shares carry no past B fees (Rule 4),
/// and pulls spend finite allowance via `poolsMove` (Rule 4).
contract IndexPoolsNestedOutboundTest is IndexPoolsNestedWorld {
    /// Rule 4: direct `exit` paying `S_B` to a fresh recipient carries zero past B fees,
    /// while an existing B holder keeps only the fees earned by their prior `S_B`.
    function testExitDirectSharePayoutCarriesNoPastFees() public {
        (uint256 idB, uint256 idA, address shareB,) = _nestedPair(100_000, 2e23, 2e23);
        address[] memory bToks = pools.tokens(idB);

        // Give alice S_A (fresh B holder) and bob both S_A and existing S_B.
        _share(idA).transfer(alice, 2e23);
        _share(idA).transfer(bob, 2e23);
        IndexShare(shareB).transfer(bob, 1e23);

        // Accrue substantial B fees before exits.
        _swapSingle(idB, bToks[0], bToks[1], 10_000e18, true);
        uint256 bobPriorB = pools.earned(idB, bob)[0];
        assertGt(bobPriorB, 0);

        // Alice exits A directly -> receives S_B with zero past B fees.
        vm.prank(alice);
        pools.exit(idA, 2e23, _zeros(2), _none(), FAR);
        assertGt(IndexShare(shareB).balanceOf(alice), 0);
        assertEq(
            pools.earned(idB, alice)[0], 0, "fresh exit recipient cannot claim past B fees"
        );

        // Bob exits A directly -> receives more S_B, keeps exact prior B fees, gains no extra.
        vm.prank(bob);
        pools.exit(idA, 2e23, _zeros(2), _none(), FAR);
        assertGt(IndexShare(shareB).balanceOf(bob), 1e23);
        assertEq(pools.earned(idB, bob)[0], bobPriorB, "existing holder gains no past B fees");

        // Future B swap DOES accrue to alice's and bob's newly received S_B.
        _swapSingle(idB, bToks[0], bToks[1], 5_000e18, true);
        assertGt(pools.earned(idB, alice)[0], 0, "alice earns future B fees");
        assertGt(pools.earned(idB, bob)[0], bobPriorB, "bob earns future B fees");
    }

    /// Rule 4 & Rule 7: deferred `exit` of `S_B` followed by both `claim(token)` and
    /// `claim(token, recipient)` pays out `S_B` carrying zero past B fees (including fees accrued
    /// while deferred).
    function testDeferredExitAndBothClaimFormsCarryNoPastFees() public {
        (uint256 idB, uint256 idA, address shareB,) = _nestedPair(100_000, 2e23, 2e23);
        address[] memory bToks = pools.tokens(idB);

        _share(idA).transfer(alice, 2e23);
        _share(idA).transfer(bob, 2e23);
        // Carol already holds S_B before receiving bob's claimed S_B.
        IndexShare(shareB).transfer(carol, 5e22);

        _swapSingle(idB, bToks[0], bToks[1], 10_000e18, true);

        address[] memory deferList = new address[](1);
        deferList[0] = shareB;
        vm.prank(alice);
        pools.exit(idA, 2e23, _zeros(2), deferList, FAR);
        vm.prank(bob);
        pools.exit(idA, 2e23, _zeros(2), deferList, FAR);

        // Accrue MORE B fees while S_B sits deferred (Rule 7 unowned remainder).
        _swapSingle(idB, bToks[0], bToks[1], 10_000e18, true);
        uint256 carolPriorB = pools.earned(idB, carol)[0];
        assertGt(carolPriorB, 0);

        // Form 1: `claim(shareB)` to msg.sender (alice, fresh B holder).
        vm.prank(alice);
        uint256 claimedAlice = pools.claim(shareB);
        assertGt(claimedAlice, 0);
        assertEq(IndexShare(shareB).balanceOf(alice), claimedAlice);
        assertEq(pools.earned(idB, alice)[0], 0, "claim(token) carries no past B fees");

        // Form 2: `claim(shareB, carol)` to existing B holder carol.
        vm.prank(bob);
        uint256 claimedCarol = pools.claim(shareB, carol);
        assertGt(claimedCarol, 0);
        assertEq(IndexShare(shareB).balanceOf(carol), 5e22 + claimedCarol);
        assertEq(
            pools.earned(idB, carol)[0], carolPriorB, "claim(token, to) adds no past B fees"
        );
        assertEq(pools.earned(idB, address(pools))[0], 0, "singleton holderFees stay zero");
    }

    /// Rule 4: `collect(A, [S_B])` paying swap fees earned in `S_B` carries no past B fees.
    function testCollectSharePayoutCarriesNoPastFees() public {
        (uint256 idB, uint256 idA, address shareB, address plain) =
            _nestedPair(100_000, 2e23, 2e23);
        address[] memory bToks = pools.tokens(idB);

        _share(idA).transfer(alice, 5e23);
        // Generate swap fees in S_B on pool A, then accrue fees on B.
        _swapSingle(idA, shareB, plain, 1e22, true);
        _swapSingle(idB, bToks[0], bToks[1], 10_000e18, true);

        address[] memory one = new address[](1);
        one[0] = shareB;
        vm.prank(alice);
        uint256[] memory got = pools.collect(idA, one);
        assertGt(got[0], 0, "alice collected S_B fees from A");
        assertEq(IndexShare(shareB).balanceOf(alice), got[0]);
        assertEq(pools.earned(idB, alice)[0], 0, "collected S_B carries no past B fees");

        // Future B swap accrues on alice's collected S_B.
        _swapSingle(idB, bToks[0], bToks[1], 5_000e18, true);
        assertGt(pools.earned(idB, alice)[0], 0);
    }

    /// Rule 4: `payProtocol(S_B)` sends protocol's `S_B` cut carrying no past B fees.
    function testPayProtocolSharePayoutCarriesNoPastFees() public {
        (uint256 idB, uint256 idA, address shareB, address plain) =
            _nestedPair(100_000, 2e23, 2e23);
        address[] memory bToks = pools.tokens(idB);

        // Generate protocol cut in S_B via both swap and donate on A.
        _swapSingle(idA, shareB, plain, 1e22, true);
        pools.donate(idA, shareB, 1e21);
        // Accrue B fees before paying protocol.
        _swapSingle(idB, bToks[0], bToks[1], 10_000e18, true);

        uint256 owedSB = pools.owed(shareB);
        assertGt(owedSB, 0);
        uint256 paid = pools.payProtocol(shareB);
        assertEq(paid, owedSB);
        assertEq(IndexShare(shareB).balanceOf(protocol), paid);
        assertEq(pools.earned(idB, protocol)[0], 0, "protocol S_B carries no past B fees");
        assertEq(pools.earned(idB, address(pools))[0], 0);

        // Future B swap DOES accrue to protocol's S_B.
        _swapSingle(idB, bToks[0], bToks[1], 5_000e18, true);
        assertGt(pools.earned(idB, protocol)[0], 0);
    }

    /// Rule 4: `swap` net payout of `S_B` to `recipient` carries no past B fees (fresh or
    /// existing holder).
    function testSwapSharePayoutCarriesNoPastFees() public {
        (uint256 idB, uint256 idA, address shareB, address plain) =
            _nestedPair(100_000, 2e23, 2e23);
        address[] memory bToks = pools.tokens(idB);

        IndexShare(shareB).transfer(bob, 5e22);
        _swapSingle(idB, bToks[0], bToks[1], 10_000e18, true);
        uint256 bobPriorB = pools.earned(idB, bob)[0];
        assertGt(bobPriorB, 0);

        // Swap plain -> S_B to fresh recipient alice.
        IndexPools.Step[] memory s1 = _singleStep(idA, plain, shareB, 1e22, true);
        (, uint256[] memory out1) = pools.swap(s1, alice, FAR);
        assertGt(out1[0], 0);
        assertEq(IndexShare(shareB).balanceOf(alice), out1[0]);
        assertEq(
            pools.earned(idB, alice)[0], 0, "swap S_B payout to fresh carries no past B fees"
        );

        // Swap plain -> S_B to existing holder bob.
        (, uint256[] memory out2) = pools.swap(s1, bob, FAR);
        assertGt(out2[0], 0);
        assertEq(IndexShare(shareB).balanceOf(bob), 5e22 + out2[0]);
        assertEq(pools.earned(idB, bob)[0], bobPriorB, "swap S_B payout adds no past B fees");
        assertEq(pools.earned(idB, address(pools))[0], 0);
    }

    /// Rule 4: pulling `S_B` via `poolsMove` spends finite allowance and reverts on shortage.
    function testSharePullSpendsFiniteAllowance() public {
        (, uint256 idA, address shareB, address plain) = _nestedPair(100_000, 2e23, 2e23);
        IndexShare(shareB).transfer(alice, 5e22);
        IndexPools.Step[] memory step = _singleStep(idA, shareB, plain, 1e21, true);

        // Insufficient allowance reverts ERC20.InsufficientAllowance.
        vm.prank(alice);
        IndexShare(shareB).approve(address(pools), 1e21 - 1);
        vm.prank(alice);
        vm.expectRevert(ERC20.InsufficientAllowance.selector);
        pools.swap(step, alice, FAR);

        // Exact finite allowance succeeds and decrements to 0.
        vm.prank(alice);
        IndexShare(shareB).approve(address(pools), 1e21);
        vm.prank(alice);
        pools.swap(step, alice, FAR);
        assertEq(
            IndexShare(shareB).allowance(alice, address(pools)), 0, "finite allowance spent"
        );
    }
}
