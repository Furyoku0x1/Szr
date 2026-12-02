// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { BalancerWorld, IndexRouter } from "./utils/IndexBalancerWorld.sol";

/// @dev The unlock that sends a waiting payment back has a gas cap (`docs/specs/index-
/// balancer-amsterdam.md`, I3; the review of 2026-12-01, finding 3). A payer whose token
/// burns gas when its receiver is paid could, uncapped, burn the hook's allowance there,
/// return cleanly and have the search before its swap skipped; capped, the unlock fails and
/// the swap is blocked, which only the payer can cause for its own swap.
contract IndexBalancerReleaseCapTest is BalancerWorld {
    address internal token;
    address internal unit;
    IndexPool internal pool;
    IndexRouter internal router;

    function setUp() public override {
        super.setUp();
        address[] memory list = _two(18, 18);
        (token, unit) = (list[0], list[1]);
        pool = _hookedAt(FULL_HOOK_GAS, list, _equal(2), _amounts(1000e18, 1000e18));
        _attach(pool, unit, token, _venue(token, unit, 1.05e18, DEEP, 3000), 1e15, 0);
        router = new IndexRouter(manager);
        IndexToken(unit).mint(address(router), 15e18);
        router.approve(unit, address(pool));
    }

    function _swapCall() internal view returns (bytes memory) {
        return abi.encode(
            address(pool),
            abi.encodeCall(
                IndexPool.swap, (unit, token, 10e18, true, 0, address(router), block.timestamp)
            )
        );
    }

    /// An honest payer's waiting payment is sent back and the swap is balanced.
    function testAnHonestWaitingPaymentIsStillSentBack() public {
        vm.recordLogs();
        router.payLocked(unit, 5e18, _swapCall());
        assertEq(router.markedAfter(), unit, "marked again");
        assertGe(_assertInvariants(pool), 1, "balanced");
    }

    /// A router that never holds the token: a user's tokens are pulled into the pool manager
    /// by `transferFrom`, and the return to the router is to a first-time recipient, a new
    /// balance slot (state gas under Amsterdam: 127,342 for the capped unlock, 35,093 today).
    /// Everything is in one top-level call, since Foundry treats the state at the start of a
    /// top-level call as original, which is what makes the slot new. It fails at a cap of
    /// 50,000 under the Amsterdam profile.
    function testAnHonestFirstTimeRecipientIsStillSentBack() public {
        IndexRouter fresh = new IndexRouter(manager);
        IndexToken(unit).mint(address(this), 15e18);
        IndexToken(unit).approve(address(fresh), 15e18);
        fresh.approve(unit, address(pool));
        vm.recordLogs();
        fresh.payFrom(unit, address(this), 15e18, _swapCallFor(fresh));
        assertEq(fresh.markedAfter(), unit, "marked again");
        assertGe(_assertInvariants(pool), 1, "balanced");
    }

    function _swapCallFor(IndexRouter payer) internal view returns (bytes memory) {
        return abi.encode(
            address(pool),
            abi.encodeCall(
                IndexPool.swap, (unit, token, 10e18, true, 0, address(payer), block.timestamp)
            )
        );
    }

    /// A token that burns a million gas in every transfer, the return's included.
    function testATokenThatBurnsGasOnTheReturnBlocksTheSwap() public {
        IndexToken(unit).setTransferBurn(1_000_000);
        vm.expectRevert(IndexPool.HookBlocked.selector);
        router.payLocked(unit, 5e18, _swapCall());
    }
}
