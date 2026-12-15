// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import {
    IIndexPoolsVenueAccess,
    UniswapVenueAdapter
} from "../src/index/venues/UniswapVenueAdapter.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { TestVenueAdapter } from "./utils/TestVenueAdapter.sol";
import { AuditV2Factory, AuditV2Pair } from "./utils/UniswapVenueMocks.sol";
import { IndexPoolsCustodianWorld } from "./IndexPoolsCustodianKit.t.sol";

/// @notice `UniswapVenueAdapter` (`docs/specs/index-pools-prelaunch-fixes.md`, Part 1).
contract UniswapVenueAdapterTest is IndexPoolsCustodianWorld {
    uint256 internal id;
    address internal share;
    address[] internal toks;
    AuditV2Factory internal factory;
    AuditV2Pair internal pair;
    UniswapVenueAdapter internal uni;
    address internal lp = makeAddr("lp");
    address internal lp2 = makeAddr("lp2");

    function setUp() public override {
        super.setUp();
        address[] memory list;
        (id, list) = _plainForActor();
        toks = list;
        share = _shareOf(id);
        factory = new AuditV2Factory();
        pair = new AuditV2Pair(address(factory), share, toks[0]);
        factory.set(share, toks[0], address(pair));
        uni = new UniswapVenueAdapter(IIndexPoolsVenueAccess(address(pools)));
        pools.setAdapter(address(uni), true);
        uni.setV2Factory(address(factory), true);
        pools.registerVenue(address(pair), address(uni));
        vm.roll(block.number + 1);
        _seed(id, address(pair), 2e23);
    }

    function _stake(address who, AuditV2Pair lpToken, uint256 amount) internal {
        lpToken.mint(who, amount);
        vm.startPrank(who);
        lpToken.approve(address(uni), type(uint256).max);
        uni.stake(address(lpToken), amount);
        vm.stopPrank();
    }

    function _accrue(uint256 poolId) internal {
        address[] memory list = pools.tokens(poolId);
        _swapSingle(poolId, list[0], list[1], 1e21, true);
        _swapSingle(poolId, list[1], list[0], 1e21, true);
    }

    function _sum(uint256[] memory list) internal pure returns (uint256 total) {
        for (uint256 i; i < list.length; i++) {
            total += list[i];
        }
    }

    // ---------------------------------------------------------------- exits (D1, D2)

    function test_movedPairKeepsExitAndHarvestedRewards() public {
        _exitAfter(true, false);
    }

    function test_revokedAdapterKeepsExitAndHarvestedRewards() public {
        _exitAfter(false, true);
    }

    function test_movedThenRevokedKeepsExitAndHarvestedRewards() public {
        _exitAfter(true, true);
    }

    /// Harvests, then moves the pair and/or revokes this adapter, accrues more fees, and
    /// leaves through `claim` and `unstake` with every fee token skipped.
    function _exitAfter(bool move, bool revoke) internal {
        _stake(lp, pair, 1e18);
        _accrue(id);
        uni.harvest(address(pair));
        (, uint256[] memory owed) = uni.earned(address(pair), id, lp);
        assertGt(_sum(owed), 0, "rewards harvested before the change");
        if (move) {
            TestVenueAdapter next = new TestVenueAdapter();
            next.allow(address(pair));
            pools.setAdapter(address(next), true);
            pools.setVenueAdapter(address(pair), address(next));
        }
        if (revoke) pools.setAdapter(address(uni), false);
        _accrue(id);
        uint256[] memory venueBefore = pools.earned(id, address(pair));
        assertGt(_sum(venueBefore), 0);
        vm.startPrank(lp);
        uint256[] memory paid = uni.claim(address(pair), id, toks, true);
        uni.unstake(address(pair), 4e17);
        uni.unstake(address(pair), 6e17, toks);
        vm.stopPrank();
        for (uint256 i; i < paid.length; i++) {
            assertEq(paid[i], owed[i], "harvested rewards paid");
        }
        assertEq(pair.balanceOf(lp), 1e18, "LP returned");
        assertEq(uni.totalStaked(address(pair)), 0);
        // D2: the old adapter no longer collects; the fees stay with the venue.
        uint256[] memory venueAfter = pools.earned(id, address(pair));
        for (uint256 i; i < venueAfter.length; i++) {
            assertEq(venueAfter[i], venueBefore[i], "nothing collected");
        }
    }

    // ---------------------------------------------------------------- blocked fee token (D3)

    function test_blockedFeeTokenLeavesWithoutHarvest() public {
        _stake(lp, pair, 1e18);
        _stake(lp2, pair, 1e18);
        _accrue(id);
        uint256[] memory venueEarned = pools.earned(id, address(pair));
        assertGt(venueEarned[1], 0);
        vm.mockCallRevert(
            toks[1], abi.encodeWithSelector(ERC20.transfer.selector, address(uni)), "blocked"
        );
        vm.startPrank(lp);
        vm.expectRevert(SafeTransferLib.TransferFailed.selector);
        uni.unstake(address(pair), 1e18);
        uni.unstake(address(pair), 1e18, toks);
        vm.stopPrank();
        assertEq(pair.balanceOf(lp), 1e18, "LP returned while the token refuses");
        vm.clearMockedCalls();
        // The leaver's part of the fees not yet collected goes to the remaining staker.
        vm.prank(lp2);
        uint256[] memory paid = uni.claim(address(pair), id, toks, true);
        for (uint256 i; i < paid.length; i++) {
            assertApproxEqAbs(paid[i], venueEarned[i], 2, "remaining staker gets it all");
        }
        vm.prank(lp);
        paid = uni.claim(address(pair), id, toks, true);
        assertEq(_sum(paid), 0, "the leaver gave it up");
    }

    // ---------------------------------------------------------------- distribution

    function test_stakersSplitByStakeAndLateStakerGetsNoEarlierFees() public {
        _stake(lp, pair, 1e18);
        _accrue(id);
        uint256[] memory early = pools.earned(id, address(pair));
        _stake(lp2, pair, 3e18);
        vm.prank(lp2);
        assertEq(
            _sum(uni.claim(address(pair), id, toks, true)), 0, "late staker: no earlier fees"
        );
        vm.prank(lp);
        uint256[] memory paid = uni.claim(address(pair), id, toks, true);
        for (uint256 i; i < paid.length; i++) {
            assertApproxEqAbs(paid[i], early[i], 1);
        }
        _accrue(id);
        uint256[] memory later = pools.earned(id, address(pair));
        vm.prank(lp);
        uint256[] memory first = uni.claim(address(pair), id, toks, true);
        vm.prank(lp2);
        uint256[] memory second = uni.claim(address(pair), id, toks, true);
        for (uint256 i; i < later.length; i++) {
            assertGt(later[i], 0);
            assertApproxEqAbs(first[i], later[i] / 4, 2, "a quarter");
            assertApproxEqAbs(second[i], later[i] * 3 / 4, 2, "three quarters");
        }
    }

    function test_pairOfTwoSharesHarvestsAndPaysBothIds() public {
        (uint256 id2,) = _plainForActor();
        address share2 = _shareOf(id2);
        AuditV2Pair both = new AuditV2Pair(address(factory), share, share2);
        factory.set(share, share2, address(both));
        pools.registerVenue(address(both), address(uni));
        vm.roll(block.number + 1);
        _seed(id, address(both), 2e23);
        _seed(id2, address(both), 2e23);
        _stake(lp, both, 1e18);
        _accrue(id);
        _accrue(id2);
        uint256[] memory earned1 = pools.earned(id, address(both));
        uint256[] memory earned2 = pools.earned(id2, address(both));
        uni.harvest(address(both));
        vm.startPrank(lp);
        uint256[] memory paid1 = uni.claim(address(both), id, toks, true);
        uint256[] memory paid2 = uni.claim(address(both), id2, pools.tokens(id2), true);
        vm.stopPrank();
        assertGt(_sum(earned1), 0);
        assertGt(_sum(earned2), 0);
        for (uint256 i; i < paid1.length; i++) {
            assertApproxEqAbs(paid1[i], earned1[i], 1);
            assertApproxEqAbs(paid2[i], earned2[i], 1);
        }
    }

    function test_noStakersHarvestGoesToProtocol() public {
        _accrue(id);
        uint256[] memory venueEarned = pools.earned(id, address(pair));
        uni.harvest(address(pair));
        for (uint256 i; i < toks.length; i++) {
            assertGt(venueEarned[i], 0);
            assertEq(uni.protocolOwed(toks[i]), venueEarned[i], "owed to the protocol");
            uint256 before = ERC20(toks[i]).balanceOf(uni.protocol());
            uni.payProtocol(toks[i]);
            assertEq(ERC20(toks[i]).balanceOf(uni.protocol()), before + venueEarned[i]);
            assertEq(uni.protocolOwed(toks[i]), 0);
        }
    }

    // ---------------------------------------------------------------- credit as received (D4)

    /// A fee token that takes 10% on transfer: the protocol's part and every staker's part
    /// are credited by what arrived, so all are paid and only dust is left.
    function test_feeOnTransferTokenAllPaidAndOnlyDustLeft() public {
        IndexToken taxed = IndexToken(toks[1]);
        // Swaps refuse a taxed token, so the fee is switched on only around each harvest.
        _accrue(id);
        uint256 toProtocol = pools.earned(id, address(pair))[1];
        taxed.setFee(1000);
        uni.harvest(address(pair));
        taxed.setFee(0);
        assertApproxEqAbs(uni.protocolOwed(address(taxed)), toProtocol * 9 / 10, 1);
        _stake(lp, pair, 1e18);
        _stake(lp2, pair, 3e18);
        _accrue(id);
        uint256 reported = pools.earned(id, address(pair))[1];
        taxed.setFee(1000);
        uni.harvest(address(pair));
        (, uint256[] memory first) = uni.earned(address(pair), id, lp);
        (, uint256[] memory second) = uni.earned(address(pair), id, lp2);
        assertApproxEqAbs(first[1] + second[1], reported * 9 / 10, 2, "nine tenths");
        vm.prank(lp);
        uni.claim(address(pair), id, toks, true);
        vm.prank(lp2);
        uni.claim(address(pair), id, toks, true);
        uni.payProtocol(address(taxed));
        assertEq(uni.protocolOwed(address(taxed)), 0);
        assertLe(taxed.balanceOf(address(uni)), 2, "only dust left");
    }

    /// A normal token is credited exactly what `collectFor` reports.
    function test_normalTokenCreditedAsReported() public {
        _stake(lp, pair, 1e18);
        _accrue(id);
        uint256[] memory reported = pools.earned(id, address(pair));
        uni.harvest(address(pair));
        (, uint256[] memory owed) = uni.earned(address(pair), id, lp);
        for (uint256 i; i < owed.length; i++) {
            assertGt(reported[i], 0);
            assertApproxEqAbs(owed[i], reported[i], 1, "as reported");
            assertEq(ERC20(toks[i]).balanceOf(address(uni)), reported[i], "all arrived");
        }
    }

    // ---------------------------------------------------------------- factories and venues

    function test_setV2Factory() public {
        vm.prank(lp);
        vm.expectRevert(UniswapVenueAdapter.NotManager.selector);
        uni.setV2Factory(address(factory), false);
        vm.expectRevert(UniswapVenueAdapter.InvalidFactory.selector);
        uni.setV2Factory(address(0), true);
        vm.expectRevert(UniswapVenueAdapter.InvalidFactory.selector);
        uni.setV2Factory(makeAddr("codeless"), true);
        _stake(lp, pair, 1e18);
        uni.setV2Factory(address(factory), false);
        assertFalse(uni.isVenue(address(pair)));
        pair.mint(lp, 1e18);
        vm.startPrank(lp);
        vm.expectRevert(UniswapVenueAdapter.InvalidVenue.selector);
        uni.stake(address(pair), 1e18);
        uni.unstake(address(pair), 1e18);
        vm.stopPrank();
        assertEq(pair.balanceOf(lp), 2e18, "revoking a factory does not stop unstake");
    }

    function test_isVenue() public {
        assertTrue(uni.isVenue(address(pair)));
        AuditV2Factory other = new AuditV2Factory();
        AuditV2Pair unapproved = new AuditV2Pair(address(other), share, toks[1]);
        other.set(share, toks[1], address(unapproved));
        assertFalse(uni.isVenue(address(unapproved)), "unapproved factory");
        AuditV2Pair plain = new AuditV2Pair(address(factory), toks[0], toks[1]);
        factory.set(toks[0], toks[1], address(plain));
        assertFalse(uni.isVenue(address(plain)), "no index share");
        AuditV2Pair fake = new AuditV2Pair(address(factory), share, toks[0]);
        assertFalse(uni.isVenue(address(fake)), "the factory names another pair");
    }

    function test_claimRefusesAnIdNotInThePair() public {
        _stake(lp, pair, 1e18);
        vm.prank(lp);
        vm.expectRevert(UniswapVenueAdapter.InvalidIndexId.selector);
        uni.claim(address(pair), id + 1, toks, true);
    }
}
