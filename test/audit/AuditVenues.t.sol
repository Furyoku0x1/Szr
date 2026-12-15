// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IndexPoolsState } from "../../src/index/pools/IndexPoolsState.sol";
import {
    IIndexPoolsVenueAccess,
    UniswapVenueAdapter
} from "../../src/index/venues/UniswapVenueAdapter.sol";
import { AuditV2Factory, AuditV2Pair } from "../utils/UniswapVenueMocks.sol";
import { IndexPoolsCustodianWorld } from "../IndexPoolsCustodianKit.t.sol";

/// @notice Audit of the venue adapters (`UniswapVenueAdapter`, venue registration paths).
contract AuditVenuesTest is IndexPoolsCustodianWorld {
    uint256 internal id;
    address internal share;
    address[] internal toks;
    AuditV2Factory internal factory;
    AuditV2Pair internal pair;
    UniswapVenueAdapter internal uni;
    address internal lp = makeAddr("lp");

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
        pair.mint(lp, 1e18);
        vm.startPrank(lp);
        pair.approve(address(uni), type(uint256).max);
        uni.stake(address(pair), 1e18);
        vm.stopPrank();
        _accrue();
    }

    function _accrue() internal {
        _swapSingle(id, toks[0], toks[1], 1e21, true);
        _swapSingle(id, toks[1], toks[0], 1e21, true);
    }

    /// Control: revoking without moving leaves the exit open, as the spec promises.
    function testRevokingAloneKeepsExitOpen() public {
        pools.setAdapter(address(uni), false);
        vm.prank(lp);
        uni.unstake(address(pair), 1e18);
        assertEq(pair.balanceOf(lp), 1e18);
    }

    /// A spoofed pair naming the approved factory and the same tokens is not vouched for.
    function testSpoofedPairCannotRegister() public {
        AuditV2Pair fake = new AuditV2Pair(address(factory), share, toks[0]);
        assertFalse(uni.isVenue(address(fake)));
        vm.expectRevert(IndexPoolsState.InvalidVenue.selector);
        pools.registerVenue(address(fake), address(uni));
    }

    /// The staker is paid what the venue earned; the adapter holds no more than it owes.
    function testStakerIsPaidVenueFees() public {
        uint256[] memory venueEarned = pools.earned(id, address(pair));
        assertGt(venueEarned[0] + venueEarned[1], 0);
        vm.prank(lp);
        uint256[] memory paid = uni.claim(address(pair), id, toks, true);
        for (uint256 i; i < paid.length; i++) {
            assertApproxEqAbs(paid[i], venueEarned[i], 1);
        }
        assertEq(pools.earned(id, address(pair))[0], 0);
    }
}
