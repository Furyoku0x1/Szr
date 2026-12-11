// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IVenuePools, TestVenueAdapter } from "./utils/TestVenueAdapter.sol";
import { IndexPoolsCustodianWorld, MockV4Custodian } from "./IndexPoolsCustodianKit.t.sol";

/// @notice An adapter with a fixed odd answer to `isVenue`, to prove registration accepts
/// exactly one word equal to 1 within the gas cap.
contract OddAdapter {
    uint256 public mode;

    function setMode(uint256 mode_) external {
        mode = mode_;
    }

    fallback() external {
        uint256 m = mode;
        assembly {
            switch m
            case 0 { revert(0, 0) }
            case 1 {
                for { } 1 { } { }
            }
            case 2 {
                mstore(0, 1)
                mstore(32, 1)
                return(0, 64)
            }
            case 3 {
                mstore(0, 2)
                return(0, 32)
            }
            case 4 {
                mstore(0, 0)
                return(0, 32)
            }
            case 5 { return(0, 0) }
            default {
                mstore(0, 1)
                return(0, 32)
            }
        }
    }
}

/// @notice Venue adapters, safety (spec `index-venue-adapters.md` S1 and S3, D3, D6):
/// nobody but a venue's approved adapter can collect its fees, a hostile adapter reaches only
/// what its own venues earned, `isVenue` answers are checked strictly, and a venue can move
/// to another adapter.
contract IndexPoolsVenuesSafetyTest is IndexPoolsCustodianWorld {
    uint256 internal idB;
    address internal sB;
    address[] internal bToks;
    address internal sink = makeAddr("sink");

    function setUp() public override {
        super.setUp();
        address[] memory list;
        (idB, list) = _plainForActor();
        bToks = list;
        sB = _shareOf(idB);
        _seed(idB, address(v4), 2e23);
        _seed(idB, alice, 2e23);
        _accrue();
    }

    function _accrue() internal {
        _swapSingle(idB, bToks[0], bToks[1], 1e21, true);
        _swapSingle(idB, bToks[1], bToks[0], 1e21, true);
    }

    function _same(uint256[] memory a, uint256[] memory b) internal pure {
        assertEq(a.length, b.length);
        for (uint256 i; i < a.length; i++) {
            assertEq(a[i], b[i], "earned changed");
        }
    }

    function _sum(uint256[] memory a) internal pure returns (uint256 total) {
        for (uint256 i; i < a.length; i++) {
            total += a[i];
        }
    }

    function _newVenue(TestVenueAdapter adapter) internal returns (address venue) {
        venue = address(new MockV4Custodian());
        adapter.allow(venue);
    }

    function _approved() internal returns (TestVenueAdapter adapter) {
        adapter = new TestVenueAdapter();
        pools.setAdapter(address(adapter), true);
    }

    // ---------------------------------------------------------------- S1

    function testCollectForAnOrdinaryWalletReverts() public {
        uint256[] memory before = pools.earned(idB, alice);
        assertGt(before[0], 0);
        vm.prank(address(venueAdapter));
        vm.expectRevert(IndexPoolsState.NotVenue.selector);
        pools.collectFor(idB, alice, bToks);
        vm.prank(alice);
        vm.expectRevert(IndexPoolsState.NotVenue.selector);
        pools.collectFor(idB, alice, bToks);
        _same(pools.earned(idB, alice), before);
    }

    function testCollectForAVenueRegisteredThisBlockReverts() public {
        TestVenueAdapter adapter = _approved();
        address w = _newVenue(adapter);
        _seed(idB, w, 1e23);
        _accrue();
        uint256[] memory before = pools.earned(idB, w);
        assertGt(before[0], 0);
        pools.registerVenue(w, address(adapter));
        vm.prank(address(adapter));
        vm.expectRevert(IndexPoolsState.NotVenue.selector);
        pools.collectFor(idB, w, bToks);
        _same(pools.earned(idB, w), before);
        // The next block it is a venue, and its adapter is paid what it earned.
        vm.roll(block.number + 1);
        adapter.collect(IVenuePools(address(pools)), idB, w, bToks, sink);
        assertEq(ERC20(bToks[0]).balanceOf(sink), before[0]);
    }

    function testCollectForByANonAdapterReverts() public {
        uint256[] memory before = pools.earned(idB, address(v4));
        assertGt(before[0], 0);
        vm.prank(alice);
        vm.expectRevert(IndexPoolsState.NotAdapter.selector);
        pools.collectFor(idB, address(v4), bToks);
        _same(pools.earned(idB, address(v4)), before);
    }

    function testCollectForByARevokedAdapterReverts() public {
        uint256[] memory before = pools.earned(idB, address(v4));
        pools.setAdapter(address(venueAdapter), false);
        vm.prank(address(venueAdapter));
        vm.expectRevert(IndexPoolsState.NotAdapter.selector);
        pools.collectFor(idB, address(v4), bToks);
        _same(pools.earned(idB, address(v4)), before);
    }

    function testCollectForByAnotherApprovedAdapterReverts() public {
        TestVenueAdapter other = _approved();
        other.allow(address(v4));
        uint256[] memory before = pools.earned(idB, address(v4));
        vm.expectRevert(IndexPoolsState.NotAdapter.selector);
        other.collect(IVenuePools(address(pools)), idB, address(v4), bToks, sink);
        _same(pools.earned(idB, address(v4)), before);
        assertEq(ERC20(bToks[0]).balanceOf(sink), 0);
    }

    // ---------------------------------------------------------------- S3

    /// A hostile adapter vouches for a victim contract that holds shares. Registering it
    /// leaves its earned in its record (D4); from the next block that record, and what it
    /// earns after, is the adapter's, and nothing else is reachable.
    function testHostileAdapterReachesOnlyItsVenuesEarned() public {
        TestVenueAdapter hostile = _approved();
        address victim = _newVenue(hostile);
        _seed(idB, victim, 1e23);
        _accrue();
        uint256[] memory beforeReg = pools.earned(idB, victim);
        assertGt(beforeReg[0], 0);

        // Anyone can register it; its earned is untouched by registering.
        vm.prank(bob);
        pools.registerVenue(victim, address(hostile));
        _same(pools.earned(idB, victim), beforeReg);
        vm.roll(block.number + 1);
        _accrue();
        uint256[] memory total = pools.earned(idB, victim);
        assertGt(total[0], beforeReg[0], "fees after registration accrue to the record");

        // Others, and the pool's own books, before the take.
        uint256[] memory aliceE = pools.earned(idB, alice);
        uint256[] memory v4E = pools.earned(idB, address(v4));
        uint256[] memory poolBal = pools.balances(idB);
        uint256 held0 = ERC20(bToks[0]).balanceOf(address(pools));
        uint256 held1 = ERC20(bToks[1]).balanceOf(address(pools));

        hostile.collect(IVenuePools(address(pools)), idB, victim, bToks, sink);
        // Paid exactly the record: before registration (D4) plus after.
        assertEq(ERC20(bToks[0]).balanceOf(sink), total[0]);
        assertEq(ERC20(bToks[1]).balanceOf(sink), total[1]);
        assertEq(_sum(pools.earned(idB, victim)), 0);
        // The pool lost exactly that, its reserves and other holders are untouched.
        assertEq(held0 - ERC20(bToks[0]).balanceOf(address(pools)), total[0]);
        assertEq(held1 - ERC20(bToks[1]).balanceOf(address(pools)), total[1]);
        _same(pools.balances(idB), poolBal);
        _same(pools.earned(idB, alice), aliceE);
        _same(pools.earned(idB, address(v4)), v4E);
        // A second take finds nothing, and it cannot reach another holder or another
        // adapter's venue.
        hostile.collect(IVenuePools(address(pools)), idB, victim, bToks, sink);
        assertEq(ERC20(bToks[0]).balanceOf(sink), total[0]);
        vm.expectRevert(IndexPoolsState.NotVenue.selector);
        hostile.collect(IVenuePools(address(pools)), idB, alice, bToks, sink);
        vm.expectRevert(IndexPoolsState.NotAdapter.selector);
        hostile.collect(IVenuePools(address(pools)), idB, address(v4), bToks, sink);
    }

    // ---------------------------------------------------------------- D3

    function _expectRefused(OddAdapter adapter, uint256 mode) internal {
        adapter.setMode(mode);
        address venue = address(new MockV4Custodian());
        vm.expectRevert(IndexPoolsState.InvalidVenue.selector);
        pools.registerVenue(venue, address(adapter));
    }

    function testRegistrationRefusesOddAnswers() public {
        OddAdapter odd = new OddAdapter();
        pools.setAdapter(address(odd), true);
        _expectRefused(odd, 0); // reverts
        _expectRefused(odd, 1); // burns all gas: cut at the cap, not the caller's gas
        _expectRefused(odd, 2); // two words
        _expectRefused(odd, 3); // the word 2
        _expectRefused(odd, 4); // the word 0
        _expectRefused(odd, 5); // no data
        // The one accepted shape: exactly the word 1.
        odd.setMode(6);
        address venue = address(new MockV4Custodian());
        pools.registerVenue(venue, address(odd));
        (address adapter,) = pools.venueOf(venue);
        assertEq(adapter, address(odd));
    }

    function testBurningAdapterCannotStarveTheCaller() public {
        OddAdapter odd = new OddAdapter();
        pools.setAdapter(address(odd), true);
        odd.setMode(1);
        address venue = address(new MockV4Custodian());
        uint256 before = gasleft();
        vm.expectRevert(IndexPoolsState.InvalidVenue.selector);
        pools.registerVenue(venue, address(odd));
        assertLt(before - gasleft(), 400_000, "the cap held");
    }

    // ---------------------------------------------------------------- D6

    function testSetVenueAdapterRefusals() public {
        TestVenueAdapter unapproved = new TestVenueAdapter();
        unapproved.allow(address(v4));
        vm.expectRevert(IndexPoolsState.InvalidAdapter.selector);
        pools.setVenueAdapter(address(v4), address(unapproved));
        // Approved, but it does not vouch for the venue.
        TestVenueAdapter silent = _approved();
        vm.expectRevert(IndexPoolsState.InvalidAdapter.selector);
        pools.setVenueAdapter(address(v4), address(silent));
        // Not a venue, and not the manager.
        silent.allow(alice);
        vm.expectRevert(IndexPoolsState.NotVenue.selector);
        pools.setVenueAdapter(alice, address(silent));
        silent.allow(address(v4));
        vm.prank(alice);
        vm.expectRevert(IndexPoolsState.NotManager.selector);
        pools.setVenueAdapter(address(v4), address(silent));
    }

    function testNewAdapterCollectsTheOldEarned() public {
        uint256[] memory due = pools.earned(idB, address(v4));
        assertGt(due[0], 0);
        TestVenueAdapter next = _approved();
        next.allow(address(v4));
        pools.setVenueAdapter(address(v4), address(next));
        _same(pools.earned(idB, address(v4)), due);
        vm.expectRevert(IndexPoolsState.NotAdapter.selector);
        venueAdapter.collect(IVenuePools(address(pools)), idB, address(v4), bToks, sink);
        next.collect(IVenuePools(address(pools)), idB, address(v4), bToks, sink);
        assertEq(ERC20(bToks[0]).balanceOf(sink), due[0]);
        assertEq(ERC20(bToks[1]).balanceOf(sink), due[1]);
    }
}
