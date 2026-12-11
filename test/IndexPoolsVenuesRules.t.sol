// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { FixedVenueAdapter } from "../src/index/venues/FixedVenueAdapter.sol";
import { ISzrLiquidity } from "../src/interfaces/ISzrModules.sol";
import { IIndexPools } from "./utils/IndexPoolsWorld.sol";
import { IndexPoolsMaker, TestVenueAdapter } from "./utils/TestVenueAdapter.sol";
import { INestedIndexPools } from "./utils/IndexPoolsNestedWorld.sol";
import {
    Call,
    IndexPoolsCustodianWorld,
    MockV4Custodian
} from "./IndexPoolsCustodianKit.t.sol";

/// @notice Venues known at deployment (D9), the protocol address (D10), and the approval and
/// registration refusals of `index-venue-adapters.md` D2 and D3.
contract IndexPoolsVenuesRulesTest is IndexPoolsCustodianWorld {
    // ---------------------------------------------------------------- D9, H-1

    /// Take shares from the venue, collect, and return them, all in one transaction. Returns
    /// what the taker gained.
    function _drain(bool initialVenue) internal returns (uint256 gained) {
        MockV4Custodian pm = new MockV4Custodian();
        if (initialVenue) {
            FixedVenueAdapter fixedAdapter = new FixedVenueAdapter(_one(address(pm)));
            _deployPoolsWith(address(fixedAdapter), _one(address(pm)));
        } else {
            _deployPools();
        }
        nested = INestedIndexPools(address(pools));
        // The deployment block has passed before any pool exists.
        vm.roll(block.number + 1);
        (uint256 id, address[] memory toks) = _plainForActor();
        address share = _shareOf(id);
        _seed(id, address(pm), 2e23);
        _swapSingle(id, toks[0], toks[1], 1e21, true);
        _swapSingle(id, toks[1], toks[0], 1e21, true);
        uint256[] memory earned = pools.earned(id, address(pm));
        assertGt(earned[0], 0);
        uint256 before =
            ERC20(toks[0]).balanceOf(address(actor)) + ERC20(toks[1]).balanceOf(address(actor));
        Call[] memory calls = new Call[](3);
        calls[0] = _c(
            address(pm), abi.encodeCall(MockV4Custodian.take, (share, address(actor), 1e23))
        );
        calls[1] = _c(address(pools), abi.encodeCall(pools.collect, (id, toks)));
        calls[2] = _send(share, address(pm), 1e23);
        actor.run(calls);
        gained = ERC20(toks[0]).balanceOf(address(actor))
            + ERC20(toks[1]).balanceOf(address(actor)) - before;
        if (initialVenue) {
            assertEq(pools.earned(id, address(pm))[0], earned[0], "the venue kept its fees");
        }
    }

    function testInitialVenueCannotBeDrainedInOneTransaction() public {
        assertEq(_drain(true), 0, "nothing carried out of the venue");
    }

    /// The control: the same sequence on a pool manager that is not a venue pays out.
    function testTheDrainWorksWithoutAnInitialVenue() public {
        assertGt(_drain(false), 0);
    }

    function testInitialVenueCountsFromTheBlockAfterDeployment() public {
        MockV4Custodian pm = new MockV4Custodian();
        FixedVenueAdapter fixedAdapter = new FixedVenueAdapter(_one(address(pm)));
        _deployPoolsWith(address(fixedAdapter), _one(address(pm)));
        assertTrue(pools.isAdapter(address(fixedAdapter)));
        (address adapter, uint256 since) = pools.venueOf(address(pm));
        assertEq(adapter, address(fixedAdapter));
        assertEq(since, block.number);
        assertFalse(pools.isVenue(address(pm)));
        vm.roll(block.number + 1);
        assertTrue(pools.isVenue(address(pm)));
    }

    function testFixedVenueAdapterVouchesOnlyForItsAddresses() public {
        address[] memory list = new address[](4);
        for (uint256 i; i < 4; i++) {
            list[i] = makeAddr(string.concat("fixed", vm.toString(i)));
        }
        FixedVenueAdapter fixedAdapter = new FixedVenueAdapter(list);
        for (uint256 i; i < 4; i++) {
            assertTrue(fixedAdapter.isVenue(list[i]));
        }
        assertFalse(fixedAdapter.isVenue(address(0)));
        assertFalse(fixedAdapter.isVenue(alice));
        assertFalse(new FixedVenueAdapter(new address[](0)).isVenue(address(0)));
        address[] memory five = new address[](5);
        vm.expectRevert(FixedVenueAdapter.InvalidVenues.selector);
        new FixedVenueAdapter(five);
        vm.expectRevert(FixedVenueAdapter.InvalidVenues.selector);
        new FixedVenueAdapter(_one(address(0)));
    }

    function testConstructorRefusesBadInitialVenues() public {
        maker = IndexPoolsMaker(deployCode("TestVenueAdapter.sol:IndexPoolsMaker"));
        MockV4Custodian pm = new MockV4Custodian();
        address[] memory venue = _one(address(pm));
        // A venue the adapter does not vouch for.
        FixedVenueAdapter other = new FixedVenueAdapter(_one(alice));
        vm.expectRevert(IndexPoolsState.InvalidVenue.selector);
        _make(address(other), venue);
        // Venues without an adapter.
        vm.expectRevert(IndexPoolsState.InvalidVenue.selector);
        _make(address(0), venue);
        // An adapter without code.
        vm.expectRevert(IndexPoolsState.InvalidAdapter.selector);
        _make(alice, venue);
        // D10: the protocol address, even when the adapter vouches for it.
        vm.etch(protocol, address(pm).code);
        address protocolAdapter = address(new FixedVenueAdapter(_one(protocol)));
        vm.expectRevert(IndexPoolsState.InvalidVenue.selector);
        _make(protocolAdapter, _one(protocol));
        // A venue given twice.
        FixedVenueAdapter fixedAdapter = new FixedVenueAdapter(venue);
        address[] memory twice = _two(address(pm), address(pm));
        vm.expectRevert(IndexPoolsState.InvalidVenue.selector);
        _make(address(fixedAdapter), twice);
        // An empty list with an adapter is fine.
        _make(address(fixedAdapter), new address[](0));
        assertTrue(pools.isAdapter(address(fixedAdapter)));
    }

    /// Builds the pools through a maker so a constructor refusal reaches the test with its
    /// own selector, and the test contract does not embed the pools' creation code.
    IndexPoolsMaker internal maker;

    function _make(address adapter, address[] memory venues) internal {
        pools = IIndexPools(
            maker.make(
                ISzrLiquidity(address(liquidity)), protocol, address(poolsAux), adapter, venues
            )
        );
    }

    // ---------------------------------------------------------------- D10

    function testTheProtocolAddressCanNeverBeAVenue() public {
        vm.etch(protocol, address(new MockV4Custodian()).code);
        venueAdapter.allow(protocol);
        vm.expectRevert(IndexPoolsState.InvalidVenue.selector);
        pools.registerVenue(protocol, address(venueAdapter));
    }

    // ---------------------------------------------------------------- D2

    function testSetAdapterIsForTheManager() public {
        TestVenueAdapter adapter = new TestVenueAdapter();
        vm.prank(alice);
        vm.expectRevert(IndexPoolsState.NotManager.selector);
        pools.setAdapter(address(adapter), true);
        vm.prank(alice);
        vm.expectRevert(IndexPoolsState.NotManager.selector);
        pools.setAdapter(address(venueAdapter), false);
    }

    function testSetAdapterRefusals() public {
        (uint256 id,) = _plainForActor();
        address module = pools.aux();
        address share = _shareOf(id);
        vm.expectRevert(IndexPoolsState.InvalidAdapter.selector);
        pools.setAdapter(address(0), true);
        vm.expectRevert(IndexPoolsState.InvalidAdapter.selector);
        pools.setAdapter(alice, true);
        vm.expectRevert(IndexPoolsState.InvalidAdapter.selector);
        pools.setAdapter(address(pools), true);
        vm.expectRevert(IndexPoolsState.InvalidAdapter.selector);
        pools.setAdapter(module, true);
        vm.expectRevert(IndexPoolsState.InvalidAdapter.selector);
        pools.setAdapter(share, true);
        // A registered venue.
        vm.expectRevert(IndexPoolsState.InvalidAdapter.selector);
        pools.setAdapter(address(v4), true);
    }

    /// An adapter that was revoked and then registered as a venue by another adapter cannot
    /// be approved again.
    function testRevokedAdapterThatBecameAVenueCannotBeReapproved() public {
        TestVenueAdapter first = new TestVenueAdapter();
        pools.setAdapter(address(first), true);
        pools.setAdapter(address(first), false);
        venueAdapter.allow(address(first));
        pools.registerVenue(address(first), address(venueAdapter));
        vm.expectRevert(IndexPoolsState.InvalidAdapter.selector);
        pools.setAdapter(address(first), true);
    }

    // ---------------------------------------------------------------- D3

    function testRegisterVenueRefusesZeroPoolsAndAux() public {
        address module = pools.aux();
        venueAdapter.allow(address(0));
        venueAdapter.allow(address(pools));
        venueAdapter.allow(module);
        vm.expectRevert(IndexPoolsState.InvalidVenue.selector);
        pools.registerVenue(address(0), address(venueAdapter));
        vm.expectRevert(IndexPoolsState.InvalidVenue.selector);
        pools.registerVenue(address(pools), address(venueAdapter));
        vm.expectRevert(IndexPoolsState.InvalidVenue.selector);
        pools.registerVenue(module, address(venueAdapter));
    }
}
