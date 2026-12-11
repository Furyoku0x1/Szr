// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { TestVenueAdapter, registerMoreTestVenues } from "./utils/TestVenueAdapter.sol";
import {
    Call,
    IndexPoolsCustodianWorld,
    MockV4Custodian
} from "./IndexPoolsCustodianKit.t.sol";

/// @notice `toProtocol` (spec `index-venue-adapters.md` D6) on an inner pool B and an outer
/// pool A = [S_B, plain], and the flash guard (section G of `index-custodians-v3.md`) for
/// venues of more than one adapter.
contract IndexPoolsVenuesProtocolTest is IndexPoolsCustodianWorld {
    uint256 internal idB;
    uint256 internal idA;
    address internal sB;
    address internal sA;
    address internal plain;
    address[] internal bToks;
    address[] internal feesA;

    function setUp() public override {
        super.setUp();
        (idB, bToks) = _plainForActor();
        sB = _shareOf(idB);
        plain = address(new IndexToken(18));
        IndexToken(plain).mint(address(this), 1e40);
        IndexToken(plain).approve(address(pools), type(uint256).max);
        IndexShare(sB).approve(address(pools), type(uint256).max);
        idA = _create(_pairSorted(sB, plain), _equal(2), FEE, address(0), 0);
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 1e23;
        amounts[1] = 1e23;
        pools.start(idA, amounts, 1e24, FAR);
        sA = _shareOf(idA);
        _seed(idB, address(v4), 2e23);
        _seed(idA, address(v4), 2e23);
        _seed(idA, address(morpho), 1e23);
        _arm(actor, _two(plain, sB), address(pools));
        feesA = nested.feeTokens(idA);
        _fees();
    }

    /// Fees on B, on A paid in plain, and on A paid in B's share.
    function _fees() internal {
        _swapSingle(idB, bToks[0], bToks[1], 1e21, true);
        _swapSingle(idA, plain, sB, 1e21, true);
        _swapSingle(idA, sB, plain, 1e21, true);
        _swapSingle(idB, bToks[1], bToks[0], 1e21, true);
    }

    function _owedOf(address[] memory list) internal view returns (uint256[] memory out) {
        out = new uint256[](list.length);
        for (uint256 i; i < list.length; i++) {
            out[i] = pools.owed(list[i]);
        }
    }

    function testToProtocolIsRefusedWhileTheAdapterIsApproved() public {
        vm.expectRevert(IndexPoolsState.AdapterApproved.selector);
        pools.toProtocol(idA, address(v4), feesA);
    }

    function testToProtocolRefusesANonVenue() public {
        pools.setAdapter(address(venueAdapter), false);
        vm.expectRevert(IndexPoolsState.NotVenue.selector);
        pools.toProtocol(idA, alice, feesA);
    }

    /// Anyone, after the revoke; the outer pool's extra fee tokens (the inner pool's tokens)
    /// and the inner share paid as a fee all move to `owed`, and `payProtocol` pays them out.
    function testToProtocolMovesExactlyEarnedOfEveryFeeToken() public {
        assertGt(feesA.length, 2, "the outer pool has extra fee tokens");
        pools.setAdapter(address(venueAdapter), false);
        uint256[] memory earned = pools.earned(idA, address(v4));
        uint256[] memory owed0 = _owedOf(feesA);
        bool sawShare;
        bool sawExtra;
        for (uint256 k; k < feesA.length; k++) {
            assertGt(earned[k], 0, "every fee token accrued");
            if (feesA[k] == sB) sawShare = true;
            if (k >= 2) sawExtra = true;
        }
        assertTrue(sawShare);
        assertTrue(sawExtra);
        vm.prank(makeAddr("anyone"));
        pools.toProtocol(idA, address(v4), feesA);
        uint256[] memory owed1 = _owedOf(feesA);
        uint256[] memory after_ = pools.earned(idA, address(v4));
        for (uint256 k; k < feesA.length; k++) {
            assertEq(owed1[k] - owed0[k], earned[k], "owed rose by exactly earned");
            assertEq(after_[k], 0, "nothing left in the venue's record");
        }
        // The protocol is paid in each token, the inner share as shares.
        for (uint256 k; k < feesA.length; k++) {
            uint256 held = ERC20(feesA[k]).balanceOf(protocol);
            uint256 paid = pools.payProtocol(feesA[k]);
            assertEq(paid, owed1[k]);
            assertEq(ERC20(feesA[k]).balanceOf(protocol) - held, paid);
            assertEq(pools.owed(feesA[k]), 0);
        }
        // A second send finds nothing.
        uint256[] memory owed2 = _owedOf(feesA);
        pools.toProtocol(idA, address(v4), feesA);
        _sameList(_owedOf(feesA), owed2);
    }

    function _sameList(uint256[] memory a, uint256[] memory b) internal pure {
        for (uint256 i; i < a.length; i++) {
            assertEq(a[i], b[i]);
        }
    }

    /// It touches only the named venue: another venue's earned stays, and the venue's
    /// record of an unlisted fee token stays.
    function testToProtocolTouchesOnlyTheListedTokensOfThatVenue() public {
        pools.setAdapter(address(venueAdapter), false);
        uint256[] memory morphoE = pools.earned(idA, address(morpho));
        uint256[] memory v4E = pools.earned(idA, address(v4));
        address[] memory first = new address[](1);
        first[0] = feesA[0];
        pools.toProtocol(idA, address(v4), first);
        uint256[] memory v4After = pools.earned(idA, address(v4));
        assertEq(v4After[0], 0);
        for (uint256 k = 1; k < feesA.length; k++) {
            assertEq(v4After[k], v4E[k]);
        }
        assertGt(morphoE[0], 0);
        _sameList(pools.earned(idA, address(morpho)), morphoE);
    }

    // ---------------------------------------------------------------- flash guard

    function _viaVenue(MockV4Custodian from, address token, address to, uint256 amount)
        internal
        pure
        returns (Call memory)
    {
        return _c(address(from), abi.encodeCall(MockV4Custodian.take, (token, to, amount)));
    }

    function _venuesOfAnotherAdapter() internal returns (MockV4Custodian x, MockV4Custodian y) {
        x = new MockV4Custodian();
        y = new MockV4Custodian();
        TestVenueAdapter other = new TestVenueAdapter();
        pools.setAdapter(address(other), true);
        address[] memory list = _two(address(x), address(y));
        registerMoreTestVenues(address(pools), other, list);
        _seed(idB, address(x), 1e23);
        _seed(idB, address(y), 1e23);
    }

    function _swapB() internal view returns (Call memory) {
        return _swapCall(idB, bToks[0], bToks[1], 1e20);
    }

    /// The guard covers venues of any adapter, and each venue keeps its own record.
    function testGuardIsPerVenueAcrossAdapters() public {
        (MockV4Custodian x, MockV4Custodian y) = _venuesOfAnotherAdapter();
        address a = address(actor);
        // x lends, a fee follows, the units return to x: refused.
        Call[] memory bad =
            _list(_viaVenue(x, sB, a, 1e21), _swapB(), _send(sB, address(x), 1e21));
        vm.expectRevert(IndexPoolsState.FlashedCustodian.selector);
        actor.run(bad);
        // x lends, a fee follows, other holdings go into y (which lent nothing): passes.
        _seed(idB, a, 1e21);
        Call[] memory ok =
            _list(_viaVenue(x, sB, a, 1e21), _swapB(), _send(sB, address(y), 1e21));
        actor.run(ok);
        // The same with no fee between passes for each venue.
        Call[] memory plainTrip = _list(_viaVenue(y, sB, a, 1e21), _send(sB, address(y), 1e21));
        actor.run(plainTrip);
        // y lends and a fee follows: x's loan is not y's, y's return is refused.
        Call[] memory cross = new Call[](4);
        cross[0] = _viaVenue(y, sB, a, 1e21);
        cross[1] = _swapB();
        cross[2] = _send(sB, address(x), 1e21);
        cross[3] = _send(sB, address(y), 1);
        vm.expectRevert(IndexPoolsState.FlashedCustodian.selector);
        actor.run(cross);
    }

    /// A venue-to-venue move marks the sender: a fee after it and shares back into the
    /// sender reverts; the receiver, which lent nothing, took them freely.
    function testVenueToVenueMoveMarksTheSender() public {
        (MockV4Custodian x, MockV4Custodian y) = _venuesOfAnotherAdapter();
        Call memory move = _viaVenue(x, sB, address(y), 1e21);
        Call memory back =
            _c(address(actor2), abi.encodeCall(actor2.run, (_list(_send(sB, address(x), 1)))));
        _seed(idB, address(actor2), 1);
        vm.expectRevert(IndexPoolsState.FlashedCustodian.selector);
        actor.run(_list(move, _swapB(), back));
        // Without the fee in between the same moves pass.
        actor.run(_list(move, back));
    }
}
