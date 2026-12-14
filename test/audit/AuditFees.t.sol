// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IndexPoolsAux } from "../../src/index/pools/IndexPoolsAux.sol";
import { IndexPoolsState } from "../../src/index/pools/IndexPoolsState.sol";
import { IndexShare } from "../../src/index/pools/IndexShare.sol";
import { IndexToken } from "../utils/IndexWorld.sol";
import { IndexPoolsWorld } from "../utils/IndexPoolsWorld.sol";

/// Vouches for whatever the test says.
contract AuditFeesAdapter {
    mapping(address => bool) public vouched;

    function setVouched(address venue) external {
        vouched[venue] = true;
    }

    function isVenue(address venue) external view returns (bool) {
        return vouched[venue];
    }
}

/// A contract holder that sends shares when told, standing in for a venue.
contract AuditFeesHolder {
    function send(IndexShare share, address to, uint256 amount) external {
        share.transfer(to, amount);
    }
}

/// Liquidity, shares and fee accounting: attacks that were tried and failed.
contract AuditFeesTest is IndexPoolsWorld {
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    /// Two pools listing the same token `shared`; returns both ids and the token list of each.
    function _twoPools() internal returns (uint256 first, uint256 second, address shared) {
        address[] memory three = _tokens(_same(18, 3));
        shared = three[1];
        address[] memory a = new address[](2);
        a[0] = three[0];
        a[1] = shared;
        address[] memory b = new address[](2);
        b[0] = shared;
        b[1] = three[2];
        first = _poolWithTokens(a, _equal(2), _units(1000, 1000), FEE);
        second = _poolWithTokens(b, _equal(2), _units(500, 500), FEE);
    }

    /// Everything the contract owes in `token`, read from its views.
    function _obligations(uint256[2] memory ids, address token, address[3] memory holders)
        internal
        view
        returns (uint256 total)
    {
        total = pools.owed(token);
        for (uint256 k; k < 2; k++) {
            uint256 id = ids[k];
            address[] memory list = pools.tokens(id);
            uint256[] memory bals = pools.balances(id);
            for (uint256 i; i < list.length; i++) {
                if (list[i] != token) continue;
                total += bals[i] + pools.unreleased(id, token);
                total += _earnedAll(id, i, holders);
            }
        }
        for (uint256 h; h < 3; h++) {
            total += pools.deferred(holders[h], token);
        }
    }

    function _earnedAll(uint256 id, uint256 index, address[3] memory holders)
        internal
        view
        returns (uint256 total)
    {
        for (uint256 h; h < 3; h++) {
            total += pools.earned(id, holders[h])[index];
        }
        total += pools.earned(id, pools.DEAD())[index];
    }

    /// The modules refuse every direct call, so no guard of `IndexPools` can be skipped.
    function testAttackFails_AuxDirectCallsRevert() public {
        IndexPoolsAux direct = poolsAux;
        vm.expectRevert(IndexPoolsState.DirectCall.selector);
        direct.join(1, 1, new uint256[](2), FAR);
        vm.expectRevert(IndexPoolsState.DirectCall.selector);
        direct.exit(1, 1, new uint256[](2), _none(), FAR);
        vm.expectRevert(IndexPoolsState.DirectCall.selector);
        direct.claim(address(1));
        vm.expectRevert(IndexPoolsState.DirectCall.selector);
        direct.collectFor(1, address(1), _none());
        vm.expectRevert(IndexPoolsState.DirectCall.selector);
        direct.toProtocol(1, address(1), _none());
    }

    /// A token shared by two pools stays covered through swaps, a donation, a deferred exit,
    /// a repeated claim, collects and protocol payment.
    function testAttackFails_SharedTokenStaysSolvent() public {
        (uint256 first, uint256 second, address shared) = _twoPools();
        address[] memory a = pools.tokens(first);
        address[] memory b = pools.tokens(second);
        _swapSingle(first, a[0], shared, 50e18, true);
        _swapSingle(second, b[1], shared, 20e18, true);
        _swapSingle(first, shared, a[0], 30e18, true);
        pools.donate(second, shared, 7e18);
        vm.warp(block.timestamp + 6 hours);
        // The creator (this contract) leaves half of pool one, deferring the shared token.
        address[] memory deferring = new address[](1);
        deferring[0] = shared;
        uint256 half = _share(first).balanceOf(address(this)) / 2;
        pools.exit(first, half, _zeros(2), deferring, FAR);
        uint256 owedHere = pools.deferred(address(this), shared);
        assertGt(owedHere, 0);
        _share(first).transfer(alice, half / 2);
        _share(second).transfer(bob, 1e20);
        uint256[2] memory ids = [first, second];
        address[3] memory holders = [address(this), alice, bob];
        uint256 held = _balanceOf(shared, address(pools));
        assertGe(held, _obligations(ids, shared, holders));
        assertLe(held - _obligations(ids, shared, holders), 100);
        // A second claim pays nothing.
        assertEq(pools.claim(shared), owedHere);
        assertEq(pools.claim(shared), 0);
        address[] memory one = new address[](1);
        one[0] = shared;
        pools.collect(first, one);
        pools.collect(second, one);
        vm.prank(alice);
        pools.collect(first, one);
        pools.payProtocol(shared);
        held = _balanceOf(shared, address(pools));
        uint256 owing = _obligations(ids, shared, holders);
        assertGe(held, owing);
        // Two-sided: only rounding dust is left over, so no bucket is missing from the sum.
        assertLe(held - owing, 100);
    }

    /// A large join made hours into a donation's release earns nothing of what had accrued.
    function testAttackFails_JoinBeforeLazyReleaseTakesNoPastAccrual() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 1000, address(0), 0);
        address token = pools.tokens(id)[0];
        pools.donate(id, token, 100e18);
        vm.warp(block.timestamp + 12 hours);
        address[] memory list = pools.tokens(id);
        _fundAll(alice, list, 1e40);
        uint256 supply = pools.totalSupply(id);
        vm.prank(alice);
        pools.join(id, supply * 100, _maxes(2), FAR);
        assertEq(pools.earned(id, alice)[0], 0);
        // A transfer forces nothing new into alice's record within the block.
        vm.prank(alice);
        _share(id).transfer(bob, 1);
        assertEq(pools.earned(id, alice)[0], 0);
        assertEq(pools.earned(id, bob)[0], 0);
    }

    /// Shares sent into and out of a venue carry no fees, so neither the depositor's fees
    /// nor the venue's can be taken by moving shares, and only the adapter collects them.
    function testAttackFails_VenueTransfersMoveNoFees() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 1000, address(0), 0);
        address[] memory list = pools.tokens(id);
        AuditFeesAdapter adapter = new AuditFeesAdapter();
        AuditFeesHolder venue = new AuditFeesHolder();
        adapter.setVouched(address(venue));
        pools.setAdapter(address(adapter), true);
        pools.registerVenue(address(venue), address(adapter));
        vm.roll(block.number + 1);
        IndexShare share = _share(id);
        share.transfer(address(venue), share.balanceOf(address(this)) / 2);
        _swapSingle(id, list[0], list[1], 40e18, true);
        uint256 venueEarned = pools.earned(id, address(venue))[0];
        uint256 mineBefore = pools.earned(id, address(this))[0];
        assertGt(venueEarned, 0);
        // Sending more into the venue keeps the sender's fees with the sender.
        share.transfer(address(venue), 1e20);
        assertEq(pools.earned(id, address(this))[0], mineBefore);
        // Taking every venue share out gives the receiver none of the venue's fees.
        venue.send(share, bob, share.balanceOf(address(venue)));
        assertEq(pools.earned(id, bob)[0], 0);
        assertEq(pools.earned(id, address(venue))[0], venueEarned);
        vm.prank(address(venue));
        vm.expectRevert(IndexPoolsState.VenueCollect.selector);
        pools.collect(id, list);
        vm.prank(bob);
        vm.expectRevert(IndexPoolsState.NotAdapter.selector);
        pools.collectFor(id, address(venue), list);
        vm.prank(address(adapter));
        uint256[] memory paid = pools.collectFor(id, address(venue), list);
        assertEq(paid[0], venueEarned);
        assertEq(IndexToken(list[0]).balanceOf(address(adapter)), venueEarned);
    }
}
