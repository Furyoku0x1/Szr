// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import {
    IIndexPoolsVenueAccess,
    IIndexPoolsVenueAux,
    UniswapVenueAdapter
} from "../src/index/venues/UniswapVenueAdapter.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { TestVenueAdapter } from "./utils/TestVenueAdapter.sol";
import { AuditV2Factory, AuditV2Pair } from "./utils/UniswapVenueMocks.sol";
import { IndexPoolsCustodianWorld } from "./IndexPoolsCustodianKit.t.sol";

/// @dev Solady's safe transfer turns every token revert into `TransferFailed`, so that is
/// the selector the blocked cases expect.
/// @notice A fee token that cannot move must block only itself
/// (`docs/specs/uniswap-v2-venue-adapter.md`, "Blocked fee tokens"). W is toks[0], which
/// always works; T is toks[1], which each test pauses or blocklists.
contract UniswapVenueAdapterBlockedTest is IndexPoolsCustodianWorld {
    uint256 internal id;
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
        address share = _shareOf(id);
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

    function _stake(address who, uint256 amount) internal {
        pair.mint(who, amount);
        vm.startPrank(who);
        pair.approve(address(uni), type(uint256).max);
        uni.stake(address(pair), amount);
        vm.stopPrank();
    }

    function _accrue() internal {
        _swapSingle(id, toks[0], toks[1], 1e21, true);
        _swapSingle(id, toks[1], toks[0], 1e21, true);
    }

    /// A blocklist on the receiver: every transfer of T to the adapter reverts. Only the
    /// pool pays the adapter, so it stands for a blocklisted pool as well.
    function _refuseTransfersTo(address receiver) internal {
        vm.mockCallRevert(
            toks[1], abi.encodeWithSelector(ERC20.transfer.selector, receiver), "blocked"
        );
    }

    function _claim(address who, address token, bool collect) internal returns (uint256) {
        address[] memory list = _one(token);
        vm.prank(who);
        return uni.claim(address(pair), id, list, collect)[0];
    }

    function _noCollect() internal {
        vm.expectCall(
            address(pools), abi.encodeWithSelector(IIndexPoolsVenueAux.collectFor.selector), 0
        );
    }

    // 1
    function test_pausedTokenBlocksOnlyItself() public {
        _stake(lp, 1e18);
        _accrue();
        IndexToken(toks[1]).setPaused(true);
        assertGt(_claim(lp, toks[0], true), 0, "W paid");
        address[] memory list = _one(toks[1]);
        vm.prank(lp);
        vm.expectRevert(SafeTransferLib.TransferFailed.selector);
        uni.claim(address(pair), id, list, true);
    }

    // 2
    /// The adapter's own send of T fails, as if it were blocklisted, with T already accrued.
    function test_blocklistedAdapterStillPaysTheOtherToken() public {
        _stake(lp, 1e18);
        _accrue();
        uni.harvest(address(pair));
        vm.mockCallRevert(
            toks[1], abi.encodeWithSelector(ERC20.transfer.selector, lp), "blocked"
        );
        assertGt(_claim(lp, toks[0], true), 0, "W paid, collecting");
        _accrue();
        uni.harvest(address(pair), id, _one(toks[0]));
        assertGt(_claim(lp, toks[0], false), 0, "W paid, not collecting");
        address[] memory list = _one(toks[1]);
        vm.prank(lp);
        vm.expectRevert(SafeTransferLib.TransferFailed.selector);
        uni.claim(address(pair), id, list, false);
    }

    // 3
    function test_poolsCannotPayStillPaysWhatWasHarvested() public {
        _stake(lp, 1e18);
        _accrue();
        uint256 harvested = pools.earned(id, address(pair))[1];
        uni.harvest(address(pair));
        _accrue();
        _refuseTransfersTo(address(uni));
        address[] memory list = _one(toks[1]);
        vm.prank(lp);
        vm.expectRevert(SafeTransferLib.TransferFailed.selector);
        uni.claim(address(pair), id, list, true);
        assertApproxEqAbs(_claim(lp, toks[1], false), harvested, 1, "harvested T paid");
    }

    // 4
    function test_listedHarvestThenClaimPaysLikeFullHarvest() public {
        _stake(lp, 1e18);
        _accrue();
        uint256 expected = pools.earned(id, address(pair))[0];
        uni.harvest(address(pair), id, _one(toks[0]));
        assertApproxEqAbs(_claim(lp, toks[0], false), expected, 1, "same as a full harvest");
        assertEq(_claim(lp, toks[1], false), 0, "T not collected");
        assertGt(pools.earned(id, address(pair))[1], 0, "T still with the venue");
    }

    // 5
    function test_stakeStillCollectsEveryToken() public {
        _stake(lp, 1e18);
        _accrue();
        uint256[] memory fees = pools.earned(id, address(pair));
        uni.harvest(address(pair), id, _one(toks[0]));
        _stake(lp2, 1e18);
        assertEq(_claim(lp2, toks[0], false), 0, "bob: no earlier W");
        assertEq(_claim(lp2, toks[1], false), 0, "bob: no earlier T");
        assertApproxEqAbs(_claim(lp, toks[0], false), fees[0], 1, "alice W");
        assertApproxEqAbs(_claim(lp, toks[1], false), fees[1], 1, "alice T");
        _accrue();
        IndexToken(toks[1]).setPaused(true);
        pair.mint(lp2, 1e18);
        vm.startPrank(lp2);
        vm.expectRevert(SafeTransferLib.TransferFailed.selector);
        uni.stake(address(pair), 1e18);
        vm.stopPrank();
    }

    // 6
    function test_unstakeSkippingABlockedTokenGivesUpOnlyItsUncollectedPart() public {
        _stake(lp, 1e18);
        _stake(lp2, 1e18);
        _accrue();
        uint256[] memory first = pools.earned(id, address(pair));
        uni.harvest(address(pair));
        _accrue();
        uint256[] memory second = pools.earned(id, address(pair));
        IndexToken(toks[1]).setPaused(true);
        vm.prank(lp);
        vm.expectRevert(SafeTransferLib.TransferFailed.selector);
        uni.unstake(address(pair), 1e18);
        address[] memory skip = new address[](3);
        skip[0] = toks[1];
        skip[1] = toks[1];
        skip[2] = address(0xdead);
        vm.prank(lp);
        uni.unstake(address(pair), 1e18, skip);
        assertEq(pair.balanceOf(lp), 1e18, "LP returned");
        IndexToken(toks[1]).setPaused(false);
        assertApproxEqAbs(_claim(lp, toks[0], false), (first[0] + second[0]) / 2, 2, "W kept");
        assertApproxEqAbs(_claim(lp, toks[1], false), first[1] / 2, 2, "harvested T kept");
        assertApproxEqAbs(
            _claim(lp2, toks[1], true), first[1] / 2 + second[1], 3, "the rest goes to lp2"
        );
    }

    function test_skippingEveryTokenMakesNoCollectCall() public {
        _stake(lp, 1e18);
        _accrue();
        _noCollect();
        for (uint256 i; i < toks.length; i++) {
            vm.expectCall(toks[i], abi.encodeWithSelector(ERC20.balanceOf.selector), 0);
            vm.expectCall(toks[i], abi.encodeWithSelector(ERC20.transfer.selector), 0);
        }
        vm.prank(lp);
        uni.unstake(address(pair), 1e18, toks);
        assertEq(pair.balanceOf(lp), 1e18, "LP returned");
    }

    // 7
    function test_badListsRevertAndEmptyIsANoOp() public {
        _stake(lp, 1e18);
        address[] memory unknown = _one(address(0xBEEF));
        address[] memory twice = new address[](2);
        twice[0] = toks[0];
        twice[1] = toks[0];
        address[] memory ok = _one(toks[0]);
        for (uint256 round; round < 3; round++) {
            // Round 1 has the adapter revoked and round 2 the pair moved: validation still
            // comes first.
            vm.expectRevert(UniswapVenueAdapter.InvalidToken.selector);
            uni.claim(address(pair), id, unknown, true);
            vm.expectRevert(UniswapVenueAdapter.DuplicateToken.selector);
            uni.claim(address(pair), id, twice, true);
            vm.expectRevert(UniswapVenueAdapter.InvalidIndexId.selector);
            uni.claim(address(pair), id + 1, ok, true);
            vm.expectRevert(UniswapVenueAdapter.InvalidToken.selector);
            uni.harvest(address(pair), id, unknown);
            vm.expectRevert(UniswapVenueAdapter.DuplicateToken.selector);
            uni.harvest(address(pair), id, twice);
            vm.expectRevert(UniswapVenueAdapter.InvalidIndexId.selector);
            uni.harvest(address(pair), id + 1, ok);
            vm.expectRevert(UniswapVenueAdapter.InvalidVenue.selector);
            uni.harvest(makeAddr("notAVenue"), id, ok);
            vm.expectRevert(UniswapVenueAdapter.InvalidVenue.selector);
            uni.claim(makeAddr("notAVenue"), id, ok, true);
            _degrade(round);
        }
        _noCollect();
        address[] memory none = new address[](0);
        vm.prank(lp);
        assertEq(uni.claim(address(pair), id, none, true).length, 0);
        uni.harvest(address(pair), id, none);
    }

    function _degrade(uint256 round) internal {
        if (round == 0) {
            pools.setAdapter(address(uni), false);
            return;
        }
        pools.setAdapter(address(uni), true);
        TestVenueAdapter next = new TestVenueAdapter();
        next.allow(address(pair));
        pools.setAdapter(address(next), true);
        pools.setVenueAdapter(address(pair), address(next));
    }

    // 8
    function test_revokedOrMovedAdapterCollectsNothingButPays() public {
        for (uint256 round; round < 2; round++) {
            _stake(lp, 1e18);
            _accrue();
            uni.harvest(address(pair));
            _accrue();
            uint256[] memory venue = pools.earned(id, address(pair));
            if (round == 0) {
                pools.setAdapter(address(uni), false);
            } else {
                pools.setAdapter(address(uni), true);
                TestVenueAdapter next = new TestVenueAdapter();
                next.allow(address(pair));
                pools.setAdapter(address(next), true);
                pools.setVenueAdapter(address(pair), address(next));
            }
            uni.harvest(address(pair), id, toks);
            assertGt(_claim(lp, toks[0], true), 0, "harvested W paid");
            assertGt(_claim(lp, toks[1], true), 0, "harvested T paid");
            uint256[] memory after_ = pools.earned(id, address(pair));
            assertEq(after_[0], venue[0], "nothing collected");
            assertEq(after_[1], venue[1], "nothing collected");
            if (round == 0) pools.setAdapter(address(uni), true);
        }
    }
}
