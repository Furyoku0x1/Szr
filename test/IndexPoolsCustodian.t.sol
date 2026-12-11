// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { IVenuePools, TestVenueAdapter } from "./utils/TestVenueAdapter.sol";
import { IndexPoolsCustodianWorld, MockV4Custodian } from "./IndexPoolsCustodianKit.t.sol";

/// @notice Venues registered through a test adapter: fee-free transfers, `VenueCollect` and
/// `collectFor` (specs `index-custodians-v3.md` A, `index-venue-adapters.md` D5).
contract IndexPoolsCustodianTest is IndexPoolsCustodianWorld {
    uint256 internal idB;
    address internal sB;
    address[] internal bToks;
    address internal collector = makeAddr("collector");

    function setUp() public override {
        super.setUp();
        address[] memory list;
        (idB, list) = _plainForActor();
        bToks = list;
        sB = _shareOf(idB);
        _seed(idB, address(v4), 2e23);
        _seed(idB, alice, 2e23);
        _swapSingle(idB, bToks[0], bToks[1], 1e21, true);
        _swapSingle(idB, bToks[1], bToks[0], 1e21, true);
    }

    // ---------------------------------------------------------------- 1. transfers

    function testTransferToAndFromCustodianMovesNoFees() public {
        uint256[] memory a0 = pools.earned(idB, alice);
        uint256[] memory v0 = pools.earned(idB, address(v4));
        assertGt(a0[0], 0);
        assertGt(v0[0], 0);
        vm.prank(alice);
        IndexShare(sB).transfer(address(v4), 1e23);
        _assertSame(pools.earned(idB, alice), a0);
        _assertSame(pools.earned(idB, address(v4)), v0);
        v4.take(sB, alice, 5e22);
        _assertSame(pools.earned(idB, alice), a0);
        _assertSame(pools.earned(idB, address(v4)), v0);
        // Both settled at their old balances: the next fee splits by the new ones.
        assertEq(ERC20(sB).balanceOf(alice), 1.5e23);
        assertEq(ERC20(sB).balanceOf(address(v4)), 2.5e23);
    }

    function testNormalTransferStillMovesFees() public {
        uint256[] memory a0 = pools.earned(idB, alice);
        uint256[] memory b0 = pools.earned(idB, bob);
        vm.prank(alice);
        IndexShare(sB).transfer(bob, 5e22);
        uint256[] memory a1 = pools.earned(idB, alice);
        uint256[] memory b1 = pools.earned(idB, bob);
        for (uint256 i; i < 2; i++) {
            uint256 moved = a0[i] * 5e22 / 2e23;
            assertEq(a1[i], a0[i] - moved, "sender keeps the rest");
            assertEq(b1[i], b0[i] + moved, "receiver gets the proportion");
        }
    }

    // ---------------------------------------------------------------- 2. adapters

    function testVenueCannotCollect() public {
        vm.prank(address(v4));
        vm.expectRevert(IndexPoolsState.VenueCollect.selector);
        pools.collect(idB, bToks);
    }

    function testCollectForPaysTheAdapterExactlyEarned() public {
        uint256[] memory due = pools.earned(idB, address(v4));
        vm.prank(alice);
        vm.expectRevert(IndexPoolsState.NotAdapter.selector);
        pools.collectFor(idB, address(v4), bToks);
        venueAdapter.collect(IVenuePools(address(pools)), idB, address(v4), bToks, collector);
        for (uint256 i; i < 2; i++) {
            assertEq(ERC20(bToks[i]).balanceOf(collector), due[i]);
            assertEq(ERC20(bToks[i]).balanceOf(address(v4)), 0);
        }
        _assertSame(pools.earned(idB, address(v4)), new uint256[](2));
        // An ordinary holder is not a venue, so nobody can collect for it.
        vm.prank(address(venueAdapter));
        vm.expectRevert(IndexPoolsState.NotVenue.selector);
        pools.collectFor(idB, alice, bToks);
    }

    /// `Collected` from `collectFor` names the venue as the holder.
    function testCollectedEventNamesVenue() public {
        uint256 due = pools.earned(idB, address(v4))[0];
        vm.expectEmit(true, true, true, true, address(pools));
        emit IndexPoolsState.Collected(idB, address(v4), bToks[0], due);
        venueAdapter.collect(IVenuePools(address(pools)), idB, address(v4), bToks, collector);
    }

    function testIsVenueAndVenueOf() public view {
        assertTrue(pools.isVenue(address(v4)));
        assertTrue(pools.isVenue(address(morpho)));
        assertFalse(pools.isVenue(address(0)));
        assertFalse(pools.isVenue(alice));
        assertFalse(pools.isVenue(address(pools)));
        (address adapter, uint256 since) = pools.venueOf(address(v4));
        assertEq(adapter, address(venueAdapter));
        assertGt(since, 0);
    }

    function testRegisterRefusalsAndNextBlockRule() public {
        TestVenueAdapter adapter2 = new TestVenueAdapter();
        address fresh = address(new MockV4Custodian());
        adapter2.allow(fresh);
        // An adapter the manager has not approved registers nothing.
        vm.expectRevert(IndexPoolsState.InvalidVenue.selector);
        pools.registerVenue(fresh, address(adapter2));
        pools.setAdapter(address(adapter2), true);
        // Already registered, an EOA, an adapter, a pool share and zero are refused.
        vm.expectRevert(IndexPoolsState.InvalidVenue.selector);
        pools.registerVenue(address(v4), address(venueAdapter));
        vm.expectRevert(IndexPoolsState.InvalidVenue.selector);
        pools.registerVenue(alice, address(adapter2));
        vm.expectRevert(IndexPoolsState.InvalidVenue.selector);
        pools.registerVenue(address(venueAdapter), address(adapter2));
        vm.expectRevert(IndexPoolsState.InvalidVenue.selector);
        pools.registerVenue(sB, address(adapter2));
        // Zero, even when the adapter vouches for it.
        adapter2.allow(address(0));
        vm.expectRevert(IndexPoolsState.InvalidVenue.selector);
        pools.registerVenue(address(0), address(adapter2));
        // An adapter that does not vouch for the address is refused.
        address other = address(new MockV4Custodian());
        vm.expectRevert(IndexPoolsState.InvalidVenue.selector);
        pools.registerVenue(other, address(adapter2));
        // A venue registered now is still an ordinary holder in this block.
        pools.registerVenue(fresh, address(adapter2));
        assertFalse(pools.isVenue(fresh));
        vm.prank(address(adapter2));
        vm.expectRevert(IndexPoolsState.NotVenue.selector);
        pools.collectFor(idB, fresh, bToks);
        vm.roll(block.number + 1);
        assertTrue(pools.isVenue(fresh));
    }

    function testRevokedAdapterFeesGoToTheProtocol() public {
        uint256[] memory due = pools.earned(idB, address(v4));
        vm.expectRevert(IndexPoolsState.AdapterApproved.selector);
        pools.toProtocol(idB, address(v4), bToks);
        pools.setAdapter(address(venueAdapter), false);
        vm.prank(address(venueAdapter));
        vm.expectRevert(IndexPoolsState.NotAdapter.selector);
        pools.collectFor(idB, address(v4), bToks);
        uint256 owedBefore = pools.owed(bToks[0]);
        pools.toProtocol(idB, address(v4), bToks);
        assertEq(pools.owed(bToks[0]) - owedBefore, due[0]);
        _assertSame(pools.earned(idB, address(v4)), new uint256[](2));
        assertTrue(pools.isVenue(address(v4)), "revoking does not unregister");
    }

    function testSetVenueAdapterMovesCollection() public {
        TestVenueAdapter adapter2 = new TestVenueAdapter();
        adapter2.allow(address(v4));
        pools.setAdapter(address(adapter2), true);
        pools.setVenueAdapter(address(v4), address(adapter2));
        vm.prank(address(venueAdapter));
        vm.expectRevert(IndexPoolsState.NotAdapter.selector);
        pools.collectFor(idB, address(v4), bToks);
        adapter2.collect(IVenuePools(address(pools)), idB, address(v4), bToks, collector);
        assertGt(ERC20(bToks[0]).balanceOf(collector), 0);
    }

    function _assertSame(uint256[] memory a, uint256[] memory b) internal pure {
        assertEq(a.length, b.length);
        for (uint256 i; i < a.length; i++) {
            assertEq(a[i], b[i]);
        }
    }
}
